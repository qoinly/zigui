// Keysym-to-KeyEvent translation shared by the Wayland and X11 arms. Both
// feed xkbcommon the same way (keycode = evdev + 8, which is the X11 core
// keycode), so the navigation table and the ctrl-folding rule live once.

const std = @import("std");
const xkb = @import("xkbcommon.zig");
const shell_types = @import("shell_types.zig");
const input = @import("../../input.zig");

const KeyMods = shell_types.KeyMods;
const KeyCode = shell_types.KeyCode;
const KeyEvent = shell_types.KeyEvent;

// Evdev keycodes (linux/input-event-codes.h) the raw-capture path reads;
// X11 core keycodes are these plus 8.
pub const KEY_ESC: u32 = 1;
pub const KEY_LEFTCTRL: u32 = 29;
pub const KEY_LEFTSHIFT: u32 = 42;
pub const KEY_RIGHTSHIFT: u32 = 54;
pub const KEY_LEFTALT: u32 = 56;
pub const KEY_RIGHTCTRL: u32 = 97;
pub const KEY_RIGHTALT: u32 = 100;
pub const KEY_LEFTMETA: u32 = 125;
pub const KEY_RIGHTMETA: u32 = 126;

// Left/right modifiers tracked from the raw evdev stream itself; xkb only
// folds them, and raw input capture needs the sides apart (the input.Mods contract).
pub fn update_raw_mods(
    mods: *input.Mods,
    key: u32,
    down: bool,
    xkb_state: ?*xkb.State,
    caps_index: u32,
) void {
    switch (key) {
        KEY_LEFTSHIFT => mods.left_shift = down,
        KEY_RIGHTSHIFT => mods.right_shift = down,
        KEY_LEFTCTRL => mods.left_control = down,
        KEY_RIGHTCTRL => mods.right_control = down,
        KEY_LEFTALT => mods.left_option = down,
        KEY_RIGHTALT => mods.right_option = down,
        KEY_LEFTMETA => mods.left_command = down,
        KEY_RIGHTMETA => mods.right_command = down,
        else => {},
    }
    if (xkb_state) |state| mods.caps_lock = xkb.mod_active(state, caps_index);
}

pub fn key_event_for(sym: u32, keycode: u32, state: *xkb.State, mods: KeyMods) ?KeyEvent {
    std.debug.assert(keycode >= 8);
    const code: ?KeyCode = switch (sym) {
        0xff51 => .left,
        0xff53 => .right,
        0xff52 => .up,
        0xff54 => .down,
        0xff08 => .backspace,
        0xffff => .delete_fwd,
        0xff0d, 0xff8d => .enter,
        0xff09, 0xfe20 => .tab, // Tab and Shift+Tab (ISO_Left_Tab); mods.shift disambiguates
        0xff1b => .escape,
        0xff50 => .home,
        0xff57 => .end,
        0xff55 => .page_up,
        0xff56 => .page_down,
        else => null,
    };
    if (code) |c| return .{ .code = c, .mods = mods };
    const ch = xkb.key_utf32(state, keycode);
    if (ch < 0x20 or ch == 0x7f) {
        // Ctrl folds letters into control codes (ctrl+a -> 0x01), but the
        // shortcut consumers key on the letter; the keysym still carries it.
        if (mods.cmd and sym >= 0x20 and sym < 0x7f)
            return .{ .code = .char, .ch = @intCast(sym), .mods = mods };
        return null;
    }
    std.debug.assert(ch <= 0x10FFFF);
    return .{ .code = .char, .ch = @intCast(ch), .mods = mods };
}

// One keyboard, so one compose sequence at a time.
var g_compose: ?*xkb.ComposeState = null;
var g_compose_tried = false;

// Opened by the first key typed into a text control, so an app without text never parses
// the table.
fn compose_state(context: *xkb.Context) ?*xkb.ComposeState {
    if (!g_compose_tried) {
        g_compose_tried = true;
        g_compose = xkb.compose_open(context);
    }
    return g_compose;
}

pub fn reset_compose() void {
    if (g_compose) |state| xkb.compose_reset(state);
}

// Null when the key is no part of a dead key or compose sequence. Otherwise the text it
// makes: empty while the sequence goes on, or when the key broke it.
pub fn compose(context: *xkb.Context, sym: u32, mods: KeyMods, buf: *[64]u8) ?[]const u8 {
    if (mods.cmd) return null;
    const state = compose_state(context) orelse return null;
    switch (xkb.compose_feed(state, sym)) {
        .nothing => return null,
        .composing => return "",
        .cancelled => {
            xkb.compose_reset(state);
            return "";
        },
        .composed => {
            const text = xkb.compose_utf8(state, buf);
            xkb.compose_reset(state);
            return text;
        },
    }
}

test "a dead key and a compose sequence make one character; plain keys and Ctrl pass" {
    xkb.load() catch return error.SkipZigTest;
    const context = xkb.context_new() orelse return error.SkipZigTest;
    if (compose_state(context) == null) return error.SkipZigTest; // no compose file here
    defer reset_compose();
    const dead_acute = 0xfe51;
    const multi_key = 0xff20;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", compose(context, dead_acute, .{}, &buf).?);
    try std.testing.expectEqualStrings("\u{e1}", compose(context, 'a', .{}, &buf).?);
    try std.testing.expectEqualStrings("", compose(context, multi_key, .{}, &buf).?);
    try std.testing.expectEqualStrings("", compose(context, '\'', .{}, &buf).?);
    try std.testing.expectEqualStrings("\u{e9}", compose(context, 'e', .{}, &buf).?);
    // A key that fits no sequence ends it, and the next one is plain again.
    try std.testing.expectEqualStrings("", compose(context, dead_acute, .{}, &buf).?);
    try std.testing.expectEqualStrings("", compose(context, 0xff0d, .{}, &buf).?);
    try std.testing.expect(compose(context, 'x', .{}, &buf) == null);
    try std.testing.expect(compose(context, dead_acute, .{ .cmd = true }, &buf) == null);
}
