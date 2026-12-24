// Easing shared by the kit's motion: the CSS cubic-bezier curves the design languages name.

const std = @import("std");

// The CSS cubic-bezier(x1, y1, x2, y2) at progress x: the curve's parameter for x by Newton's
// method, bisection holding it inside [0, 1], then its y.
pub fn cubic_bezier(c: [4]f32, x: f32) f32 {
    std.debug.assert(x >= 0);
    std.debug.assert(x <= 1);
    // The control points' x stay in [0, 1], so x along the curve only grows.
    std.debug.assert(c[0] >= 0);
    std.debug.assert(c[0] <= 1);
    std.debug.assert(c[2] >= 0);
    std.debug.assert(c[2] <= 1);
    const bx = struct {
        fn at(p1: f32, p2: f32, s: f32) f32 {
            const r = 1 - s;
            return 3 * r * r * s * p1 + 3 * r * s * s * p2 + s * s * s;
        }
        fn slope(p1: f32, p2: f32, s: f32) f32 {
            const r = 1 - s;
            return 3 * r * r * p1 + 6 * r * s * (p2 - p1) + 3 * s * s * (1 - p2);
        }
    };
    var lo: f32 = 0;
    var hi: f32 = 1;
    var s: f32 = x;
    for (0..24) |_| {
        const err = bx.at(c[0], c[2], s) - x;
        if (@abs(err) < 1e-5) break;
        if (err > 0) hi = s else lo = s;
        const d = bx.slope(c[0], c[2], s);
        const next = if (@abs(d) > 1e-6) s - err / d else (lo + hi) / 2;
        s = if (next > lo and next < hi) next else (lo + hi) / 2;
    }
    std.debug.assert(s >= 0);
    std.debug.assert(s <= 1);
    return bx.at(c[1], c[3], s);
}

test "the emphasized curves start and land on their ends, and lean the way Material's do" {
    try std.testing.expectApproxEqAbs(@as(f32, 0), cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 1), 1e-4);
    // Decelerate is most of the way there by a quarter of the time; accelerate has barely left.
    try std.testing.expect(cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 0.25) > 0.75);
    try std.testing.expect(cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, 0.25) < 0.06);
    var prev: f32 = 0;
    var i: u32 = 1;
    while (i <= 20) : (i += 1) {
        const y = cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, @as(f32, @floatFromInt(i)) / 20);
        try std.testing.expect(y >= prev - 1e-4); // monotonic
        prev = y;
    }
}
