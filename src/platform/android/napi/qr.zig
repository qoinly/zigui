// The camera QR scanner. scan() starts ZiguiQrScanActivity, which owns the camera and its
// permission; its camera thread hands each frame's luma plane to on_native_decode (the pure
// Zig decoder), and the activity reports how it ended through on_native_result. The app
// reads that once through take_result.
//
// The decoded bytes stay native: the camera thread writes them into g_found before the
// activity posts the result to the UI thread, and nothing decodes after a hit, so the UI
// thread reads a settled buffer. A QR's bytes need not be UTF-8, so they never pass
// through a Java String.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const custom_shell = @import("../custom_shell.zig");
const qr = @import("../../../qr/qr.zig");

// The activity's outcome codes, matching ZiguiQrScanActivity.
pub const TEXT = 1;
pub const CANCELLED = 2;
pub const DENIED = 3;
pub const UNAVAILABLE = 4;

// The largest frame decoded: the activity asks for 640x480 and takes at most 1280x720.
const MAX_W = 1280;
const MAX_H = 720;
const TEXT_MAX = qr.max_text;

var g_work: [qr.work_size(MAX_W, MAX_H)]u8 = undefined;
var g_found: [TEXT_MAX]u8 = undefined;
var g_found_len: usize = 0;
// A frame decoded since scan(): only then may the activity report TEXT.
var g_found_ok = false;
// One decode at a time: a closing scanner's camera thread may still be on its last frame
// when the next scanner's first one arrives, and both write g_work and g_found.
var g_busy = std.atomic.Value(bool).init(false);
var g_code: i32 = 0; // 0 = nothing since the last take
// What the app was handed: valid until the next scan.
var g_text: [TEXT_MAX]u8 = undefined;

const CLASS = "io.qoinly.zigui.ZiguiQrScanActivity";

pub fn scan(prompt: []const u8) void {
    scan_with(prompt, false);
}

// `secure`: the scanner's window carries FLAG_SECURE, so the camera picture (a code that is a
// secret, on a screen) is kept out of screenshots, recordings, casts and the recent apps card.
pub fn scan_with(prompt: []const u8, secure: bool) void {
    std.debug.assert(prompt.len <= util.STR_MAX);
    g_code = 0;
    g_found_ok = false;
    const c = util.ctx() orelse return;
    const t = c.env.*;
    // An app built without include_qr_scanner has no activity to start.
    const cls = util.load_app_class(c.env, c.activity, CLASS) orelse {
        g_code = UNAVAILABLE;
        return;
    };
    defer t.DeleteLocalRef(c.env, cls);
    const sig = "(Landroid/app/Activity;Ljava/lang/String;Z)Z";
    const m = t.GetStaticMethodID(c.env, cls, "start", sig) orelse {
        t.ExceptionClear(c.env);
        g_code = UNAVAILABLE;
        return;
    };
    const p = util.jstr(c.env, prompt) orelse {
        t.ExceptionClear(c.env); // NewStringUTF leaves an OutOfMemoryError pending when it fails
        g_code = UNAVAILABLE; // no Java string, no scanner: say so rather than never end
        return;
    };
    defer t.DeleteLocalRef(c.env, p);
    var a = [_]jni.jvalue{ .{ .l = c.activity }, .{ .l = p }, .{ .z = @intFromBool(secure) } };
    // start() catches a failed startActivity (an undeclared activity) and says so; clearing
    // after it covers anything it could not catch, so no exception stays pending.
    const started = t.CallStaticBooleanMethodA(c.env, cls, m, &a) != 0;
    t.ExceptionClear(c.env);
    if (!started) g_code = UNAVAILABLE;
    std.debug.assert(g_code == 0 or g_code == UNAVAILABLE);
}

// The camera thread's frame: true when it held a QR code, whose bytes are then in g_found.
pub fn on_native_decode(env: jni.JNIEnv, buf: jni.jobject, w: i32, h: i32, stride: i32) bool {
    if (w <= 0 or h <= 0 or stride < w or w > MAX_W or h > MAX_H) return false;
    const t = env.*;
    const base = t.GetDirectBufferAddress(env, buf) orelse return false;
    const cap = t.GetDirectBufferCapacity(env, buf);
    const uw: usize = @intCast(w);
    const uh: usize = @intCast(h);
    const us: usize = @intCast(stride);
    // The last row may stop at its width, short of a whole stride.
    if (cap < 0 or @as(usize, @intCast(cap)) < (uh - 1) * us + uw) return false;
    const g = qr.Gray{ .px = base[0..@intCast(cap)], .w = uw, .h = uh, .stride = us };
    // Taken: drop this frame, the next comes in a moment.
    if (g_busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return false;
    defer g_busy.store(false, .release);
    std.debug.assert(g_work.len >= qr.work_size(uw, uh));
    const text = qr.decode(g, &g_work, &g_found) orelse return false;
    // Decoded in place, so g_found holds it.
    std.debug.assert(@intFromPtr(text.ptr) == @intFromPtr(&g_found));
    g_found_len = text.len;
    g_found_ok = true;
    return true;
}

// The activity ended: a code was read (its bytes are in g_found), or the user backed out,
// refused the camera, or there is no camera.
pub fn on_native_result(code: i32) void {
    std.debug.assert(code >= TEXT);
    std.debug.assert(code <= UNAVAILABLE);
    std.debug.assert(code != TEXT or g_found_ok); // TEXT follows a decoded frame
    g_code = code;
    // The app may already be back on screen and idle: draw a frame so its poll sees this.
    custom_shell.request_redraw();
}

pub const Taken = struct { code: i32, text: []const u8 };

pub fn wipe() void {
    std.crypto.secureZero(u8, &g_text);
    // A camera thread mid-decode owns g_work and g_found; what it finds now was never handed out.
    if (g_busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return;
    defer g_busy.store(false, .release);
    std.crypto.secureZero(u8, &g_found);
    std.crypto.secureZero(u8, &g_work);
    g_found_len = 0;
    std.debug.assert(std.mem.allEqual(u8, &g_text, 0));
}

// The outcome, read once; null while the scanner is still open (or was never opened).
pub fn take_result() ?Taken {
    if (g_code == 0) return null;
    const code = g_code;
    g_code = 0;
    std.debug.assert(code >= TEXT);
    std.debug.assert(code <= UNAVAILABLE);
    if (code != TEXT) return .{ .code = code, .text = "" };
    std.debug.assert(g_found_ok);
    @memcpy(g_text[0..g_found_len], g_found[0..g_found_len]);
    return .{ .code = code, .text = g_text[0..g_found_len] };
}
