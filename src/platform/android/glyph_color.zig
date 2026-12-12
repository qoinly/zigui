const std = @import("std");

// The pure parts of colour glyphs on Android, apart from JNI so a host test reaches them: which
// code points are drawn into a colour bitmap at all, and whether what came back has colour.

// Whether a code point may come from a colour font: the emoji blocks, and the older symbols that
// have an emoji form. A candidate is drawn into an RGBA bitmap and looked at; anything else goes
// straight to coverage. Wider than the set of real emoji on purpose: a miss here would draw an
// emoji as a silhouette, a false hit costs one larger bitmap at the glyph's first use.
pub fn candidate(cp: u21) bool {
    if (cp >= 0x1F000 and cp <= 0x1FFFF) return true;
    if (cp >= 0x2190 and cp <= 0x2BFF) return true; // arrows, technical, dingbats, symbols
    return switch (cp) {
        0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x3030, 0x303D, 0x3297, 0x3299 => true,
        else => false,
    };
}

// UTF-16 units of a code point: what Java's string indices count.
pub fn utf16_units(cp: u21) u8 {
    return if (cp > 0xFFFF) 2 else 1;
}

// Whether an RGBA bitmap (premultiplied, `stride` bytes a row) holds a colour font's glyph.
// The paint is white, so a glyph from a text font comes out with red, green and blue each
// equal to alpha in every pixel; one pixel where a channel is not its alpha is a colour
// font's, a black or grey one included. A pure white colour glyph cannot be told from text.
pub fn has_color(px: []const u8, w: u32, h: u32, stride: u32) bool {
    std.debug.assert(stride >= w * 4);
    if (h == 0) return false;
    std.debug.assert(px.len >= @as(usize, stride) * (h - 1) + @as(usize, w) * 4);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const row = px[@as(usize, y) * stride ..][0 .. @as(usize, w) * 4];
        var x: usize = 0;
        while (x < row.len) : (x += 4) {
            const alpha = row[x + 3];
            if (row[x] != alpha or row[x + 1] != alpha or row[x + 2] != alpha) return true;
        }
    }
    return false;
}

// Rows of an RGBA bitmap copied tight (w*4 a row), for the colour atlas.
pub fn copy_rgba(dst: []u8, px: []const u8, w: u32, h: u32, stride: u32) void {
    std.debug.assert(dst.len == @as(usize, w) * h * 4);
    std.debug.assert(stride >= w * 4);
    const n = @as(usize, w) * 4;
    var y: usize = 0;
    while (y < h) : (y += 1) @memcpy(dst[y * n ..][0..n], px[y * stride ..][0..n]);
}

// The alpha of an RGBA bitmap as coverage (w a row), for the mono atlas.
pub fn copy_alpha(dst: []u8, px: []const u8, w: u32, h: u32, stride: u32) void {
    std.debug.assert(dst.len == @as(usize, w) * h);
    std.debug.assert(stride >= w * 4);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) dst[y * w + x] = px[y * stride + x * 4 + 3];
    }
}

test "emoji blocks and the old symbols with an emoji form are candidates, text is not" {
    const emoji = [_]u21{ 0x1F600, 0x1F44D, 0x1F3FD, 0x1F1EE, 0x2764, 0x2600, 0x2B50, 0xA9 };
    for (emoji) |cp| {
        try std.testing.expect(candidate(cp));
    }
    for ([_]u21{ 'a', '0', ' ', 0x00E9, 0x4E2D, 0x6F22, 0x20000, 0xFE0F, 0x200D, 0x20AC }) |cp| {
        try std.testing.expect(!candidate(cp));
    }
    try std.testing.expectEqual(@as(u8, 1), utf16_units('a'));
    try std.testing.expectEqual(@as(u8, 1), utf16_units(0xFFFF));
    try std.testing.expectEqual(@as(u8, 2), utf16_units(0x10000));
    try std.testing.expectEqual(@as(u8, 2), utf16_units(0x1F600));
}

test "a white glyph has no colour, one coloured pixel anywhere makes a colour glyph" {
    // 2x2, stride 12 (one pixel of padding a row), white coverage of different strengths.
    var px = [_]u8{
        255, 255, 255, 255, 40, 40, 40, 40, 9, 9, 9, 9,
        0,   0,   0,   0,   7,  7,  7,  7,  9, 9, 9, 9,
    };
    try std.testing.expect(!has_color(&px, 2, 2, 12));
    px[12 + 4] = 200; // red of the last pixel
    try std.testing.expect(has_color(&px, 2, 2, 12));
    px[12 + 4] = 7;
    px[8] = 1; // the padding is not looked at
    try std.testing.expect(!has_color(&px, 2, 2, 12));
    px[2] = 0; // blue of the first pixel
    try std.testing.expect(has_color(&px, 2, 2, 12));
    try std.testing.expect(!has_color(&px, 0, 0, 12));
    // A black or grey pixel of a colour font: channels equal each other, not their alpha.
    const black = [_]u8{ 0, 0, 0, 255 };
    try std.testing.expect(has_color(&black, 1, 1, 4));
    const grey = [_]u8{ 90, 90, 90, 255 };
    try std.testing.expect(has_color(&grey, 1, 1, 4));
}

test "rows are copied without the stride's padding, as colour and as coverage" {
    const px = [_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  99, 99, 99, 99,
        11, 12, 13, 14, 15, 16, 17, 18, 99, 99, 99, 99,
    };
    var rgba: [16]u8 = undefined;
    copy_rgba(&rgba, &px, 2, 2, 12);
    const tight = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 16, 17, 18 };
    try std.testing.expectEqualSlices(u8, &tight, &rgba);
    var alpha: [4]u8 = undefined;
    copy_alpha(&alpha, &px, 2, 2, 12);
    try std.testing.expectEqualSlices(u8, &.{ 4, 8, 14, 18 }, &alpha);
}
