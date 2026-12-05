// Z-order layers. A backend draws a run of the frame's primitives as one batch: every shape
// first, then every glyph over them. So a box drawn after some text still sits under that
// text. A layer mark cuts the run there: what follows it (an overlay's scrim and panel)
// draws above everything before it, glyphs included. Each cut costs one more batch.

const std = @import("std");

pub const MAX = 8;
// The frosted regions a frame holds: a nav bg + its circle buttons + a tab bar, and an
// overlay's glass over them, each drawn where it falls in the draw order.
pub const MAX_FROST = 6;
pub const Mark = [3]u32; // the counts of prims, mono sprites and color sprites at the cut

pub const Range = struct {
    lo: [3]usize,
    hi: [3]usize,
};

// Cuts [lo, hi) at the marks that fall inside it, in order, into `out`; returns how many
// ranges there are. Without a mark inside, that is the one range [lo, hi).
pub fn split(marks: []const Mark, lo: [3]usize, hi: [3]usize, out: *[MAX + 1]Range) usize {
    std.debug.assert(marks.len <= MAX);
    std.debug.assert(lo[0] <= hi[0]);
    var n: usize = 0;
    var from = lo;
    for (marks) |m| {
        const at = [3]usize{ m[0], m[1], m[2] };
        if (!inside(from, at, hi)) continue;
        if (std.mem.eql(usize, &from, &at)) continue;
        out[n] = .{ .lo = from, .hi = at };
        n += 1;
        from = at;
    }
    std.debug.assert(n <= MAX);
    out[n] = .{ .lo = from, .hi = hi };
    return n + 1;
}

fn inside(lo: [3]usize, at: [3]usize, hi: [3]usize) bool {
    std.debug.assert(lo[0] <= hi[0]);
    std.debug.assert(lo[1] <= hi[1]);
    for (0..3) |k| if (at[k] < lo[k] or at[k] > hi[k]) return false;
    return true;
}

test "layers: marks cut a range into ordered runs" {
    var out: [MAX + 1]Range = undefined;
    const none = split(&.{}, .{ 0, 0, 0 }, .{ 9, 4, 1 }, &out);
    try std.testing.expect(none == 1);
    const marks = [_]Mark{ .{ 2, 1, 0 }, .{ 2, 1, 0 }, .{ 7, 3, 1 } };
    const n = split(&marks, .{ 0, 0, 0 }, .{ 9, 4, 1 }, &out);
    try std.testing.expect(n == 3);
    try std.testing.expect(out[1].lo[0] == 2);
    try std.testing.expect(out[1].hi[1] == 3);
    // A range that starts past a mark ignores it.
    const tail = split(&marks, .{ 5, 2, 0 }, .{ 9, 4, 1 }, &out);
    try std.testing.expect(tail == 2);
    try std.testing.expect(out[0].hi[0] == 7);
}
