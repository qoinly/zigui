// Device status: battery level/charging (BatteryManager), connectivity
// (ConnectivityManager) and the device name. Read-only queries an app polls; a miss
// reads as the safe default (0% / not charging / offline / empty).

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const secure_cache = @import("secure_cache.zig");

const JNIEnv = util.JNIEnv;

// BatteryManager.getIntProperty(BATTERY_PROPERTY_CAPACITY) - the charge percent.
pub fn battery_level() u8 {
    const c = util.ctx() orelse return 0;
    const env = c.env;
    const t = env.*;
    const bm = util.system_service(env, c.activity, "batterymanager") orelse return 0;
    defer t.DeleteLocalRef(env, bm);
    const bm_cls = t.GetObjectClass(env, bm) orelse return 0;
    defer t.DeleteLocalRef(env, bm_cls);
    const prop = t.GetMethodID(env, bm_cls, "getIntProperty", "(I)I") orelse return 0;
    var a = [_]jni.jvalue{.{ .i = 4 }}; // 4 = BATTERY_PROPERTY_CAPACITY
    const v = t.CallIntMethodA(env, bm, prop, &a);
    if (v < 0) return 0; // the property is unknown on this device
    return @intCast(@min(v, 100));
}

// The activity's reduceMotion(): Settings.Global.ANIMATOR_DURATION_SCALE is 0. A miss (no
// activity, a lookup that threw) keeps motion on. UI thread only; the facade reads it at most
// once a frame, and the method id is looked up once (it stays valid while the class is loaded).
var g_reduce_motion: jni.jmethodID = null;

pub fn reduce_motion() bool {
    const c = util.ctx() orelse return false;
    const env = c.env;
    const t = env.*;
    if (g_reduce_motion == null) {
        const cls = t.GetObjectClass(env, c.activity) orelse return false;
        defer t.DeleteLocalRef(env, cls);
        g_reduce_motion = t.GetMethodID(env, cls, "reduceMotion", "()Z") orelse {
            t.ExceptionClear(env);
            return false;
        };
    }
    const on = t.CallBooleanMethodA(env, c.activity, g_reduce_motion, null) != 0;
    if (t.ExceptionCheck(env) != 0) {
        t.ExceptionClear(env);
        return false;
    }
    return on;
}

// BatteryManager.isCharging() (API 23+).
pub fn charging() bool {
    const c = util.ctx() orelse return false;
    const env = c.env;
    const t = env.*;
    const bm = util.system_service(env, c.activity, "batterymanager") orelse return false;
    defer t.DeleteLocalRef(env, bm);
    const bm_cls = t.GetObjectClass(env, bm) orelse return false;
    defer t.DeleteLocalRef(env, bm_cls);
    const m = t.GetMethodID(env, bm_cls, "isCharging", "()Z") orelse return false;
    return t.CallBooleanMethodA(env, bm, m, null) != 0;
}

// Whether the active network can reach the internet (NET_CAPABILITY_INTERNET).
pub fn online() bool {
    const caps = active_caps() orelse return false;
    const env = caps.env;
    defer env.*.DeleteLocalRef(env, caps.obj);
    return caps_has(env, caps.obj, "hasCapability", 12); // 12 = NET_CAPABILITY_INTERNET
}

// 0 = none, 1 = wifi, 2 = cellular, 3 = other; the facade maps it to NetworkType.
pub fn network_code() u8 {
    const caps = active_caps() orelse return 0;
    const env = caps.env;
    defer env.*.DeleteLocalRef(env, caps.obj);
    if (caps_has(env, caps.obj, "hasTransport", 1)) return 1; // 1 = TRANSPORT_WIFI
    if (caps_has(env, caps.obj, "hasTransport", 0)) return 2; // 0 = TRANSPORT_CELLULAR
    return 3; // a network with neither transport (ethernet, vpn, ...)
}

const Caps = struct { env: JNIEnv, obj: jni.jobject };

// ConnectivityManager.getActiveNetwork() -> getNetworkCapabilities(). Null when
// offline. The caller owns the returned NetworkCapabilities local ref.
fn active_caps() ?Caps {
    const c = util.ctx() orelse return null;
    const env = c.env;
    const t = env.*;
    const cm = util.system_service(env, c.activity, "connectivity") orelse return null;
    defer t.DeleteLocalRef(env, cm);
    const cm_cls = t.GetObjectClass(env, cm) orelse return null;
    defer t.DeleteLocalRef(env, cm_cls);
    const get_net = t.GetMethodID(
        env,
        cm_cls,
        "getActiveNetwork",
        "()Landroid/net/Network;",
    ) orelse return null;
    const net = t.CallObjectMethodA(env, cm, get_net, null) orelse return null;
    defer t.DeleteLocalRef(env, net);
    const get_caps = t.GetMethodID(
        env,
        cm_cls,
        "getNetworkCapabilities",
        "(Landroid/net/Network;)Landroid/net/NetworkCapabilities;",
    ) orelse return null;
    var a = [_]jni.jvalue{.{ .l = net }};
    const caps = t.CallObjectMethodA(env, cm, get_caps, &a) orelse return null;
    return .{ .env = env, .obj = caps };
}

fn caps_has(env: JNIEnv, caps: jni.jobject, method: [*:0]const u8, code: jni.jint) bool {
    const t = env.*;
    const cls = t.GetObjectClass(env, caps) orelse return false;
    defer t.DeleteLocalRef(env, cls);
    const m = t.GetMethodID(env, cls, method, "(I)Z") orelse return false;
    var a = [_]jni.jvalue{.{ .i = code }};
    return t.CallBooleanMethodA(env, caps, m, &a) != 0;
}

// Context.getFilesDir().getAbsolutePath() copied into buf - the app's private internal
// storage directory (persistent, app-owned, no permission needed). Empty on failure.
// This is where an app keeps its own files; the framework creates it before onCreate.
pub fn files_dir(buf: []u8) []const u8 {
    const c = util.ctx() orelse return "";
    const env = c.env;
    const t = env.*;
    const act_cls = t.GetObjectClass(env, c.activity) orelse return "";
    defer t.DeleteLocalRef(env, act_cls);
    const get_files = t.GetMethodID(env, act_cls, "getFilesDir", "()Ljava/io/File;") orelse return "";
    const file = t.CallObjectMethodA(env, c.activity, get_files, null) orelse return "";
    defer t.DeleteLocalRef(env, file);
    const file_cls = t.GetObjectClass(env, file) orelse return "";
    defer t.DeleteLocalRef(env, file_cls);
    const get_path = t.GetMethodID(env, file_cls, "getAbsolutePath", "()Ljava/lang/String;") orelse return "";
    const path = t.CallObjectMethodA(env, file, get_path, null) orelse return "";
    defer t.DeleteLocalRef(env, path);
    return util.read_jstr(env, path, buf);
}

// The name the owner gave the device (Settings > About phone > Device name), else the
// maker's model name, copied into buf. Empty only when both reads fail.
pub fn name(buf: []u8) []const u8 {
    const c = util.ctx() orelse return buf[0..0];
    const given = global_device_name(c, buf);
    std.debug.assert(given.len <= buf.len);
    if (given.len > 0) return given;
    const model = build_model(c.env, buf);
    std.debug.assert(model.len <= buf.len);
    return model;
}

// Settings.Global.getString(getContentResolver(), "device_name"); empty on a device that
// never set one.
fn global_device_name(c: util.Ctx, buf: []u8) []const u8 {
    const env = c.env;
    const t = env.*;
    defer t.ExceptionClear(env); // a miss reads as no name, never a pending exception
    const act_cls = t.GetObjectClass(env, c.activity) orelse return buf[0..0];
    defer t.DeleteLocalRef(env, act_cls);
    const get_cr = t.GetMethodID(
        env,
        act_cls,
        "getContentResolver",
        "()Landroid/content/ContentResolver;",
    ) orelse return buf[0..0];
    const cr = t.CallObjectMethodA(env, c.activity, get_cr, null) orelse return buf[0..0];
    defer t.DeleteLocalRef(env, cr);
    const cls = t.FindClass(env, "android/provider/Settings$Global") orelse return buf[0..0];
    defer t.DeleteLocalRef(env, cls);
    const get = t.GetStaticMethodID(
        env,
        cls,
        "getString",
        "(Landroid/content/ContentResolver;Ljava/lang/String;)Ljava/lang/String;",
    ) orelse return buf[0..0];
    const key = util.jstr(env, "device_name") orelse return buf[0..0];
    defer t.DeleteLocalRef(env, key);
    var a = [_]jni.jvalue{ .{ .l = cr }, .{ .l = key } };
    const s = t.CallStaticObjectMethodA(env, cls, get, &a) orelse return buf[0..0];
    defer t.DeleteLocalRef(env, s);
    const out = util.read_jstr(env, s, buf);
    std.debug.assert(out.len <= buf.len);
    std.debug.assert(out.ptr == buf.ptr); // copied, not a view of the JVM's
    return out;
}

// Build.MODEL, the maker's name for the model ("Pixel 9 Pro").
fn build_model(env: JNIEnv, buf: []u8) []const u8 {
    const t = env.*;
    defer t.ExceptionClear(env);
    const cls = t.FindClass(env, "android/os/Build") orelse return buf[0..0];
    defer t.DeleteLocalRef(env, cls);
    const f = t.GetStaticFieldID(env, cls, "MODEL", "Ljava/lang/String;") orelse return buf[0..0];
    const s = t.GetStaticObjectField(env, cls, f) orelse return buf[0..0];
    defer t.DeleteLocalRef(env, s);
    const out = util.read_jstr(env, s, buf);
    std.debug.assert(out.len <= buf.len);
    std.debug.assert(out.ptr == buf.ptr);
    return out;
}

// The state last handed to the activity; null until a call reached one.
var g_secure_screen: ?bool = null;

// ZiguiActivity.setSecureScreen(on): FLAG_SECURE on the activity's window, set or cleared on
// the UI thread, and kept in a static there so that a window made again for this process starts
// with it. Cached only once the call went through, so one made before an activity is bound, or
// one that threw, is made again.
pub fn secure_screen(on: bool) void {
    if (!secure_cache.needed(g_secure_screen, on)) return;
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const act_cls = t.GetObjectClass(env, c.activity) orelse {
        t.ExceptionClear(env); // nothing may stay pending for the next JNI call
        return;
    };
    defer t.DeleteLocalRef(env, act_cls);
    const set = t.GetMethodID(env, act_cls, "setSecureScreen", "(Z)V") orelse {
        t.ExceptionClear(env); // an activity that is not zigui's: nothing to set
        return;
    };
    var args = [_]jni.jvalue{.{ .z = @intFromBool(on) }};
    t.CallVoidMethodA(env, c.activity, set, &args);
    const threw = t.ExceptionCheck(env) != 0;
    if (threw) t.ExceptionClear(env);
    g_secure_screen = secure_cache.remembered(g_secure_screen, on, threw);
    std.debug.assert(threw or g_secure_screen.? == on);
}

// PackageManager.getPackageInfo(packageName, 0).versionName copied into buf - the app's
// own manifest versionName; empty when it is null (a build without one). Reading the
// own package never throws NameNotFoundException, so no exception check is needed.
pub fn app_version(buf: []u8) []const u8 {
    const c = util.ctx() orelse return "";
    const env = c.env;
    const t = env.*;
    const act_cls = t.GetObjectClass(env, c.activity) orelse return "";
    defer t.DeleteLocalRef(env, act_cls);

    const get_pm = t.GetMethodID(
        env,
        act_cls,
        "getPackageManager",
        "()Landroid/content/pm/PackageManager;",
    ) orelse return "";
    const pm = t.CallObjectMethodA(env, c.activity, get_pm, null) orelse return "";
    defer t.DeleteLocalRef(env, pm);
    const get_name = t.GetMethodID(env, act_cls, "getPackageName", "()Ljava/lang/String;") orelse
        return "";
    const pkg = t.CallObjectMethodA(env, c.activity, get_name, null) orelse return "";
    defer t.DeleteLocalRef(env, pkg);

    const pm_cls = t.GetObjectClass(env, pm) orelse return "";
    defer t.DeleteLocalRef(env, pm_cls);
    const get_info = t.GetMethodID(
        env,
        pm_cls,
        "getPackageInfo",
        "(Ljava/lang/String;I)Landroid/content/pm/PackageInfo;",
    ) orelse return "";
    var ia = [_]jni.jvalue{ .{ .l = pkg }, .{ .i = 0 } };
    const info = t.CallObjectMethodA(env, pm, get_info, &ia) orelse return "";
    defer t.DeleteLocalRef(env, info);

    const info_cls = t.GetObjectClass(env, info) orelse return "";
    defer t.DeleteLocalRef(env, info_cls);
    const fid = t.GetFieldID(env, info_cls, "versionName", "Ljava/lang/String;") orelse return "";
    const vname = t.GetObjectField(env, info, fid) orelse return "";
    defer t.DeleteLocalRef(env, vname);
    return util.read_jstr(env, vname, buf);
}
