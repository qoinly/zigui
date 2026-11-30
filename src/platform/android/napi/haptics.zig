// Haptics. `feedback` is View.performHapticFeedback on the window's decor view: the
// system's own pattern for each meaning, off when the user turned touch feedback off, and
// no VIBRATE permission. `vibrate` is VibrationEffect.createOneShot -> Vibrator.vibrate.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const Feedback = @import("../../../napi/haptics.zig").Feedback;

// HapticFeedbackConstants.
const LONG_PRESS: i32 = 0;
const VIRTUAL_KEY: i32 = 1;
const CLOCK_TICK: i32 = 4;
const CONTEXT_CLICK: i32 = 6;
const CONFIRM: i32 = 16; // API 30
const REJECT: i32 = 17; // API 30

var sdk_int: i32 = 0; // Build.VERSION.SDK_INT, read once

pub fn feedback(kind: Feedback) void {
    std.debug.assert(@intFromEnum(kind) <= @intFromEnum(Feedback.failure));
    const c = util.ctx() orelse return;
    std.debug.assert(c.activity != null);
    // Below API 30 an unknown constant plays nothing, so the outcomes fall back to taps.
    const modern = sdk(c.env) >= 30;
    const constant: i32 = switch (kind) {
        .selection => CLOCK_TICK,
        .light => VIRTUAL_KEY,
        .medium => CONTEXT_CLICK,
        .heavy, .warning => LONG_PRESS,
        .success => if (modern) CONFIRM else VIRTUAL_KEY,
        .failure => if (modern) REJECT else LONG_PRESS,
    };
    perform(c.env, c.activity, constant);
}

// The method ids, looked up once: they stay valid for the process (framework classes).
const Ids = struct { window: jni.jmethodID, decor: jni.jmethodID, perform: jni.jmethodID };
var ids: ?Ids = null;

fn perform(env: util.JNIEnv, activity: jni.jobject, constant: i32) void {
    std.debug.assert(constant >= 0);
    std.debug.assert(activity != null);
    const t = env.*;
    const m = ids orelse lookup(env) orelse return;
    const window = t.CallObjectMethodA(env, activity, m.window, null) orelse return;
    defer t.DeleteLocalRef(env, window);
    const decor = t.CallObjectMethodA(env, window, m.decor, null) orelse return;
    defer t.DeleteLocalRef(env, decor);
    var a = [_]jni.jvalue{.{ .i = constant }};
    _ = t.CallBooleanMethodA(env, decor, m.perform, &a);
}

fn lookup(env: util.JNIEnv) ?Ids {
    std.debug.assert(ids == null);
    const t = env.*;
    defer t.ExceptionClear(env); // a failed lookup leaves its error pending
    const window = method(env, "android/app/Activity", "getWindow", "()Landroid/view/Window;");
    const decor = method(env, "android/view/Window", "getDecorView", "()Landroid/view/View;");
    const perform_m = method(env, "android/view/View", "performHapticFeedback", "(I)Z");
    if (window == null or decor == null or perform_m == null) return null;
    ids = .{ .window = window, .decor = decor, .perform = perform_m };
    std.debug.assert(ids != null);
    return ids;
}

fn method(
    env: util.JNIEnv,
    class: [*:0]const u8,
    name: [*:0]const u8,
    sig: [*:0]const u8,
) jni.jmethodID {
    std.debug.assert(class[0] != 0);
    std.debug.assert(name[0] != 0);
    const t = env.*;
    const cls = t.FindClass(env, class) orelse return null;
    defer t.DeleteLocalRef(env, cls);
    return t.GetMethodID(env, cls, name, sig);
}

fn sdk(env: util.JNIEnv) i32 {
    std.debug.assert(sdk_int >= 0);
    if (sdk_int > 0) return sdk_int;
    const t = env.*;
    defer t.ExceptionClear(env); // a failed lookup leaves its error pending
    const cls = t.FindClass(env, "android/os/Build$VERSION") orelse return 0;
    defer t.DeleteLocalRef(env, cls);
    const f = t.GetStaticFieldID(env, cls, "SDK_INT", "I") orelse return 0;
    sdk_int = t.GetStaticIntField(env, cls, f);
    std.debug.assert(sdk_int > 0);
    return sdk_int;
}

pub fn vibrate(ms: i64) void {
    std.debug.assert(ms > 0); // a zero-length buzz is a caller bug, not a request
    const c = util.ctx() orelse return;
    const env = c.env;
    const t = env.*;
    const vib = util.system_service(env, c.activity, "vibrator") orelse return;
    defer t.DeleteLocalRef(env, vib);
    const eff_cls = t.FindClass(env, "android/os/VibrationEffect") orelse return;
    defer t.DeleteLocalRef(env, eff_cls);
    const create = t.GetStaticMethodID(
        env,
        eff_cls,
        "createOneShot",
        "(JI)Landroid/os/VibrationEffect;",
    ) orelse return;
    var ca = [_]jni.jvalue{ .{ .j = ms }, .{ .i = -1 } }; // -1 = DEFAULT_AMPLITUDE
    const effect = t.CallStaticObjectMethodA(env, eff_cls, create, &ca) orelse return;
    defer t.DeleteLocalRef(env, effect);
    const vib_cls = t.GetObjectClass(env, vib) orelse return;
    defer t.DeleteLocalRef(env, vib_cls);
    const vibrate_m = t.GetMethodID(
        env,
        vib_cls,
        "vibrate",
        "(Landroid/os/VibrationEffect;)V",
    ) orelse return;
    var va = [_]jni.jvalue{.{ .l = effect }};
    t.CallVoidMethodA(env, vib, vibrate_m, &va);
}
