// The parts of ISO/IEC 18004 that both the encoder and the reader need: block layout per
// version and level, the function patterns, the format and version words, and the masks.
// Versions 1 to 10 only (up to 57 modules a side, 274 data bytes at level L).
const std = @import("std");

pub const MAX_VERSION = 10;
pub const MAX_SIZE = 17 + 4 * MAX_VERSION;
pub const MAX_CODEWORDS = 346; // version 10's total
pub const MAX_DATA = 274; // version 10 at level L

// Error correction level. The order is the format word's two bits: M=0, L=1, H=2, Q=3.
pub const Ecl = enum(u2) { m = 0, l = 1, h = 2, q = 3 };

// One version and level: `ec` check bytes per block, `g1` blocks of `d1` data bytes, then
// `g2` blocks of d1 + 1.
pub const Blocks = struct {
    ec: u8,
    g1: u8,
    d1: u8,
    g2: u8 = 0,

    pub fn count(self: Blocks) usize {
        return @as(usize, self.g1) + self.g2;
    }
    pub fn data_len(self: Blocks) usize {
        return @as(usize, self.g1) * self.d1 + @as(usize, self.g2) * (self.d1 + 1);
    }
    pub fn total(self: Blocks) usize {
        return self.data_len() + self.count() * self.ec;
    }
};

fn lay(ec: u8, g1: u8, d1: u8, g2: u8) Blocks {
    return .{ .ec = ec, .g1 = g1, .d1 = d1, .g2 = g2 };
}

// [version - 1][level as L, M, Q, H].
const block_table = [MAX_VERSION][4]Blocks{
    .{ lay(7, 1, 19, 0), lay(10, 1, 16, 0), lay(13, 1, 13, 0), lay(17, 1, 9, 0) },
    .{ lay(10, 1, 34, 0), lay(16, 1, 28, 0), lay(22, 1, 22, 0), lay(28, 1, 16, 0) },
    .{ lay(15, 1, 55, 0), lay(26, 1, 44, 0), lay(18, 2, 17, 0), lay(22, 2, 13, 0) },
    .{ lay(20, 1, 80, 0), lay(18, 2, 32, 0), lay(26, 2, 24, 0), lay(16, 4, 9, 0) },
    .{ lay(26, 1, 108, 0), lay(24, 2, 43, 0), lay(18, 2, 15, 2), lay(22, 2, 11, 2) },
    .{ lay(18, 2, 68, 0), lay(16, 4, 27, 0), lay(24, 4, 19, 0), lay(28, 4, 15, 0) },
    .{ lay(20, 2, 78, 0), lay(18, 4, 31, 0), lay(18, 2, 14, 4), lay(26, 4, 13, 1) },
    .{ lay(24, 2, 97, 0), lay(22, 2, 38, 2), lay(22, 4, 18, 2), lay(26, 4, 14, 2) },
    .{ lay(30, 2, 116, 0), lay(22, 3, 36, 2), lay(20, 4, 16, 4), lay(24, 4, 12, 4) },
    .{ lay(18, 2, 68, 2), lay(26, 4, 43, 1), lay(24, 6, 19, 2), lay(28, 6, 15, 2) },
};

const totals = [MAX_VERSION]u16{ 26, 44, 70, 100, 134, 172, 196, 242, 292, 346 };

pub fn blocks(version: u8, ecl: Ecl) Blocks {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= MAX_VERSION);
    const col: usize = switch (ecl) {
        .l => 0,
        .m => 1,
        .q => 2,
        .h => 3,
    };
    const b = block_table[version - 1][col];
    std.debug.assert(b.total() == totals[version - 1]);
    return b;
}

pub fn size(version: u8) u8 {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= MAX_VERSION);
    const s = 17 + 4 * version;
    std.debug.assert(s <= MAX_SIZE);
    return s;
}

pub fn total_codewords(version: u8) usize {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= MAX_VERSION);
    return totals[version - 1];
}

// Alignment pattern centers, along each axis, per version.
pub fn alignment(version: u8) []const u8 {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= MAX_VERSION);
    const table = [MAX_VERSION][]const u8{
        &.{},        &.{ 6, 18 },     &.{ 6, 22 },     &.{ 6, 26 },     &.{ 6, 30 },
        &.{ 6, 34 }, &.{ 6, 22, 38 }, &.{ 6, 24, 42 }, &.{ 6, 26, 46 }, &.{ 6, 28, 50 },
    };
    const a = table[version - 1];
    std.debug.assert(a.len == 0 or a[a.len - 1] == size(version) - 7);
    return a;
}

// A square of modules; x is the column, y the row.
pub const Matrix = struct {
    size: u8 = 0,
    dark: [MAX_SIZE * MAX_SIZE]bool = @splat(false),

    pub fn get(self: *const Matrix, x: usize, y: usize) bool {
        std.debug.assert(x < self.size);
        std.debug.assert(y < self.size);
        return self.dark[y * MAX_SIZE + x];
    }
    pub fn set(self: *Matrix, x: usize, y: usize, v: bool) void {
        std.debug.assert(x < self.size);
        std.debug.assert(y < self.size);
        self.dark[y * MAX_SIZE + x] = v;
    }
};

// The 15-bit format word: level and mask, BCH-protected, XORed with 0x5412.
pub fn format_bits(ecl: Ecl, mask: u3) u15 {
    const data: u32 = (@as(u32, @backingInt(ecl)) << 3) | mask;
    var rem = data;
    for (0..10) |_| rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    const bits = ((data << 10) | (rem & 0x3ff)) ^ 0x5412;
    std.debug.assert(bits >> 15 == 0);
    std.debug.assert(bits != 0); // the XOR mask keeps the word from ever being all light
    return @intCast(bits);
}

// The 18-bit version word for version 7 and up.
pub fn version_bits(version: u8) u18 {
    std.debug.assert(version >= 7);
    std.debug.assert(version <= 40);
    var rem: u32 = version;
    for (0..12) |_| rem = (rem << 1) ^ ((rem >> 11) * 0x1f25);
    const bits = (@as(u32, version) << 12) | (rem & 0xfff);
    std.debug.assert(bits >> 18 == 0);
    return @intCast(bits);
}

// Where format bit i (0 = least significant) sits: the copy around the top-left finder.
pub fn format_pos_a(i: usize) [2]u8 {
    std.debug.assert(i < 15);
    const p: [2]u8 = if (i <= 5) .{ 8, @intCast(i) } else if (i == 6) .{ 8, 7 } else if (i == 7)
        .{ 8, 8 }
    else if (i == 8) .{ 7, 8 } else .{ @intCast(14 - i), 8 };
    std.debug.assert(p[0] <= 8);
    std.debug.assert(p[1] <= 8);
    return p;
}

// The second copy, split between the top-right and bottom-left finders.
pub fn format_pos_b(i: usize, n: u8) [2]u8 {
    std.debug.assert(i < 15);
    std.debug.assert(n >= 21);
    if (i < 8) return .{ @intCast(n - 1 - i), 8 };
    return .{ 8, @intCast(n - 15 + i) };
}

// Version bit i: the block above the bottom-left finder (the other copy is its transpose).
pub fn version_pos(i: usize, n: u8) [2]u8 {
    std.debug.assert(i < 18);
    std.debug.assert(n >= 45);
    return .{ @intCast(i / 3), @intCast(n - 11 + i % 3) };
}

// Whether mask `m` flips module (x, y).
pub fn mask_flips(m: u3, x: usize, y: usize) bool {
    std.debug.assert(x < MAX_SIZE);
    std.debug.assert(y < MAX_SIZE);
    return switch (m) {
        0 => (x + y) % 2 == 0,
        1 => y % 2 == 0,
        2 => x % 3 == 0,
        3 => (x + y) % 3 == 0,
        4 => (x / 3 + y / 2) % 2 == 0,
        5 => x * y % 2 + x * y % 3 == 0,
        6 => (x * y % 2 + x * y % 3) % 2 == 0,
        7 => ((x + y) % 2 + x * y % 3) % 2 == 0,
    };
}

// Draws the function patterns into `m` (finders, separators, timing, alignment, the dark
// module) and marks every function module, format and version areas included, in `func`.
pub fn draw_functions(version: u8, m: *Matrix, func: *Matrix) void {
    const n = size(version);
    m.* = .{ .size = n };
    func.* = .{ .size = n };
    for (0..n) |i| {
        put(m, func, 6, i, i % 2 == 0);
        put(m, func, i, 6, i % 2 == 0);
    }
    finder(m, func, 3, 3);
    finder(m, func, n - 4, 3);
    finder(m, func, 3, n - 4);
    const a = alignment(version);
    for (a, 0..) |cy, i| for (a, 0..) |cx, j| {
        const last = a.len - 1;
        const corner = (i == 0 and j == 0) or (i == 0 and j == last) or (i == last and j == 0);
        if (!corner) align_pattern(m, func, cx, cy);
    };
    for (0..15) |i| {
        const p = format_pos_a(i);
        const q = format_pos_b(i, n);
        put(m, func, p[0], p[1], false);
        put(m, func, q[0], q[1], false);
    }
    put(m, func, 8, n - 8, true); // always dark
    if (version >= 7) for (0..18) |i| {
        const p = version_pos(i, n);
        const bit = (version_bits(version) >> @intCast(i)) & 1 == 1;
        put(m, func, p[0], p[1], bit);
        put(m, func, p[1], p[0], bit);
    };
    std.debug.assert(func.get(8, n - 8));
    std.debug.assert(m.get(3, 3));
}

fn put(m: *Matrix, func: *Matrix, x: usize, y: usize, v: bool) void {
    m.set(x, y, v);
    func.set(x, y, true);
}

fn finder(m: *Matrix, func: *Matrix, cx: usize, cy: usize) void {
    std.debug.assert(cx >= 3);
    std.debug.assert(cy >= 3);
    std.debug.assert(cx + 3 < m.size);
    std.debug.assert(cy + 3 < m.size);
    var dy: i32 = -4;
    while (dy <= 4) : (dy += 1) {
        var dx: i32 = -4;
        while (dx <= 4) : (dx += 1) {
            const x = @as(i32, @intCast(cx)) + dx;
            const y = @as(i32, @intCast(cy)) + dy;
            if (x < 0 or y < 0 or x >= m.size or y >= m.size) continue;
            const d = @max(@abs(dx), @abs(dy));
            put(m, func, @intCast(x), @intCast(y), d != 2 and d != 4);
        }
    }
}

fn align_pattern(m: *Matrix, func: *Matrix, cx: usize, cy: usize) void {
    std.debug.assert(cx >= 2);
    std.debug.assert(cy >= 2);
    std.debug.assert(cx + 2 < m.size);
    std.debug.assert(cy + 2 < m.size);
    for (0..5) |j| for (0..5) |i| {
        const d = @max(@abs(@as(i32, @intCast(i)) - 2), @abs(@as(i32, @intCast(j)) - 2));
        put(m, func, cx + i - 2, cy + j - 2, d != 1);
    };
}

// The non-function modules, read or written two columns at a time from the bottom right,
// zigzagging up and down, skipping the vertical timing column. Calls f(ctx, x, y) for each.
pub fn walk(
    func: *const Matrix,
    ctx: anytype,
    comptime f: fn (@TypeOf(ctx), usize, usize) void,
) void {
    const n: usize = func.size;
    std.debug.assert(n >= 21);
    std.debug.assert(n <= MAX_SIZE);
    var right: usize = n - 1;
    while (right >= 1) {
        if (right == 6) right = 5;
        const upward = (right + 1) & 2 == 0;
        for (0..n) |vert| {
            const y = if (upward) n - 1 - vert else vert;
            for (0..2) |j| {
                const x = right - j;
                if (!func.get(x, y)) f(ctx, x, y);
            }
        }
        if (right < 2) break;
        right -= 2;
    }
    std.debug.assert(func.get(6, 6));
}

test "spec: every block layout sums to its version's codewords, and data fills the rest" {
    for (1..MAX_VERSION + 1) |v| {
        var m: Matrix = .{};
        var func: Matrix = .{};
        draw_functions(@intCast(v), &m, &func);
        var free: usize = 0;
        for (0..func.size) |y| for (0..func.size) |x| {
            if (!func.get(x, y)) free += 1;
        };
        // Whole codewords, plus 0, 3, 4 or 7 remainder bits.
        const left = free - total_codewords(@intCast(v)) * 8;
        try std.testing.expect(left < 8);
        for ([_]Ecl{ .l, .m, .q, .h }) |e| _ = blocks(@intCast(v), e);
    }
}

test "spec: the format and version words match the standard's tables" {
    try std.testing.expectEqual(@as(u15, 0x5412), format_bits(.m, 0));
    try std.testing.expectEqual(@as(u15, 0x77c4), format_bits(.l, 0));
    try std.testing.expectEqual(@as(u15, 0x1689), format_bits(.h, 0));
    try std.testing.expectEqual(@as(u15, 0x083b), format_bits(.h, 7));
    try std.testing.expectEqual(@as(u18, 0x07c94), version_bits(7));
    try std.testing.expectEqual(@as(u18, 0x0a4d3), version_bits(10));
}
