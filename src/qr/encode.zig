// Text into a QR symbol: one byte-mode segment, the smallest version from 1 to 10 that holds
// it at the asked level, and the mask with the lowest penalty (or the one asked for).
const std = @import("std");
const spec = @import("spec.zig");
const rs = @import("rs.zig");

const Matrix = spec.Matrix;
pub const Ecl = spec.Ecl;

pub const Options = struct {
    ecl: Ecl = .m,
    // A fixed mask, for tests that compare against another encoder; null picks the best.
    mask: ?u3 = null,
};

pub const Error = error{TooLong};

// The most bytes `ecl` holds in version 10, the largest this encoder makes.
pub fn capacity(ecl: Ecl) usize {
    const cap = spec.blocks(spec.MAX_VERSION, ecl).data_len();
    const bits = cap * 8 - 4 - count_bits(spec.MAX_VERSION);
    std.debug.assert(bits > 0);
    std.debug.assert(bits / 8 < cap);
    return bits / 8;
}

pub fn encode(text: []const u8, opts: Options, out: *Matrix) Error!void {
    const version = pick_version(text.len, opts.ecl) orelse return error.TooLong;
    var data: [spec.MAX_DATA]u8 = undefined;
    const b = spec.blocks(version, opts.ecl);
    bitstream(text, version, data[0..b.data_len()]);
    var all: [spec.MAX_CODEWORDS]u8 = undefined;
    interleave(data[0..b.data_len()], b, all[0..b.total()]);
    var func: Matrix = .{};
    spec.draw_functions(version, out, &func);
    var w = Writer{ .m = out, .bytes = all[0..b.total()] };
    spec.walk(&func, &w, Writer.put);
    std.debug.assert(w.i >= b.total() * 8);
    const mask = opts.mask orelse best_mask(out, &func, opts.ecl);
    apply_mask(out, &func, mask);
    draw_format(out, opts.ecl, mask);
    std.debug.assert(out.size == spec.size(version));
}

fn count_bits(version: u8) usize {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= spec.MAX_VERSION);
    return if (version <= 9) 8 else 16;
}

fn pick_version(len: usize, ecl: Ecl) ?u8 {
    std.debug.assert(spec.MAX_VERSION <= 26); // count_bits only knows versions below 27
    var v: u8 = 1;
    while (v <= spec.MAX_VERSION) : (v += 1) {
        const room = spec.blocks(v, ecl).data_len() * 8;
        if (4 + count_bits(v) + 8 * len <= room) return v;
    }
    std.debug.assert(len > capacity(ecl));
    return null;
}

const Bits = struct {
    buf: []u8,
    n: usize = 0,

    fn add(self: *Bits, value: usize, count: usize) void {
        std.debug.assert(count <= 16);
        std.debug.assert(self.n + count <= self.buf.len * 8);
        var i = count;
        while (i > 0) {
            i -= 1;
            const bit: u8 = @intCast((value >> @intCast(i)) & 1);
            self.buf[self.n / 8] |= bit << @intCast(7 - self.n % 8);
            self.n += 1;
        }
    }
};

// Mode, count, bytes, terminator, then the 0xEC 0x11 pad up to the data capacity.
fn bitstream(text: []const u8, version: u8, out: []u8) void {
    std.debug.assert(4 + count_bits(version) + 8 * text.len <= out.len * 8);
    @memset(out, 0);
    var bits = Bits{ .buf = out };
    bits.add(0b0100, 4);
    bits.add(text.len, count_bits(version));
    for (text) |c| bits.add(c, 8);
    bits.add(0, @min(4, out.len * 8 - bits.n));
    bits.n = (bits.n + 7) / 8 * 8;
    var pad: u8 = 0xec;
    var i = bits.n / 8;
    while (i < out.len) : (i += 1) {
        out[i] = pad;
        pad ^= 0xec ^ 0x11;
    }
    std.debug.assert(bits.n <= out.len * 8);
}

// Splits the data into its blocks, adds each block's check bytes, and interleaves them:
// every block's first data byte, then every block's second, and so on, then the checks.
fn interleave(data: []const u8, b: spec.Blocks, out: []u8) void {
    std.debug.assert(data.len == b.data_len());
    std.debug.assert(out.len == b.total());
    var ecs: [8][rs.MAX_EC]u8 = undefined; // up to version 10 a level has at most 8 blocks
    std.debug.assert(b.count() <= ecs.len);
    var o: usize = 0;
    for (0..b.d1 + 1) |i| {
        var start: usize = 0;
        for (0..b.count()) |k| {
            const len: usize = if (k < b.g1) b.d1 else b.d1 + 1;
            if (i == 0) rs.encode(data[start .. start + len], ecs[k][0..b.ec]);
            if (i < len) {
                out[o] = data[start + i];
                o += 1;
            }
            start += len;
        }
    }
    for (0..b.ec) |i| for (0..b.count()) |k| {
        out[o] = ecs[k][i];
        o += 1;
    };
    std.debug.assert(o == out.len);
}

const Writer = struct {
    m: *Matrix,
    bytes: []const u8,
    i: usize = 0,

    fn put(self: *Writer, x: usize, y: usize) void {
        std.debug.assert(self.i < self.bytes.len * 8 + 8); // at most 7 remainder bits
        std.debug.assert(x < self.m.size);
        std.debug.assert(y < self.m.size);
        // Past the last codeword come the remainder bits, left light.
        const bit = self.i < self.bytes.len * 8 and
            (self.bytes[self.i / 8] >> @intCast(7 - self.i % 8)) & 1 == 1;
        self.m.set(x, y, bit);
        self.i += 1;
    }
};

pub fn apply_mask(m: *Matrix, func: *const Matrix, mask: u3) void {
    std.debug.assert(m.size == func.size);
    std.debug.assert(m.size >= 21);
    for (0..m.size) |y| for (0..m.size) |x| {
        if (!func.get(x, y) and spec.mask_flips(mask, x, y)) m.set(x, y, !m.get(x, y));
    };
}

fn draw_format(m: *Matrix, ecl: Ecl, mask: u3) void {
    const bits = spec.format_bits(ecl, mask);
    std.debug.assert(m.size >= 21);
    for (0..15) |i| {
        const bit = (bits >> @intCast(i)) & 1 == 1;
        const p = spec.format_pos_a(i);
        const q = spec.format_pos_b(i, m.size);
        m.set(p[0], p[1], bit);
        m.set(q[0], q[1], bit);
    }
    std.debug.assert(m.get(8, m.size - 8)); // the dark module is not a format bit
}

fn best_mask(m: *Matrix, func: *const Matrix, ecl: Ecl) u3 {
    std.debug.assert(m.size == func.size);
    var best: u3 = 0;
    var best_score: usize = std.math.maxInt(usize);
    for (0..8) |i| {
        const mask: u3 = @intCast(i);
        apply_mask(m, func, mask);
        draw_format(m, ecl, mask);
        const s = penalty(m);
        if (s < best_score) {
            best_score = s;
            best = mask;
        }
        apply_mask(m, func, mask); // a mask is its own inverse
    }
    std.debug.assert(best_score < std.math.maxInt(usize));
    return best;
}

// The standard's four penalty rules: long runs, 2x2 blocks, finder-like runs, and how far
// the dark share strays from half.
fn penalty(m: *const Matrix) usize {
    const n: usize = m.size;
    std.debug.assert(n >= 21);
    var score: usize = 0;
    var dark: usize = 0;
    for (0..n) |a| {
        score += line_penalty(m, a, true) + line_penalty(m, a, false);
        for (0..n) |b| {
            if (m.get(b, a)) dark += 1;
            if (a + 1 < n and b + 1 < n) {
                const c = m.get(b, a);
                const same = c == m.get(b + 1, a) and c == m.get(b, a + 1);
                if (same and c == m.get(b + 1, a + 1)) score += 3;
            }
        }
    }
    const total = n * n;
    const off = if (dark * 20 > total * 10) dark * 20 - total * 10 else total * 10 - dark * 20;
    score += ((off + total - 1) / total -| 1) * 10;
    std.debug.assert(dark <= total);
    return score;
}

fn line_penalty(m: *const Matrix, a: usize, row: bool) usize {
    const n: usize = m.size;
    std.debug.assert(a < n);
    var score: usize = 0;
    var run: usize = 0;
    var prev = false;
    var window: u11 = 0; // the last 11 modules, newest in bit 0
    // The line with four light quiet-zone modules on each side, so a finder-like run counts
    // the same at either end.
    for (0..n + 8) |p| {
        const inside = p >= 4 and p < n + 4;
        const v = inside and (if (row) m.get(p - 4, a) else m.get(a, p - 4));
        if (inside) {
            if (p > 4 and v == prev) run += 1 else {
                if (run >= 5) score += run - 2;
                run = 1;
            }
            prev = v;
        }
        window = (window << 1) | @intFromBool(v);
        if (p >= 10 and (window == 0b00001011101 or window == 0b10111010000)) score += 40;
    }
    if (run >= 5) score += run - 2;
    std.debug.assert(score < 100_000);
    return score;
}

test "encode: a finder-like run costs the same at either end of a line" {
    var m: Matrix = .{ .size = 21 };
    const pattern = [_]bool{ true, false, true, true, true, false, true };
    for (pattern, 0..) |v, i| {
        m.set(i, 0, v); // row 0 starts with it
        m.set(20 - i, 1, v); // row 1 ends with it, mirrored
    }
    try std.testing.expectEqual(line_penalty(&m, 0, true), line_penalty(&m, 1, true));
    try std.testing.expect(line_penalty(&m, 0, true) >= 40);
}

test "encode: the smallest version that fits is picked, and too much text is refused" {
    var m: Matrix = .{};
    try encode("hello", .{}, &m);
    try std.testing.expectEqual(@as(u8, 21), m.size);
    var big: [300]u8 = @splat('a');
    try encode(big[0..capacity(.m)], .{}, &m);
    try std.testing.expectEqual(@as(u8, 57), m.size);
    try std.testing.expectError(error.TooLong, encode(big[0 .. capacity(.m) + 1], .{}, &m));
}
