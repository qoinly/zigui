package io.qoinly.zigui;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.RectF;
import android.graphics.SurfaceTexture;
import android.graphics.drawable.GradientDrawable;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.graphics.ImageFormat;
import android.media.Image;
import android.media.ImageReader;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Log;
import android.util.Size;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import java.nio.ByteBuffer;
import java.util.Arrays;

// The camera QR scanner behind napi.qr. It is its own activity so it owns its permission
// prompt, its lifecycle (the camera closes in onPause) and Back. Camera2 only, no library:
// a preview on a TextureView and a small YUV stream whose luma plane native decodes (pure
// Zig). The result goes to native once, then the activity finishes.
public class ZiguiQrScanActivity extends Activity {
    // Outcome codes, matching napi/qr.zig.
    private static final int TEXT = 1;
    private static final int CANCELLED = 2;
    private static final int DENIED = 3;
    private static final int UNAVAILABLE = 4;

    private static final int PERMISSION_REQUEST = 7301;
    // A decode every 100 ms at most: a busy scan never holds a core.
    private static final long DECODE_GAP_MS = 100;
    // Small frames decode fast and a QR code fills enough of them.
    private static final int WANT_W = 640;
    private static final int WANT_H = 480;
    private static final int MAX_W = 1280;
    private static final int MAX_H = 720;

    private TextureView preview;
    // The camera of this open, if any; the UI thread owns the field, the camera thread the
    // object's insides. Set the moment an open starts, so a second open never races it.
    private Cam cam;
    private Size previewSize;
    private int sensorOrientation;
    private boolean asked;
    private boolean reported;
    // Set on the camera thread at the first hit; no frame decodes after it.
    private volatile boolean found;
    private long lastDecode;

    // False when the activity cannot start, most likely because the app's manifest does not
    // declare it; native then reports the scan as unavailable.
    // `secure`: the window is kept out of screenshots, recordings, casts and the recent apps
    // card, for a code that is a secret.
    public static boolean start(Activity from, String prompt, boolean secure) {
        Intent i = new Intent(from, ZiguiQrScanActivity.class);
        i.putExtra("prompt", prompt);
        i.putExtra("secure", secure);
        try {
            from.startActivity(i);
            return true;
        } catch (RuntimeException e) {
            Log.w("zigui", "QR scanner did not start (is it in the manifest?)", e);
            return false;
        }
    }

    private static native boolean nativeDecode(ByteBuffer luma, int w, int h, int stride);

    private static native void nativeOnResult(int code);

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        // Before the first frame: a picture taken while it is up never shows the camera.
        if (getIntent().getBooleanExtra("secure", false)) {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        }
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        preview = new TextureView(this);
        root.addView(preview, new FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        root.addView(viewfinder(), new FrameLayout.LayoutParams(dp(240), dp(240), Gravity.CENTER));
        final View close = closeButton();
        int corner = Gravity.TOP | Gravity.START;
        root.addView(close, new FrameLayout.LayoutParams(dp(48), dp(48), corner));
        final TextView hint = prompt(getIntent().getStringExtra("prompt"));
        int wrap = ViewGroup.LayoutParams.WRAP_CONTENT;
        int match = ViewGroup.LayoutParams.MATCH_PARENT;
        root.addView(hint, new FrameLayout.LayoutParams(match, wrap, Gravity.BOTTOM));
        // Edge to edge: keep the close button and the prompt clear of the system bars.
        root.setOnApplyWindowInsetsListener(new View.OnApplyWindowInsetsListener() {
            public WindowInsets onApplyWindowInsets(View v, WindowInsets in) {
                FrameLayout.LayoutParams c = (FrameLayout.LayoutParams) close.getLayoutParams();
                c.topMargin = in.getSystemWindowInsetTop() + dp(4);
                c.leftMargin = in.getSystemWindowInsetLeft() + dp(4);
                close.setLayoutParams(c);
                hint.setPadding(dp(24), dp(20), dp(24), in.getSystemWindowInsetBottom() + dp(28));
                return in;
            }
        });
        setContentView(root);
        // Android 13 and up: Back reports the cancel before the activity goes, so the app
        // has it the moment it shows again.
        if (Build.VERSION.SDK_INT >= 33) {
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT, new OnBackInvokedCallback() {
                    public void onBackInvoked() {
                        finishWith(CANCELLED);
                    }
                });
        }
    }

    private int dp(float v) {
        return Math.round(TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }

    private View viewfinder() {
        View v = new View(this);
        GradientDrawable d = new GradientDrawable();
        d.setCornerRadius(dp(20));
        d.setStroke(dp(3), Color.WHITE);
        d.setColor(Color.TRANSPARENT);
        v.setBackground(d);
        return v;
    }

    private View closeButton() {
        TextView b = new TextView(this);
        b.setText("\u2715"); // MULTIPLICATION X
        b.setTextColor(Color.WHITE);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 22);
        b.setGravity(Gravity.CENTER);
        GradientDrawable d = new GradientDrawable();
        d.setShape(GradientDrawable.OVAL);
        d.setColor(0x66000000);
        b.setBackground(d);
        b.setContentDescription("Close");
        b.setOnClickListener(new View.OnClickListener() {
            public void onClick(View v) {
                finishWith(CANCELLED);
            }
        });
        return b;
    }

    private TextView prompt(String text) {
        TextView t = new TextView(this);
        t.setText(text == null ? "" : text);
        t.setTextColor(Color.WHITE);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        t.setGravity(Gravity.CENTER);
        t.setBackgroundColor(0x88000000);
        return t;
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startWhenReady();
            return;
        }
        // Asked once per open: a refusal ends the scan instead of asking again.
        if (!asked) {
            asked = true;
            requestPermissions(new String[] { Manifest.permission.CAMERA }, PERMISSION_REQUEST);
        }
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] perms, int[] grants) {
        if (code != PERMISSION_REQUEST) return;
        boolean ok = grants.length > 0 && grants[0] == PackageManager.PERMISSION_GRANTED;
        if (!ok) finishWith(DENIED);
        // Granted: onResume runs next and opens the camera.
    }

    @Override
    protected void onPause() {
        stopCamera();
        super.onPause();
    }

    // With configChanges declared, a turn keeps the activity and the camera: refit only.
    @Override
    public void onConfigurationChanged(Configuration c) {
        super.onConfigurationChanged(c);
        fitPreview();
    }

    // Below Android 13 Back lands here.
    @Override
    public void onBackPressed() {
        finishWith(CANCELLED);
    }

    @Override
    protected void onDestroy() {
        stopCamera();
        // Closed some other way (the task removed). A configuration change recreates the
        // scanner, which goes on scanning, so it is not the end of the scan.
        if (!reported && !isChangingConfigurations()) report(CANCELLED);
        super.onDestroy();
    }

    private void report(int code) {
        if (reported) return;
        reported = true;
        nativeOnResult(code);
    }

    private void finishWith(int code) {
        stopCamera();
        report(code);
        finish();
    }

    private void startWhenReady() {
        if (preview.isAvailable()) {
            openCamera();
            return;
        }
        preview.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
            public void onSurfaceTextureAvailable(SurfaceTexture s, int w, int h) {
                openCamera();
            }
            public void onSurfaceTextureSizeChanged(SurfaceTexture s, int w, int h) {
                fitPreview();
            }
            public boolean onSurfaceTextureDestroyed(SurfaceTexture s) {
                return true;
            }
            public void onSurfaceTextureUpdated(SurfaceTexture s) {}
        });
    }

    // The back camera, or the first one there is; null when the device has none.
    private String pickCamera(CameraManager cm) throws CameraAccessException {
        String[] ids = cm.getCameraIdList();
        for (String id : ids) {
            Integer facing = cm.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
            if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) return id;
        }
        return ids.length > 0 ? ids[0] : null;
    }

    // The supported size nearest want x wantH by area, within max x maxH.
    private static Size nearest(Size[] sizes, int want, int wantH, int max, int maxH) {
        Size best = null;
        long bestOff = Long.MAX_VALUE;
        long target = (long) want * wantH;
        for (Size s : sizes) {
            if (s.getWidth() > max || s.getHeight() > maxH) continue;
            long off = Math.abs((long) s.getWidth() * s.getHeight() - target);
            if (off < bestOff) {
                best = s;
                bestOff = off;
            }
        }
        return best;
    }

    private void openCamera() {
        if (cam != null || reported) return;
        CameraManager cm = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
        try {
            String id = pickCamera(cm);
            if (id == null) {
                finishWith(UNAVAILABLE);
                return;
            }
            CameraCharacteristics ch = cm.getCameraCharacteristics(id);
            StreamConfigurationMap map =
                ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            Integer so = ch.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorOrientation = so == null ? 90 : so;
            Size[] yuvs = map == null ? null : map.getOutputSizes(ImageFormat.YUV_420_888);
            Size yuv = yuvs == null ? null : nearest(yuvs, WANT_W, WANT_H, MAX_W, MAX_H);
            if (yuv == null) {
                finishWith(UNAVAILABLE);
                return;
            }
            previewSize = nearest(map.getOutputSizes(SurfaceTexture.class), 1280, 720, 1920, 1080);
            if (previewSize == null) previewSize = yuv;
            cam = new Cam(yuv);
            cm.openCamera(id, cam, cam.handler);
        } catch (CameraAccessException | SecurityException | IllegalArgumentException e) {
            // The open never started, so no callback will end the thread: the teardown does.
            if (cam != null) cam.opening = false;
            finishWith(UNAVAILABLE);
        }
    }

    // One open of the camera: its thread, reader and device. Everything but stop() runs on
    // its own thread, so a teardown waits behind whatever that thread is doing (a frame
    // native is reading included) and the reader never closes under a decode.
    private final class Cam extends CameraDevice.StateCallback {
        final HandlerThread thread = new HandlerThread("zigui-qr");
        final Handler handler;
        final ImageReader reader;
        // Written on the UI thread by stop(), read on the camera thread.
        volatile boolean stopped;
        // Until the device's open callback runs: the thread must outlive it to close it.
        boolean opening = true;
        CameraDevice device;
        CameraCaptureSession session;
        Surface shown;

        Cam(Size yuv) {
            thread.start();
            handler = new Handler(thread.getLooper());
            int fmt = ImageFormat.YUV_420_888;
            reader = ImageReader.newInstance(yuv.getWidth(), yuv.getHeight(), fmt, 2);
            reader.setOnImageAvailableListener(new ImageReader.OnImageAvailableListener() {
                public void onImageAvailable(ImageReader r) {
                    if (!stopped) onFrame(r);
                }
            }, handler);
        }

        // UI thread. The teardown queues behind the frame being decoded, if any.
        void stop() {
            stopped = true;
            handler.post(new Runnable() {
                public void run() {
                    teardown();
                }
            });
        }

        void teardown() {
            if (session != null) {
                try {
                    session.close();
                } catch (IllegalStateException e) {
                    // Closed already, with its device.
                }
            }
            session = null;
            if (device != null) device.close();
            device = null;
            reader.close();
            if (shown != null) shown.release();
            shown = null;
            // A device still opening would call back into a dead thread and stay open.
            if (!opening) thread.quitSafely();
        }

        // A late open after stop() closes the device it was handed, then ends the thread.
        private boolean settle(CameraDevice d) {
            opening = false;
            if (!stopped) return false;
            d.close();
            thread.quitSafely();
            return true;
        }

        @Override
        public void onOpened(CameraDevice d) {
            if (settle(d)) return;
            device = d;
            startSession(d);
        }

        @Override
        public void onDisconnected(CameraDevice d) {
            if (settle(d)) return;
            d.close();
            device = null;
        }

        @Override
        public void onError(CameraDevice d, int error) {
            if (settle(d)) return;
            d.close();
            device = null;
            runOnUiThread(new Runnable() {
                public void run() {
                    finishWith(UNAVAILABLE);
                }
            });
        }

        // Camera thread, with the device just opened (never the field: stop may clear it).
        private void startSession(CameraDevice d) {
            SurfaceTexture st = preview.getSurfaceTexture();
            if (st == null) return;
            st.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
            runOnUiThread(new Runnable() {
                public void run() {
                    fitPreview();
                }
            });
            shown = new Surface(st);
            try {
                final CaptureRequest.Builder rb =
                    d.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                rb.addTarget(shown);
                rb.addTarget(reader.getSurface());
                int af = CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE;
                rb.set(CaptureRequest.CONTROL_AF_MODE, af);
                d.createCaptureSession(Arrays.asList(shown, reader.getSurface()),
                    new CameraCaptureSession.StateCallback() {
                        public void onConfigured(CameraCaptureSession s) {
                            if (stopped) {
                                s.close();
                                return;
                            }
                            session = s;
                            try {
                                s.setRepeatingRequest(rb.build(), null, handler);
                            } catch (CameraAccessException | IllegalStateException e) {
                                // The device closed meanwhile; the teardown has it.
                            }
                        }
                        public void onConfigureFailed(CameraCaptureSession s) {
                            if (stopped) return;
                            runOnUiThread(new Runnable() {
                                public void run() {
                                    finishWith(UNAVAILABLE);
                                }
                            });
                        }
                    }, handler);
            } catch (CameraAccessException | IllegalStateException e) {
                // The device closed between open and session; the teardown has it.
            }
        }
    }

    // Camera thread. Drops frames while one decodes or the gap has not passed.
    private void onFrame(ImageReader r) {
        Image img;
        try {
            img = r.acquireLatestImage();
        } catch (IllegalStateException e) {
            return; // the reader closed under us
        }
        if (img == null) return;
        try {
            long now = SystemClock.uptimeMillis();
            if (found || now - lastDecode < DECODE_GAP_MS) return;
            lastDecode = now;
            Image.Plane y = img.getPlanes()[0];
            if (nativeDecode(y.getBuffer(), img.getWidth(), img.getHeight(), y.getRowStride())) {
                found = true;
                runOnUiThread(new Runnable() {
                    public void run() {
                        finishWith(TEXT);
                    }
                });
            }
        } finally {
            img.close();
        }
    }

    // Scales the preview to cover the view without stretching, turned for the display
    // when the device is held sideways (the sensor is mounted landscape).
    private void fitPreview() {
        if (previewSize == null) return;
        int vw = preview.getWidth();
        int vh = preview.getHeight();
        if (vw == 0 || vh == 0) return;
        int rotation = getWindowManager().getDefaultDisplay().getRotation();
        boolean sideways = rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270;
        // The buffer as the display sees it: turned upright already in portrait.
        boolean swap = (sensorOrientation % 180 != 0) != sideways;
        float bw = swap ? previewSize.getHeight() : previewSize.getWidth();
        float bh = swap ? previewSize.getWidth() : previewSize.getHeight();
        Matrix m = new Matrix();
        RectF view = new RectF(0, 0, vw, vh);
        if (sideways) {
            RectF buf = new RectF(0, 0, previewSize.getHeight(), previewSize.getWidth());
            buf.offset(view.centerX() - buf.centerX(), view.centerY() - buf.centerY());
            m.setRectToRect(view, buf, Matrix.ScaleToFit.FILL);
            float pw = previewSize.getWidth();
            float ph = previewSize.getHeight();
            float s = Math.max(vh / ph, vw / pw);
            m.postScale(s, s, view.centerX(), view.centerY());
            m.postRotate(90 * (rotation - 2), view.centerX(), view.centerY());
        } else {
            float s = Math.max(vw / bw, vh / bh);
            m.setScale(s * bw / vw, s * bh / vh, view.centerX(), view.centerY());
            if (rotation == Surface.ROTATION_180) m.postRotate(180, view.centerX(), view.centerY());
        }
        preview.setTransform(m);
    }

    private void stopCamera() {
        if (cam != null) cam.stop();
        cam = null;
    }
}
