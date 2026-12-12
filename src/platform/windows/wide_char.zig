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

const testing = std.testing;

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
