// Which keys the native EDIT child hands to the app instead of acting on them. A single-line
// EDIT does nothing useful with Enter, Escape or Tab (it beeps), so those always go to the
// app; Up and Down go only while a completion popup asks for them.
const std = @import("std");

pub const FieldKey = enum { enter, shift_enter, escape, up, down, tab, shift_tab };

pub const VK_TAB = 0x09;
pub const VK_RETURN = 0x0D;
pub const VK_ESCAPE = 0x1B;
pub const VK_UP = 0x26;
pub const VK_DOWN = 0x28;

pub const Held = struct { shift: bool = false, ctrl: bool = false };

// The special a key-down means, or null when the EDIT keeps the key. Ctrl+Tab is not Tab: it
// stays out of the form's way, as on Linux.
pub fn special(vk: usize, held: Held, intercept: bool) ?FieldKey {
    const shift = held.shift;
    if (vk == VK_TAB and held.ctrl) return null;
    return switch (vk) {
        VK_RETURN => if (shift) .shift_enter else .enter,
        VK_ESCAPE => .escape,
        VK_UP => if (intercept) .up else null,
        VK_DOWN => if (intercept) .down else null,
        VK_TAB => if (shift) .shift_tab else .tab,
        else => null,
    };
}

// Whether a WM_CHAR is the character half of a key the EDIT must not see: Enter (CR, or LF with
// Ctrl held), Escape and Tab, which a single-line EDIT answers with a beep.
pub fn swallowed_char(unit: usize) bool {
    return unit == '\r' or unit == '\n' or unit == 0x1B or unit == '\t';
}

const testing = std.testing;

test "Enter, Escape and Tab always go to the app; Up and Down only while a popup asks" {
    try testing.expectEqual(@as(?FieldKey, .enter), special(VK_RETURN, .{}, false));
    const shifted: Held = .{ .shift = true };
    try testing.expectEqual(@as(?FieldKey, .shift_enter), special(VK_RETURN, shifted, false));
    try testing.expectEqual(@as(?FieldKey, .escape), special(VK_ESCAPE, .{}, false));
    for ([_]usize{ VK_UP, VK_DOWN }) |vk| {
        try testing.expectEqual(@as(?FieldKey, null), special(vk, .{}, false));
        try testing.expect(special(vk, .{}, true) != null);
    }
    try testing.expectEqual(@as(?FieldKey, null), special(VK_TAB, .{ .ctrl = true }, false));
    const both: Held = .{ .ctrl = true, .shift = true };
    try testing.expectEqual(@as(?FieldKey, null), special(VK_TAB, both, true));
    for ([_]bool{ false, true }) |intercept| {
        try testing.expectEqual(@as(?FieldKey, .tab), special(VK_TAB, .{}, intercept));
        try testing.expectEqual(@as(?FieldKey, .shift_tab), special(VK_TAB, shifted, intercept));
    }
    try testing.expectEqual(@as(?FieldKey, null), special('A', .{}, true));
    // Left stays the EDIT's.
    try testing.expectEqual(@as(?FieldKey, null), special(0x25, .{}, true));
}

test "the EDIT never sees the character of Enter, Escape or Tab, and sees every other one" {
    for ([_]usize{ '\r', '\n', 0x1B, '\t' }) |c| try testing.expect(swallowed_char(c));
    for ([_]usize{ 'a', ' ', 0x08, 0x16, 0x65E5 }) |c| try testing.expect(!swallowed_char(c));
}
