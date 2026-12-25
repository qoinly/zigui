// zigui ships ZiguiActivity in the fixed package io.qoinly.zigui, so the JNI native
// methods it declares resolve against these exported symbols (the name encodes that
// package/class). Each forwards to the matching internal bridge. They live in the
// library, not the app, so a consumer writes no Java and no JNI glue - referencing
// zigui.App pulls app.zig, which references this file, emitting the symbols. This
// file is reached only through the android backend, so the exports are android-only.
//
// The optional bridges (accessibility, notification listener, broadcast, biometric)
// are gated by android_caps: a comptime-false cap drops its @export, and since nothing
// else references that bridge, Zig leaves the whole napi module out of the .so. So an
// app that does not declare a capability carries none of its code.

const std = @import("std");
const caps = @import("android_caps");

const ime = @import("ime.zig");
const custom_shell = @import("custom_shell.zig");
const picker = @import("napi/picker.zig");
const links = @import("napi/links.zig");
const biometric = @import("napi/biometric.zig");
const notification_listener = @import("napi/notification_listener.zig");
const broadcast = @import("napi/broadcast.zig");
const accessibility = @import("napi/accessibility.zig");
const qr = @import("napi/qr.zig");
const java = @import("napi/java.zig");

// ZiguiActivity's hidden EditText pushes every edit here (the erased env + String).
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnText(
    env: *anyopaque,
    this: *anyopaque,
    text: ?*anyopaque,
    caret: i32,
) callconv(.c) void {
    _ = this;
    ime.on_native_text(env, text, caret);
}

// Multi-line editing: characters deleted before the caret, then the inserted text.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnDelta(
    env: *anyopaque,
    this: *anyopaque,
    deleted: i32,
    text: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    ime.on_native_delta(env, deleted, text);
}

// The keyboard's Return in a single-line field, reported to the kit as Enter.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnReturn(
    env: *anyopaque,
    this: *anyopaque,
) callconv(.c) void {
    _ = env;
    _ = this;
    custom_shell.report_return();
}

// A hardware Tab in a single-line field (`shift`: Shift+Tab), reported to the kit as Tab.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnTab(
    env: *anyopaque,
    this: *anyopaque,
    shift: u8,
) callconv(.c) void {
    _ = env;
    _ = this;
    custom_shell.report_tab(shift != 0);
}

// The back funnel: pop the route stack; the jboolean is whether the press was
// consumed (the Java side backgrounds the app when it was not).
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnBack(
    env: *anyopaque,
    this: *anyopaque,
) callconv(.c) u8 {
    _ = env;
    _ = this;
    return @intFromBool(custom_shell.dispatch_back());
}

// The predictive back gesture (API 34): 0 started, 1 progressed, 2 cancelled, with the touch
// in pixels, the progress and the swipe edge. Its end is nativeOnBack (committed) or phase 2.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnBackGesture(
    env: *anyopaque,
    this: *anyopaque,
    phase: i32,
    x: f32,
    y: f32,
    progress: f32,
    edge: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    if (phase < 0 or phase > 2) return;
    const p: custom_shell.BackPhase = @fromBackingInt(@intCast(@as(u8, @intCast(phase))));
    custom_shell.dispatch_back_gesture(p, x, y, progress, if (edge == 1) 1 else 0);
}

// The document picker's onActivityResult forwards the chosen file's display name +
// local path here.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnFile(
    env: *anyopaque,
    this: *anyopaque,
    name: ?*anyopaque,
    path: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    picker.on_native_file(env, name, path);
}

// The window-insets listener forwards the system bars' insets in pixels here, each time they
// change: a surface laid out while they were hidden lays out again under them.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnBarInsets(
    env: *anyopaque,
    this: *anyopaque,
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    if (left < 0 or top < 0 or right < 0 or bottom < 0) return;
    custom_shell.report_bar_insets(.{ .left = left, .top = top, .right = right, .bottom = bottom });
}

// The window-insets listener forwards the soft-keyboard (IME) bottom inset in pixels here,
// so a scroll can keep a focused field above the keyboard.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnImeInset(
    env: *anyopaque,
    this: *anyopaque,
    px: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    custom_shell.set_ime_inset(px);
}

// The keyboard's open or close animation started (true) or ended (false), so the loop keeps
// drawing while its inset steps through onProgress.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnImeMoving(
    env: *anyopaque,
    this: *anyopaque,
    moving: u8,
) callconv(.c) void {
    _ = env;
    _ = this;
    std.debug.assert(moving <= 1); // a jboolean
    custom_shell.set_ime_moving(moving != 0);
    // What the next frame's loop reads, so a moving keyboard keeps it drawing.
    std.debug.assert(custom_shell.keyboard_moving() == (moving != 0));
}

// The activity reports the soft keyboard put away by the user (it stayed hidden past a field
// switch's restart), for the focused single-line field to let go.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnImeDismissed(
    env: *anyopaque,
    this: *anyopaque,
) callconv(.c) void {
    _ = env;
    _ = this;
    custom_shell.report_dismiss();
}

// The window-layout extension forwards the fold state (FoldingFeature.STATE_*; 0 = none)
// here, so a view can adapt to the fold posture.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnFold(
    env: *anyopaque,
    this: *anyopaque,
    state: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    std.debug.assert(state >= 0); // FoldingFeature.STATE_*, or 0 for no feature
    const fold = @import("../../fold.zig");
    fold.on_state(state);
    std.debug.assert(fold.present());
    // A half-open posture keeps the window size, so no resize would rebuild the layout.
    custom_shell.request_redraw();
}

// A dismissed picker or a failed import: clear the in-flight flag.
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnFileCancel(
    env: *anyopaque,
    this: *anyopaque,
) callconv(.c) void {
    _ = env;
    _ = this;
    picker.on_native_cancel();
}

// The create-document picker's onActivityResult forwards the save outcome here
// (SaveOutcome's order: 0 saved, 1 cancelled, 2 failed).
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnSave(
    env: *anyopaque,
    this: *anyopaque,
    outcome: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    std.debug.assert(outcome >= 0); // ZiguiActivity sends only SaveOutcome's values
    std.debug.assert(outcome <= 2);
    picker.on_native_save(outcome);
}

// The share chooser's onActivityResult forwards the outcome here
// (ShareOutcome's order: 0 shared, 1 cancelled, 2 failed).
export fn Java_io_qoinly_zigui_ZiguiActivity_nativeOnShare(
    env: *anyopaque,
    this: *anyopaque,
    outcome: i32,
) callconv(.c) void {
    _ = env;
    _ = this;
    std.debug.assert(outcome >= 0); // ZiguiActivity sends only ShareOutcome's values
    std.debug.assert(outcome <= 2);
    links.on_native_share(outcome);
}

// The scanner's camera thread hands each frame's luma plane (a direct ByteBuffer) here;
// the jboolean is whether it held a QR code. Static methods get the class, not an object.
fn on_qr_decode(
    env: *anyopaque,
    cls: *anyopaque,
    buf: ?*anyopaque,
    w: i32,
    h: i32,
    stride: i32,
) callconv(.c) u8 {
    _ = cls;
    if (buf == null) return 0;
    return @intFromBool(qr.on_native_decode(@ptrCast(@alignCast(env)), buf, w, h, stride));
}

// The scanner closed: 1 read (the bytes are native already), 2 cancelled, 3 denied,
// 4 no camera.
fn on_qr_result(env: *anyopaque, cls: *anyopaque, code: i32) callconv(.c) void {
    _ = env;
    _ = cls;
    if (code < qr.TEXT or code > qr.UNAVAILABLE) return; // only the four outcomes bridge
    qr.on_native_result(code);
}

// The BiometricPrompt callback forwards the terminal outcome (1 ok, 2 failed) here.
fn on_biometric(env: *anyopaque, this: *anyopaque, result: i32) callconv(.c) void {
    _ = env;
    _ = this;
    biometric.on_native_biometric(result);
}

// The shipped notification listener forwards each posted notification's package,
// title, and text here.
fn on_notification(
    env: *anyopaque,
    this: *anyopaque,
    pkg: ?*anyopaque,
    title: ?*anyopaque,
    text: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    notification_listener.on_native_notification(env, pkg, title, text);
}

// A subscribed (runtime) broadcast receiver forwards each match's action + a String[]
// of alternating key, value extras here.
fn on_broadcast(
    env: *anyopaque,
    this: *anyopaque,
    action: ?*anyopaque,
    kv: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    broadcast.on_native_broadcast(env, action, kv);
}

// The manifest-declared (static) receiver forwards each broadcast here for the
// headless path (may run on a cold-started process).
fn on_static_broadcast(
    env: *anyopaque,
    this: *anyopaque,
    action: ?*anyopaque,
    kv: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    broadcast.on_native_static_broadcast(env, action, kv);
}

// The accessibility service forwards each subscribed event's type, package, and text.
fn on_a11y_event(
    env: *anyopaque,
    this: *anyopaque,
    event_type: i32,
    pkg: ?*anyopaque,
    text: ?*anyopaque,
) callconv(.c) void {
    _ = this;
    accessibility.on_native_a11y_event(env, event_type, pkg, text);
}

// The app's own Java posted a message through ZiguiBridge.post (UTF-8 byte arrays).
fn on_java_post(
    env: *anyopaque,
    cls: *anyopaque,
    channel: ?*anyopaque,
    body: ?*anyopaque,
) callconv(.c) void {
    _ = cls;
    if (channel == null or body == null) return;
    java.on_native_post(@ptrCast(@alignCast(env)), channel, body);
}

comptime {
    if (caps.biometric) @export(&on_biometric, .{
        .name = "Java_io_qoinly_zigui_ZiguiActivity_nativeOnBiometric",
    });
    if (caps.notification_listener) @export(&on_notification, .{
        .name = "Java_io_qoinly_zigui_ZiguiNotificationListenerService_nativeOnNotification",
    });
    if (caps.broadcast) @export(&on_broadcast, .{
        .name = "Java_io_qoinly_zigui_ZiguiActivity_nativeOnBroadcast",
    });
    if (caps.broadcast) @export(&on_static_broadcast, .{
        .name = "Java_io_qoinly_zigui_ZiguiBroadcastReceiver_nativeOnBroadcast",
    });
    if (caps.accessibility) @export(&on_a11y_event, .{
        .name = "Java_io_qoinly_zigui_ZiguiAccessibilityService_nativeOnA11yEvent",
    });
    if (caps.qr_scanner) @export(&on_qr_decode, .{
        .name = "Java_io_qoinly_zigui_ZiguiQrScanActivity_nativeDecode",
    });
    if (caps.qr_scanner) @export(&on_qr_result, .{
        .name = "Java_io_qoinly_zigui_ZiguiQrScanActivity_nativeOnResult",
    });
    if (caps.java_bridge) @export(&on_java_post, .{
        .name = "Java_io_qoinly_zigui_ZiguiBridge_nativePost",
    });
}
