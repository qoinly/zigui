const std = @import("std");

// A tiny PNG decoder (no external deps). Produces 8-bit RGBA. Supports the common
// non-interlaced 8-bit color types (grayscale, RGB, palette, gray+alpha, RGBA) with
// tRNS transparency; interlaced and 16-bit PNGs are reported Unsupported for now.

pub const Rgba = @import("pixels.zig").Rgba;

pub const Error = error{ InvalidPng, Unsupported } || std.mem.Allocator.Error;

const signature = "\x89PNG\r\n\x1a\n";

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Rgba {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], signature)) return error.InvalidPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var palette: []const u8 = &.{}; // RGB triples
    var trns: []const u8 = &.{}; // per-palette alpha, or a single transparent color
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var i: usize = 8;
    while (i + 8 <= bytes.len) {
        const len = readU32(bytes[i..][0..4]);
        const kind = bytes[i + 4 ..][0..4];
        i += 8;
        if (len > bytes.len - i or bytes.len - i - len < 4) return error.InvalidPng;
        const data = bytes[i..][0..len];
        i += len + 4; // skip the trailing CRC
        if (eq(kind, "IHDR")) {
            if (len < 13) return error.InvalidPng;
            width = readU32(data[0..4]);
            height = readU32(data[4..8]);
            bit_depth = data[8];
            color_type = data[9];
            interlace = data[12];
        } else if (eq(kind, "PLTE")) {
            palette = data;
        } else if (eq(kind, "tRNS")) {
            trns = data;
        } else if (eq(kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (eq(kind, "IEND")) {
            break;
        }
    }

    if (width == 0 or height == 0 or width > 1 << 16 or height > 1 << 16) return error.InvalidPng;
    if (interlace != 0) return error.Unsupported;
    if (bit_depth != 8) return error.Unsupported;
    const channels: u32 = switch (color_type) {
        0 => 1, // grayscale
        2 => 3, // rgb
        3 => 1, // palette index
        4 => 2, // gray + alpha
        6 => 4, // rgba
        else => return error.Unsupported,
    };

    const stride = width * channels;
    const raw_len = (stride + 1) * height; // each scanline is prefixed with a filter byte

    var in: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&in, .zlib, &window);
    const raw = dec.reader.allocRemaining(gpa, .limited(raw_len + 64)) catch return error.InvalidPng;
    defer gpa.free(raw);
    if (raw.len < raw_len) return error.InvalidPng;

    const rows = try gpa.alloc(u8, stride * height);
    defer gpa.free(rows);
    try unfilter(raw, rows, height, stride, channels);

    const out = try gpa.alloc(u8, width * height * 4);
    errdefer gpa.free(out);
    try expand_rgba(rows, out, width, height, color_type, palette, trns);
    return .{ .width = width, .height = height, .pixels = out };
}

// Reverse the per-scanline PNG filters into contiguous unfiltered rows.
fn unfilter(raw: []const u8, out: []u8, height: u32, stride: u32, channels: u32) Error!void {
    const bpp = channels; // 8-bit: bytes per pixel == channels
    var y: u32 = 0;
    var src: usize = 0;
    while (y < height) : (y += 1) {
        const filter = raw[src];
        src += 1;
        const row = out[y * stride ..][0..stride];
        const prev: ?[]const u8 = if (y == 0) null else out[(y - 1) * stride ..][0..stride];
        var x: u32 = 0;
        while (x < stride) : (x += 1) {
            const cur = raw[src + x];
            const a: u32 = if (x >= bpp) row[x - bpp] else 0; // left
            const b: u32 = if (prev) |p| p[x] else 0; // up
            const c: u32 = if (prev != null and x >= bpp) prev.?[x - bpp] else 0; // up-left
            row[x] = switch (filter) {
                0 => cur,
                1 => cur +% @as(u8, @truncate(a)),
                2 => cur +% @as(u8, @truncate(b)),
                3 => cur +% @as(u8, @truncate((a + b) / 2)),
                4 => cur +% @as(u8, @truncate(paeth(a, b, c))),
                else => return error.InvalidPng,
            };
        }
        src += stride;
    }
}

fn paeth(a: u32, b: u32, c: u32) u32 {
    const p = @as(i32, @intCast(a)) + @as(i32, @intCast(b)) - @as(i32, @intCast(c));
    const pa = @abs(p - @as(i32, @intCast(a)));
    const pb = @abs(p - @as(i32, @intCast(b)));
    const pc = @abs(p - @as(i32, @intCast(c)));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn expand_rgba(rows: []const u8, out: []u8, width: u32, height: u32, color_type: u8, palette: []const u8, trns: []const u8) Error!void {
    const n = width * height;
    switch (color_type) {
        6 => @memcpy(out, rows[0 .. n * 4]), // already RGBA
        2 => { // RGB -> RGBA
            var p: usize = 0;
            while (p < n) : (p += 1) {
                out[p * 4 + 0] = rows[p * 3 + 0];
                out[p * 4 + 1] = rows[p * 3 + 1];
                out[p * 4 + 2] = rows[p * 3 + 2];
                out[p * 4 + 3] = 255;
            }
        },
        0 => { // grayscale -> RGBA
            var p: usize = 0;
            while (p < n) : (p += 1) {
                const g = rows[p];
                out[p * 4 + 0] = g;
                out[p * 4 + 1] = g;
                out[p * 4 + 2] = g;
                out[p * 4 + 3] = 255;
            }
        },
        4 => { // gray + alpha -> RGBA
            var p: usize = 0;
            while (p < n) : (p += 1) {
                const g = rows[p * 2];
                out[p * 4 + 0] = g;
                out[p * 4 + 1] = g;
                out[p * 4 + 2] = g;
                out[p * 4 + 3] = rows[p * 2 + 1];
            }
        },
        3 => { // palette index -> RGBA
            if (palette.len < 3) return error.InvalidPng;
            var p: usize = 0;
            while (p < n) : (p += 1) {
                const idx: usize = rows[p];
                if (idx * 3 + 2 >= palette.len) return error.InvalidPng;
                out[p * 4 + 0] = palette[idx * 3 + 0];
                out[p * 4 + 1] = palette[idx * 3 + 1];
                out[p * 4 + 2] = palette[idx * 3 + 2];
                out[p * 4 + 3] = if (idx < trns.len) trns[idx] else 255;
            }
        },
        else => return error.Unsupported,
    }
}

fn readU32(b: *const [4]u8) u32 {
    return std.mem.readInt(u32, b, .big);
}
fn eq(a: *const [4]u8, comptime b: *const [4:0]u8) bool {
    return std.mem.eql(u8, a, b);
}

const chunks_max: u32 = 65536;
const dim_max: u32 = 16384;
const pixels_max: u64 = 32 * 1024 * 1024; // an 8K screen, or two 4K ones

pub fn fits(width: u64, height: u64) bool {
    if (width == 0 or width > dim_max) return false;
    if (height == 0 or height > dim_max) return false;
    return width * height <= pixels_max;
}

pub const Info = struct { len: usize, width: u32, height: u32 };

/// Finds where the PNG at the start of `bytes` ends, and its size, from the chunk headers alone,
/// before anything is unpacked: a small file can claim gigabytes.
pub fn inspect(bytes: []const u8) ?Info {
    if (bytes.len < 8 + 25 + 12) return null;
    if (!std.mem.eql(u8, bytes[0..8], signature)) return null;
    if (readU32(bytes[8..12]) != 13 or !eq(bytes[12..16], "IHDR")) return null;
    const width = readU32(bytes[16..20]);
    const height = readU32(bytes[20..24]);
    if (!fits(width, height)) return null;
    var i: usize = 8 + 25;
    for (0..chunks_max) |_| {
        if (bytes.len - i < 12) return null;
        const len: usize = readU32(bytes[i..][0..4]);
        const kind = bytes[i + 4 ..][0..4];
        if (bytes.len - i - 12 < len) return null;
        i += 12 + len;
        std.debug.assert(i <= bytes.len);
        // decode() keeps the last header it meets, so a second one could hide a larger size.
        if (eq(kind, "IHDR")) return null;
        if (eq(kind, "IEND")) {
            return if (len == 0) .{ .len = i, .width = width, .height = height } else null;
        }
    }
    return null;
}

/// Writes RGBA rows as a PNG into a fixed buffer; error.WriteFailed means it does not fit.
/// About 350 KiB, so it belongs on the heap, and it points into itself, so it must not move.
pub const RowWriter = struct {
    out: std.Io.Writer,
    deflate: flate.Compress,
    window: [flate.max_window_len]u8,
    above: [dim_max * 4]u8, // the last row, which the next one is written against
    row_len: usize,
    rows_left: u32,

    const flate = std.compress.flate;
    const idat_at = 8 + 25;

    pub fn init(self: *RowWriter, buf: []u8, width: u32, height: u32) std.Io.Writer.Error!void {
        std.debug.assert(fits(width, height));
        self.out = .fixed(buf);
        self.row_len = @as(usize, width) * 4;
        self.rows_left = height;
        @memset(self.above[0..self.row_len], 0);
        var ihdr: [13]u8 = @splat(0);
        std.mem.writeInt(u32, ihdr[0..4], width, .big);
        std.mem.writeInt(u32, ihdr[4..8], height, .big);
        ihdr[8] = 8;
        ihdr[9] = 6;
        try self.out.writeAll(signature);
        try self.begin_chunk("IHDR", ihdr.len);
        try self.out.writeAll(&ihdr);
        try self.end_chunk(8);
        try self.begin_chunk("IDAT", 0);
        // The fastest level: a 4K screenshot must not hold up the frame.
        self.deflate = try .init(&self.out, &self.window, .zlib, .fastest);
    }

    /// Leaves `rgba` changed. Every row gets the "up" filter: for photos it is smaller and no
    /// slower than none, and choosing one per row would cost more than it saves.
    pub fn write_row(self: *RowWriter, rgba: []u8) std.Io.Writer.Error!void {
        std.debug.assert(rgba.len == self.row_len);
        std.debug.assert(self.rows_left > 0);
        self.rows_left -= 1;
        for (rgba, self.above[0..rgba.len]) |*byte, *above| {
            const value = byte.*;
            byte.* = value -% above.*;
            above.* = value;
        }
        try self.deflate.writer.writeByte(2);
        try self.deflate.writer.writeAll(rgba);
    }

    pub fn finish(self: *RowWriter) std.Io.Writer.Error![]const u8 {
        std.debug.assert(self.rows_left == 0);
        try self.deflate.finish();
        const len = self.out.end - idat_at - 8;
        if (len > std.math.maxInt(u32)) return error.WriteFailed;
        std.mem.writeInt(u32, self.out.buffer[idat_at..][0..4], @intCast(len), .big);
        try self.end_chunk(idat_at);
        const iend_at = self.out.end;
        try self.begin_chunk("IEND", 0);
        try self.end_chunk(iend_at);
        std.debug.assert(self.out.end > iend_at);
        return self.out.buffered();
    }

    fn begin_chunk(self: *RowWriter, kind: *const [4]u8, len: u32) std.Io.Writer.Error!void {
        try self.out.writeInt(u32, len, .big);
        try self.out.writeAll(kind);
    }

    fn end_chunk(self: *RowWriter, start: usize) std.Io.Writer.Error!void {
        std.debug.assert(start + 8 <= self.out.end);
        const crc = std.hash.Crc32.hash(self.out.buffer[start + 4 .. self.out.end]);
        try self.out.writeInt(u32, crc, .big);
    }
};

const testing = std.testing;

fn encode_for_test(buf: []u8, width: u32, height: u32, rgba: []const u8) ![]const u8 {
    const rows = try testing.allocator.create(RowWriter);
    defer testing.allocator.destroy(rows);
    try rows.init(buf, width, height);
    const row = try testing.allocator.alloc(u8, width * 4);
    defer testing.allocator.free(row);
    for (0..height) |y| {
        @memcpy(row, rgba[y * width * 4 ..][0 .. width * 4]);
        try rows.write_row(row);
    }
    return rows.finish();
}

test "png: rows written out decode to the same pixels, and a short buffer is an error" {
    const width = 300;
    const height = 200; // more than the compressor's window
    const rgba = try testing.allocator.alloc(u8, width * height * 4);
    defer testing.allocator.free(rgba);
    var prng = std.Random.DefaultPrng.init(1);
    for (rgba, 0..) |*b, i| {
        b.* = if (i < rgba.len / 2) prng.random().int(u8) else @truncate(i / 1200);
    }
    const buf = try testing.allocator.alloc(u8, rgba.len * 2);
    defer testing.allocator.free(buf);
    const enc = try encode_for_test(buf, width, height, rgba);
    try testing.expect(enc.len < rgba.len);
    const img = try decode(testing.allocator, enc);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, width), img.width);
    try testing.expectEqualSlices(u8, rgba, img.pixels);
    for ([_]usize{ 0, 20, 45, 1000, enc.len - 1 }) |short| {
        const got = encode_for_test(buf[0..short], width, height, rgba);
        try testing.expectError(error.WriteFailed, got);
    }
}

test "png: inspect finds the end, and refuses a cut, a second header or too many pixels" {
    const sample = @embedFile("testdata/rgba_2x1.png");
    const padded = sample ++ "tail";
    const info = inspect(padded) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Info{ .len = sample.len, .width = 2, .height = 1 }, info);
    for (0..sample.len) |cut| try testing.expectEqual(@as(?Info, null), inspect(sample[0..cut]));
    const twice = sample[0..33] ++ sample[8..33] ++ sample[33..];
    try testing.expectEqual(@as(?Info, null), inspect(twice));
    var huge = sample.*;
    std.mem.writeInt(u32, huge[16..20], dim_max, .big);
    std.mem.writeInt(u32, huge[20..24], pixels_max / dim_max, .big);
    try testing.expect(inspect(&huge) != null);
    std.mem.writeInt(u32, huge[20..24], pixels_max / dim_max + 1, .big);
    try testing.expectEqual(@as(?Info, null), inspect(&huge));
}

test "png: decode an 8-bit RGB image written by PIL matches the source pixels" {
    // A 3x2 PNG produced by PIL with known pixels (see the generator in the test data).
    const bytes = @embedFile("testdata/rgb_3x2.png");
    const img = try decode(testing.allocator, bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 3), img.width);
    try testing.expectEqual(@as(u32, 2), img.height);
    // pixel (0,0) = red, (1,0) = green, (2,0) = blue, (0,1) = white, opaque.
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.pixels[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, img.pixels[4..8]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, img.pixels[8..12]);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, img.pixels[12..16]);
}

test "png: decode an RGBA image preserves the alpha channel" {
    const img = try decode(testing.allocator, @embedFile("testdata/rgba_2x1.png"));
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), img.width);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.pixels[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 128 }, img.pixels[4..8]);
}
