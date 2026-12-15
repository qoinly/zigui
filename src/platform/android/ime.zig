// The soft-keyboard (IME) bridge. A pure NativeActivity has no InputConnection,
// so the ZiguiActivity Java shim hosts a hidden EditText that owns the editing;
// every change is pushed here via the exported nativeOnText, and the kit draws
// the value (text_field_native_paint is false on Android). Native raises/dismisses
// the keyboard by calling showKeyboard/hideKeyboard back on the activity.

const field_hint = @import("../../field_hint.zig");
const std = @import("std");
const jni = @import("jni.zig");
const utf8 = @import("napi/utf8.zig");
const custom_shell = @import("custom_shell.zig");

pub const FIELD_BUF_MAX: usize = @import("../../field_size.zig").BYTES; // the kit's TextField

var g_buf: [FIELD_BUF_MAX]u8 = undefined;
var g_len: usize = 0;
var g_caret: usize = 0;

// The app's ZiguiActivity.nativeOnText (a package-named JNI export it owns)
// forwards here whenever the edited text changes; the full text + caret become
// the field's value for the kit to draw. The env/string arrive erased so the app
// export needs no zigui-internal JNI types.
pub fn on_native_text(env_ptr: *anyopaque, text: ?*anyopaque, caret_index: i32) void {
    const env: jni.JNIEnv = @ptrCast(@alignCast(env_ptr));
    const text_ref = text orelse return;
    const table = env.*;
    const chars = table.GetStringUTFChars(env, text_ref, null) orelse return;
    defer table.ReleaseStringUTFChars(env, text_ref, chars);
    const slice = std.mem.span(chars);
    // Back a cap-truncation off any split codepoint so the kit never shapes an
    // invalid trailing sequence.
    g_len = utf8.floor(slice, @min(slice.len, g_buf.len));
    @memcpy(g_buf[0..g_len], slice[0..g_len]);
    g_caret = byte_at_unit(g_buf[0..g_len], @intCast(@max(caret_index, 0)));
    std.debug.assert(g_len <= g_buf.len);
    std.debug.assert(g_caret <= g_len);
    custom_shell.request_redraw();
}

// Seeds the editor with the field's current value and raises the soft keyboard.
pub fn show_keyboard(
    initial: []const u8,
    password: bool,
    masked: bool,
    kind: field_hint.Keyboard,
) void {
    std.debug.assert(initial.len <= FIELD_BUF_MAX); // a field value never exceeds the buffer
    std.debug.assert(g_len <= g_buf.len); // the editor state the kit polls stays consistent
    // The editor reports its text back from the UI thread a frame or more later; until then the
    // kit reads the new field's own value, not what the field before it left here.
    g_len = utf8.floor(initial, @min(initial.len, g_buf.len));
    @memcpy(g_buf[0..g_len], initial[0..g_len]);
    g_caret = g_len;
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const method = table.GetMethodID(
        env,
        class,
        "showKeyboard",
        "(Ljava/lang/String;ZZI)V",
    ) orelse return;
    const java_string = jstring(env, initial) orelse return;
    defer table.DeleteLocalRef(env, java_string);
    var args = [_]jni.jvalue{
        .{ .l = java_string },
        .{ .z = @intFromBool(password) },
        .{ .z = @intFromBool(masked) },
        .{ .i = kind_code(kind) },
    };
    table.CallVoidMethodA(env, activity, method, &args);
}

// The activity's KIND_* for a field kind (it switches on these numbers).
fn kind_code(kind: field_hint.Keyboard) i32 {
    const code: i32 = switch (kind) {
        .text => 0,
        .url => 1,
        .plain => 2,
    };
    std.debug.assert(code >= 0);
    std.debug.assert(code <= 2);
    return code;
}

// Java indexes a String in UTF-16 units; the kit, in bytes of the UTF-8 it holds. JNI's
// UTF chars are modified UTF-8 (a supplementary character arrives as two 3-byte halves),
// so every sequence is one unit, but a plain 4-byte one counts two all the same.
fn units_of(lead: u8) usize {
    std.debug.assert(lead & 0xC0 != 0x80); // a lead byte, not a continuation
    const n: usize = if (lead >= 0xF0) 2 else 1;
    std.debug.assert(n == 1 or n == 2);
    return n;
}

fn utf16_units(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |c| {
        if (c & 0xC0 != 0x80) n += units_of(c); // a lead byte starts one character
    }
    std.debug.assert(n <= bytes.len * 2);
    std.debug.assert(n == 0 or bytes.len > 0);
    return n;
}

// The byte offset in `bytes` where UTF-16 index `units` falls (the end past the last one).
fn byte_at_unit(bytes: []const u8, units: usize) usize {
    var seen: usize = 0;
    for (bytes, 0..) |c, i| {
        if (c & 0xC0 == 0x80) continue;
        if (seen >= units) return i;
        seen += units_of(c);
    }
    std.debug.assert(seen <= bytes.len * 2);
    std.debug.assert(units > 0 or bytes.len == 0); // index 0 returned at the first character
    return bytes.len;
}

// Replace bytes [a, b) of the field's value with `text` and put the caret after it, as a
// completion accepts. The keyboard's composing word starts over, or it would come back.
pub fn replace(a_in: usize, b_in: usize, text: []const u8) void {
    // Clamped, as on macOS: an accept lands a frame after it was picked, and the text may
    // have shortened since (a Backspace in that frame).
    const b = @min(b_in, g_len);
    const a = @min(a_in, b);
    std.debug.assert(a <= b);
    std.debug.assert(b <= g_len);
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const sig = "(IILjava/lang/String;)V";
    const method = table.GetMethodID(env, class, "replaceText", sig) orelse return;
    const java_string = jstring(env, text) orelse return;
    defer table.DeleteLocalRef(env, java_string);
    var args = [_]jni.jvalue{
        .{ .i = @intCast(utf16_units(g_buf[0..a])) },
        .{ .i = @intCast(utf16_units(g_buf[0..b])) },
        .{ .l = java_string },
    };
    table.CallVoidMethodA(env, activity, method, &args);
    table.ExceptionClear(env); // a throw on the UI side must not leak into the next JNI call
}

test "UTF-16 indexes map to the bytes of the field's value and back" {
    const s = "a\xc3\xa9b\xed\xa0\xbd\xed\xb8\x80c"; // a, e-acute, b, an emoji's two halves, c
    try std.testing.expectEqual(@as(usize, 6), utf16_units(s));
    try std.testing.expectEqual(@as(usize, 0), byte_at_unit(s, 0));
    try std.testing.expectEqual(@as(usize, 3), byte_at_unit(s, 2)); // after the e-acute
    try std.testing.expectEqual(@as(usize, 10), byte_at_unit(s, 5)); // after both halves
    try std.testing.expectEqual(s.len, byte_at_unit(s, 99));
    try std.testing.expectEqual(@as(usize, 3), utf16_units(s[0..byte_at_unit(s, 3)]));
}

// Delta mode, for multi-line editors that keep their own text (a textarea can be far larger
// than this bridge's buffer, and owns its caret, selection and undo). The hidden editor holds
// only a fixed filler; the activity reports each edit as characters deleted before the caret
// plus text inserted, and those arrive here as ordinary key events for the focused editor.
pub fn show_keyboard_delta() void {
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const method = table.GetMethodID(env, class, "showKeyboardDelta", "()V") orelse return;
    table.CallVoidMethodA(env, activity, method, null);
}

// The activity's nativeOnDelta forwards here (main thread, like the frame loop).
pub fn on_native_delta(env_ptr: *anyopaque, deleted: i32, text: ?*anyopaque) void {
    const d = custom_shell.mouse_dispatch() orelse return;
    var n: i32 = 0;
    while (n < deleted) : (n += 1) d.on_key(d.ctx, .{ .code = .backspace });
    if (text) |text_ref| {
        const env: jni.JNIEnv = @ptrCast(@alignCast(env_ptr));
        const table = env.*;
        const chars = table.GetStringUTFChars(env, text_ref, null) orelse return;
        defer table.ReleaseStringUTFChars(env, text_ref, chars);
        const view = std.unicode.Utf8View.init(std.mem.span(chars)) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp == '\n') {
                d.on_key(d.ctx, .{ .code = .enter });
            } else if (cp == '\t') {
                d.on_key(d.ctx, .{ .code = .tab });
            } else {
                d.on_key(d.ctx, .{ .code = .char, .ch = cp });
            }
        }
    }
    custom_shell.request_redraw();
}

// The focused field's secret was revealed or hidden again: the keyboard switches between a
// masked and a visible password without dropping the field.
pub fn set_secure(password: bool, masked: bool) void {
    std.debug.assert(g_len <= g_buf.len);
    std.debug.assert(g_caret <= g_len);
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const method = table.GetMethodID(env, class, "setSecureField", "(ZZ)V") orelse return;
    var args = [_]jni.jvalue{ .{ .z = @intFromBool(password) }, .{ .z = @intFromBool(masked) } };
    table.CallVoidMethodA(env, activity, method, &args);
}

// The focused field was a password: its text goes from the buffer the kit reads, now that no
// field is focused to read it. The Java editor's own copy is a managed string and can't be wiped.
pub fn wipe() void {
    std.crypto.secureZero(u8, &g_buf); // past the length too: characters deleted while typing
    g_len = 0;
    g_caret = 0;
}

pub fn hide_keyboard() void {
    std.debug.assert(g_len <= g_buf.len); // the editor state the kit polls stays consistent
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const method = table.GetMethodID(env, class, "hideKeyboard", "()V") orelse return;
    table.CallVoidMethodA(env, activity, method, null);
}

pub fn value(buf: []u8) []const u8 {
    std.debug.assert(g_len <= g_buf.len); // the editor invariant on_native_text holds
    std.debug.assert(g_caret <= g_len); // the caret the kit draws alongside stays in range
    const n = @min(g_len, buf.len);
    @memcpy(buf[0..n], g_buf[0..n]);
    return buf[0..n];
}

pub fn caret() usize {
    std.debug.assert(g_caret <= g_len);
    return g_caret;
}

// A Java String from a field's UTF-8, passed in the modified UTF-8 NewStringUTF reads: a
// character past U+FFFF goes as its surrogate pair, which CheckJNI wants. When there is no
// string an OutOfMemoryError is pending; it is cleared and the caller gives up.
fn jstring(env: jni.JNIEnv, s: []const u8) ?jni.jobject {
    std.debug.assert(s.len <= FIELD_BUF_MAX); // callers seed from a field value, which fits
    var buf: [2 * FIELD_BUF_MAX + 1]u8 = undefined; // utf8.modified_cap of a full field
    std.debug.assert(buf.len >= utf8.modified_cap(s.len));
    const z = utf8.to_modified(s, &buf) orelse return null;
    const str = env.*.NewStringUTF(env, z.ptr);
    if (str == null) env.*.ExceptionClear(env);
    return str;
}
