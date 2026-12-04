// Clipboard via ClipboardManager.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const utf8 = @import("utf8.zig");

// The system stamps every clip it takes (ClipDescription.getTimestamp, wall-clock ms). The
// stamp of our own last write, and of the clip changed() last saw, tell our writes from an
// outside one without reading the content, so polling never shows Android 12's "pasted"
// toast. g_seen is 0 until the first stamp is seen and never goes back to 0 after.
// Past what one clip carries: the binder sends the text as UTF-16 in a 1 MB buffer shared
// with the process's other calls, so about half a million characters fail there (the write
// throws and is cleared). Refusing larger text up front spares a doubled copy of it.
const MAX_TEXT = 4 << 20;

var g_own: i64 = -1;
var g_seen: i64 = 0;
var g_primed = false;
// Our last write could not be stamped (the app unfocused, so Android hid the clipboard).
// The system stamps a clip with its wall clock as it takes it, so a stamp inside the window
// the write ran in is ours; any other is an outside change made meanwhile.
var g_own_pending = false;
var g_put_lo: i64 = 0;
var g_put_hi: i64 = 0;
const PUT_SLACK_MS = 100; // the system's clock read and ours are not the same instant

pub fn write(text: []const u8) void {
    std.debug.assert(g_own == -1 or g_own > 0); // no write yet, or a real stamp
    if (g_primed) std.debug.assert(g_seen != 0);
    put(text, false);
}

// Marked sensitive (ClipDescription.EXTRA_IS_SENSITIVE, API 33+): the system preview, and
// keyboards that honour the flag, hide it. Older Android ignores it. Android has no per-clip
// expiry, so expire_seconds is the caller's to act on (it clears the clipboard itself).
pub fn write_sensitive(text: []const u8, expire_seconds: u32) void {
    std.debug.assert(expire_seconds > 0);
    std.debug.assert(g_own == -1 or g_own > 0); // no write yet, or a real stamp
    put(text, true);
}

// setPrimaryClip(ClipData.newPlainText("", text)), then remember the stamp it got.
fn put(text: []const u8, sensitive: bool) void {
    std.debug.assert(g_own == -1 or g_own > 0);
    if (text.len > MAX_TEXT) return; // past any clip; the binder would refuse it anyway
    if (g_primed) std.debug.assert(g_seen != 0);
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const cm = util.system_service(env, c.activity, "clipboard") orelse return;
    defer t.DeleteLocalRef(env, cm);
    const clip = plain_clip(env, text) orelse {
        t.ExceptionClear(env); // a lookup that missed, or newPlainText that threw
        return;
    };
    defer t.DeleteLocalRef(env, clip);
    if (sensitive) mark_sensitive(env, clip);
    t.ExceptionClear(env); // whatever marking left behind: setPrimaryClip needs a clean env
    var sa = [_]jni.jvalue{.{ .l = clip }};
    const lo = wall_ms();
    if (!call_void(env, cm, "setPrimaryClip", "(Landroid/content/ClipData;)V", &sa)) return;
    // Read back the stamp the system gave it: our own write is not a change.
    const own = stamp(env, cm);
    if (own == 0) {
        g_own_pending = true;
        g_put_lo = lo;
        g_put_hi = wall_ms();
        return;
    }
    g_own = own;
    g_seen = own;
    g_primed = true;
    g_own_pending = false;
}

fn plain_clip(env: util.JNIEnv, text: []const u8) jni.jobject {
    std.debug.assert(text.len <= MAX_TEXT);
    std.debug.assert(jni.on_ui_thread()); // env is the UI thread's
    // Bad UTF-8 leaves the clipboard alone, as on macOS (jstr_long refuses it).
    const t = env.*;
    const data_cls = t.FindClass(env, "android/content/ClipData") orelse return null;
    defer t.DeleteLocalRef(env, data_cls);
    const make = t.GetStaticMethodID(
        env,
        data_cls,
        "newPlainText",
        "(Ljava/lang/CharSequence;Ljava/lang/CharSequence;)Landroid/content/ClipData;",
    ) orelse return null;
    const label = util.jstr(env, "") orelse return null;
    defer t.DeleteLocalRef(env, label);
    const val = util.jstr_long(env, text) orelse return null;
    defer t.DeleteLocalRef(env, val);
    var ma = [_]jni.jvalue{ .{ .l = label }, .{ .l = val } };
    return t.CallStaticObjectMethodA(env, data_cls, make, &ma);
}

// clip.getDescription().getExtras() (a new PersistableBundle when it has none) gets
// IS_SENSITIVE = true and goes back with setExtras. Any miss leaves a plain clip.
fn mark_sensitive(env: util.JNIEnv, clip: jni.jobject) void {
    std.debug.assert(clip != null);
    std.debug.assert(jni.on_ui_thread()); // env is the UI thread's
    const t = env.*;
    const desc_sig = "()Landroid/content/ClipDescription;";
    const desc = call_obj(env, clip, "getDescription", desc_sig) orelse return;
    defer t.DeleteLocalRef(env, desc);
    const bundle_sig = "()Landroid/os/PersistableBundle;";
    const extras = call_obj(env, desc, "getExtras", bundle_sig) orelse new_bundle: {
        const cls = t.FindClass(env, "android/os/PersistableBundle") orelse {
            t.ExceptionClear(env);
            return;
        };
        defer t.DeleteLocalRef(env, cls);
        const ctor = t.GetMethodID(env, cls, "<init>", "()V") orelse {
            t.ExceptionClear(env);
            return;
        };
        break :new_bundle t.NewObjectA(env, cls, ctor, null) orelse return;
    };
    defer t.DeleteLocalRef(env, extras);
    const key = util.jstr(env, "android.content.extra.IS_SENSITIVE") orelse return;
    defer t.DeleteLocalRef(env, key);
    var pa = [_]jni.jvalue{ .{ .l = key }, .{ .z = 1 } };
    if (!call_void(env, extras, "putBoolean", "(Ljava/lang/String;Z)V", &pa)) return;
    var ea = [_]jni.jvalue{.{ .l = extras }};
    _ = call_void(env, desc, "setExtras", "(Landroid/os/PersistableBundle;)V", &ea);
}

// obj.name() returning an object; null, with no exception left pending, on any miss.
fn call_obj(
    env: util.JNIEnv,
    obj: jni.jobject,
    name: [*:0]const u8,
    sig: [*:0]const u8,
) jni.jobject {
    std.debug.assert(obj != null);
    std.debug.assert(name[0] != 0);
    std.debug.assert(sig[0] == '(');
    const t = env.*;
    const cls = t.GetObjectClass(env, obj) orelse return null;
    defer t.DeleteLocalRef(env, cls);
    const m = t.GetMethodID(env, cls, name, sig) orelse {
        t.ExceptionClear(env);
        return null;
    };
    const r = t.CallObjectMethodA(env, obj, m, null);
    if (t.ExceptionCheck(env) != 0) {
        t.ExceptionClear(env);
        return null;
    }
    return r;
}

fn call_void(
    env: util.JNIEnv,
    obj: jni.jobject,
    name: [*:0]const u8,
    sig: [*:0]const u8,
    args: []const jni.jvalue,
) bool {
    std.debug.assert(obj != null);
    std.debug.assert(args.len > 0);
    std.debug.assert(sig[0] == '(');
    const t = env.*;
    const cls = t.GetObjectClass(env, obj) orelse return false;
    defer t.DeleteLocalRef(env, cls);
    const m = t.GetMethodID(env, cls, name, sig) orelse {
        t.ExceptionClear(env);
        return false;
    };
    t.CallVoidMethodA(env, obj, m, args.ptr);
    if (t.ExceptionCheck(env) != 0) {
        t.ExceptionClear(env); // a binder failure, or an OEM SecurityException
        return false;
    }
    return true;
}

// The primary clip's stamp, from its description (no content read, no toast); 0 when there
// is no clip or the app may not see it (Android 10+ hides it from an unfocused app).
fn stamp(env: util.JNIEnv, cm: jni.jobject) i64 {
    std.debug.assert(jni.on_ui_thread()); // env is the UI thread's
    std.debug.assert(cm != null);
    const t = env.*;
    const sig = "()Landroid/content/ClipDescription;";
    const desc = call_obj(env, cm, "getPrimaryClipDescription", sig) orelse return 0;
    defer t.DeleteLocalRef(env, desc);
    const cls = t.GetObjectClass(env, desc) orelse return 0;
    defer t.DeleteLocalRef(env, cls);
    const m = t.GetMethodID(env, cls, "getTimestamp", "()J") orelse {
        t.ExceptionClear(env);
        return 0;
    };
    const ts = t.CallLongMethodA(env, desc, m, null);
    if (t.ExceptionCheck(env) != 0) {
        t.ExceptionClear(env);
        return 0;
    }
    return @max(ts, 0); // a stamp before 1970 would be a broken clock: no information
}

// True once per change made outside this app: the primary clip's stamp moved, and not to
// our own write's. The first poll only takes a baseline. A stamp of 0 (no clip, or the app
// unfocused and blind to it) says nothing, so it neither fires nor moves the baseline; a
// clear by another app is therefore not reported. Two clips stamped in the same millisecond
// look alike, and after an unstamped write anything stamped in its window (100 ms either
// side) does too: an outside clip that close to our write passes as ours, so a caller
// clearing "its" clip could clear that one.
pub fn changed() bool {
    if (g_primed) std.debug.assert(g_seen != 0);
    const c = util.ctx() orelse return false;
    const env = c.env;
    const cm = util.system_service(env, c.activity, "clipboard") orelse return false;
    defer env.*.DeleteLocalRef(env, cm);
    const ts = stamp(env, cm);
    if (ts == 0) return false;
    if (g_own_pending) return settle_pending(ts);
    if (!g_primed) {
        // A first look: a baseline, not a change.
        g_primed = true;
        g_seen = ts;
        return false;
    }
    std.debug.assert(jni.on_ui_thread()); // env is the UI thread's
    if (ts == g_seen) return false;
    g_seen = ts;
    return ts != g_own;
}

// The first stamp seen after an unstamped write of ours: ours if it falls in the window that
// write ran in, else a change made meanwhile (reported, and our write is lost under it). If
// the system refused our write (its clipboard-write app-op denied, which throws nothing),
// the stamp is the older clip's and reads as a change: one false report.
fn settle_pending(ts: i64) bool {
    std.debug.assert(g_own_pending);
    std.debug.assert(ts > 0);
    g_own_pending = false;
    g_primed = true;
    g_seen = ts;
    const ours = ts >= g_put_lo - PUT_SLACK_MS and ts <= g_put_hi + PUT_SLACK_MS;
    if (ours) g_own = ts;
    return !ours;
}

// Wall-clock ms, the time base the system stamps clips with.
fn wall_ms() i64 {
    var tp: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.REALTIME, &tp);
    std.debug.assert(rc == 0); // REALTIME always exists on Linux
    const sec: i64 = @intCast(tp.sec);
    const ms = sec * 1000 + @divTrunc(@as(i64, @intCast(tp.nsec)), 1_000_000);
    std.debug.assert(ms > 0);
    return ms;
}

// getPrimaryClip().getItemAt(0).coerceToText(context).toString(), copied into buf;
// an empty span on any miss (no clip, empty clipboard).
pub fn read(buf: []u8) []const u8 {
    const empty = buf[0..0];
    const c = util.ctx() orelse return empty;
    const env = c.env;
    const t = env.*;
    const cm = util.system_service(env, c.activity, "clipboard") orelse return empty;
    defer t.DeleteLocalRef(env, cm);
    const cm_cls = t.GetObjectClass(env, cm) orelse return empty;
    defer t.DeleteLocalRef(env, cm_cls);
    const get_clip = t.GetMethodID(
        env,
        cm_cls,
        "getPrimaryClip",
        "()Landroid/content/ClipData;",
    ) orelse return empty;
    const clip = t.CallObjectMethodA(env, cm, get_clip, null) orelse return empty;
    defer t.DeleteLocalRef(env, clip);
    const clip_cls = t.GetObjectClass(env, clip) orelse return empty;
    defer t.DeleteLocalRef(env, clip_cls);
    const get_item = t.GetMethodID(
        env,
        clip_cls,
        "getItemAt",
        "(I)Landroid/content/ClipData$Item;",
    ) orelse return empty;
    var ia = [_]jni.jvalue{.{ .i = 0 }};
    const item = t.CallObjectMethodA(env, clip, get_item, &ia) orelse return empty;
    defer t.DeleteLocalRef(env, item);
    const item_cls = t.GetObjectClass(env, item) orelse return empty;
    defer t.DeleteLocalRef(env, item_cls);
    const coerce = t.GetMethodID(
        env,
        item_cls,
        "coerceToText",
        "(Landroid/content/Context;)Ljava/lang/CharSequence;",
    ) orelse return empty;
    var ca = [_]jni.jvalue{.{ .l = c.activity }};
    const cs = t.CallObjectMethodA(env, item, coerce, &ca) orelse return empty;
    defer t.DeleteLocalRef(env, cs);
    const cs_cls = t.GetObjectClass(env, cs) orelse return empty;
    defer t.DeleteLocalRef(env, cs_cls);
    const to_str = t.GetMethodID(
        env,
        cs_cls,
        "toString",
        "()Ljava/lang/String;",
    ) orelse return empty;
    const str = t.CallObjectMethodA(env, cs, to_str, null) orelse return empty;
    defer t.DeleteLocalRef(env, str);
    const chars = t.GetStringUTFChars(env, str, null) orelse return empty;
    defer t.ReleaseStringUTFChars(env, str, chars);
    // GetStringUTFChars hands back modified UTF-8: turn a NUL and a surrogate pair back into
    // what was copied, cut on a codepoint when buf is short.
    const n = utf8.from_modified(std.mem.span(chars), buf);
    return buf[0..n];
}
