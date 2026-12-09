// The system document picker. open_file launches it; the chosen file's display name
// plus a readable local path (a copy ZiguiActivity.onActivityResult imports into the
// app's cacheDir) come back through on_native_file, and the app reads them once via
// take_file. pending() reports the in-flight pick (drive a spinner off it). The result
// lands on the UI thread, off the render thread, so it wakes the loop via
// background.nudge() rather than relying on an animating frame.

const jni = @import("../jni.zig");
const util = @import("util.zig");
const background = @import("../../../background.zig");
const display_link = @import("../display_link.zig");
const std = @import("std");
const PickedFile = @import("../../../napi/picker_types.zig").PickedFile;
const SaveOutcome = @import("../../../napi/picker_types.zig").SaveOutcome;

const JNIEnv = util.JNIEnv;

// The request id startActivityForResult tags the pick with; the app's
// onActivityResult must echo it back so this is the only result it reads.
pub const FILE_REQUEST_CODE: jni.jint = 0x5A16;

// The picked file's display name + local path, awaiting the app's one take_file. The
// name caps at a leaf filename; the path at a cacheDir absolute path.
var g_name: [256]u8 = undefined;
var g_name_len: usize = 0;
var g_path: [1024]u8 = undefined;
var g_path_len: usize = 0;
var g_valid: bool = false;
var g_pending: bool = false;

// Launches the system document picker (ACTION_OPEN_DOCUMENT). The chosen file's name +
// path arrive later through on_native_file via the activity's onActivityResult.
pub fn open_file() void {
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const intent_cls = t.FindClass(env, "android/content/Intent") orelse return;
    defer t.DeleteLocalRef(env, intent_cls);
    const ctor = t.GetMethodID(env, intent_cls, "<init>", "(Ljava/lang/String;)V") orelse return;
    const action = util.jstr(env, "android.intent.action.OPEN_DOCUMENT") orelse return;
    defer t.DeleteLocalRef(env, action);
    var aa = [_]jni.jvalue{.{ .l = action }};
    const intent = t.NewObjectA(env, intent_cls, ctor, &aa) orelse return;
    defer t.DeleteLocalRef(env, intent);

    const add_cat = t.GetMethodID(
        env,
        intent_cls,
        "addCategory",
        "(Ljava/lang/String;)Landroid/content/Intent;",
    ) orelse return;
    const cat = util.jstr(env, "android.intent.category.OPENABLE") orelse return;
    defer t.DeleteLocalRef(env, cat);
    var cata = [_]jni.jvalue{.{ .l = cat }};
    if (t.CallObjectMethodA(env, intent, add_cat, &cata)) |r| t.DeleteLocalRef(env, r);

    const set_type = t.GetMethodID(
        env,
        intent_cls,
        "setType",
        "(Ljava/lang/String;)Landroid/content/Intent;",
    ) orelse return;
    const mime = util.jstr(env, "*/*") orelse return;
    defer t.DeleteLocalRef(env, mime);
    var ta = [_]jni.jvalue{.{ .l = mime }};
    if (t.CallObjectMethodA(env, intent, set_type, &ta)) |r| t.DeleteLocalRef(env, r);

    const act_cls = t.GetObjectClass(env, c.activity) orelse return;
    defer t.DeleteLocalRef(env, act_cls);
    const start = t.GetMethodID(
        env,
        act_cls,
        "startActivityForResult",
        "(Landroid/content/Intent;I)V",
    ) orelse return;
    var sa = [_]jni.jvalue{ .{ .l = intent }, .{ .i = FILE_REQUEST_CODE } };
    t.CallVoidMethodA(env, c.activity, start, &sa);
    g_valid = false; // drop any undrained prior result before this pick
    g_pending = true; // the result or cancel clears it
}

// Whether a pick is in flight (between open_file and the result/cancel). A caller
// drives a spinner off this.
pub fn pending() bool {
    return g_pending;
}

// The picked file's name + local path, returned once after a pick (null until then,
// and again after the single read). The slices live until the next open_file.
pub fn take_file() ?PickedFile {
    if (!g_valid) return null;
    g_valid = false;
    return .{ .name = g_name[0..g_name_len], .path = g_path[0..g_path_len] };
}

// onActivityResult forwards the picked file's display name + cacheDir path here (the
// erased env + two Java Strings). Stashed for the app's one take_file, then the loop is
// woken so the next poll lands it.
pub fn on_native_file(env_ptr: *anyopaque, name: ?*anyopaque, path: ?*anyopaque) void {
    const env: JNIEnv = @ptrCast(@alignCast(env_ptr));
    g_name_len = util.read_jstr(env, name, &g_name).len;
    g_path_len = util.read_jstr(env, path, &g_path).len;
    g_valid = true;
    g_pending = false;
    display_link.wake(); // un-stall the vsync chain so a frame lands this result on resume
    background.nudge();
}

// onActivityResult forwards a cancel or a failed import here: clear the in-flight flag
// so the spinner stops, and wake the loop so the change shows.
pub fn on_native_cancel() void {
    g_pending = false;
    display_link.wake();
    background.nudge();
}

// --- save (ACTION_CREATE_DOCUMENT) ---------------------------------------------------
// save_file hands over a path the app wrote; save_bytes hands over the bytes themselves.
// ZiguiActivity writes either to the user-chosen location (a content:// the native side
// can't open), then reports the outcome through on_native_save.
var g_save_pending: bool = false;
var g_save_outcome: ?SaveOutcome = null;

// Launch the system create-document picker to save `src_path`'s contents under `name`.
pub fn save_file(name: []const u8, src_path: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(src_path.len > 0);
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const jname = util.jstr(env, name) orelse return;
    defer t.DeleteLocalRef(env, jname);
    const jsrc = util.jstr(env, src_path) orelse return;
    defer t.DeleteLocalRef(env, jsrc);
    const act_cls = t.GetObjectClass(env, c.activity) orelse return;
    defer t.DeleteLocalRef(env, act_cls);
    const mid = t.GetMethodID(
        env,
        act_cls,
        "startSaveDocument",
        "(Ljava/lang/String;Ljava/lang/String;)V",
    ) orelse return;
    var args = [_]jni.jvalue{ .{ .l = jname }, .{ .l = jsrc } };
    g_save_outcome = null;
    g_save_pending = true;
    // Last: the activity reports a save that cannot start right away, inside this call.
    t.CallVoidMethodA(env, c.activity, mid, &args);
    std.debug.assert(g_save_pending or g_save_outcome == .failed); // started, or could not
}

// The most a save from memory carries: the bytes cross JNI as one byte[].
pub const save_bytes_max: u32 = 64 * 1024 * 1024;

// Launch the create-document picker to save `bytes` under `name`. The bytes go over as a
// Java byte[] the activity holds until the user picks, then writes to the chosen content
// URI and zeroes; they are never written to the app's own storage. The caller may wipe its
// buffer once this returns. A call while a save is in flight is ignored.
pub fn save_bytes(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    if (g_save_pending) return;
    if (bytes.len > save_bytes_max) return save_failed();
    const c = util.ctx() orelse return save_failed();
    const env = c.env;
    const t = env.*;
    const jname = util.jstr(env, name) orelse return save_failed();
    defer t.DeleteLocalRef(env, jname);
    const jmime = util.jstr(env, mime) orelse return save_failed();
    defer t.DeleteLocalRef(env, jmime);
    const len: jni.jint = @intCast(bytes.len);
    const jbytes = t.NewByteArray(env, len) orelse {
        t.ExceptionClear(env); // an OutOfMemoryError
        return save_failed();
    };
    defer t.DeleteLocalRef(env, jbytes);
    t.SetByteArrayRegion(env, jbytes, 0, len, bytes.ptr);
    const act_cls = t.GetObjectClass(env, c.activity) orelse return save_failed();
    defer t.DeleteLocalRef(env, act_cls);
    const sig = "(Ljava/lang/String;Ljava/lang/String;[B)V";
    const mid = t.GetMethodID(env, act_cls, "startSaveBytes", sig) orelse {
        t.ExceptionClear(env); // a shell without the method
        return save_failed();
    };
    var args = [_]jni.jvalue{ .{ .l = jname }, .{ .l = jmime }, .{ .l = jbytes } };
    g_save_outcome = null;
    g_save_pending = true;
    // Last: the activity reports a save that cannot start right away, inside this call.
    t.CallVoidMethodA(env, c.activity, mid, &args);
    std.debug.assert(g_save_pending or g_save_outcome == .failed); // started, or could not
}

// A save that never reached the picker: report it, so a caller polling never waits forever.
fn save_failed() void {
    g_save_pending = false;
    g_save_outcome = .failed;
    std.debug.assert(!g_save_pending);
    display_link.wake_any(); // safe off the UI thread, where ctx() refuses the call
    background.nudge();
}

pub fn save_pending() bool {
    return g_save_pending;
}

// The outcome of the last save once it lands (null until then), yielded once. A dismissed
// picker reads as cancelled, so the app can show nothing for it.
pub fn save_outcome() ?SaveOutcome {
    if (g_save_pending) std.debug.assert(g_save_outcome == null); // in flight: nothing yet
    if (g_save_outcome != null) std.debug.assert(!g_save_pending); // landed: none in flight
    defer g_save_outcome = null;
    return g_save_outcome;
}

// The same as a bool (true = written); read one of the two, each yields once.
pub fn save_result() ?bool {
    const in_flight = g_save_pending;
    const o = save_outcome() orelse return null;
    std.debug.assert(!in_flight);
    std.debug.assert(g_save_outcome == null); // yielded once
    return o == .saved;
}

// onActivityResult forwards the save outcome here, in SaveOutcome's order.
pub fn on_native_save(outcome: i32) void {
    // Not asserting a pending save: the app may have been restarted while the picker was up.
    std.debug.assert(outcome >= 0);
    std.debug.assert(outcome <= @backingInt(SaveOutcome.failed));
    g_save_outcome = switch (outcome) {
        @backingInt(SaveOutcome.saved) => .saved,
        @backingInt(SaveOutcome.cancelled) => .cancelled,
        else => .failed,
    };
    g_save_pending = false;
    display_link.wake();
    background.nudge();
}
