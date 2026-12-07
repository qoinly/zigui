package io.qoinly.zigui;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.content.Context;
import android.graphics.Rect;
import android.os.Build;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityManager;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeProvider;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.List;

// The screen readers' view of a zigui window. NativeActivity owns the surface and takes every
// input event, so this View fills the window, draws nothing and gets no touches; it exists to
// hand accessibility services a virtual node per semantics element through its provider. Native
// writes each node as a packed record (see semantics_bridge.zig: the slot and bit numbers below
// are its own). Everything runs on the main thread, as the frame loop does.
public class ZiguiA11y extends View {
    // semantics_bridge.zig: slot
    private static final int BITS = 0, ACTIONS = 1, LIVE = 2, PARENT = 3;
    private static final int LEFT = 4, TOP = 5, RIGHT = 6, BOTTOM = 7;
    private static final int RANGE_MIN = 8, RANGE_MAX = 9, RANGE_NOW = 10;
    private static final int CLASS_LEN = 11, LABEL_LEN = 12, VALUE_LEN = 13, HINT_LEN = 14;
    private static final int CHILD_COUNT = 15, SLOTS = 16;
    // semantics_bridge.zig: bit
    private static final int ENABLED = 1, SELECTED = 2, CHECKABLE = 4, CHECKED = 8;
    private static final int FOCUSED = 16, HEADING = 32, EDITABLE = 64, PASSWORD = 128;
    private static final int SENSITIVE = 256, VISIBLE = 512, PANE = 1024, FOCUSABLE = 2048;
    private static final int RANGE = 4096, TEXT = 8192;
    // semantics_bridge.zig: action
    private static final int A_CLICK = 1, A_LONG_CLICK = 2, A_FORWARD = 4, A_BACKWARD = 8;
    private static final int A_DISMISS = 16, A_SHOW = 32;

    // A record: the header, up to 1024 children and 32 KiB of text fit with room to spare.
    private final ByteBuffer buf =
        ByteBuffer.allocateDirect(64 * 1024).order(ByteOrder.nativeOrder());
    private final AccessibilityManager am;
    private final int[] location = new int[2];
    private Provider provider;

    private final AccessibilityManager.TouchExplorationStateChangeListener touchListener =
        new AccessibilityManager.TouchExplorationStateChangeListener() {
            public void onTouchExplorationStateChanged(boolean on) { report(); }
        };
    private final AccessibilityManager.AccessibilityStateChangeListener stateListener =
        new AccessibilityManager.AccessibilityStateChangeListener() {
            public void onAccessibilityStateChanged(boolean on) { report(); }
        };
    private AccessibilityManager.AccessibilityServicesStateChangeListener servicesListener;

    public ZiguiA11y(ZiguiActivity activity) {
        super(activity);
        setWillNotDraw(true);
        setFocusable(false);
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        activity.addContentView(this, new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        am = (AccessibilityManager) activity.getSystemService(Context.ACCESSIBILITY_SERVICE);
        am.addTouchExplorationStateChangeListener(touchListener);
        am.addAccessibilityStateChangeListener(stateListener);
        // Switch Access turning on or off changes the service list, not the enabled state.
        if (Build.VERSION.SDK_INT >= 33) {
            servicesListener = new AccessibilityManager.AccessibilityServicesStateChangeListener() {
                public void onAccessibilityServicesStateChanged(AccessibilityManager m) {
                    report();
                }
            };
            am.addAccessibilityServicesStateChangeListener(
                activity.getMainExecutor(), servicesListener);
        }
        report();
    }

    // Called from native when the window closes.
    public void detach() {
        am.removeTouchExplorationStateChangeListener(touchListener);
        am.removeAccessibilityStateChangeListener(stateListener);
        if (servicesListener != null) {
            am.removeAccessibilityServicesStateChangeListener(servicesListener);
        }
        ViewGroup parent = (ViewGroup) getParent();
        if (parent != null) parent.removeView(this);
    }

    private void report() {
        boolean touch = am.isEnabled() && am.isTouchExplorationEnabled();
        nativeSignal(touch || switchAccess(), touch, Build.VERSION.SDK_INT);
    }

    private boolean switchAccess() {
        if (!am.isEnabled()) return false;
        List<AccessibilityServiceInfo> list =
            am.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK);
        for (AccessibilityServiceInfo info : list) {
            if (info.getId() != null && info.getId().contains(".switchaccess/")) return true;
        }
        return false;
    }

    @Override
    public AccessibilityNodeProvider getAccessibilityNodeProvider() {
        if (provider == null) provider = new Provider();
        return provider;
    }

    private final class Provider extends AccessibilityNodeProvider {
        @Override
        public AccessibilityNodeInfo createAccessibilityNodeInfo(int id) {
            int len = nativeFill(id, buf);
            if (len < 0) return null;
            return id == HOST_VIEW_ID ? root() : node(id);
        }
    }

    private AccessibilityNodeInfo root() {
        AccessibilityNodeInfo info = Build.VERSION.SDK_INT >= 30
            ? new AccessibilityNodeInfo(this) : AccessibilityNodeInfo.obtain(this);
        onInitializeAccessibilityNodeInfo(info);
        int n = buf.getInt(CHILD_COUNT * 4);
        for (int i = 0; i < n; i++) info.addChild(this, buf.getInt((SLOTS + i) * 4));
        return info;
    }

    private AccessibilityNodeInfo node(int id) {
        AccessibilityNodeInfo info = Build.VERSION.SDK_INT >= 30
            ? new AccessibilityNodeInfo(this, id) : AccessibilityNodeInfo.obtain(this, id);
        info.setPackageName(getContext().getPackageName());
        int parent = buf.getInt(PARENT * 4);
        if (parent == View.NO_ID) info.setParent(this); else info.setParent(this, parent);
        int n = buf.getInt(CHILD_COUNT * 4);
        for (int i = 0; i < n; i++) info.addChild(this, buf.getInt((SLOTS + i) * 4));
        int at = (SLOTS + n) * 4;
        String cls = string(at, buf.getInt(CLASS_LEN * 4));
        at += buf.getInt(CLASS_LEN * 4);
        String label = string(at, buf.getInt(LABEL_LEN * 4));
        at += buf.getInt(LABEL_LEN * 4);
        String value = string(at, buf.getInt(VALUE_LEN * 4));
        at += buf.getInt(VALUE_LEN * 4);
        String hint = string(at, buf.getInt(HINT_LEN * 4));
        info.setClassName(cls);
        bounds(info);
        flags(info, buf.getInt(BITS * 4), label, value);
        actions(info, buf.getInt(ACTIONS * 4), hint);
        int live = buf.getInt(LIVE * 4);
        if (live != 0) {
            info.setLiveRegion(live == 1 ? View.ACCESSIBILITY_LIVE_REGION_POLITE
                : View.ACCESSIBILITY_LIVE_REGION_ASSERTIVE);
        }
        return info;
    }

    private String string(int at, int len) {
        byte[] bytes = new byte[len];
        for (int i = 0; i < len; i++) bytes[i] = buf.get(at + i);
        return new String(bytes, StandardCharsets.UTF_8);
    }

    private void bounds(AccessibilityNodeInfo info) {
        getLocationOnScreen(location);
        Rect r = new Rect(buf.getInt(LEFT * 4), buf.getInt(TOP * 4),
            buf.getInt(RIGHT * 4), buf.getInt(BOTTOM * 4));
        r.offset(location[0], location[1]);
        info.setBoundsInScreen(r);
    }

    private void flags(AccessibilityNodeInfo info, int bits, String label, String value) {
        boolean editable = (bits & EDITABLE) != 0;
        if (editable) {
            info.setEditable(true);
            info.setHintText(label);
            info.setText(value);
        } else if ((bits & TEXT) != 0) {
            info.setText(label);
        } else {
            info.setContentDescription(label);
            if (value.length() > 0 && Build.VERSION.SDK_INT >= 30) info.setStateDescription(value);
        }
        info.setEnabled((bits & ENABLED) != 0);
        info.setSelected((bits & SELECTED) != 0);
        info.setCheckable((bits & CHECKABLE) != 0);
        info.setChecked((bits & CHECKED) != 0);
        info.setFocused((bits & FOCUSED) != 0);
        info.setPassword((bits & PASSWORD) != 0);
        if ((bits & SENSITIVE) != 0 && Build.VERSION.SDK_INT >= 34) {
            info.setAccessibilityDataSensitive(true);
        }
        info.setVisibleToUser((bits & VISIBLE) != 0);
        if (Build.VERSION.SDK_INT >= 28) {
            info.setHeading((bits & HEADING) != 0);
            info.setScreenReaderFocusable((bits & FOCUSABLE) != 0);
            if ((bits & PANE) != 0 && label.length() > 0) info.setPaneTitle(label);
        }
        if ((bits & RANGE) != 0) {
            info.setRangeInfo(new AccessibilityNodeInfo.RangeInfo(
                AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_FLOAT,
                buf.getFloat(RANGE_MIN * 4), buf.getFloat(RANGE_MAX * 4),
                buf.getFloat(RANGE_NOW * 4)));
        }
    }

    private void actions(AccessibilityNodeInfo info, int actions, String hint) {
        if ((actions & A_CLICK) != 0) {
            info.setClickable(true);
            info.addAction(new AccessibilityNodeInfo.AccessibilityAction(
                AccessibilityNodeInfo.ACTION_CLICK, hint.length() > 0 ? hint : null));
        }
        if ((actions & A_LONG_CLICK) != 0) {
            info.setLongClickable(true);
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_LONG_CLICK);
        }
        if ((actions & (A_FORWARD | A_BACKWARD)) != 0) info.setScrollable(true);
        if ((actions & A_FORWARD) != 0) {
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_FORWARD);
        }
        if ((actions & A_BACKWARD) != 0) {
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_BACKWARD);
        }
        if ((actions & A_DISMISS) != 0) {
            info.setDismissable(true);
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_DISMISS);
        }
        if ((actions & A_SHOW) != 0) {
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SHOW_ON_SCREEN);
        }
    }

    private native void nativeSignal(boolean on, boolean touch, int sdk);
    private native int nativeFill(int id, ByteBuffer buf);
}
