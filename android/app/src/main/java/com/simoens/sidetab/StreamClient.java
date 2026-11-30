package com.simoens.sidetab;

import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.SystemClock;
import android.view.Surface;

import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Connects to SideTab on the Mac, decodes the H.264 stream straight onto the
 * screen and sends text lines (hello, input, stats) back.
 *
 * Wire format, Mac to tablet: [4-byte big-endian length][1-byte kind][payload]
 *   kind 1 = video: 1 flag byte (1 = keyframe) + H.264 in Annex B form
 *   kind 2 = text:  "on", "off" or "key=value"
 * Tablet to Mac: one UTF-8 line per message.
 */
final class StreamClient {

    interface Listener {
        void onStatus(int messageId);
        void onVideoSize(int width, int height);
        void onFirstFrame();
    }

    private static final int KIND_VIDEO = 1;
    private static final int KIND_TEXT = 2;

    private final String host;
    private final int port;
    private final Surface surface;
    private final int screenWidth;
    private final int screenHeight;
    private final float refreshRate;
    private final Listener listener;
    private final ExecutorService writer = Executors.newSingleThreadExecutor();

    private volatile boolean running;
    private volatile Socket socket;
    private volatile OutputStream out;
    private Thread readThread;
    private Thread renderThread;

    // Decoder state (network thread, except where noted)
    private volatile MediaCodec codec;
    private byte[] codecSps;
    private boolean waitingForKeyframe = true;
    private boolean macIsOn = true;
    private volatile boolean shownFirstFrame;
    private long lastKeyframeRequest;

    // Stats (any thread)
    private final AtomicInteger received = new AtomicInteger();
    private final AtomicInteger rendered = new AtomicInteger();
    private final AtomicInteger decodeMicros = new AtomicInteger();
    private volatile long maxGapMs;
    private long lastArrival;
    private long lastStats = SystemClock.uptimeMillis();

    StreamClient(String host, int port, Surface surface, int screenWidth, int screenHeight,
                 float refreshRate, Listener listener) {
        this.host = host;
        this.port = port;
        this.surface = surface;
        this.screenWidth = screenWidth;
        this.screenHeight = screenHeight;
        this.refreshRate = refreshRate;
        this.listener = listener;
    }

    void start() {
        running = true;
        readThread = new Thread(this::run, "SideTab network");
        readThread.setPriority(Thread.MAX_PRIORITY);
        readThread.start();
    }

    void stop() {
        running = false;
        closeSocket();
        if (readThread != null) readThread.interrupt();
        releaseCodec();
        writer.shutdownNow();
    }

    /** Queues one message (a JSON line) for the Mac. Safe from any thread. */
    void send(String line) {
        OutputStream stream = out;
        if (stream == null || !running) return;
        try {
            writer.execute(() -> {
                try {
                    stream.write((line + "\n").getBytes(StandardCharsets.UTF_8));
                    stream.flush();
                } catch (IOException ignored) {
                    // The read loop notices the broken connection and reconnects.
                }
            });
        } catch (RuntimeException ignored) {
            // Writer already shut down.
        }
    }

    // ---- Connection ----

    private void run() {
        while (running) {
            listener.onStatus(R.string.connecting);
            try (Socket s = new Socket()) {
                s.setTcpNoDelay(true);
                s.setReceiveBufferSize(1 << 20);
                s.connect(new InetSocketAddress(host, port), 2000);
                socket = s;
                out = s.getOutputStream();
                send("{\"type\":\"hello\",\"w\":" + screenWidth + ",\"h\":" + screenHeight
                        + ",\"refresh\":" + Math.round(refreshRate) + ",\"native\":true}");
                readLoop(new DataInputStream(new BufferedInputStream(s.getInputStream(), 1 << 18)));
            } catch (IOException e) {
                // Not connected or connection lost: try again shortly.
            } finally {
                out = null;
                socket = null;
                releaseCodec();
                shownFirstFrame = false;
                waitingForKeyframe = true;
            }
            if (!running) break;
            listener.onStatus(R.string.waiting_for_mac);
            SystemClock.sleep(1000);
        }
    }

    private void closeSocket() {
        Socket s = socket;
        if (s != null) {
            try { s.close(); } catch (IOException ignored) { }
        }
    }

    private void readLoop(DataInputStream in) throws IOException {
        byte[] buffer = new byte[1 << 20];
        while (running) {
            int length = in.readInt();
            if (length <= 0 || length > 64 << 20) throw new IOException("bad message length");
            int kind = in.readUnsignedByte();
            int payload = length - 1;
            if (buffer.length < payload) buffer = new byte[Math.max(payload, buffer.length * 2)];
            in.readFully(buffer, 0, payload);
            if (kind == KIND_VIDEO) {
                handleFrame(buffer, payload);
            } else if (kind == KIND_TEXT) {
                handleText(new String(buffer, 0, payload, StandardCharsets.UTF_8));
            }
            maybeSendStats();
        }
    }

    private void handleText(String text) {
        if (text.equals("off")) {
            macIsOn = false;
            releaseCodec();
            shownFirstFrame = false;
            waitingForKeyframe = true;
            listener.onStatus(R.string.mac_off);
        } else if (text.equals("on")) {
            macIsOn = true;
            if (!shownFirstFrame) listener.onStatus(R.string.connecting);
        }
        // "key=value" settings are for the browser viewer; nothing to do here.
    }

    private void requestKeyframe() {
        long now = SystemClock.uptimeMillis();
        if (now - lastKeyframeRequest > 500) {
            lastKeyframeRequest = now;
            send("key");
        }
    }

    // ---- Decoding ----

    private void handleFrame(byte[] data, int length) {
        if (!macIsOn || length < 2) return;
        long now = SystemClock.uptimeMillis();
        if (lastArrival != 0) maxGapMs = Math.max(maxGapMs, now - lastArrival);
        lastArrival = now;
        received.incrementAndGet();

        boolean keyframe = data[0] == 1;
        int offset = 1;
        int size = length - 1;

        if (keyframe) {
            byte[][] parameterSets = findParameterSets(data, offset, size);
            if (parameterSets == null) return;
            if (codec == null || !Arrays.equals(parameterSets[0], codecSps)) {
                openCodec(parameterSets[0], parameterSets[1]);
                if (codec == null) return;
            }
            waitingForKeyframe = false;
        } else if (waitingForKeyframe || codec == null) {
            return;
        }

        MediaCodec decoder = codec;
        try {
            int index = decoder.dequeueInputBuffer(20_000);
            if (index < 0) {
                // Decoder is backed up: skip to a fresh keyframe rather than lag.
                waitingForKeyframe = true;
                requestKeyframe();
                return;
            }
            ByteBuffer input = decoder.getInputBuffer(index);
            if (input == null || input.capacity() < size) {
                decoder.queueInputBuffer(index, 0, 0, 0, 0);
                waitingForKeyframe = true;
                requestKeyframe();
                return;
            }
            input.clear();
            input.put(data, offset, size);
            long ptsMicros = System.nanoTime() / 1000;
            decoder.queueInputBuffer(index, 0, size, ptsMicros, keyframe ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
        } catch (IllegalStateException e) {
            // Decoder broke (e.g. the screen went off). Start again from a keyframe.
            releaseCodec();
            waitingForKeyframe = true;
            requestKeyframe();
        }
    }

    private void openCodec(byte[] sps, byte[] pps) {
        releaseCodec();
        try {
            // The real size comes from the SPS; the decoder reports it once it starts.
            MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 1920, 1080);
            format.setByteBuffer("csd-0", ByteBuffer.wrap(sps));
            format.setByteBuffer("csd-1", ByteBuffer.wrap(pps));
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);        // hand frames over immediately
            format.setInteger(MediaFormat.KEY_PRIORITY, 0);           // real time
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, Math.max(60, Math.round(refreshRate)));
            format.setInteger(MediaFormat.KEY_MAX_WIDTH, 4096);
            format.setInteger(MediaFormat.KEY_MAX_HEIGHT, 2304);
            MediaCodec decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            decoder.configure(format, surface, null, 0);
            decoder.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT);
            decoder.start();
            codec = decoder;
            codecSps = sps;
            renderThread = new Thread(() -> renderLoop(decoder), "SideTab render");
            renderThread.setPriority(Thread.MAX_PRIORITY);
            renderThread.start();
        } catch (IOException | RuntimeException e) {
            codec = null;
            codecSps = null;
            listener.onStatus(R.string.cannot_play);
        }
    }

    /** Puts every decoded frame on screen the moment it is ready. */
    private void renderLoop(MediaCodec decoder) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        while (running && codec == decoder) {
            int index;
            try {
                index = decoder.dequeueOutputBuffer(info, 50_000);
            } catch (IllegalStateException e) {
                return;
            }
            if (index >= 0) {
                long delay = System.nanoTime() / 1000 - info.presentationTimeUs;
                if (delay >= 0 && delay < 1_000_000) decodeMicros.addAndGet((int) delay);
                try {
                    decoder.releaseOutputBuffer(index, true);
                } catch (IllegalStateException e) {
                    return;
                }
                rendered.incrementAndGet();
                if (!shownFirstFrame) {
                    shownFirstFrame = true;
                    listener.onFirstFrame();
                }
            } else if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                try {
                    MediaFormat format = decoder.getOutputFormat();
                    int width = format.getInteger(MediaFormat.KEY_WIDTH);
                    int height = format.getInteger(MediaFormat.KEY_HEIGHT);
                    if (format.containsKey("crop-right") && format.containsKey("crop-left")) {
                        width = format.getInteger("crop-right") - format.getInteger("crop-left") + 1;
                    }
                    if (format.containsKey("crop-bottom") && format.containsKey("crop-top")) {
                        height = format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1;
                    }
                    listener.onVideoSize(width, height);
                } catch (RuntimeException ignored) {
                    // Size unknown: the picture just fills the screen.
                }
            }
        }
    }

    private void releaseCodec() {
        MediaCodec decoder = codec;
        codec = null;
        codecSps = null;
        if (decoder == null) return;
        try { decoder.stop(); } catch (RuntimeException ignored) { }
        try { decoder.release(); } catch (RuntimeException ignored) { }
    }

    /** Returns { SPS, PPS }, each with its start code, from a keyframe; null if missing. */
    static byte[][] findParameterSets(byte[] data, int offset, int length) {
        byte[] sps = null;
        byte[] pps = null;
        int end = offset + length;
        int start = nextStartCode(data, offset, end);
        while (start >= 0 && (sps == null || pps == null)) {
            int header = start + 4;
            if (header >= end) break;
            int next = nextStartCode(data, header, end);
            int unitEnd = next < 0 ? end : next;
            int type = data[header] & 0x1f;
            if (type == 7 && sps == null) sps = Arrays.copyOfRange(data, start, unitEnd);
            else if (type == 8 && pps == null) pps = Arrays.copyOfRange(data, start, unitEnd);
            else if (type == 5) break;   // the picture itself; parameter sets come before it
            start = next;
        }
        return sps != null && pps != null ? new byte[][] { sps, pps } : null;
    }

    /** Index of the next 00 00 00 01 start code at or after {@code from}, or -1. */
    private static int nextStartCode(byte[] data, int from, int end) {
        for (int i = from; i + 3 < end; i++) {
            if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) return i;
        }
        return -1;
    }

    // ---- Stats ----

    private void maybeSendStats() {
        long now = SystemClock.uptimeMillis();
        if (now - lastStats < 2000) return;
        long elapsed = now - lastStats;
        lastStats = now;
        int frames = received.getAndSet(0);
        int shown = rendered.getAndSet(0);
        int micros = decodeMicros.getAndSet(0);
        long gap = maxGapMs;
        maxGapMs = 0;
        if (frames == 0) return;
        send("{\"type\":\"stats\",\"native\":true,\"recvFps\":" + Math.round(frames * 1000f / elapsed)
                + ",\"drawnFps\":" + Math.round(shown * 1000f / elapsed)
                + ",\"decodeMs\":" + (shown > 0 ? Math.round(micros / 1000f / shown) : 0)
                + ",\"maxGapMs\":" + gap
                + ",\"refresh\":" + Math.round(refreshRate) + "}");
    }
}
