// Text on its way to a system service that refuses bytes it can't read: a message is worth
// showing without its one broken byte, and a cut must not leave half a character.
const std = @import("std");

// The whole characters of `text` that fit `out`, without zeros and bytes that are not UTF-8.
pub fn clean(out: []u8, text: []const u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = i + n;
        if (text[i] == 0 or end > text.len or !std.unicode.utf8ValidateSlice(text[i..end])) {
            i += 1;
            continue;
        }
        if (len + n > out.len) break;
        @memcpy(out[len..][0..n], text[i..end]);
        len += n;
        i = end;
    }
    std.debug.assert(len <= out.len);
    return out[0..len];
}

test "clean keeps whole characters and drops what is not text" {
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("hi!\u{e9}", clean(&out, "hi\x00!\xff\u{e9}"));
    try std.testing.expectEqualStrings("ab", clean(&out, "\xf0ab\xf0\x9f")); // cut characters
    try std.testing.expectEqualStrings("1234567", clean(&out, "1234567\u{1f600}")); // no room
    try std.testing.expectEqualStrings("", clean(&out, ""));
}
