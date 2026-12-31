// Walks text one character at a time where the text may be anything, as in an editor or a label.
const std = @import("std");

pub const Char = struct { cp: u21, end: usize };

// The character at `start` and the offset after it. A byte that is not part of valid UTF-8 is a
// character of its own, U+FFFD.
pub fn at(text: []const u8, start: usize) Char {
    std.debug.assert(start < text.len);
    const broken: Char = .{ .cp = std.unicode.replacement_character, .end = start + 1 };
    if (text[start] < 0x80) return .{ .cp = text[start], .end = start + 1 };
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch return broken;
    if (start + len > text.len) return broken;
    const cp = std.unicode.utf8Decode(text[start .. start + len]) catch return broken;
    return .{ .cp = cp, .end = start + len };
}

test "good characters come out whole and every bad byte alone" {
    const bad = std.unicode.replacement_character;
    const cases = .{
        .{ "a\u{e9}\u{d55c}\u{1F600}", &[_]u21{ 'a', 0xE9, 0xD55C, 0x1F600 } },
        .{ "ab\xffc", &[_]u21{ 'a', 'b', bad, 'c' } },
        .{ "\x93\u{e9}\x94", &[_]u21{ bad, 0xE9, bad } },
        .{ "\xe4\xb8", &[_]u21{ bad, bad } }, // cut short
        .{ "\xed\xa0\x80", &[_]u21{ bad, bad, bad } }, // half of a surrogate pair
    };
    inline for (cases) |case| {
        var i: usize = 0;
        for (case[1]) |want| {
            const char = at(case[0], i);
            try std.testing.expectEqual(want, char.cp);
            i = char.end;
        }
        try std.testing.expectEqual(case[0].len, i);
    }
}
