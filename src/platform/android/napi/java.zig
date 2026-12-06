// The app's own Java (androidApk's extra_java_dirs). call runs a static method of an app
// class on the UI thread; the class answers through ZiguiBridge.post(channel, body) from
// any thread, and on_native_post queues that here until take() reads it.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const background = @import("../../../background.zig");

extern fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

const inbox = @import("../../../napi/inbox.zig");

pub const BODY_MAX = inbox.BODY_MAX;
pub const CHANNEL_MAX = inbox.CHANNEL_MAX;
pub const NAME_MAX: usize = 255;
pub const CHANNEL_QUEUE_MAX = inbox.CHANNEL_QUEUE_MAX;

var g_inbox: inbox.Inbox = .{};

// `class` (dotted) . `method`, a `public static void method(Activity, String)`, with `arg`.
// False when the class or method isn't there or the method threw (the exception is cleared).
pub fn call(class: []const u8, method: []const u8, arg: []const u8) bool {
    std.debug.assert(class.len > 0 and class.len <= NAME_MAX);
    std.debug.assert(method.len > 0 and method.len <= NAME_MAX);
    const c = util.ctx() orelse return false;
    const t = c.env.*;
    const cls = util.load_app_class(c.env, c.activity, class) orelse return false;
    defer t.DeleteLocalRef(c.env, cls);
    var name: [NAME_MAX + 1]u8 = undefined;
    @memcpy(name[0..method.len], method);
    name[method.len] = 0;
    const sig = "(Landroid/app/Activity;Ljava/lang/String;)V";
    const mid = t.GetStaticMethodID(c.env, cls, name[0..method.len :0], sig) orelse {
        t.ExceptionClear(c.env);
        return false;
    };
    const jarg = util.jstr_long(c.env, arg) orelse return false;
    defer t.DeleteLocalRef(c.env, jarg);
    var args = [_]jni.jvalue{ .{ .l = c.activity }, .{ .l = jarg } };
    t.CallStaticVoidMethodA(c.env, cls, mid, &args);
    if (t.ExceptionCheck(c.env) == 0) return true;
    t.ExceptionClear(c.env);
    return false;
}

// ZiguiBridge.nativePost, on whichever Java thread posted: copy the message in, then raise
// the loop's completion edge (atomic) so the UI thread draws a frame and take() sees it.
pub fn on_native_post(env: jni.JNIEnv, channel: jni.jobject, body: jni.jobject) void {
    const t = env.*;
    const channel_len: usize = @intCast(@max(0, t.GetArrayLength(env, channel)));
    const body_len: usize = @intCast(@max(0, t.GetArrayLength(env, body)));
    if (!g_inbox.admits(channel_len, body_len)) return log_drop(.too_big);
    const gpa = std.heap.c_allocator;
    const copy = gpa.alloc(u8, body_len) catch return log_drop(g_inbox.record(.out_of_memory));
    var name: [CHANNEL_MAX]u8 = undefined;
    t.GetByteArrayRegion(env, channel, 0, @intCast(channel_len), &name);
    t.GetByteArrayRegion(env, body, 0, @intCast(body_len), copy.ptr);
    if (g_inbox.post_owned(gpa, name[0..channel_len], copy)) |why| return log_drop(why);
    background.nudge();
}

fn log_drop(why: inbox.Drop) void {
    var buf: [96]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, "napi.java: dropped {s}", .{inbox.describe(why)}, 0) catch return;
    _ = __android_log_write(5, "zigui", line);
}

// How many messages were dropped since the app started.
pub fn dropped() u64 {
    return g_inbox.dropped_count();
}

// The oldest message on `channel`, copied into `out`; null when none waits. A body longer
// than `out` is dropped, logged, so `out` sized BODY_MAX always fits.
pub fn take(channel: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
    return switch (g_inbox.take(std.heap.c_allocator, channel, out)) {
        .none => null,
        .body => |b| b,
        .dropped => |why| {
            log_drop(why);
            return null;
        },
    };
}
