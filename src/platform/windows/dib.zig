// Pure Zig conversion between clipboard bitmaps (CF_DIB, CF_DIBV5) and PNG.
const std = @import("std");
const png = @import("../../image/png.zig");

const header_len_min: usize = 40;
const bi_rgb: u32 = 0;
const bi_bitfields: u32 = 3;
const masks_at: usize = 40;
const masks_len: usize = 12;

const Bitmap = struct {
    width: u32,
    height: u32,
    top_down: bool,
    bits: u16,
    r_mask: u32,
    g_mask: u32,
    b_mask: u32,
    a_mask: u32,
    palette: []const u8, // 4 bytes per color: blue, green, red, unused
    stride: usize,
    pixels: []const u8,

    fn row(bitmap: *const Bitmap, y: usize) []const u8 {
        std.debug.assert(y < bitmap.height);
        std.debug.assert(bitmap.pixels.len == bitmap.stride * bitmap.height);
        const from_top = if (bitmap.top_down) y else bitmap.height - 1 - y;
        return bitmap.pixels[from_top * bitmap.stride ..][0..bitmap.stride];
    }
};

fn read_u32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn parse(dib: []const u8) ?Bitmap {
    if (dib.len < header_len_min) return null;
    const header_len: usize = read_u32(dib, 0);
    if (header_len < header_len_min or header_len > dib.len) return null;
    const width: i32 = @bitCast(read_u32(dib, 4));
    const height: i32 = @bitCast(read_u32(dib, 8));
    if (width <= 0 or !png.fits(@abs(width), @abs(height))) return null;
    const bits = std.mem.readInt(u16, dib[14..16], .little);
    var bitmap: Bitmap = .{
        .width = @abs(width),
        .height = @abs(height),
        .top_down = height < 0,
        .bits = bits,
        .r_mask = 0x00FF_0000,
        .g_mask = 0x0000_FF00,
        .b_mask = 0x0000_00FF,
        .a_mask = if (bits == 32) 0xFF00_0000 else 0,
        .palette = &.{},
        .stride = (@as(usize, @abs(width)) * bits + 31) / 32 * 4,
        .pixels = &.{},
    };
    switch (bits) {
        1, 4, 8, 24, 32 => {},
        16 => {
            bitmap.r_mask = 0x7C00;
            bitmap.g_mask = 0x03E0;
            bitmap.b_mask = 0x001F;
        },
        else => return null,
    }
    const pixels_len = bitmap.stride * bitmap.height;
    var at = header_len;
    const compression = read_u32(dib, 16);
    if (compression == bi_bitfields) {
        at = read_masks(&bitmap, dib, header_len, pixels_len) orelse return null;
    } else if (compression != bi_rgb) return null;
    const colors_used: usize = read_u32(dib, 32);
    if (colors_used > 256) return null;
    const whole_palette = colors_used == 0 and bits <= 8;
    const colors = if (whole_palette) @as(usize, 1) << @intCast(bits) else colors_used;
    if (dib.len - at < colors * 4) return null;
    bitmap.palette = dib[at..][0 .. colors * 4];
    at += colors * 4;
    if (dib.len - at < pixels_len) return null;
    bitmap.pixels = dib[at..][0..pixels_len];
    return bitmap;
}

// Reads the channel masks and returns where the header ends. They sit at the same offset whether
// they follow the oldest header or are fields of a newer one.
fn read_masks(bitmap: *Bitmap, dib: []const u8, header_len: usize, pixels_len: usize) ?usize {
    std.debug.assert(header_len >= header_len_min);
    std.debug.assert(header_len <= dib.len);
    if (bitmap.bits != 16 and bitmap.bits != 32) return null;
    if (dib.len < masks_at + masks_len) return null;
    bitmap.r_mask = read_u32(dib, masks_at);
    bitmap.g_mask = read_u32(dib, masks_at + 4);
    bitmap.b_mask = read_u32(dib, masks_at + 8);
    bitmap.a_mask = if (header_len >= 56) read_u32(dib, 52) else 0;
    if (header_len == header_len_min) return masks_at + masks_len;
    if (header_len < masks_at + masks_len) return null;
    // Windows builds a V5 bitmap out of a plain one by swapping the header, and leaves the
    // plain one's masks in front of the pixels.
    const rest = dib[header_len..];
    if (rest.len < masks_len + pixels_len) return header_len;
    const repeated = std.mem.eql(u8, rest[0..masks_len], dib[masks_at..][0..masks_len]);
    return if (repeated) header_len + masks_len else header_len;
}

fn pixel_at(bitmap: *const Bitmap, row: []const u8, x: usize) u32 {
    std.debug.assert(x < bitmap.width);
    std.debug.assert(row.len == bitmap.stride);
    switch (bitmap.bits) {
        16 => return std.mem.readInt(u16, row[x * 2 ..][0..2], .little),
        24 => return std.mem.readInt(u24, row[x * 3 ..][0..3], .little),
        32 => return read_u32(row, x * 4),
        else => |bits| {
            const bit = x * bits;
            const byte = row[bit / 8];
            const index_max = (@as(usize, 1) << @intCast(bits)) - 1;
            const at = ((byte >> @intCast(8 - bits - bit % 8)) & index_max) * 4;
            return if (at < bitmap.palette.len) read_u32(bitmap.palette, at) else 0;
        },
    }
}

fn channel(pixel: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const value_max = mask >> shift;
    const value = (pixel & mask) >> shift;
    std.debug.assert(value_max > 0);
    std.debug.assert(value <= value_max);
    if (value_max == 255) return @intCast(value);
    return @intCast(@as(u64, value) * 255 / value_max);
}

// Many apps leave the alpha bytes of an opaque bitmap at zero.
fn has_alpha(bitmap: *const Bitmap) bool {
    std.debug.assert(bitmap.pixels.len % 4 == 0);
    if (bitmap.a_mask == 0) return false;
    std.debug.assert(bitmap.bits == 16 or bitmap.bits == 32);
    for (0..bitmap.height) |y| {
        const row = bitmap.row(y);
        for (0..bitmap.width) |x| {
            if (pixel_at(bitmap, row, x) & bitmap.a_mask != 0) return true;
        }
    }
    return false;
}

/// Null when `dib` is not a bitmap this reads, empty when its PNG does not fit `out`.
pub fn dib_to_png(gpa: std.mem.Allocator, dib: []const u8, out: []u8) ?[]const u8 {
    const bitmap = parse(dib) orelse return null;
    return write_png(gpa, &bitmap, out) catch "";
}

// Row by row; allocates only the compressor and one row, for this call.
fn write_png(gpa: std.mem.Allocator, bitmap: *const Bitmap, out: []u8) ![]const u8 {
    std.debug.assert(png.fits(bitmap.width, bitmap.height));
    const alpha = has_alpha(bitmap);
    const rgba = try gpa.alloc(u8, @as(usize, bitmap.width) * 4);
    defer gpa.free(rgba);
    const rows = try gpa.create(png.RowWriter);
    defer gpa.destroy(rows);
    try rows.init(out, bitmap.width, bitmap.height);
    for (0..bitmap.height) |y| {
        const row = bitmap.row(y);
        for (0..bitmap.width) |x| {
            const pixel = pixel_at(bitmap, row, x);
            rgba[x * 4 ..][0..4].* = .{
                channel(pixel, bitmap.r_mask),
                channel(pixel, bitmap.g_mask),
                channel(pixel, bitmap.b_mask),
                if (alpha) channel(pixel, bitmap.a_mask) else 255,
            };
        }
        try rows.write_row(rgba);
    }
    return rows.finish();
}

pub fn dib_len(img: png.Rgba) usize {
    std.debug.assert(png.fits(img.width, img.height));
    std.debug.assert(img.pixels.len == @as(usize, img.width) * img.height * 4);
    return header_len_min + img.pixels.len;
}

pub fn write_dib(img: png.Rgba, out: []u8) void {
    std.debug.assert(out.len == dib_len(img));
    const header = out[0..header_len_min];
    @memset(header, 0);
    std.mem.writeInt(u32, header[0..4], header_len_min, .little);
    std.mem.writeInt(u32, header[4..8], img.width, .little);
    std.mem.writeInt(u32, header[8..12], img.height, .little);
    std.mem.writeInt(u16, header[12..14], 1, .little);
    std.mem.writeInt(u16, header[14..16], 32, .little);
    std.mem.writeInt(u32, header[20..24], @intCast(img.pixels.len), .little);
    const stride = @as(usize, img.width) * 4;
    for (0..img.height) |y| {
        const source = img.pixels[y * stride ..][0..stride];
        const target = out[header_len_min + (img.height - 1 - y) * stride ..][0..stride];
        for (0..img.width) |x| {
            const pixel = source[x * 4 ..][0..4];
            target[x * 4 ..][0..4].* = .{ pixel[2], pixel[1], pixel[0], pixel[3] };
        }
    }
}

const testing = std.testing;

const TestHeader = struct {
    len: u32 = 40,
    width: i32,
    height: i32 = 1,
    bits: u16 = 32,
    compression: u32 = bi_rgb,
    masks: ?[4]u32 = null,
    colors: u32 = 0,
};

fn expect_pixels(comptime header: TestHeader, body: []const u8, expected: []const [4]u8) !void {
    var dib: [512]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], header.len, .little);
    std.mem.writeInt(i32, dib[4..8], header.width, .little);
    std.mem.writeInt(i32, dib[8..12], header.height, .little);
    std.mem.writeInt(u16, dib[14..16], header.bits, .little);
    std.mem.writeInt(u32, dib[16..20], header.compression, .little);
    std.mem.writeInt(u32, dib[32..36], header.colors, .little);
    if (header.masks) |masks| {
        const count = if (header.len >= 56) 4 else 3;
        for (masks[0..count], 0..) |mask, i| {
            std.mem.writeInt(u32, dib[40 + i * 4 ..][0..4], mask, .little);
        }
    }
    const start = if (header.len == 40 and header.masks != null) 52 else header.len;
    @memcpy(dib[start..][0..body.len], body);
    // An exact-sized copy, so reading past the end is caught.
    const exact = try testing.allocator.dupe(u8, dib[0 .. start + body.len]);
    defer testing.allocator.free(exact);
    var out: [1024]u8 = undefined;
    const bytes = dib_to_png(testing.allocator, exact, &out) orelse return error.NotConverted;
    const img = try png.decode(testing.allocator, bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), img.pixels);
}

const bgra_masks = [4]u32{ 0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0xFF00_0000 };
const bgra_mask_bytes = [12]u8{ 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0 };

test "dib: 32-bit pixels keep their alpha, and none at all means opaque" {
    const h: TestHeader = .{ .width = 2 };
    try expect_pixels(h, &.{ 3, 2, 1, 9, 6, 5, 4, 0 }, &.{ .{ 1, 2, 3, 9 }, .{ 4, 5, 6, 0 } });
    try expect_pixels(h, &.{ 3, 2, 1, 0, 6, 5, 4, 0 }, &.{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } });
}

test "dib: masks after the oldest header" {
    const masks: [4]u32 = .{ 0x0000_00FF, 0x0000_FF00, 0x00FF_0000, 0 };
    const h: TestHeader = .{ .width = 1, .compression = bi_bitfields, .masks = masks };
    try expect_pixels(h, &.{ 1, 2, 3, 0 }, &.{.{ 1, 2, 3, 255 }});
}

test "dib: V4 and V5 headers, with and without the masks repeated before the pixels" {
    const body = [_]u8{ 3, 2, 1, 9, 6, 5, 4, 8 };
    const expected = [_][4]u8{ .{ 1, 2, 3, 9 }, .{ 4, 5, 6, 8 } };
    inline for (.{ 108, 124 }) |len| {
        const h: TestHeader = .{
            .len = len,
            .width = 2,
            .compression = bi_bitfields,
            .masks = bgra_masks,
        };
        try expect_pixels(h, &body, &expected);
        try expect_pixels(h, &(bgra_mask_bytes ++ body), &expected);
    }
}

test "dib: a V5 bitmap with an alpha mask and zero alpha is opaque" {
    const h: TestHeader = .{
        .len = 124,
        .width = 1,
        .compression = bi_bitfields,
        .masks = bgra_masks,
    };
    try expect_pixels(h, &.{ 3, 2, 1, 0 }, &.{.{ 1, 2, 3, 255 }});
}

test "dib: rows run bottom up unless the height is negative, each padded to 4 bytes" {
    const body = [_]u8{ 3, 2, 1, 0, 6, 5, 4, 0 };
    const first: [4]u8 = .{ 1, 2, 3, 255 };
    const second: [4]u8 = .{ 4, 5, 6, 255 };
    try expect_pixels(.{ .width = 1, .height = 2, .bits = 24 }, &body, &.{ second, first });
    try expect_pixels(.{ .width = 1, .height = -2, .bits = 24 }, &body, &.{ first, second });
}

test "dib: 16-bit and palette pixels" {
    try expect_pixels(.{ .width = 2, .bits = 16 }, &.{ 0x00, 0x7C, 0x1F, 0x00 }, &.{
        .{ 255, 0, 0, 255 },
        .{ 0, 0, 255, 255 },
    });
    const palette = [_]u8{ 3, 2, 1, 0, 6, 5, 4, 0 };
    const expected = [_][4]u8{ .{ 4, 5, 6, 255 }, .{ 1, 2, 3, 255 } };
    try expect_pixels(.{ .width = 2, .bits = 1 }, &(palette ++ .{ 0x80, 0, 0, 0 }), &expected);
    const four: TestHeader = .{ .width = 3, .bits = 4, .colors = 2 };
    const past_palette = [_][4]u8{.{ 0, 0, 0, 255 }};
    try expect_pixels(four, &(palette ++ .{ 0x10, 0x70, 0, 0 }), &(expected ++ past_palette));
}

test "dib: a size the data does not hold, or beyond the limits, is refused" {
    const body: [8]u8 = @splat(0);
    const int_min = std.math.minInt(i32);
    const bad = [_]TestHeader{
        .{ .width = 3 },
        .{ .width = 0 },
        .{ .width = -1 },
        .{ .width = 1, .height = 0 },
        .{ .width = 1, .height = int_min },
        .{ .width = 16384, .height = 16384 },
        .{ .width = std.math.maxInt(i32), .height = std.math.maxInt(i32) },
        .{ .width = 1, .bits = 0 },
        .{ .width = 1, .bits = 64 },
        .{ .width = 1, .colors = 257 },
        .{ .width = 1, .bits = 8 },
        .{ .width = 1, .bits = 24, .compression = bi_bitfields },
        .{ .width = 1, .compression = 1 },
        .{ .len = 39, .width = 1 },
        .{ .len = 44, .width = 1, .compression = bi_bitfields },
    };
    inline for (bad) |header| {
        try testing.expectError(error.NotConverted, expect_pixels(header, &body, &.{}));
    }
}

test "dib: a PNG goes out as a bottom-up bitmap and comes back the same" {
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 255, 255, 255, 0, 255 };
    const img: png.Rgba = .{ .width = 2, .height = 2, .pixels = @constCast(&rgba) };
    var dib: [40 + 16]u8 = undefined;
    try testing.expectEqual(dib.len, dib_len(img));
    write_dib(img, &dib);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, dib[40..44]); // blue, from the last row
    var out: [512]u8 = undefined;
    const bytes = dib_to_png(testing.allocator, &dib, &out).?;
    const back = try png.decode(testing.allocator, bytes);
    defer back.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &rgba, back.pixels);
    try testing.expectEqualStrings("", dib_to_png(testing.allocator, &dib, out[0..60]).?);
}
