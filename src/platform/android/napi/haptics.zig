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

fn perform(env: util.JNIEnv, activity: jni.jobject, constant: i32) void {
    std.debug.assert(constant >= 0);
    std.debug.assert(activity != null);
    const t = env.*;
    const act_cls = t.GetObjectClass(env, activity) orelse return;
    defer t.DeleteLocalRef(env, act_cls);
    const get_window =
        t.GetMethodID(env, act_cls, "getWindow", "()Landroid/view/Window;") orelse return;
    const window = t.CallObjectMethodA(env, activity, get_window, null) orelse return;
    defer t.DeleteLocalRef(env, window);
    const win_cls = t.GetObjectClass(env, window) orelse return;
    defer t.DeleteLocalRef(env, win_cls);
    const get_decor =
        t.GetMethodID(env, win_cls, "getDecorView", "()Landroid/view/View;") orelse return;
    const decor = t.CallObjectMethodA(env, window, get_decor, null) orelse return;
    defer t.DeleteLocalRef(env, decor);
    const view_cls = t.GetObjectClass(env, decor) orelse return;
    defer t.DeleteLocalRef(env, view_cls);
    const m = t.GetMethodID(env, view_cls, "performHapticFeedback", "(I)Z") orelse return;
    var a = [_]jni.jvalue{.{ .i = constant }};
    _ = t.CallBooleanMethodA(env, decor, m, &a);
}

fn sdk(env: util.JNIEnv) i32 {
    std.debug.assert(sdk_int >= 0);
    if (sdk_int > 0) return sdk_int;
    const t = env.*;
    const cls = t.FindClass(env, "android/os/Build$VERSION") orelse {
        t.ExceptionClear(env);
        return 0;
    };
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
