// A caret asked for the next time a field is reached. A field just reached has its whole
// text selected, so typing replaces it; an app that took a field away for a moment (an
// overlay over it) and gives it back wants the caret where it was instead. Asked once,
// taken once: the next field any backend reaches takes it, and only the field it names
// uses it.
const std = @import("std");

const Asked = struct { id: u32, caret: usize };

var asked: ?Asked = null;

pub fn ask(id: u32, caret: usize) void {
    std.debug.assert(id != 0);
    asked = .{ .id = id, .caret = caret };
}

// The caret (a byte offset into the field's text, which may be past its end or inside a
// character: the caller clamps) for field `id` as it is reached, or null to select all.
pub fn take(id: u32) ?usize {
    std.debug.assert(id != 0);
    const a = asked orelse return null;
    asked = null;
    if (a.id != id) return null;
    return a.caret;
}

// The start of the character holding byte `at` of `text`, with `at` held to the text.
pub fn char_start(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and i < text.len and text[i] & 0xC0 == 0x80) i -= 1;
    std.debug.assert(i <= text.len);
    return i;
}

test "a caret asked for a field is taken once, by that field only" {
    try std.testing.expectEqual(@as(?usize, null), take(7));
    ask(7, 3);
    try std.testing.expectEqual(@as(?usize, 3), take(7));
    try std.testing.expectEqual(@as(?usize, null), take(7));
    // Another field reached first uses nothing and ends the request.
    ask(7, 3);
    try std.testing.expectEqual(@as(?usize, null), take(8));
    try std.testing.expectEqual(@as(?usize, null), take(7));
}

test "a caret is held to the text and to the start of a character" {
    try std.testing.expectEqual(@as(usize, 2), char_start("abc", 2));
    try std.testing.expectEqual(@as(usize, 3), char_start("abc", 9));
    try std.testing.expectEqual(@as(usize, 1), char_start("a\xc3\xa9b", 2)); // inside the two-byte character
    try std.testing.expectEqual(@as(usize, 3), char_start("a\xc3\xa9b", 3));
    try std.testing.expectEqual(@as(usize, 0), char_start("", 0));
}
