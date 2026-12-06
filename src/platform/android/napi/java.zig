// The app's own Java (androidApk's extra_java_dirs). call runs a static method of an app
// class on the UI thread; the class answers through ZiguiBridge.post(channel, body) from
// any thread, and on_native_post queues that here until take() reads it.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const background = @import("../../../background.zig");

extern fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

pub const BODY_MAX: usize = 64 * 1024;
pub const CHANNEL_MAX: usize = 64;
pub const NAME_MAX: usize = 255;
// Messages waiting for take(); a full queue drops what arrives, logged. One channel holds
// at most CHANNEL_QUEUE_MAX of them, so a channel nobody reads can't starve the others.
const QUEUE_MAX = 32;
pub const CHANNEL_QUEUE_MAX = 16;

const Message = struct { channel_len: u8, channel: [CHANNEL_MAX]u8, body: []u8 };

var g_lock = std.atomic.Value(bool).init(false);
var g_queue: [QUEUE_MAX]Message = undefined;
var g_len: usize = 0;
var g_dropped = std.atomic.Value(u64).init(0);

fn lock() void {
    while (g_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlock() void {
    g_lock.store(false, .release);
}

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
    if (channel_len == 0 or channel_len > CHANNEL_MAX or body_len > BODY_MAX) {
        return drop("a message over its size limit");
    }
    const copy = std.heap.c_allocator.alloc(u8, body_len) catch return drop("out of memory");
    var m: Message = .{ .channel_len = @intCast(channel_len), .channel = undefined, .body = copy };
    t.GetByteArrayRegion(env, channel, 0, @intCast(channel_len), &m.channel);
    t.GetByteArrayRegion(env, body, 0, @intCast(body_len), copy.ptr);
    lock();
    var same: usize = 0;
    for (g_queue[0..g_len]) |q| {
        if (std.mem.eql(u8, q.channel[0..q.channel_len], m.channel[0..m.channel_len])) same += 1;
    }
    const full = g_len == QUEUE_MAX or same == CHANNEL_QUEUE_MAX;
    if (!full) {
        g_queue[g_len] = m;
        g_len += 1;
    }
    std.debug.assert(g_len <= QUEUE_MAX);
    unlock();
    if (full) {
        std.heap.c_allocator.free(copy);
        return drop("a message, its channel or the queue is full");
    }
    background.nudge();
}

fn drop(comptime what: []const u8) void {
    _ = g_dropped.fetchAdd(1, .monotonic);
    _ = __android_log_write(5, "zigui", "napi.java: dropped " ++ what);
}

// How many messages were dropped since the app started.
pub fn dropped() u64 {
    return g_dropped.load(.monotonic);
}

// The oldest message on `channel`, copied into `out`; null when none waits. A body longer
// than `out` is dropped, logged, so `out` sized BODY_MAX always fits.
pub fn take(channel: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
    lock();
    var found: ?Message = null;
    for (g_queue[0..g_len], 0..) |m, i| {
        if (!std.mem.eql(u8, m.channel[0..m.channel_len], channel)) continue;
        found = m;
        std.mem.copyForwards(Message, g_queue[i .. g_len - 1], g_queue[i + 1 .. g_len]);
        g_len -= 1;
        break;
    }
    std.debug.assert(g_len < QUEUE_MAX or found == null);
    unlock();
    const m = found orelse return null;
    defer std.heap.c_allocator.free(m.body);
    if (m.body.len > out.len) {
        drop("a message longer than the caller's buffer");
        return null;
    }
    @memcpy(out[0..m.body.len], m.body);
    return out[0..m.body.len];
}
