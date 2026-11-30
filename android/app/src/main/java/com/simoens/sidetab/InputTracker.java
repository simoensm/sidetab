package com.simoens.sidetab;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Choreographer;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;

import java.util.Locale;

/**
 * Turns touches and S Pen input on the video into the same messages the
 * browser viewer sends, so the Mac handles both the same way.
 *
 * S Pen: hover moves the pointer, the tip clicks and drags, the side button
 * held while tapping right-clicks.
 * Fingers: tap = click, double tap = double-click, long press = right-click,
 * two fingers scroll (with momentum), a quick two-finger tap right-clicks.
 * Sliding one finger does nothing.
 * Palm rejection: fingers are ignored while the pen is near the screen.
 */
final class InputTracker {

    private enum Gesture { NONE, TAP, HOLD, IDLE, TWO, SCROLL, DONE }

    private static final long LONG_PRESS_MS = 450;
    private static final float SLIDE_PX = 12f;
    private static final float SCROLL_START_PX = 14f;

    private final View view;
    private final StreamClient client;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final float density;

    // Pen
    private boolean penDown;
    private long penNearUntil;

    // Fingers
    private Gesture gesture = Gesture.NONE;
    private long gestureStart;
    private float startX, startY;           // first finger, view pixels
    private float lastX, lastY;              // latest position of the first finger
    private float startCx, startCy;          // midpoint of two fingers when they landed
    private float lastCx, lastCy;
    private boolean scrolling;
    private float velocityX, velocityY;      // pixels per millisecond
    private long velocityTime;
    private Momentum momentum;

    private final Runnable longPress = () -> {
        if (gesture != Gesture.TAP) return;
        gesture = Gesture.HOLD;              // right-click when lifted
        view().performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
    };

    InputTracker(Context context, View view, StreamClient client) {
        this.view = view;
        this.client = client;
        this.density = context.getResources().getDisplayMetrics().density;
    }

    private View view() {
        return view;
    }

    void cancel() {
        handler.removeCallbacks(longPress);
        stopMomentum();
        endScroll();
        if (penDown) send("up", lastX, lastY, null);
        penDown = false;
        gesture = Gesture.NONE;
    }

    // ---- Events ----

    boolean onTouch(MotionEvent event) {
        int tool = event.getToolType(0);
        if (tool == MotionEvent.TOOL_TYPE_STYLUS || tool == MotionEvent.TOOL_TYPE_ERASER
                || tool == MotionEvent.TOOL_TYPE_MOUSE) {
            onPen(event);
        } else {
            onFingers(event);
        }
        return true;
    }

    /** Hovering S Pen (and mouse) movement. */
    boolean onGenericMotion(MotionEvent event) {
        int tool = event.getToolType(0);
        if (tool != MotionEvent.TOOL_TYPE_STYLUS && tool != MotionEvent.TOOL_TYPE_ERASER
                && tool != MotionEvent.TOOL_TYPE_MOUSE) {
            return false;
        }
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_HOVER_ENTER:
            case MotionEvent.ACTION_HOVER_MOVE:
                penNear(600);
                send("move", event.getX(), event.getY(), null);
                return true;
            case MotionEvent.ACTION_HOVER_EXIT:
                penNear(400);
                return true;
            default:
                return false;
        }
    }

    private void penNear(long ms) {
        penNearUntil = SystemClock.uptimeMillis() + ms;
        if (gesture != Gesture.NONE && gesture != Gesture.DONE) {
            // A palm touched first: drop it.
            handler.removeCallbacks(longPress);
            endScroll();
            gesture = Gesture.DONE;
        }
    }

    private void onPen(MotionEvent event) {
        penNear(600);
        float x = event.getX();
        float y = event.getY();
        lastX = x;
        lastY = y;
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                penDown = true;
                boolean side = (event.getButtonState() & (MotionEvent.BUTTON_STYLUS_PRIMARY
                        | MotionEvent.BUTTON_STYLUS_SECONDARY | MotionEvent.BUTTON_SECONDARY)) != 0
                        || event.getToolType(0) == MotionEvent.TOOL_TYPE_ERASER;
                send("down", x, y, side ? "1" : "0");
                break;
            case MotionEvent.ACTION_MOVE:
                send("move", x, y, null);
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                if (penDown) send("up", x, y, null);
                penDown = false;
                break;
            default:
                break;
        }
    }

    private void onFingers(MotionEvent event) {
        long now = SystemClock.uptimeMillis();
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN: {
                if (now < penNearUntil) {           // palm rejection
                    gesture = Gesture.DONE;
                    return;
                }
                stopMomentum();
                startX = lastX = event.getX();
                startY = lastY = event.getY();
                send("point", startX, startY, null);   // pointer goes where you touch
                gesture = Gesture.TAP;
                gestureStart = now;
                handler.removeCallbacks(longPress);
                handler.postDelayed(longPress, LONG_PRESS_MS);
                break;
            }
            case MotionEvent.ACTION_POINTER_DOWN: {
                if (event.getPointerCount() == 2
                        && (gesture == Gesture.TAP || gesture == Gesture.HOLD || gesture == Gesture.IDLE)) {
                    handler.removeCallbacks(longPress);
                    gesture = Gesture.TWO;          // becomes a scroll once the fingers move
                    gestureStart = now;
                    startCx = lastCx = midX(event);
                    startCy = lastCy = midY(event);
                    velocityX = velocityY = 0;
                    velocityTime = now;
                }
                break;
            }
            case MotionEvent.ACTION_MOVE: {
                if (gesture == Gesture.DONE || gesture == Gesture.NONE) return;
                lastX = event.getX(0);
                lastY = event.getY(0);
                if (event.getPointerCount() == 1) {
                    if ((gesture == Gesture.TAP || gesture == Gesture.HOLD)
                            && Math.hypot(lastX - startX, lastY - startY) > SLIDE_PX * density) {
                        handler.removeCallbacks(longPress);
                        gesture = Gesture.IDLE;     // one finger sliding does nothing
                    }
                    return;
                }
                float cx = midX(event);
                float cy = midY(event);
                if (gesture == Gesture.TWO
                        && Math.hypot(cx - startCx, cy - startCy) > SCROLL_START_PX * density) {
                    gesture = Gesture.SCROLL;
                    // Include the movement made before it counted as a scroll.
                    lastCx = startCx;
                    lastCy = startCy;
                }
                if (gesture == Gesture.SCROLL) {
                    float dx = cx - lastCx;
                    float dy = cy - lastCy;
                    lastCx = cx;
                    lastCy = cy;
                    trackVelocity(dx, dy, now);
                    scrollBy(dx, dy, cx, cy);
                }
                break;
            }
            case MotionEvent.ACTION_POINTER_UP: {
                if (gesture == Gesture.SCROLL) {
                    endScroll();
                    startMomentum(now);
                    gesture = Gesture.DONE;
                } else if (gesture == Gesture.TWO) {
                    if (now - gestureStart < 350) send("right", midX(event), midY(event), null);   // two-finger tap
                    gesture = Gesture.DONE;
                }
                break;
            }
            case MotionEvent.ACTION_UP: {
                handler.removeCallbacks(longPress);
                float x = event.getX();
                float y = event.getY();
                if (gesture == Gesture.TAP) {
                    send("down", x, y, "0");        // tap = click (twice = double-click)
                    send("up", x, y, null);
                } else if (gesture == Gesture.HOLD) {
                    send("right", x, y, null);      // long press = right-click
                } else if (gesture == Gesture.SCROLL) {
                    endScroll();
                    startMomentum(now);
                }
                gesture = Gesture.NONE;
                break;
            }
            case MotionEvent.ACTION_CANCEL: {
                handler.removeCallbacks(longPress);
                endScroll();
                gesture = Gesture.NONE;
                break;
            }
            default:
                break;
        }
    }

    private static float midX(MotionEvent e) {
        return (e.getX(0) + e.getX(1)) / 2f;
    }

    private static float midY(MotionEvent e) {
        return (e.getY(0) + e.getY(1)) / 2f;
    }

    // ---- Scrolling ----

    private void scrollBy(float dx, float dy, float atX, float atY) {
        if (dx == 0 && dy == 0) return;
        float w = Math.max(1, view.getWidth());
        float h = Math.max(1, view.getHeight());
        if (!scrolling) {
            scrolling = true;
            client.send(String.format(Locale.US,
                    "{\"type\":\"input\",\"e\":\"scroll\",\"ph\":\"begin\",\"dx\":%.6f,\"dy\":%.6f,\"x\":%.5f,\"y\":%.5f}",
                    dx / w, dy / h, clamp(atX / w), clamp(atY / h)));
        } else {
            client.send(String.format(Locale.US,
                    "{\"type\":\"input\",\"e\":\"scroll\",\"ph\":\"change\",\"dx\":%.6f,\"dy\":%.6f}", dx / w, dy / h));
        }
    }

    private void endScroll() {
        if (scrolling) client.send("{\"type\":\"input\",\"e\":\"scroll\",\"ph\":\"end\",\"dx\":0,\"dy\":0}");
        scrolling = false;
    }

    private void trackVelocity(float dx, float dy, long now) {
        float dt = Math.max(1, now - velocityTime);
        velocityX = 0.6f * (dx / dt) + 0.4f * velocityX;
        velocityY = 0.6f * (dy / dt) + 0.4f * velocityY;
        velocityTime = now;
    }

    private void startMomentum(long now) {
        if (now - velocityTime > 60) return;                       // fingers had stopped
        if (Math.hypot(velocityX, velocityY) < 0.35f * density) return;
        momentum = new Momentum(velocityX, velocityY);
        Choreographer.getInstance().postFrameCallback(momentum);
    }

    private void stopMomentum() {
        if (momentum != null) {
            Choreographer.getInstance().removeFrameCallback(momentum);
            momentum = null;
        }
    }

    /** Keeps scrolling after a flick and slows down like iOS does. */
    private final class Momentum implements Choreographer.FrameCallback {
        private float vx;
        private float vy;
        private long lastNanos;

        Momentum(float vx, float vy) {
            this.vx = vx;
            this.vy = vy;
        }

        @Override
        public void doFrame(long frameTimeNanos) {
            if (momentum != this) return;
            if (lastNanos == 0) lastNanos = frameTimeNanos;
            float dt = (frameTimeNanos - lastNanos) / 1_000_000f;
            lastNanos = frameTimeNanos;
            float decay = (float) Math.pow(0.996, dt);
            vx *= decay;
            vy *= decay;
            if (Math.hypot(vx, vy) < 0.03f * density) {
                momentum = null;
                return;
            }
            float w = Math.max(1, view.getWidth());
            float h = Math.max(1, view.getHeight());
            if (dt > 0) {
                client.send(String.format(Locale.US,
                        "{\"type\":\"input\",\"e\":\"scroll\",\"ph\":\"mchange\",\"dx\":%.6f,\"dy\":%.6f}",
                        vx * dt / w, vy * dt / h));
            }
            Choreographer.getInstance().postFrameCallback(this);
        }
    }

    // ---- Messages ----

    private void send(String kind, float x, float y, String button) {
        float w = Math.max(1, view.getWidth());
        float h = Math.max(1, view.getHeight());
        String b = button == null ? "" : ",\"b\":" + button;
        client.send(String.format(Locale.US, "{\"type\":\"input\",\"e\":\"%s\",\"x\":%.5f,\"y\":%.5f%s}",
                kind, clamp(x / w), clamp(y / h), b));
    }

    private static float clamp(float v) {
        return Math.max(0f, Math.min(1f, v));
    }
}
