// The pure half of the iOS hardware keyboard (hardware_keys.zig): which kit key a UIKey names,
// and whether the kit should see it given who holds the keyboard. No UIKit here, so the host
// tests reach it.
const std = @import("std");
const shell_types = @import("../linux/shell_types.zig");

const KeyEvent = shell_types.KeyEvent;
const KeyCode = shell_types.KeyCode;

pub const Holder = enum { none, field, editor };

// UIKeyboardHIDUsage values of the keys the kit names; anything else is a character.
pub fn code_for_usage(usage: isize) ?KeyCode {
    std.debug.assert(usage >= 0);
    const code: ?KeyCode = switch (usage) {
        0x28, 0x58 => .enter, // Return, keypad Enter
        0x29 => .escape,
        0x2A => .backspace,
        0x2B => .tab,
        0x4A => .home,
        0x4B => .page_up,
        0x4C => .delete_fwd,
        0x4D => .end,
        0x4E => .page_down,
        0x4F => .right,
        0x50 => .left,
        0x51 => .down,
        0x52 => .up,
        else => null,
    };
    std.debug.assert(code != .char);
    return code;
}

// The one character a key types, or null. UIKit names keys it has no glyph for with a string
// ("UIKeyInputF1"), so anything longer than one codepoint is no character.
pub fn single_codepoint(text: []const u8) ?u21 {
    if (text.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len != text.len) return null;
    const cp = std.unicode.utf8Decode(text) catch return null;
    std.debug.assert(cp <= 0x10FFFF);
    std.debug.assert(text.len <= 4);
    // Control characters (Escape's) and the private-use function-key glyphs are no text.
    if (cp < 0x20 or cp == 0x7F or (cp >= 0xF700 and cp <= 0xF8FF)) return null;
    return cp;
}

// Whether the kit should see `ev`, given who holds the keyboard. A native field types and edits
// on its own (its Cmd or Ctrl A/C/V/X/Z included); the editor's view gets characters, Return,
// Tab and Delete from UIKit; a press reaching here from either would otherwise land twice.
pub fn forwarded(ev: KeyEvent, holder: Holder) bool {
    std.debug.assert(ev.code != .char or ev.ch != 0);
    const chord = ev.mods.cmd or ev.mods.ctrl;
    const out = switch (holder) {
        .none => true,
        .field => chord and !field_edit_chord(ev),
        .editor => chord or switch (ev.code) {
            .char, .enter, .tab, .backspace => false,
            else => true,
        },
    };
    std.debug.assert(holder != .none or out);
    return out;
}

fn field_edit_chord(ev: KeyEvent) bool {
    std.debug.assert(ev.mods.cmd or ev.mods.ctrl);
    std.debug.assert(ev.code != .char or ev.ch != 0);
    if (ev.code != .char or ev.ch >= 128) return false;
    return switch (std.ascii.toLower(@intCast(ev.ch))) {
        'a', 'c', 'v', 'x', 'z' => true,
        else => false,
    };
}

test "a field keeps its own typing and edit chords" {
    const k: KeyEvent = .{ .code = .char, .ch = 'k' };
    const cmd_k: KeyEvent = .{ .code = .char, .ch = 'k', .mods = .{ .cmd = true } };
    const cmd_v: KeyEvent = .{ .code = .char, .ch = 'v', .mods = .{ .cmd = true } };
    const ctrl_a: KeyEvent = .{ .code = .char, .ch = 'a', .mods = .{ .ctrl = true } };
    const cmd_enter: KeyEvent = .{ .code = .enter, .mods = .{ .cmd = true } };
    try std.testing.expect(!forwarded(k, .field));
    try std.testing.expect(forwarded(cmd_k, .field));
    try std.testing.expect(!forwarded(cmd_v, .field));
    try std.testing.expect(!forwarded(ctrl_a, .field));
    try std.testing.expect(forwarded(cmd_enter, .field));
    try std.testing.expect(forwarded(k, .none));
}

test "the editor gets the keys its view does not" {
    const cmd_z: KeyEvent = .{ .code = .char, .ch = 'z', .mods = .{ .cmd = true } };
    try std.testing.expect(!forwarded(.{ .code = .char, .ch = 'a' }, .editor));
    try std.testing.expect(!forwarded(.{ .code = .enter }, .editor));
    try std.testing.expect(forwarded(.{ .code = .left }, .editor));
    try std.testing.expect(forwarded(cmd_z, .editor));
}

test "a named key is no character" {
    try std.testing.expect(single_codepoint("\x1b") == null);
    try std.testing.expect(single_codepoint("UIKeyInputF1") == null);
    try std.testing.expect(single_codepoint("") == null);
    try std.testing.expect(single_codepoint("k").? == 'k');
    try std.testing.expect(single_codepoint("\xc3\xa9").? == 0xE9);
    try std.testing.expect(code_for_usage(0x52).? == .up);
    try std.testing.expect(code_for_usage(0x04) == null);
}
