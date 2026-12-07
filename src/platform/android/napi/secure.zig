// Hardware-backed local secret store: a stable 32-byte key per alias, sealed by an
// AndroidKeyStore key and persisted (sealed) in the app's files dir. The crypto lives
// in ZiguiSecureStore.java; these are the JNI calls into it. Unavailable when the key could
// not be read or created (class not bundled, keystore unavailable): the caller then treats
// secrets as unavailable rather than inventing an unstable key.

const std = @import("std");
const jni = @import("../jni.zig");
const util = @import("util.zig");
const KeyState = @import("../../../napi/secure.zig").KeyState;

const KEY_LEN = 32;
const LOST: i8 = 1; // ZiguiSecureStore.LOST, the one byte getKey returns for a lost key

pub fn get_key(alias: []const u8, out: *[KEY_LEN]u8) KeyState {
    std.debug.assert(alias.len > 0);
    var b: [KEY_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &b);
    const n = call(alias, "getKey", &b) orelse return .unavailable;
    if (n == 1 and @as(i8, @bitCast(b[0])) == LOST) return .lost;
    if (n != KEY_LEN) return .unavailable;
    out.* = b;
    std.debug.assert(n == out.len);
    return .ok;
}

pub fn reset_key(alias: []const u8, out: *[KEY_LEN]u8) bool {
    std.debug.assert(alias.len > 0);
    var b: [KEY_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &b);
    const n = call(alias, "resetKey", &b) orelse return false;
    if (n != KEY_LEN) return false;
    out.* = b;
    std.debug.assert(n == out.len);
    return true;
}

// Calls ZiguiSecureStore.<method>(Context, String) -> byte[] and copies up to 32 bytes of the
// result into `buf`; the result's length, or null for a null result or a failed call.
fn call(alias: []const u8, comptime method: [:0]const u8, buf: *[KEY_LEN]u8) ?usize {
    std.debug.assert(alias.len > 0);
    std.debug.assert(method.len > 0);
    const c = util.ctx() orelse return null;
    const env = c.env;
    const t = env.*;

    const name = "io.qoinly.zigui.ZiguiSecureStore";
    const cls = util.load_app_class(env, c.activity, name) orelse return null;
    defer t.DeleteLocalRef(env, cls);
    const sig = "(Landroid/content/Context;Ljava/lang/String;)[B";
    const mid = t.GetStaticMethodID(env, cls, method, sig) orelse {
        t.ExceptionClear(env);
        return null;
    };

    const jalias = util.jstr(env, alias) orelse return null;
    defer t.DeleteLocalRef(env, jalias);
    var a = [_]jni.jvalue{ .{ .l = c.activity }, .{ .l = jalias } };
    const arr = t.CallStaticObjectMethodA(env, cls, mid, &a) orelse {
        t.ExceptionClear(env); // a thrown exception leaves the slot pending; clear it
        return null;
    };
    defer t.DeleteLocalRef(env, arr);

    const len = t.GetArrayLength(env, arr);
    if (len < 0 or len > KEY_LEN) return null;
    t.GetByteArrayRegion(env, arr, 0, len, buf);
    return @intCast(len);
}
