// A byte-boundary helper for the android string bridges. The napi domains copy a
// Java string into a fixed scratch buffer and may cut it at the cap; cutting mid
// codepoint would hand a torn UTF-8 sequence across the JNI / glyph-atlas boundary.
// Pure (std only) so the host test build can exercise it without the android tree.

const std = @import("std");

// The largest length <= `n` that does not split a UTF-8 codepoint: back off while
// the byte at the cut is a continuation byte (10xxxxxx). `n` is an end index into
// `span` (n <= span.len); a cut at span.len or at 0 already sits on a boundary.
pub fn floor(span: []const u8, n: usize) usize {
    std.debug.assert(n <= span.len);
    var m = n;
    while (m > 0 and m < span.len and (span[m] & 0xc0) == 0x80) m -= 1;
    std.debug.assert(m <= n); // the back-off only ever shrinks the cut
    return m;
}

test floor {
    const t = std.testing;
    // ASCII never moves; a cut at the end or at 0 is already on a boundary.
    try t.expectEqual(@as(usize, 3), floor("abc", 3));
    try t.expectEqual(@as(usize, 2), floor("abc", 2));
    try t.expectEqual(@as(usize, 0), floor("abc", 0));
    // A 2-byte run C3 A9: a cut at len holds, a cut between the bytes backs off.
    try t.expectEqual(@as(usize, 2), floor("\xc3\xa9", 2));
    try t.expectEqual(@as(usize, 0), floor("\xc3\xa9", 1));
    // A 3-byte run E2 82 AC: cutting anywhere inside it backs off to its lead.
    try t.expectEqual(@as(usize, 0), floor("\xe2\x82\xac", 1));
    try t.expectEqual(@as(usize, 0), floor("\xe2\x82\xac", 2));
    try t.expectEqual(@as(usize, 3), floor("\xe2\x82\xac", 3));
    // 'a' then the 3-byte run: cuts inside the run land just after the 'a'.
    try t.expectEqual(@as(usize, 1), floor("a\xe2\x82\xac", 1));
    try t.expectEqual(@as(usize, 1), floor("a\xe2\x82\xac", 2));
    try t.expectEqual(@as(usize, 1), floor("a\xe2\x82\xac", 3));
    try t.expectEqual(@as(usize, 4), floor("a\xe2\x82\xac", 4));
}

// The most bytes to_modified needs for `len` bytes of UTF-8: a NUL grows to 2 and a 4-byte
// sequence to 6, so never more than twice, plus the terminator. `len` is a clipboard text,
// bounded by the caller well below where 2 * len + 1 could overflow.
pub fn modified_cap(len: usize) usize {
    std.debug.assert(len < std.math.maxInt(usize) / 2);
    std.debug.assert(len <= 64 << 20); // clipboard text: the caller refuses anything near this
    return 2 * len + 1;
}

// Valid UTF-8 into the "modified UTF-8" JNI's NewStringUTF reads, NUL-terminated in `out`:
// U+0000 becomes C0 80 (a raw 0 would end the string there), and a codepoint past U+FFFF
// becomes its UTF-16 surrogate pair, three bytes each (a 4-byte sequence is invalid to
// CheckJNI, which aborts a debuggable app on it). Null when `s` is not valid UTF-8.
pub fn to_modified(s: []const u8, out: []u8) ?[:0]u8 {
    std.debug.assert(out.len >= modified_cap(s.len));
    std.debug.assert(@intFromPtr(out.ptr) != @intFromPtr(s.ptr)); // not in place: it grows
    if (!std.unicode.utf8ValidateSlice(s)) return null;
    var o: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch unreachable;
        if (s[i] == 0) {
            out[o] = 0xc0;
            out[o + 1] = 0x80;
            o += 2;
        } else if (n == 4) {
            const cp = std.unicode.utf8Decode(s[i .. i + 4]) catch unreachable;
            const v = cp - 0x10000;
            o += surrogate(@intCast(0xd800 + (v >> 10)), out[o..]);
            o += surrogate(@intCast(0xdc00 + (v & 0x3ff)), out[o..]);
        } else {
            @memcpy(out[o .. o + n], s[i .. i + n]);
            o += n;
        }
        i += n;
    }
    std.debug.assert(o < out.len);
    out[o] = 0;
    return out[0..o :0];
}

// One UTF-16 surrogate written as a 3-byte sequence; returns 3.
fn surrogate(u: u16, out: []u8) usize {
    std.debug.assert(u >= 0xd800);
    std.debug.assert(u <= 0xdfff);
    out[0] = 0xe0 | @as(u8, @intCast(u >> 12));
    out[1] = 0x80 | @as(u8, @intCast((u >> 6) & 0x3f));
    out[2] = 0x80 | @as(u8, @intCast(u & 0x3f));
    return 3;
}

test to_modified {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("abc", to_modified("abc", &buf).?);
    const bmp = "caf\xc3\xa9 \xe2\x82\xac"; // 2- and 3-byte sequences pass as they are
    try t.expectEqualStrings(bmp, to_modified(bmp, &buf).?);
    // A NUL inside the text survives as C0 80 instead of ending the string.
    try t.expectEqualStrings("a\xc0\x80b", to_modified("a\x00b", &buf).?);
    // U+1F600 (F0 9F 98 80) is the pair D83D DE00, each as three bytes.
    try t.expectEqualStrings("\xed\xa0\xbd\xed\xb8\x80", to_modified("\xf0\x9f\x98\x80", &buf).?);
    try t.expect(to_modified("\xff", &buf) == null);
    try t.expect(to_modified("\xc3", &buf) == null);
    // The worst cases fit the stated cap: all NULs, all 4-byte sequences.
    var nuls: [20]u8 = @splat(0);
    try t.expectEqual(@as(usize, 40), to_modified(&nuls, &buf).?.len);
    const grin = "\xf0\x9f\x98\x80";
    const emoji = grin ++ grin ++ grin ++ grin ++ grin;
    try t.expectEqual(@as(usize, 30), to_modified(emoji, &buf).?.len);
    try t.expect(modified_cap(emoji.len) >= 31);
}

// Modified UTF-8 from GetStringUTFChars back into standard UTF-8 in `out`, cut at a
// codepoint boundary when `out` is short: C0 80 becomes U+0000 and a 3-byte surrogate pair
// becomes one 4-byte sequence. Anything else is copied as it is. Returns the bytes written.
pub fn from_modified(m: []const u8, out: []u8) usize {
    std.debug.assert(m.len < std.math.maxInt(usize) / 2);
    var o: usize = 0;
    var i: usize = 0;
    while (i < m.len) {
        if (i + 1 < m.len and m[i] == 0xc0 and m[i + 1] == 0x80) {
            if (o + 1 > out.len) break;
            out[o] = 0;
            o += 1;
            i += 2;
            continue;
        }
        if (lone_surrogate(m, i)) {
            // Java strings can hold an unpaired surrogate; UTF-8 cannot. U+FFFD is 3 bytes,
            // the same as the surrogate it replaces.
            if (o + 3 > out.len) break;
            @memcpy(out[o .. o + 3], "\xef\xbf\xbd");
            o += 3;
            i += 3;
            continue;
        }
        if (pair_at(m, i)) |cp| {
            if (o + 4 > out.len) break;
            _ = std.unicode.utf8Encode(cp, out[o .. o + 4]) catch unreachable;
            o += 4;
            i += 6;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(m[i]) catch 1;
        const step = @min(n, m.len - i);
        if (o + step > out.len) break;
        @memcpy(out[o .. o + step], m[i .. i + step]);
        o += step;
        i += step;
    }
    std.debug.assert(o <= out.len);
    std.debug.assert(o <= m.len); // nothing grows on the way back
    return o;
}

// A 3-byte surrogate (ED A0..BF xx) at m[i] that does not start a valid pair, nor ends one.
fn lone_surrogate(m: []const u8, i: usize) bool {
    std.debug.assert(i < m.len);
    std.debug.assert(m.len < std.math.maxInt(usize) / 2); // i + 3 cannot overflow
    if (i + 3 > m.len) return false;
    if (m[i] != 0xed or m[i + 1] < 0xa0 or m[i + 1] > 0xbf) return false;
    if (m[i + 2] & 0xc0 != 0x80) return false; // a whole 3-byte sequence, or not ours
    return pair_at(m, i) == null;
}

// The codepoint a high and a low surrogate at m[i..i+6] encode, or null if they are not one.
fn pair_at(m: []const u8, i: usize) ?u21 {
    std.debug.assert(i < m.len);
    if (i + 6 > m.len) return null;
    if (m[i] != 0xed or m[i + 3] != 0xed) return null;
    for ([_]usize{ 1, 2, 4, 5 }) |k| {
        if (m[i + k] & 0xc0 != 0x80) return null; // continuation bytes only
    }
    const hi = (@as(u21, m[i + 1] & 0x3f) << 6) | (m[i + 2] & 0x3f) | 0xd000;
    const lo = (@as(u21, m[i + 4] & 0x3f) << 6) | (m[i + 5] & 0x3f) | 0xd000;
    if (hi < 0xd800 or hi > 0xdbff or lo < 0xdc00 or lo > 0xdfff) return null;
    const cp = 0x10000 + ((hi - 0xd800) << 10) + (lo - 0xdc00);
    std.debug.assert(cp <= 0x10ffff);
    return cp;
}

test from_modified {
    const t = std.testing;
    var mod: [128]u8 = undefined;
    var back: [128]u8 = undefined;
    const samples = [_][]const u8{
        "abc", "a\x00b", "\xf0\x9f\x98\x80x", "caf\xc3\xa9\xe2\x82\xac", "",
    };
    for (samples) |s| {
        const m = to_modified(s, &mod).?;
        try t.expectEqualStrings(s, back[0..from_modified(m, &back)]);
    }
    // An unpaired surrogate from Java comes back as U+FFFD, and the text around it intact.
    try t.expectEqualStrings("a\xef\xbf\xbdb", back[0..from_modified("a\xed\xa0\xbdb", &back)]);
    try t.expectEqualStrings("\xef\xbf\xbd", back[0..from_modified("\xed\xb8\x80", &back)]);
    // A cut-off surrogate keeps the byte after it.
    try t.expectEqualStrings("\xed\xa0 z", back[0..from_modified("\xed\xa0 z", &back)]);
    // A short `out` cuts before the codepoint that would not fit, never inside it.
    const m = to_modified("ab\xf0\x9f\x98\x80", &mod).?;
    try t.expectEqual(@as(usize, 2), from_modified(m, back[0..5]));
    try t.expectEqual(@as(usize, 6), from_modified(m, back[0..6]));
}
