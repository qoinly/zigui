// A sampled module grid back into its text: format word, unmask, codewords, Reed-Solomon,
// then the segments. The grid comes from a camera, so anything in it may be garbage: every
// count and length is checked against the room it claims, and a bad grid is an error.
const std = @import("std");
const spec = @import("spec.zig");
const rs = @import("rs.zig");
const encode = @import("encode.zig");

const Matrix = spec.Matrix;

// The longest text any symbol up to version 10 holds: numeric mode at 10-L, three digits
// in 10 bits. A buffer this long never fails a read for room.
pub const MAX_TEXT = max_text: {
    const bits = spec.MAX_DATA * 8 - 4 - 12; // mode and the 12-bit numeric count
    const tail = bits % 10;
    break :max_text bits / 10 * 3 + @as(usize, if (tail >= 7) 2 else if (tail >= 4) 1 else 0);
};

pub const Error = error{ BadSize, BadFormat, BadVersion, TooManyErrors, BadData, OutOfSpace };

// The text, written into `out`. Byte segments are copied as they are (an ECI header is
// skipped); numeric and alphanumeric ones become their ASCII characters.
pub fn read(grid: *const Matrix, out: []u8) Error![]u8 {
    const n = grid.size;
    if (n < 21 or n > spec.MAX_SIZE or (n - 17) % 4 != 0) return error.BadSize;
    const version: u8 = (n - 17) / 4;
    if (version >= 7 and read_version(grid) != version) return error.BadVersion;
    const format = read_format(grid) orelse return error.BadFormat;
    var m = grid.*;
    var func: Matrix = .{};
    var scratch: Matrix = .{};
    spec.draw_functions(version, &scratch, &func);
    encode.apply_mask(&m, &func, format.mask);
    const b = spec.blocks(version, format.ecl);
    var raw: [spec.MAX_CODEWORDS]u8 = @splat(0);
    var r = Reader{ .m = &m, .bytes = raw[0..b.total()] };
    spec.walk(&func, &r, Reader.take);
    var data: [spec.MAX_DATA]u8 = undefined;
    try deinterleave(raw[0..b.total()], b, data[0..b.data_len()]);
    const text = try segments(data[0..b.data_len()], version, out);
    std.debug.assert(text.len <= out.len);
    std.debug.assert(r.i == b.total() * 8);
    return text;
}

const Format = struct { ecl: spec.Ecl, mask: u3 };

// The valid format word nearest either copy, if within 3 bits (the BCH code fixes 3).
fn read_format(m: *const Matrix) ?Format {
    std.debug.assert(m.size >= 21);
    var a: u32 = 0;
    var b: u32 = 0;
    for (0..15) |i| {
        const p = spec.format_pos_a(i);
        const q = spec.format_pos_b(i, m.size);
        a |= @as(u32, @intFromBool(m.get(p[0], p[1]))) << @intCast(i);
        b |= @as(u32, @intFromBool(m.get(q[0], q[1]))) << @intCast(i);
    }
    var best: ?Format = null;
    var best_d: u32 = 4;
    for (0..32) |i| {
        const f = Format{ .ecl = @fromBackingInt(@intCast(i >> 3)), .mask = @intCast(i & 7) };
        const w = spec.format_bits(f.ecl, f.mask);
        const d = @min(@popCount(a ^ w), @popCount(b ^ w));
        if (d < best_d) {
            best_d = d;
            best = f;
        }
    }
    std.debug.assert(best == null or best_d <= 3);
    return best;
}

// The version both 18-bit blocks agree on most, within 3 bits; 0 when neither is close.
fn read_version(m: *const Matrix) u8 {
    std.debug.assert(m.size >= 45);
    var a: u32 = 0;
    var b: u32 = 0;
    for (0..18) |i| {
        const p = spec.version_pos(i, m.size);
        a |= @as(u32, @intFromBool(m.get(p[0], p[1]))) << @intCast(i);
        b |= @as(u32, @intFromBool(m.get(p[1], p[0]))) << @intCast(i);
    }
    var best: u8 = 0;
    var best_d: u32 = 4;
    var v: u8 = 7;
    while (v <= 40) : (v += 1) {
        const w = spec.version_bits(v);
        const d = @min(@popCount(a ^ w), @popCount(b ^ w));
        if (d < best_d) {
            best_d = d;
            best = v;
        }
    }
    std.debug.assert(best == 0 or best >= 7);
    return best;
}

const Reader = struct {
    m: *const Matrix,
    bytes: []u8,
    i: usize = 0,

    fn take(self: *Reader, x: usize, y: usize) void {
        std.debug.assert(x < self.m.size);
        std.debug.assert(y < self.m.size);
        if (self.i >= self.bytes.len * 8) return; // the remainder bits
        std.debug.assert(self.bytes.len <= spec.MAX_CODEWORDS);
        if (self.m.get(x, y)) self.bytes[self.i / 8] |= @as(u8, 0x80) >> @intCast(self.i % 8);
        self.i += 1;
    }
};

// Undoes the interleave, corrects each block and gathers the data bytes in order.
fn deinterleave(raw: []const u8, b: spec.Blocks, out: []u8) Error!void {
    std.debug.assert(raw.len == b.total());
    std.debug.assert(out.len == b.data_len());
    const count = b.count();
    var block: [rs.MAX_BLOCK]u8 = undefined;
    var start: usize = 0;
    for (0..count) |k| {
        const len: usize = if (k < b.g1) b.d1 else b.d1 + 1;
        for (0..len) |i| {
            // The short blocks have no byte at index d1, so those slots go to the long ones.
            const at = if (i < b.d1) i * count + k else b.d1 * count + (k - b.g1);
            block[i] = raw[at];
        }
        for (0..b.ec) |i| block[len + i] = raw[b.data_len() + i * count + k];
        _ = rs.correct(block[0 .. len + b.ec], b.ec) catch return error.TooManyErrors;
        @memcpy(out[start .. start + len], block[0..len]);
        start += len;
    }
    std.debug.assert(start == out.len);
}

const Bits = struct {
    buf: []const u8,
    n: usize = 0,

    fn left(self: *const Bits) usize {
        return self.buf.len * 8 - self.n;
    }
    fn get(self: *Bits, count: usize) Error!u32 {
        std.debug.assert(count <= 16);
        std.debug.assert(self.n <= self.buf.len * 8);
        if (count > self.left()) return error.BadData;
        var v: u32 = 0;
        for (0..count) |_| {
            v = (v << 1) | ((self.buf[self.n / 8] >> @intCast(7 - self.n % 8)) & 1);
            self.n += 1;
        }
        return v;
    }
};

const alnum = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";

fn segments(data: []const u8, version: u8, out: []u8) Error![]u8 {
    std.debug.assert(version >= 1);
    std.debug.assert(version <= spec.MAX_VERSION);
    std.debug.assert(data.len <= spec.MAX_DATA);
    var bits = Bits{ .buf = data };
    var o: usize = 0;
    const big = version >= 10;
    while (bits.left() >= 4) {
        const mode = try bits.get(4);
        switch (mode) {
            0 => break,
            0b0100 => o = try byte_seg(&bits, if (big) 16 else 8, out, o),
            0b0010 => o = try alnum_seg(&bits, if (big) 11 else 9, out, o),
            0b0001 => o = try numeric_seg(&bits, if (big) 12 else 10, out, o),
            0b0111 => try skip_eci(&bits),
            else => return error.BadData, // kanji, structured append, FNC1: not ours
        }
    }
    std.debug.assert(o <= out.len);
    return out[0..o];
}

fn byte_seg(bits: *Bits, count_bits: usize, out: []u8, o: usize) Error!usize {
    const count = try bits.get(count_bits);
    if (o + count > out.len) return error.OutOfSpace;
    std.debug.assert(count_bits == 8 or count_bits == 16);
    for (0..count) |i| out[o + i] = @intCast(try bits.get(8));
    std.debug.assert(o + count <= out.len);
    return o + count;
}

fn alnum_seg(bits: *Bits, count_bits: usize, out: []u8, o: usize) Error!usize {
    std.debug.assert(count_bits == 9 or count_bits == 11);
    std.debug.assert(o <= out.len);
    const count = try bits.get(count_bits);
    if (o + count > out.len) return error.OutOfSpace;
    var i: usize = 0;
    while (i + 1 < count) : (i += 2) {
        const v = try bits.get(11);
        if (v >= 45 * 45) return error.BadData;
        out[o + i] = alnum[v / 45];
        out[o + i + 1] = alnum[v % 45];
    }
    if (i < count) {
        const v = try bits.get(6);
        if (v >= 45) return error.BadData;
        out[o + i] = alnum[v];
    }
    return o + count;
}

fn numeric_seg(bits: *Bits, count_bits: usize, out: []u8, o: usize) Error!usize {
    std.debug.assert(count_bits == 10 or count_bits == 12);
    std.debug.assert(o <= out.len);
    const count = try bits.get(count_bits);
    if (o + count > out.len) return error.OutOfSpace;
    var i: usize = 0;
    while (i < count) {
        const take: usize = @min(3, count - i);
        const widths = [4]usize{ 0, 4, 7, 10 };
        const limits = [4]u32{ 1, 10, 100, 1000 };
        const v = try bits.get(widths[take]);
        if (v >= limits[take]) return error.BadData;
        var d = take;
        var x = v;
        while (d > 0) : (x /= 10) {
            d -= 1;
            out[o + i + d] = '0' + @as(u8, @intCast(x % 10));
        }
        i += take;
    }
    return o + count;
}

// An ECI designator is 1, 2 or 3 bytes, told apart by its leading bits.
fn skip_eci(bits: *Bits) Error!void {
    std.debug.assert(bits.n >= 4); // the mode came first
    const first = try bits.get(8);
    std.debug.assert(bits.n >= 12); // the mode and the designator's first byte
    if (first & 0x80 == 0) return;
    if (first & 0xc0 == 0x80) {
        _ = try bits.get(8);
        return;
    }
    if (first & 0xe0 == 0xc0) {
        _ = try bits.get(16);
        return;
    }
    return error.BadData;
}

test "read: whatever the encoder writes reads back, at every level and many sizes" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for ([_]spec.Ecl{ .l, .m, .q, .h }) |ecl| {
        var len: usize = 0;
        while (len <= encode.capacity(ecl)) : (len += 1 + len / 4) {
            var text: [300]u8 = undefined;
            r.bytes(text[0..len]);
            var m: Matrix = .{};
            try encode.encode(text[0..len], .{ .ecl = ecl }, &m);
            var out: [300]u8 = undefined;
            try std.testing.expectEqualSlices(u8, text[0..len], try read(&m, &out));
        }
    }
}

test "read: flipped modules up to what the level corrects still read" {
    var m: Matrix = .{};
    const text = "dover:join:AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdEfGhIjKlMnOpQr";
    try encode.encode(text, .{ .ecl = .m }, &m);
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    // Flip a handful of modules in the lower right, away from the format words.
    for (0..6) |_| {
        const x = m.size / 2 + r.uintLessThan(usize, m.size / 2 - 9);
        const y = m.size / 2 + r.uintLessThan(usize, m.size / 2 - 9);
        m.set(x, y, !m.get(x, y));
    }
    var out: [300]u8 = undefined;
    try std.testing.expectEqualStrings(text, try read(&m, &out));
}

test "read: numeric and alphanumeric segments from another encoder read as text" {
    // python-qrcode at version 1-M: one alphanumeric segment (mask 2), one numeric (mask 5).
    const alpha = [_][]const u8{
        "111111100101001111111", "100000100000001000001", "101110101000001011101",
        "101110101010101011101", "101110101111101011101", "100000101100101000001",
        "111111101010101111111", "000000001111100000000", "101111100010101111100",
        "011101001000111101111", "100111100111010001001", "110110000010001100000",
        "100010101111001000100", "000000001100100001011", "111111100100100011101",
        "100000101100001100100", "101110101000011001101", "101110101100111101100",
        "101110101000000011000", "100000100111110000101", "111111101101100010000",
    };
    const numeric = [_][]const u8{
        "111111100010001111111", "100000101000001000001", "101110101101001011101",
        "101110101010101011101", "101110100011101011101", "100000100110101000001",
        "111111101010101111111", "000000001111100000000", "100000101010111001110",
        "111000001100101011101", "010101110011010011111", "111011011010000011100",
        "011101110100001001011", "000000001001111001100", "111111100100101100010",
        "100000100001110010010", "101110100000100110000", "101110100110100001100",
        "101110100100001011011", "100000100010000101010", "111111101001010100000",
    };
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("HELLO WORLD 12345", try read(&grid_of(&alpha), &out));
    try std.testing.expectEqualStrings("0123456789012", try read(&grid_of(&numeric), &out));
}

fn grid_of(rows: []const []const u8) Matrix {
    var m: Matrix = .{ .size = @intCast(rows.len) };
    std.debug.assert(rows.len <= spec.MAX_SIZE);
    for (rows, 0..) |row, y| for (row, 0..) |c, x| m.set(x, y, c == '1');
    std.debug.assert(m.size >= 21);
    return m;
}

test "read: text longer than the caller's buffer is refused, not overrun" {
    var m: Matrix = .{};
    try encode.encode("hello, world", .{}, &m);
    var short: [5]u8 = undefined;
    try std.testing.expectError(error.OutOfSpace, read(&m, &short));
    const alpha = [_][]const u8{
        "111111100101001111111", "100000100000001000001", "101110101000001011101",
        "101110101010101011101", "101110101111101011101", "100000101100101000001",
        "111111101010101111111", "000000001111100000000", "101111100010101111100",
        "011101001000111101111", "100111100111010001001", "110110000010001100000",
        "100010101111001000100", "000000001100100001011", "111111100100100011101",
        "100000101100001100100", "101110101000011001101", "101110101100111101100",
        "101110101000000011000", "100000100111110000101", "111111101101100010000",
    };
    try std.testing.expectError(error.OutOfSpace, read(&grid_of(&alpha), &short));
    const numeric = [_][]const u8{
        "111111100010001111111", "100000101000001000001", "101110101101001011101",
        "101110101010101011101", "101110100011101011101", "100000100110101000001",
        "111111101010101111111", "000000001111100000000", "100000101010111001110",
        "111000001100101011101", "010101110011010011111", "111011011010000011100",
        "011101110100001001011", "000000001001111001100", "111111100100101100010",
        "100000100001110010010", "101110100000100110000", "101110100110100001100",
        "101110100100001011011", "100000100010000101010", "111111101001010100000",
    };
    try std.testing.expectError(error.OutOfSpace, read(&grid_of(&numeric), &short));
}

test "read: random grids never panic, and almost never read" {
    var prng = std.Random.DefaultPrng.init(0xbad);
    const r = prng.random();
    var hits: usize = 0;
    for (0..3000) |i| {
        var m: Matrix = .{ .size = @intCast(17 + 4 * (1 + i % spec.MAX_VERSION)) };
        if (i % 7 == 0) m.size = r.int(u8) % (spec.MAX_SIZE + 1); // any size at all
        for (&m.dark) |*d| d.* = r.boolean();
        var out: [16]u8 = undefined; // small on purpose: a long read must not overrun it
        if (read(&m, &out)) |_| hits += 1 else |_| {}
    }
    try std.testing.expect(hits < 10);
}

test "read: the longest text is 10-L numeric, 652 digits" {
    try std.testing.expectEqual(@as(usize, 652), MAX_TEXT);
    try std.testing.expect(MAX_TEXT > encode.capacity(.l)); // more than byte mode holds
}
