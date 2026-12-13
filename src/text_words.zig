// Where a word stops in a one-line field, which mostly holds URLs: at spaces and at the URL's
// own punctuation, so a word move, a word delete and a double-click take a path segment or a
// query value rather than the whole URL. Generic over the unit: UTF-8 bytes (the kit's values)
// or UTF-16 units (the Windows EDIT). Every delimiter is ASCII, so a boundary found here is
// always a character boundary in either encoding.
const std = @import("std");

pub fn delimiter(unit: u32) bool {
    return switch (unit) {
        ' ', '\t', '/', '?', '&', '=', '.', ':', '#' => true,
        else => false,
    };
}

// The start of the word left of `at`: back over delimiters, then over the word.
pub fn left(comptime T: type, text: []const T, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and delimiter(text[i - 1])) i -= 1;
    while (i > 0 and !delimiter(text[i - 1])) i -= 1;
    std.debug.assert(i <= at);
    return i;
}

// The start of the run of word characters that ends at `at` (`at` itself right after a
// delimiter).
pub fn start(comptime T: type, text: []const T, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and !delimiter(text[i - 1])) i -= 1;
    std.debug.assert(i <= at);
    return i;
}

// The start of the word right of `at`: over the word, then over the delimiters after it.
pub fn right(comptime T: type, text: []const T, at: usize) usize {
    var i = @min(at, text.len);
    while (i < text.len and !delimiter(text[i])) i += 1;
    while (i < text.len and delimiter(text[i])) i += 1;
    std.debug.assert(i >= @min(at, text.len));
    return i;
}

// What a double-click at `at` selects: the word it falls in (or the one just left of it, at
// the word's end), or the run of delimiters when it falls between words.
pub fn around(comptime T: type, text: []const T, at_in: usize) [2]usize {
    const at = @min(at_in, text.len);
    if (text.len == 0) return .{ 0, 0 };
    const word_after = at < text.len and !delimiter(text[at]);
    const word_before = at > 0 and !delimiter(text[at - 1]);
    const on_word = word_after or word_before;
    var a = at;
    var b = at;
    if (on_word) {
        while (a > 0 and !delimiter(text[a - 1])) a -= 1;
        while (b < text.len and !delimiter(text[b])) b += 1;
    } else {
        while (a > 0 and delimiter(text[a - 1])) a -= 1;
        while (b < text.len and delimiter(text[b])) b += 1;
    }
    std.debug.assert(a <= at and at <= b and b <= text.len);
    return .{ a, b };
}

const testing = std.testing;

test "words stop at URL punctuation and spaces, in bytes and in UTF-16" {
    const s = "https://x.test/get?alpha=one&b";
    try testing.expectEqual(@as(usize, 29), left(u8, s, s.len));
    try testing.expectEqual(@as(usize, 25), left(u8, s, 29));
    try testing.expectEqual(@as(usize, 19), left(u8, s, 25));
    try testing.expectEqual(@as(usize, 8), right(u8, s, 0));
    try testing.expectEqual(@as(usize, 25), right(u8, s, 19));
    try testing.expectEqual(@as(usize, 25), start(u8, s, 28));
    const w = std.unicode.utf8ToUtf16LeStringLiteral("https://x.test/get?alpha=one&b");
    try testing.expectEqual(@as(usize, 29), left(u16, w, w.len));
    try testing.expectEqual(@as(usize, 8), right(u16, w, 0));
}

test "a double-click takes the word, the word just left at its end, or the punctuation run" {
    const s = "https://x.test/get?alpha=one&b";
    try testing.expectEqual([2]usize{ 25, 28 }, around(u8, s, 26)); // inside "one"
    try testing.expectEqual([2]usize{ 25, 28 }, around(u8, s, 28)); // at its end, before '&'
    try testing.expectEqual([2]usize{ 0, 5 }, around(u8, s, 0)); // "https"
    try testing.expectEqual([2]usize{ 5, 8 }, around(u8, "https://x", 6)); // between: "://"
    try testing.expectEqual([2]usize{ 0, 0 }, around(u8, "", 0));
    // A multi-byte character is a word character: "中文" stays whole.
    try testing.expectEqual([2]usize{ 1, 7 }, around(u8, "/\u{4E2D}\u{6587}/", 3));
}
