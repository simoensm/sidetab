package com.simoens.sidetab;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;

/**
 * SideTab for Android: shows the Mac's extra display at the tablet's full
 * refresh rate and sends touches and S Pen input back.
 *
 * The Mac reaches this app through the USB cable: SideTab on the Mac runs
 * "adb reverse", so 127.0.0.1:8082 on the tablet is SideTab's video port.
 */
public final class MainActivity extends Activity implements SurfaceHolder.Callback, StreamClient.Listener {

    private final Handler main = new Handler(Looper.getMainLooper());
    private FrameLayout root;
    private SurfaceView surfaceView;
    private TextView status;
    private StreamClient client;
    private InputTracker input;
    private int videoWidth;
    private int videoHeight;
    private float refreshRate = 60f;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        useFastestRefreshRate();

        root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);

        surfaceView = new SurfaceView(this);
        surfaceView.getHolder().addCallback(this);
        root.addView(surfaceView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        status = new TextView(this);
        status.setTextColor(Color.rgb(161, 161, 166));
        status.setTextSize(17);
        status.setGravity(Gravity.CENTER);
        status.setPadding(48, 48, 48, 48);
        status.setText(R.string.connecting);
        root.addView(status, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER));

        setContentView(root);
        root.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> layoutVideo());
    }

    @Override
    protected void onResume() {
        super.onResume();
        hideSystemBars();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) hideSystemBars();
    }

    /** Full screen; the system bars come back with a swipe from the edge. */
    private void hideSystemBars() {
        WindowInsetsController controller = getWindow().getInsetsController();
        if (controller == null) return;
        controller.hide(WindowInsets.Type.systemBars());
        controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
    }

    /** Asks for the display mode with the highest refresh rate at the current resolution (120 Hz on a Tab S9). */
    private void useFastestRefreshRate() {
        Display display = getDisplay();
        if (display == null) return;
        Display.Mode current = display.getMode();
        Display.Mode best = current;
        for (Display.Mode mode : display.getSupportedModes()) {
            if (mode.getPhysicalWidth() == current.getPhysicalWidth()
                    && mode.getPhysicalHeight() == current.getPhysicalHeight()
                    && mode.getRefreshRate() > best.getRefreshRate()) {
                best = mode;
            }
        }
        refreshRate = best.getRefreshRate();
        WindowManager.LayoutParams params = getWindow().getAttributes();
        params.preferredDisplayModeId = best.getModeId();
        params.preferredRefreshRate = best.getRefreshRate();
        getWindow().setAttributes(params);
    }

    // ---- Surface ----

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        Surface surface = holder.getSurface();
        // Tell Android this surface is video at the screen's full rate, so it
        // doesn't drop the panel to 60 Hz to save power.
        try {
            surface.setFrameRate(refreshRate, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
        } catch (RuntimeException ignored) {
            // Older Android: the window's preferred mode still applies.
        }
        int[] size = screenSize();
        client = new StreamClient("127.0.0.1", 8082, surface, size[0], size[1], refreshRate, this);
        input = new InputTracker(this, surfaceView, client);
        surfaceView.setOnTouchListener((v, event) -> input.onTouch(event));
        surfaceView.setOnGenericMotionListener((v, event) -> input.onGenericMotion(event));
        client.start();
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        if (input != null) input.cancel();
        if (client != null) client.stop();
        client = null;
        input = null;
    }

    /** Landscape screen size in real pixels. */
    private int[] screenSize() {
        Display display = getDisplay();
        Display.Mode mode = display != null ? display.getMode() : null;
        int w = mode != null ? mode.getPhysicalWidth() : root.getWidth();
        int h = mode != null ? mode.getPhysicalHeight() : root.getHeight();
        return new int[] { Math.max(w, h), Math.min(w, h) };
    }

    /** Sizes the video to fit the screen without stretching (thin bars if the shapes differ). */
    private void layoutVideo() {
        int viewW = root.getWidth();
        int viewH = root.getHeight();
        if (viewW == 0 || viewH == 0) return;
        int w = viewW;
        int h = viewH;
        if (videoWidth > 0 && videoHeight > 0) {
            float scale = Math.min(viewW / (float) videoWidth, viewH / (float) videoHeight);
            w = Math.round(videoWidth * scale);
            h = Math.round(videoHeight * scale);
        }
        FrameLayout.LayoutParams params = (FrameLayout.LayoutParams) surfaceView.getLayoutParams();
        if (params.width != w || params.height != h) {
            params.width = w;
            params.height = h;
            params.gravity = Gravity.CENTER;
            surfaceView.setLayoutParams(params);
        }
    }

    // ---- StreamClient.Listener (called on background threads) ----

    @Override
    public void onStatus(int messageId) {
        main.post(() -> {
            status.setText(messageId);
            status.setVisibility(View.VISIBLE);
        });
    }

    @Override
    public void onVideoSize(int width, int height) {
        main.post(() -> {
            videoWidth = width;
            videoHeight = height;
            layoutVideo();
        });
    }

    @Override
    public void onFirstFrame() {
        main.post(() -> status.setVisibility(View.GONE));
    }
}
