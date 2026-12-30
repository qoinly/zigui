// Characters as Windows hands them over and takes them: UTF-16 units, one per WM_CHAR, a
// character outside the basic plane as two.
const std = @import("std");

// The character `unit` completes, or null while it is only a first half. `pending` holds a first
// half between two calls; a half that never gets its partner is dropped.
pub fn joined(pending: *u16, unit: u16) ?u21 {
    const high = unit >= 0xD800 and unit <= 0xDBFF;
    const low = unit >= 0xDC00 and unit <= 0xDFFF;
    if (high) {
        pending.* = unit;
        return null;
    }
    const first = pending.*;
    pending.* = 0;
    if (!low) return unit;
    if (first == 0) return null;
    std.debug.assert(first >= 0xD800);
    std.debug.assert(first <= 0xDBFF);
    return 0x10000 + ((@as(u21, first) - 0xD800) << 10) + (@as(u21, unit) - 0xDC00);
}

// `cp` as the units a keyboard would send for it: one, or two for a character outside the basic
// plane. None for a value that is no character.
pub fn units(cp: u21, out: *[2]u16) []const u16 {
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return out[0..0];
    if (cp < 0x10000) {
        out[0] = @intCast(cp);
        return out[0..1];
    }
    const v = cp - 0x10000;
    out[0] = @intCast(0xD800 + (v >> 10));
    out[1] = @intCast(0xDC00 + (v & 0x3FF));
    return out[0..2];
}

// Characters that take no room and draw nothing by themselves: joiners, direction marks,
// variation selectors. A font that maps one to a visible mark must not get to draw it.
pub fn draws_nothing(cp: u21) bool {
    return switch (cp) {
        0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0xFEFF => true,
        0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        else => false,
    };
}

// `wide` as UTF-8 into `out`, as much of it as fits: whole characters only, ending before the
// first unit that is no text. std's conversion writes without checking its room, so anything
// read from Windows into a caller's buffer goes through here.
pub fn to_utf8(out: []u8, wide: []const u16) []const u8 {
    var it = std.unicode.Utf16LeIterator.init(wide);
    var len: usize = 0;
    while (it.nextCodepoint() catch null) |cp| {
        var enc: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(cp, &enc) catch break;
        if (len + k > out.len) break;
        @memcpy(out[len..][0..k], enc[0..k]);
        len += k;
    }
    std.debug.assert(len <= out.len);
    return out[0..len];
}

// The same, or null when `wide` does not fit whole: for a path, where a cut one names
// another file.
pub fn to_utf8_whole(out: []u8, wide: []const u16) ?[]const u8 {
    const got = to_utf8(out, wide);
    return if (units_of(got) == wide.len) got else null;
}

// How many bytes `wide` takes as UTF-8. A unit that is no text counts three, as its
// replacement would.
pub fn utf8_len(wide: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < wide.len) : (i += 1) {
        const u = wide[i];
        const pair = u >= 0xD800 and u <= 0xDBFF and i + 1 < wide.len and
            wide[i + 1] >= 0xDC00 and wide[i + 1] <= 0xDFFF;
        if (pair) {
            n += 4;
            i += 1;
        } else n += if (u < 0x80) 1 else if (u < 0x800) @as(usize, 2) else 3;
    }
    return n;
}

// How many units to take out just before `caret` so `wide` fits `max_bytes` as UTF-8: whole
// characters, the ones typed or pasted last. Zero when it already fits.
pub fn excess_before(wide: []const u16, caret: usize, max_bytes: usize) usize {
    std.debug.assert(caret <= wide.len);
    var over = utf8_len(wide);
    var at = caret;
    while (over > max_bytes and at > 0) {
        const low = wide[at - 1] >= 0xDC00 and wide[at - 1] <= 0xDFFF;
        const pair = low and at >= 2 and wide[at - 2] >= 0xD800 and wide[at - 2] <= 0xDBFF;
        const step: usize = if (pair) 2 else 1;
        over -= utf8_len(wide[at - step .. at]);
        at -= step;
    }
    return caret - at;
}

// How many UTF-16 units `text` (UTF-8) takes: where a byte offset falls for a call that counts
// in units. Bytes that are no text count one unit each, so an offset never runs past the end.
pub fn units_of(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + len <= text.len) len else 1;
        n += if (step == 4) 2 else 1;
        i += step;
    }
    return n;
}

// Whether `text` (UTF-8) converts into `room` UTF-16 units. std's conversion writes without
// checking its room, so every fixed buffer asks this, or cuts with byte_at, first.
pub fn fits(text: []const u8, room: usize) bool {
    return units_of(text) <= room;
}

// The longest start of `text` (UTF-8) that converts into `room` UTF-16 units: its length in
// bytes, between characters. What a fixed buffer cuts a too-long text to.
pub fn cut_to(text: []const u8, room: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + len <= text.len) len else 1;
        const takes: usize = if (step == 4) 2 else 1;
        if (n + takes > room) break;
        n += takes;
        i += step;
    }
    std.debug.assert(n <= room);
    return i;
}

// The byte offset in `text` (UTF-8) that `count` UTF-16 units reach, never inside a character
// and never past the end.
pub fn byte_at(text: []const u8, count: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < count) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = if (i + len <= text.len) len else 1;
        n += if (step == 4) 2 else 1;
        i += step;
    }
    std.debug.assert(i <= text.len);
    return i;
}

// `text` as UTF-16 into `out` with zeros after it, as many whole characters as fit. Bytes that
// are no text are left out rather than taking the rest with them.
pub fn from_utf8_z(out: []u16, text: []const u8) void {
    std.debug.assert(out.len > 0);
    @memset(out, 0);
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const cp = first_char(text[i..]) orelse {
            i += 1;
            continue;
        };
        i += std.unicode.utf8CodepointSequenceLength(cp) catch unreachable; // just decoded
        if (cp == 0) continue; // it would end the text
        var pair: [2]u16 = undefined;
        const wide = units(cp, &pair);
        if (len + wide.len >= out.len) break;
        @memcpy(out[len..][0..wide.len], wide);
        len += wide.len;
    }
    std.debug.assert(out[len] == 0);
}

fn first_char(text: []const u8) ?u21 {
    const n = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (n > text.len) return null;
    return std.unicode.utf8Decode(text[0..n]) catch null;
}

const testing = std.testing;

test "from_utf8_z fits whole characters and skips what is no text" {
    var out: [4]u16 = undefined;
    from_utf8_z(&out, "a\xff\x00\u{e9}");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0xE9, 0, 0 }, &out);
    from_utf8_z(&out, "ab\u{1f600}"); // no room for its two halves and the zero
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 0, 0 }, &out);
    from_utf8_z(&out, "a\u{1f600}\xf0");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0xD83D, 0xDE00, 0 }, &out);
}

test "byte offsets and UTF-16 units agree across plain, accented, CJK and emoji text" {
    const text = "a\u{e9}\u{65e5}\u{1f600}z"; // 1 + 2 + 3 + 4 + 1 bytes; 1 + 1 + 1 + 2 + 1 units
    try testing.expectEqual(@as(usize, 6), units_of(text));
    try testing.expectEqual(@as(usize, 0), units_of(""));
    const offsets = [_][2]usize{
        .{ 0, 0 }, .{ 1, 1 }, .{ 2, 3 }, .{ 3, 6 }, .{ 5, 10 }, .{ 6, 11 },
    };
    for (offsets) |p| {
        try testing.expectEqual(p[1], byte_at(text, p[0]));
        try testing.expectEqual(p[0], units_of(text[0..p[1]]));
    }
    try testing.expectEqual(@as(usize, 10), byte_at(text, 4)); // half an emoji: on to its end
    try testing.expectEqual(@as(usize, 11), byte_at(text, 99));
    try testing.expectEqual(@as(usize, 2), units_of("\xff\xfe")); // not text: a unit a byte
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    // A field that holds bytes: what was typed last is what goes when it runs over.
    try testing.expectEqual(@as(usize, 6), utf8_len(L("a\u{e9}\u{65e5}")));
    try testing.expectEqual(@as(usize, 4), utf8_len(L("\u{1f600}")));
    try testing.expectEqual(@as(usize, 3), utf8_len(&[_]u16{0xd800}));
    try testing.expectEqual(@as(usize, 0), excess_before(L("abc"), 3, 3));
    try testing.expectEqual(@as(usize, 1), excess_before(L("abcd"), 4, 3));
    // Five bytes into four: the kanji goes. A pair goes whole.
    try testing.expectEqual(@as(usize, 1), excess_before(L("ab\u{65e5}"), 3, 4));
    try testing.expectEqual(@as(usize, 2), excess_before(L("ab\u{1f600}"), 4, 5));
    // Typed mid-text: what was typed goes, not the end. Nothing before the caret: nothing.
    try testing.expectEqual(@as(usize, 2), excess_before(L("xy__"), 2, 2));
    try testing.expectEqual(@as(usize, 0), excess_before(L("abcd"), 0, 3));
    // Out of Windows into a small buffer: whole characters, never past the end.
    var small: [5]u8 = undefined;
    try testing.expectEqualStrings("ab", to_utf8(&small, L("ab")));
    // The last character would not fit, so it is left out whole.
    try testing.expectEqualStrings("ab\u{e9}", to_utf8(&small, L("ab\u{e9}\u{65e5}")));
    try testing.expectEqualStrings("a", to_utf8(small[0..4], L("a\u{1f600}")));
    try testing.expectEqualStrings("", to_utf8(small[0..0], L("a")));
    try testing.expectEqualStrings("a", to_utf8(&small, &[_]u16{ 'a', 0xd800, 'b' }));
    try testing.expect(to_utf8_whole(&small, L("abcde")) != null);
    try testing.expect(to_utf8_whole(&small, L("abcdef")) == null);
    try testing.expect(to_utf8_whole(&small, L("ab\u{65e5}")) != null);
    try testing.expect(to_utf8_whole(&small, L("abc\u{65e5}")) == null);
    try testing.expect(fits("abc", 3) and !fits("abcd", 3));
    try testing.expect(!fits("\u{1f600}", 1) and fits("\u{1f600}", 2));
    // A cut for a buffer of so many units never takes more than fit, nor half a character.
    var long: [1200]u8 = undefined; // 300 emoji: 600 units, 1200 bytes
    for (0..300) |i| @memcpy(long[i * 4 ..][0..4], "\u{1f600}");
    const cut = long[0..cut_to(&long, 511)];
    try testing.expectEqual(@as(usize, 510), units_of(cut)); // 255 whole emoji, no half one
    try testing.expectEqual(@as(usize, 0), cut.len % 4);
    try testing.expectEqual(@as(usize, 3), cut_to("abc", 5));
    try testing.expectEqual(@as(usize, 2), cut_to("abc", 2));
    try testing.expectEqual(@as(usize, 0), cut_to("\u{1f600}", 1));
    try testing.expectEqual(@as(usize, 0), cut_to("abc", 0));
}

test "joiners, direction marks and variation selectors draw nothing; text does" {
    const quiet = [_]u21{
        0x200D, 0x200C, 0x200B, 0x200E, 0x202E, 0x2060, 0xFE0F, 0xFE0E, 0xFEFF, 0xE0100,
    };
    for (quiet) |cp| try testing.expect(draws_nothing(cp));
    for ([_]u21{ 'a', ' ', 0x2713, 0x65E5, 0x1F600, 0x2010, 0x00AD, 0x3000 }) |cp| {
        try testing.expect(!draws_nothing(cp));
    }
}

test "a character outside the basic plane arrives as two units and is joined into one" {
    var pending: u16 = 0;
    try testing.expectEqual(@as(?u21, 'a'), joined(&pending, 'a'));
    try testing.expectEqual(@as(?u21, 0x65E5), joined(&pending, 0x65E5));
    try testing.expectEqual(@as(?u21, null), joined(&pending, 0xD83D));
    try testing.expectEqual(@as(?u21, 0x1F600), joined(&pending, 0xDE00));
    try testing.expectEqual(@as(u16, 0), pending);
}

test "a half without its partner types nothing, and the next character is whole" {
    var pending: u16 = 0;
    try testing.expectEqual(@as(?u21, null), joined(&pending, 0xDE00)); // a second half alone
    try testing.expectEqual(@as(?u21, null), joined(&pending, 0xD83D));
    try testing.expectEqual(@as(?u21, 'x'), joined(&pending, 'x')); // the first half is dropped
    try testing.expectEqual(@as(?u21, null), joined(&pending, 0xD83D));
    try testing.expectEqual(@as(?u21, null), joined(&pending, 0xD83D)); // a newer first half wins
    try testing.expectEqual(@as(?u21, 0x1F600), joined(&pending, 0xDE00));
}

test "units and joined agree on every kind of character" {
    for ([_]u21{ 'a', 0xE9, 0x65E5, 0xFFFD, 0x10000, 0x1F600, 0x10FFFF }) |cp| {
        var buf: [2]u16 = undefined;
        var pending: u16 = 0;
        var got: ?u21 = null;
        for (units(cp, &buf)) |u| got = joined(&pending, u);
        try testing.expectEqual(@as(?u21, cp), got);
    }
    var buf: [2]u16 = undefined;
    try testing.expectEqual(@as(usize, 0), units(0xD800, &buf).len);
    try testing.expectEqual(@as(usize, 0), units(0x110000, &buf).len);
}
