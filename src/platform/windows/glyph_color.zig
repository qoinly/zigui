// The parts of colour emoji on Windows that need no DirectWrite, so a host test reaches them:
// which characters are emoji first, and laying a glyph's colour layers over each other.
const std = @import("std");
const RECT = @import("win32.zig").RECT;

// Whether the emoji font is asked for `cp` before the symbol font. `next` is the character
// after it, 0 at the end of the line: a variation selector or a skin tone there overrides the
// default.
pub fn emoji_first(cp: u32, next: u32) bool {
    return switch (next) {
        0xFE0E => false,
        0xFE0F, 0x1F3FB...0x1F3FF => true,
        else => emoji_by_default(cp),
    };
}

// Emoji_Presentation=Yes in Unicode 18's emoji-data.txt.
fn emoji_by_default(cp: u32) bool {
    return switch (cp) {
        0x231A...0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x25FD...0x25FE, 0x2614...0x2615 => true,
        0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA...0x26AB, 0x26BD...0x26BE => true,
        0x26C4...0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2...0x26F3, 0x26F5, 0x26FA, 0x26FD => true,
        0x2705, 0x270A...0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755, 0x2757 => true,
        0x2795...0x2797, 0x27B0, 0x27BF, 0x2B1B...0x2B1C, 0x2B50, 0x2B55 => true,
        0x1F004, 0x1F0CF, 0x1F18E, 0x1F191...0x1F19A, 0x1F1E6...0x1F1FF, 0x1F201 => true,
        0x1F21A, 0x1F22F, 0x1F232...0x1F236, 0x1F238...0x1F23A, 0x1F250...0x1F251 => true,
        0x1F300...0x1F320, 0x1F32D...0x1F335, 0x1F337...0x1F37C, 0x1F37E...0x1F393 => true,
        0x1F3A0...0x1F3CA, 0x1F3CF...0x1F3D3, 0x1F3E0...0x1F3F0, 0x1F3F4 => true,
        0x1F3F8...0x1F43E, 0x1F440, 0x1F442...0x1F4FC, 0x1F4FF...0x1F53D => true,
        0x1F54B...0x1F54E, 0x1F550...0x1F567, 0x1F57A, 0x1F595...0x1F596, 0x1F5A4 => true,
        0x1F5FB...0x1F64F, 0x1F680...0x1F6C5, 0x1F6CC, 0x1F6D0...0x1F6D2 => true,
        0x1F6D5...0x1F6D9, 0x1F6DC...0x1F6DF, 0x1F6EB...0x1F6EC, 0x1F6F4...0x1F6FC => true,
        0x1F7E0...0x1F7EB, 0x1F7F0, 0x1F90C...0x1F93A, 0x1F93C...0x1F945 => true,
        0x1F947...0x1F9FF, 0x1FA70...0x1FA7C, 0x1FA80...0x1FAC6, 0x1FAC8 => true,
        0x1FACC...0x1FADD, 0x1FADF...0x1FAEB, 0x1FAEF...0x1FAFA => true,
        else => false,
    };
}

// One flat shape of a colour glyph: where it goes in pixels, and its straight-alpha RGBA, null
// when the font leaves it to the text colour.
pub const Layer = struct { area: RECT, color: ?[4]u8 };

// The box around every layer. Null when none has a colour of its own: such a glyph is an
// outline to tint, as text is.
pub fn tile_area(layers: []const Layer) ?RECT {
    var area: ?RECT = null;
    var own_color = false;
    for (layers) |layer| {
        std.debug.assert(layer.area.right > layer.area.left);
        std.debug.assert(layer.area.bottom > layer.area.top);
        own_color = own_color or layer.color != null;
        const a = area orelse layer.area;
        area = .{
            .left = @min(a.left, layer.area.left),
            .top = @min(a.top, layer.area.top),
            .right = @max(a.right, layer.area.right),
            .bottom = @max(a.bottom, layer.area.bottom),
        };
    }
    return if (own_color) area else null;
}

// Draws `layer` over `tile`, the premultiplied RGBA pixels of `area`. `coverage` is ClearType's:
// three bytes a pixel, averaged since the tile has one alpha.
pub fn blend(tile: []u8, area: RECT, layer: Layer, coverage: []const u8) void {
    const stride: usize = @intCast(area.right - area.left);
    const left: usize = @intCast(layer.area.left - area.left);
    const top: usize = @intCast(layer.area.top - area.top);
    const width: usize = @intCast(layer.area.right - layer.area.left);
    const height: usize = @intCast(layer.area.bottom - layer.area.top);
    std.debug.assert(left + width <= stride);
    std.debug.assert((top + height) * stride * 4 <= tile.len);
    std.debug.assert(coverage.len == width * height * 3);

    // A tile is kept for a glyph whatever the text colour, so next to coloured layers the
    // ones left to that colour are black.
    const color = layer.color orelse [4]u8{ 0, 0, 0, 255 };
    const source = [4]u32{ color[0], color[1], color[2], 255 };
    for (0..height) |y| {
        const row = tile[((top + y) * stride + left) * 4 ..][0 .. width * 4];
        for (0..width) |x| {
            const c = coverage[(y * width + x) * 3 ..][0..3];
            const alpha = div255(color[3] * ((@as(u32, c[0]) + c[1] + c[2]) / 3));
            for (row[x * 4 ..][0..4], source) |*channel, from| {
                channel.* = @intCast(div255(from * alpha + channel.* * (255 - alpha)));
            }
        }
    }
}

// DirectWrite's 0..1 channels as bytes.
pub fn rgba8(color: [4]f32) [4]u8 {
    var out: [4]u8 = undefined;
    for (&out, color) |*to, from| to.* = @intFromFloat(@round(std.math.clamp(from, 0, 1) * 255));
    return out;
}

fn div255(v: u32) u32 {
    return (v + 127) / 255;
}

// The renderer's blend multiplies by alpha itself, so the atlas holds straight alpha.
pub fn unpremultiply(tile: []u8) void {
    std.debug.assert(tile.len % 4 == 0);
    var i: usize = 0;
    while (i < tile.len) : (i += 4) {
        const alpha: u32 = tile[i + 3];
        if (alpha == 0) continue;
        for (tile[i..][0..3]) |*channel| {
            std.debug.assert(channel.* <= alpha);
            channel.* = @intCast((channel.* * @as(u32, 255) + alpha / 2) / alpha);
        }
    }
}

const testing = std.testing;

test "characters are emoji first as Unicode says, at both ends of its ranges" {
    var count: u32 = 0;
    for (0..0x110000) |cp| count += @intFromBool(emoji_first(@intCast(cp), 0));
    try testing.expectEqual(@as(u32, 1228), count); // the file's own total
    for ([_]u32{ 0x231A, 0x23EC, 0x23F3, 0x2B55, 0x1F004, 0x1F19A, 0x1F600, 0x1FAFA }) |cp| {
        try testing.expect(emoji_first(cp, 'a'));
    }
    // Pause, stop and record, a check mark, a heart: text unless a selector says otherwise.
    for ([_]u32{ '1', 0x2319, 0x23ED, 0x23F8, 0x23F9, 0x23FA, 0x2713, 0x2764, 0x1FAFB }) |cp| {
        try testing.expect(!emoji_first(cp, 'a'));
    }
}

test "a variation selector or a skin tone picks the form" {
    try testing.expect(emoji_first(0x2764, 0xFE0F));
    try testing.expect(!emoji_first(0x231A, 0xFE0E));
    try testing.expect(emoji_first(0x231A, 0xFE0F));
    try testing.expect(!emoji_first(0x2764, 0xFE0E));
    for ([_]u32{ 0x1F3FB, 0x1F3FF }) |tone| try testing.expect(emoji_first(0x270C, tone));
}

const RED = [4]u8{ 255, 0, 0, 255 };

test "a tile spans its layers, and a glyph all in the text colour has none" {
    const a: RECT = .{ .left = -4, .top = -10, .right = 2, .bottom = -4 };
    const b: RECT = .{ .left = 1, .top = -12, .right = 5, .bottom = -6 };
    const both: RECT = .{ .left = -4, .top = -12, .right = 5, .bottom = -4 };
    const mixed = [_]Layer{ .{ .area = a, .color = null }, .{ .area = b, .color = RED } };
    try testing.expectEqual(@as(?RECT, both), tile_area(&mixed));
    const text_only = [_]Layer{ .{ .area = a, .color = null }, .{ .area = b, .color = null } };
    try testing.expectEqual(@as(?RECT, null), tile_area(&text_only));
    try testing.expectEqual(@as(?RECT, null), tile_area(&.{}));
}

test "layers blend in order at their place in the tile and leave the rest clear" {
    const area: RECT = .{ .left = -1, .top = -2, .right = 2, .bottom = 0 };
    var tile: [3 * 2 * 4]u8 = @splat(0);
    // Red over the two right pixels of the lower row, the second one half covered.
    const low: RECT = .{ .left = 0, .top = -1, .right = 2, .bottom = 0 };
    const half = [_]u8{ 255, 255, 255, 64, 128, 192 };
    blend(&tile, area, .{ .area = low, .color = RED }, &half);
    // Half of green over the first of them, and the text colour on the pixel above it.
    const one: RECT = .{ .left = 0, .top = -1, .right = 1, .bottom = 0 };
    const above: RECT = .{ .left = 0, .top = -2, .right = 1, .bottom = -1 };
    const full: [3]u8 = @splat(255);
    blend(&tile, area, .{ .area = one, .color = .{ 0, 255, 0, 128 } }, &full);
    blend(&tile, area, .{ .area = above, .color = null }, &full);
    unpremultiply(&tile);
    const want = [_]u8{
        0, 0, 0, 0, 0,   0,   0, 255, 0,   0, 0, 0,
        0, 0, 0, 0, 127, 128, 0, 255, 255, 0, 0, 128,
    };
    try testing.expectEqualSlices(u8, &want, &tile);
}
