package io.qoinly.zigui;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.content.Context;
import android.graphics.Rect;
import android.os.Build;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityManager;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeProvider;
import android.widget.EditText;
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
    private static final int CHILD_COUNT = 15, AFTER = 16, SLOTS = 17;
    // semantics_bridge.zig: bit
    private static final int ENABLED = 1, SELECTED = 2, CHECKABLE = 4, CHECKED = 8;
    private static final int FOCUSED = 16, HEADING = 32, EDITABLE = 64, PASSWORD = 128;
    private static final int SENSITIVE = 256, VISIBLE = 512, PANE = 1024, FOCUSABLE = 2048;
    private static final int RANGE = 4096, TEXT = 8192, WITHHELD = 16384, TAB = 32768;
    // TalkBack names a node by its widget class and has no class for a tab: toolkits say the
    // word themselves, as the node's role description.
    private static final String TAB_ROLE = "Tab";
    // semantics_bridge.zig: action
    private static final int A_CLICK = 1, A_LONG_CLICK = 2, A_FORWARD = 4, A_BACKWARD = 8;
    private static final int A_DISMISS = 16, A_SHOW = 32;
    // semantics_bridge.zig: Code
    private static final int C_CLICK = 0, C_LONG_CLICK = 1, C_FORWARD = 2, C_BACKWARD = 3;
    private static final int C_DISMISS = 4, C_SHOW = 5;
    private static final int NONE = Integer.MIN_VALUE;
    private static final int HOST = AccessibilityNodeProvider.HOST_VIEW_ID;
    // semantics_bridge.zig: EventKind, and the announcer's node
    private static final int E_STRUCTURE = 0, E_CHANGED = 1, E_SCREEN = 2, E_LIVE = 3;
    private static final int E_ANNOUNCE = 4, ANNOUNCER = 0;
    // An announcement stays a node this long: long enough to be read, not to be landed on later.
    private static final long ANNOUNCE_MS = 6000;
    // A node a service scrolled says so this long after: by then a frame has drawn and the tree
    // the service reads next is the scrolled one.
    private static final long SCROLLED_MS = 100;

    // A record: the header, up to 1024 children and 32 KiB of text fit with room to spare.
    private final ByteBuffer buf =
        ByteBuffer.allocateDirect(64 * 1024).order(ByteOrder.nativeOrder());
    private final AccessibilityManager am;
    private final int[] location = new int[2];
    private final int[] inWindow = new int[2];
    private Provider provider;
    private int focused = NONE; // the node holding the screen reader's focus
    private int hovered = 0; // the element a finger exploring the screen is on (0: none)
    // While a field edits one line, the activity's real EditText stands in the tree in its place,
    // so a screen reader edits, reads and moves the cursor in a real field, as on iOS.
    private final EditText edit;
    private final View frame; // the editor's parent, which leaves it out while it stands in
    private int field = 0; // the field it stands in for (0: none)
    private boolean editFocused; // it holds the screen reader's focus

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
        edit = activity.editor();
        edit.setAccessibilityDelegate(new StandIn());
        // The editor sits beside this view: standing in, it is read in its field's place only.
        frame = (View) edit.getParent();
        if (frame != null) frame.setAccessibilityDelegate(new View.AccessibilityDelegate() {
            @Override
            public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
                super.onInitializeAccessibilityNodeInfo(host, info);
                info.removeChild(edit);
            }
        });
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
        removeCallbacks(announced);
        field = 0;
        standIn(false);
        edit.setAccessibilityDelegate(null);
        if (frame != null) frame.setAccessibilityDelegate(null);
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
        nativeSignal(touch || switchAccess(), touch, am.isEnabled(), Build.VERSION.SDK_INT);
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
            return id == HOST ? root() : node(id);
        }

        @Override
        public AccessibilityNodeInfo findFocus(int kind) {
            if (kind != AccessibilityNodeInfo.FOCUS_ACCESSIBILITY || focused == NONE) return null;
            return createAccessibilityNodeInfo(focused);
        }

        @Override
        public boolean performAction(int id, int action, Bundle args) {
            if (id == HOST) return performAccessibilityAction(action, args);
            switch (action) {
                case AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS: return focus(id);
                case AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS: return unfocus(id);
                case AccessibilityNodeInfo.ACTION_CLICK: return run(id, C_CLICK);
                case AccessibilityNodeInfo.ACTION_LONG_CLICK: return run(id, C_LONG_CLICK);
                case AccessibilityNodeInfo.ACTION_SCROLL_FORWARD: return run(id, C_FORWARD);
                case AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD: return run(id, C_BACKWARD);
                case AccessibilityNodeInfo.ACTION_DISMISS: return run(id, C_DISMISS);
                default:
                    if (action == android.R.id.accessibilityActionShowOnScreen) {
                        return run(id, C_SHOW);
                    }
                    return false;
            }
        }
    }

    private boolean focus(int id) {
        if (focused == id) return false;
        if (focused != NONE) unfocus(focused);
        focused = id;
        nativeFocus(id);
        send(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED, 0);
        return true;
    }

    private boolean unfocus(int id) {
        if (focused != id) return false;
        focused = NONE;
        nativeFocus(0);
        send(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED, 0);
        return true;
    }

    // A refused action (the element changed since it was read) has the service read it again.
    private boolean run(int id, int code) {
        boolean done = nativePerform(id, code);
        if (!done) {
            send(id, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                AccessibilityEvent.CONTENT_CHANGE_TYPE_UNDEFINED);
        } else if (code == C_CLICK) {
            send(id, AccessibilityEvent.TYPE_VIEW_CLICKED, 0);
        } else if (code == C_FORWARD || code == C_BACKWARD) {
            scrolled(id);
        }
        return done;
    }

    // TalkBack scrolls a list when the reader steps past its last row in view, then waits for
    // the list to report the scroll before it moves onto what came into view; hearing nothing,
    // it gives up and leaves the list for whatever follows it.
    private void scrolled(final int id) {
        postDelayed(new Runnable() {
            public void run() { send(id, AccessibilityEvent.TYPE_VIEW_SCROLLED, 0); }
        }, SCROLLED_MS);
    }

    private final Runnable announced = new Runnable() {
        public void run() {
            nativeAnnounced();
            send(HOST, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
        }
    };

    // Called from native at the end of a frame that changed what the services were told.
    public void event(int kind, int id) {
        switch (kind) {
            case E_STRUCTURE:
                send(HOST, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
                break;
            case E_CHANGED:
                send(id, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_UNDEFINED);
                break;
            case E_SCREEN: // a sheet opened or the page changed: the reader starts over there
                send(HOST, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
                if (id > 0 && am.isTouchExplorationEnabled()) focus(id);
                break;
            case E_LIVE:
                send(id, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_TEXT);
                break;
            case E_ANNOUNCE: // the announcer joins the tree and its live region reads out
                removeCallbacks(announced);
                send(HOST, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
                send(ANNOUNCER, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
                    AccessibilityEvent.CONTENT_CHANGE_TYPE_TEXT);
                postDelayed(announced, ANNOUNCE_MS);
                break;
        }
    }

    // Called from native as a finger exploring the screen moves onto another element (0: none).
    public void hover(int id) {
        if (id == hovered) return;
        if (hovered != 0) hoverEvent(hovered, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT);
        hovered = id;
        if (id != 0) hoverEvent(id, AccessibilityEvent.TYPE_VIEW_HOVER_ENTER);
    }

    private void hoverEvent(int id, int type) {
        if (field != 0 && id == field) edit.sendAccessibilityEvent(type); else send(id, type, 0);
    }

    // Called from native as a single-line edit starts (the field's id) or ends (0). The reader
    // follows: onto the real field as it starts, back to the field's node as it ends.
    public void field(int id) {
        if (id == field) return;
        int was = field;
        boolean had = editFocused;
        field = id;
        standIn(id != 0 && nativeFill(id, buf) >= 0 && (buf.getInt(BITS * 4) & SENSITIVE) != 0);
        send(HOST, AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
            AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
        if (!am.isEnabled() || !am.isTouchExplorationEnabled()) return;
        if (id != 0) {
            edit.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, null);
        } else if (had) {
            edit.performAccessibilityAction(
                AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS, null);
            focus(was);
        }
    }

    // The editor joins the tree while it stands in, and is no service's to read once it is done.
    // A secret's edits reach accessibility tools only (API 34+): its events, not just its node.
    private void standIn(boolean secret) {
        edit.setImportantForAccessibility(field != 0
            ? IMPORTANT_FOR_ACCESSIBILITY_YES : IMPORTANT_FOR_ACCESSIBILITY_NO);
        if (Build.VERSION.SDK_INT >= 34) {
            edit.setAccessibilityDataSensitive(secret
                ? ACCESSIBILITY_DATA_SENSITIVE_YES : ACCESSIBILITY_DATA_SENSITIVE_AUTO);
        }
    }

    // The native rule withholds the field's value from the services that run: below API 34
    // with no screen reader, where a secret cannot be kept from the ones that are not tools.
    private boolean withheld() {
        return field != 0 && nativeFill(field, buf) >= 0 && (buf.getInt(BITS * 4) & WITHHELD) != 0;
    }

    private static void strip(AccessibilityEvent event) {
        event.getText().clear();
        event.setBeforeText(null);
        event.setContentDescription(null);
    }

    // The editor's node, in its field's place: the field's bounds, parent and name. Its text,
    // cursor, password masking and editing actions are the EditText's own.
    private final class StandIn extends View.AccessibilityDelegate {
        @Override
        public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
            super.onInitializeAccessibilityNodeInfo(host, info);
            if (field == 0 || nativeFill(field, buf) < 0) return;
            int parent = buf.getInt(PARENT * 4);
            if (parent == View.NO_ID) info.setParent(ZiguiA11y.this);
            else info.setParent(ZiguiA11y.this, parent);
            after(info);
            bounds(info);
            int n = buf.getInt(CHILD_COUNT * 4);
            int at = (SLOTS + n) * 4 + buf.getInt(CLASS_LEN * 4);
            if (Build.VERSION.SDK_INT >= 26) {
                info.setHintText(string(at, buf.getInt(LABEL_LEN * 4)));
            }
            int bits = buf.getInt(BITS * 4);
            if ((bits & SENSITIVE) != 0 && Build.VERSION.SDK_INT >= 34) {
                info.setAccessibilityDataSensitive(true);
            }
            if ((bits & WITHHELD) != 0) {
                info.setText("");
                info.removeAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_COPY);
                info.removeAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CUT);
                info.removeAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SET_SELECTION);
            }
            info.setVisibleToUser((bits & VISIBLE) != 0);
        }

        // A text or selection change carries the text, and the text before it: not a withheld one.
        @Override
        public void onInitializeAccessibilityEvent(View host, AccessibilityEvent event) {
            super.onInitializeAccessibilityEvent(host, event);
            if (withheld()) strip(event);
        }

        @Override
        public void onPopulateAccessibilityEvent(View host, AccessibilityEvent event) {
            super.onPopulateAccessibilityEvent(host, event);
            if (withheld()) strip(event);
        }

        @Override
        public boolean performAccessibilityAction(View host, int action, Bundle args) {
            // A withheld value is not to be selected and copied out either; pasting in is fine.
            boolean takes = action == AccessibilityNodeInfo.ACTION_COPY
                || action == AccessibilityNodeInfo.ACTION_CUT
                || action == AccessibilityNodeInfo.ACTION_SET_SELECTION;
            if (takes && withheld()) return false;
            // The reader's previous node lets go inside super, so the ring moves after it.
            boolean done = super.performAccessibilityAction(host, action, args);
            if (action == AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS && done && field != 0) {
                editFocused = true;
                nativeFocus(field);
            } else if (action == AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS) {
                if (editFocused && focused == NONE) nativeFocus(0);
                editFocused = false;
            }
            return done;
        }
    }

    private void send(int id, int type, int changes) {
        if (!am.isEnabled() || getParent() == null) return;
        AccessibilityEvent e = Build.VERSION.SDK_INT >= 30
            ? new AccessibilityEvent(type) : AccessibilityEvent.obtain(type);
        e.setPackageName(getContext().getPackageName());
        e.setEnabled(true);
        if (id == HOST) e.setSource(this); else e.setSource(this, id);
        if (changes != 0 || type == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED) {
            e.setContentChangeTypes(changes);
        }
        getParent().requestSendAccessibilityEvent(this, e);
    }

    private AccessibilityNodeInfo root() {
        AccessibilityNodeInfo info = Build.VERSION.SDK_INT >= 30
            ? new AccessibilityNodeInfo(this) : AccessibilityNodeInfo.obtain(this);
        onInitializeAccessibilityNodeInfo(info);
        children(info);
        return info;
    }

    private void children(AccessibilityNodeInfo info) {
        int n = buf.getInt(CHILD_COUNT * 4);
        for (int i = 0; i < n; i++) {
            int child = buf.getInt((SLOTS + i) * 4);
            if (field != 0 && child == field) info.addChild(edit); else info.addChild(this, child);
        }
    }

    private AccessibilityNodeInfo node(int id) {
        AccessibilityNodeInfo info = Build.VERSION.SDK_INT >= 30
            ? new AccessibilityNodeInfo(this, id) : AccessibilityNodeInfo.obtain(this, id);
        info.setPackageName(getContext().getPackageName());
        int parent = buf.getInt(PARENT * 4);
        if (parent == View.NO_ID) info.setParent(this); else info.setParent(this, parent);
        children(info);
        after(info);
        int n = buf.getInt(CHILD_COUNT * 4);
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
        int actions = buf.getInt(ACTIONS * 4);
        actions(info, actions, hint);
        // A container with nothing to say (a sheet's panel, which only dismisses) is no stop,
        // though what it holds is.
        int acts = A_CLICK | A_LONG_CLICK | A_FORWARD | A_BACKWARD;
        info.setImportantForAccessibility(
            (buf.getInt(BITS * 4) & FOCUSABLE) != 0 || (actions & acts) != 0);
        info.setAccessibilityFocused(id == focused);
        info.addAction(id == focused
            ? AccessibilityNodeInfo.AccessibilityAction.ACTION_CLEAR_ACCESSIBILITY_FOCUS
            : AccessibilityNodeInfo.AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS);
        int live = buf.getInt(LIVE * 4);
        if (live != 0) {
            info.setLiveRegion(live == 1 ? View.ACCESSIBILITY_LIVE_REGION_POLITE
                : View.ACCESSIBILITY_LIVE_REGION_ASSERTIVE);
        }
        return info;
    }

    // The sibling this node is read after, the editor when it stands in for that sibling.
    private void after(AccessibilityNodeInfo info) {
        int before = buf.getInt(AFTER * 4);
        if (before == 0) return;
        if (field != 0 && before == field) info.setTraversalAfter(edit);
        else info.setTraversalAfter(this, before);
    }

    private String string(int at, int len) {
        byte[] bytes = new byte[len];
        for (int i = 0; i < len; i++) bytes[i] = buf.get(at + i);
        return new String(bytes, StandardCharsets.UTF_8);
    }

    // A node's rect is in the native surface's pixels, and the surface fills the window. This
    // view sits in the content frame, which may start lower (under the theme's action bar), so
    // the rect is placed from the window's origin on screen, not from this view's.
    private void bounds(AccessibilityNodeInfo info) {
        getLocationOnScreen(location);
        getLocationInWindow(inWindow);
        Rect r = new Rect(buf.getInt(LEFT * 4), buf.getInt(TOP * 4),
            buf.getInt(RIGHT * 4), buf.getInt(BOTTOM * 4));
        r.offset(location[0] - inWindow[0], location[1] - inWindow[1]);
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
        if ((bits & TAB) != 0) {
            info.getExtras().putCharSequence("AccessibilityNodeInfo.roleDescription", TAB_ROLE);
        }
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

    private native void nativeSignal(boolean on, boolean touch, boolean any, int sdk);
    private native int nativeFill(int id, ByteBuffer buf);
    private native boolean nativePerform(int id, int code);
    private native void nativeFocus(int id);
    private native void nativeAnnounced();
}
