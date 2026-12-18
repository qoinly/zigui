// Outbound intents: open a url in the browser, or share text or a file through the chooser.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const background = @import("../../../background.zig");
const display_link = @import("../display_link.zig");
const share_types = @import("../../../napi/share_types.zig");
const ShareOutcome = share_types.ShareOutcome;

// new Intent(ACTION_VIEW, Uri.parse(url)) -> startActivity, opening the url in the
// browser (or whichever app claims it).
pub fn open_url(url: []const u8) void {
    std.debug.assert(url.len > 0);
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const uri_cls = t.FindClass(env, "android/net/Uri") orelse return;
    defer t.DeleteLocalRef(env, uri_cls);
    const parse = t.GetStaticMethodID(
        env,
        uri_cls,
        "parse",
        "(Ljava/lang/String;)Landroid/net/Uri;",
    ) orelse return;
    const url_str = util.jstr(env, url) orelse return;
    defer t.DeleteLocalRef(env, url_str);
    var pa = [_]jni.jvalue{.{ .l = url_str }};
    const uri = t.CallStaticObjectMethodA(env, uri_cls, parse, &pa) orelse return;
    defer t.DeleteLocalRef(env, uri);
    const intent_cls = t.FindClass(env, "android/content/Intent") orelse return;
    defer t.DeleteLocalRef(env, intent_cls);
    const ctor = t.GetMethodID(
        env,
        intent_cls,
        "<init>",
        "(Ljava/lang/String;Landroid/net/Uri;)V",
    ) orelse return;
    const action = util.jstr(env, "android.intent.action.VIEW") orelse return;
    defer t.DeleteLocalRef(env, action);
    var ia = [_]jni.jvalue{ .{ .l = action }, .{ .l = uri } };
    const intent = t.NewObjectA(env, intent_cls, ctor, &ia) orelse return;
    defer t.DeleteLocalRef(env, intent);
    util.start_activity(env, c.activity, intent);
}

// new Intent(ACTION_SEND).setType("text/plain").putExtra(EXTRA_TEXT, text), wrapped
// in a chooser so the user picks the target app.
pub fn share_text(text: []const u8) void {
    std.debug.assert(text.len > 0);
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const intent_cls = t.FindClass(env, "android/content/Intent") orelse return;
    defer t.DeleteLocalRef(env, intent_cls);
    const ctor = t.GetMethodID(env, intent_cls, "<init>", "(Ljava/lang/String;)V") orelse return;
    const action = util.jstr(env, "android.intent.action.SEND") orelse return;
    defer t.DeleteLocalRef(env, action);
    var aa = [_]jni.jvalue{.{ .l = action }};
    const intent = t.NewObjectA(env, intent_cls, ctor, &aa) orelse return;
    defer t.DeleteLocalRef(env, intent);

    const set_type = t.GetMethodID(
        env,
        intent_cls,
        "setType",
        "(Ljava/lang/String;)Landroid/content/Intent;",
    ) orelse return;
    const mime = util.jstr(env, "text/plain") orelse return;
    defer t.DeleteLocalRef(env, mime);
    var ta = [_]jni.jvalue{.{ .l = mime }};
    if (t.CallObjectMethodA(env, intent, set_type, &ta)) |r| t.DeleteLocalRef(env, r);

    const put_extra = t.GetMethodID(
        env,
        intent_cls,
        "putExtra",
        "(Ljava/lang/String;Ljava/lang/String;)Landroid/content/Intent;",
    ) orelse return;
    const key = util.jstr(env, "android.intent.extra.TEXT") orelse return;
    defer t.DeleteLocalRef(env, key);
    const val = util.jstr(env, text) orelse return;
    defer t.DeleteLocalRef(env, val);
    var ea = [_]jni.jvalue{ .{ .l = key }, .{ .l = val } };
    if (t.CallObjectMethodA(env, intent, put_extra, &ea)) |r| t.DeleteLocalRef(env, r);

    const make = t.GetStaticMethodID(
        env,
        intent_cls,
        "createChooser",
        "(Landroid/content/Intent;Ljava/lang/CharSequence;)Landroid/content/Intent;",
    ) orelse return;
    var ma = [_]jni.jvalue{ .{ .l = intent }, .{ .l = null } };
    const chooser = t.CallStaticObjectMethodA(env, intent_cls, make, &ma) orelse return;
    defer t.DeleteLocalRef(env, chooser);
    util.start_activity(env, c.activity, chooser);
}

// A file share: ZiguiActivity writes the bytes to cacheDir/shared/<folder>/<name>, offers its
// content:// URI (ZiguiShareProvider, which the app's manifest declares) through the chooser,
// and reports the outcome through on_native_share. The file stays until the next share, as the
// receiving app may read it after the chooser is gone.
var g_share_pending: bool = false;
var g_share_outcome: ?ShareOutcome = null;

pub fn share_file(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    if (g_share_pending) return;
    if (!share_types.name_ok(name)) return share_failed();
    if (bytes.len > share_types.share_bytes_max) return share_failed();
    const c = util.ctx() orelse return share_failed();
    const env = c.env;
    const t = env.*;
    const jname = util.jstr(env, name) orelse return share_failed();
    defer t.DeleteLocalRef(env, jname);
    const jmime = util.jstr(env, if (mime.len > 0) mime else "application/octet-stream") orelse
        return share_failed();
    defer t.DeleteLocalRef(env, jmime);
    const len: jni.jint = @intCast(bytes.len);
    const jbytes = t.NewByteArray(env, len) orelse {
        t.ExceptionClear(env); // an OutOfMemoryError
        return share_failed();
    };
    defer t.DeleteLocalRef(env, jbytes);
    t.SetByteArrayRegion(env, jbytes, 0, len, bytes.ptr);
    const act_cls = t.GetObjectClass(env, c.activity) orelse return share_failed();
    defer t.DeleteLocalRef(env, act_cls);
    const sig = "(Ljava/lang/String;Ljava/lang/String;[B)V";
    const mid = t.GetMethodID(env, act_cls, "startShareBytes", sig) orelse {
        t.ExceptionClear(env); // a shell without the method
        return share_failed();
    };
    var args = [_]jni.jvalue{ .{ .l = jname }, .{ .l = jmime }, .{ .l = jbytes } };
    g_share_outcome = null;
    g_share_pending = true;
    // Last: the activity reports a share that cannot start right away, inside this call.
    t.CallVoidMethodA(env, c.activity, mid, &args);
    if (t.ExceptionCheck(env) != 0) {
        t.ExceptionClear(env); // left pending, it would abort the next JNI call
        return share_failed();
    }
    std.debug.assert(g_share_pending or g_share_outcome == .failed); // started, or could not
}

// A share that never reached the chooser: report it, so a caller polling never waits forever.
fn share_failed() void {
    g_share_pending = false;
    g_share_outcome = .failed;
    std.debug.assert(!g_share_pending);
    display_link.wake_any(); // safe off the UI thread, where ctx() refuses the call
    background.nudge();
}

// How the last share ended, once; null while the chooser is up.
pub fn share_outcome() ?ShareOutcome {
    if (g_share_pending) std.debug.assert(g_share_outcome == null); // in flight: nothing yet
    if (g_share_outcome != null) std.debug.assert(!g_share_pending); // landed: none in flight
    defer g_share_outcome = null;
    return g_share_outcome;
}

// onActivityResult forwards the outcome here, in ShareOutcome's order.
pub fn on_native_share(outcome: i32) void {
    // Not asserting a pending share: the app may have been restarted while the chooser was up.
    std.debug.assert(outcome >= 0);
    std.debug.assert(outcome <= @backingInt(ShareOutcome.failed));
    g_share_outcome = switch (outcome) {
        @backingInt(ShareOutcome.shared) => .shared,
        @backingInt(ShareOutcome.cancelled) => .cancelled,
        else => .failed,
    };
    g_share_pending = false;
    display_link.wake();
    background.nudge();
}
