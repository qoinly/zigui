const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const host = @import("host.zig");
const atlas = @import("atlas.zig");

const GLYPHS_MAX: usize = 4096;
const FONTS_MAX: usize = 64;

const JOINER = 0x200d;
const JOINED_BYTES_MAX: usize = 64;

const Char = struct { code_point: u21, len: usize };

fn decode_char(bytes: []const u8) Char {
    std.debug.assert(bytes.len > 0);
    const bad: Char = .{ .code_point = std.unicode.replacement_character, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return bad;
    std.debug.assert(len <= 4);
    if (len > bytes.len) return bad;
    const code_point = std.unicode.utf8Decode(bytes[0..len]) catch return bad;
    return .{ .code_point = code_point, .len = len };
}

// The bytes of the character at the start and of those drawn with it: marks, an emoji's color and
// its joined parts, and the second letter of a flag. The rest draw as if they stood alone.
fn joined_len(bytes: []const u8) usize {
    const first = decode_char(bytes);
    var at = first.len;
    if (is_flag_letter(first.code_point) and at < bytes.len) {
        const second = decode_char(bytes[at..]);
        return if (is_flag_letter(second.code_point)) at + second.len else at;
    }
    var is_joining = false;
    while (at < bytes.len) {
        const next = decode_char(bytes[at..]);
        if (!is_joining and !is_joined(next.code_point)) break;
        if (at + next.len > JOINED_BYTES_MAX) break;
        is_joining = next.code_point == JOINER;
        at += next.len;
    }
    std.debug.assert(at >= first.len);
    std.debug.assert(at <= bytes.len);
    return at;
}

fn is_flag_letter(code_point: u21) bool {
    return code_point >= 0x1f1e6 and code_point <= 0x1f1ff;
}

fn is_joined(code_point: u21) bool {
    return switch (code_point) {
        JOINER,
        0x0300...0x036f, // accents
        0x1160...0x11ff,
        0xd7b0...0xd7fb, // the vowel and the end of a Korean syllable
        0x20d0...0x20ff, // the box around a key's digit
        0xfe00...0xfe0f, // whether to draw in color
        0x1f3fb...0x1f3ff, // skin
        0xe0020...0xe007f, // the region of a flag
        => true,
        else => false,
    };
}

// The host keeps every font it is given, so the list outlives an app that is started again.
var g_fonts: [FONTS_MAX]u64 = undefined;
var g_fonts_len: usize = 0;
var g_fonts_full_logged = false;

// A glyph's id is its code point or the host's number for joined ones: the browser gives no glyph
// ids, and draws each on its own, so there is no kerning, no ligature and no joined script.
pub const WebTextSystem = struct {
    allocator: std.mem.Allocator,
    glyphs: std.ArrayListUnmanaged(ts.ShapedGlyph) = .empty,
    pixels: std.ArrayListUnmanaged(u8) = .empty,
    raster_origin: geometry.Point(i32) = .{ .x = 0, .y = 0 },
    run: [1]ts.ShapedRun = undefined,

    pub fn init(allocator: std.mem.Allocator) WebTextSystem {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WebTextSystem) void {
        self.glyphs.deinit(self.allocator);
        self.pixels.deinit(self.allocator);
    }

    pub fn platform_text_system(self: *WebTextSystem) ts.PlatformTextSystem {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: ts.PlatformTextSystem.VTable = .{
        .font_id = font_id,
        .font_metrics = font_metrics,
        .layout_line = layout_line,
        .rasterize_glyph = rasterize_glyph,
        .glyph_raster_bounds = glyph_raster_bounds,
    };

    fn font_id(_: *anyopaque, family: []const u8, weight: ts.FontWeight) ts.FontId {
        const key = std.hash.Wyhash.hash(@backingInt(weight), family);
        const fonts = g_fonts[0..g_fonts_len];
        if (std.mem.indexOfScalar(u64, fonts, key)) |id| return @intCast(id);
        if (g_fonts_len == FONTS_MAX) {
            if (!g_fonts_full_logged) std.log.scoped(.zigui_text).warn(
                "more than {d} font families and weights: the rest use the first one",
                .{FONTS_MAX},
            );
            g_fonts_full_logged = true;
            return 0;
        }
        host.add_font(family.ptr, family.len, @backingInt(weight));
        g_fonts[g_fonts_len] = key;
        g_fonts_len += 1;
        std.debug.assert(g_fonts_len <= FONTS_MAX);
        return @intCast(g_fonts_len - 1);
    }

    fn font_metrics(_: *anyopaque, id: ts.FontId, font_size: f32) ts.FontMetrics {
        const metrics = host_metrics(id, font_size);
        return .{
            .units_per_em = 1000,
            .ascent = metrics.ascent,
            .descent = metrics.descent,
            .line_gap = 0,
            .cap_height = metrics.cap_height,
            .x_height = metrics.x_height,
        };
    }

    fn host_metrics(id: ts.FontId, font_size: f32) host.Metrics {
        std.debug.assert(id < g_fonts_len);
        std.debug.assert(font_size > 0);
        var metrics: host.Metrics = undefined;
        host.font_metrics(id, font_size, &metrics);
        return metrics;
    }

    fn layout_line(
        ptr: *anyopaque,
        text: []const u8,
        font_size: f32,
        id: ts.FontId,
    ) ts.LineLayout {
        const self: *WebTextSystem = @ptrCast(@alignCast(ptr));
        const metrics = host_metrics(id, font_size);
        self.glyphs.clearRetainingCapacity();
        var width: f32 = 0;
        var ink_ascent: f32 = 0;
        var ink_descent: f32 = 0;
        var at: usize = 0;
        while (at < text.len and self.glyphs.items.len < GLYPHS_MAX) {
            const rest = text[at..];
            var len = joined_len(rest);
            const char = decode_char(rest);
            const joined = if (len > char.len) host.join_glyph(rest.ptr, len) else 0;
            const glyph = if (joined != 0) joined else char.code_point;
            if (joined == 0) len = char.len;
            self.glyphs.append(self.allocator, .{
                .id = glyph,
                .position = .{ .x = width, .y = 0 },
                .index = at,
            }) catch break;
            var extent: host.Extent = undefined;
            host.measure_glyph(id, font_size, glyph, &extent);
            width += extent.advance;
            ink_ascent = @max(ink_ascent, extent.ink_ascent);
            ink_descent = @max(ink_descent, extent.ink_descent);
            at += len;
        }
        std.debug.assert(at <= text.len);
        std.debug.assert(self.glyphs.items.len <= at);
        self.run[0] = .{ .font_id = id, .glyphs = self.glyphs.items };
        return .{
            .width = width,
            .ascent = metrics.ascent,
            .descent = metrics.descent,
            .ink_ascent = if (ink_ascent > 0) ink_ascent else metrics.cap_height,
            .ink_descent = ink_descent,
            .runs = if (self.glyphs.items.len == 0) &.{} else &self.run,
        };
    }

    fn rasterize_glyph(ptr: *anyopaque, params: ts.RenderGlyphParams) ?ts.GlyphBitmap {
        const self: *WebTextSystem = @ptrCast(@alignCast(ptr));
        std.debug.assert(params.font_id < g_fonts_len);
        std.debug.assert(params.font_size * params.scale_factor > 0);
        const size = params.font_size * params.scale_factor;
        var raster: host.Raster = undefined;
        host.raster_glyph(params.font_id, size, params.glyph_id, atlas.TILE_SIDE_MAX, &raster);
        if (raster.width == 0 or raster.height == 0) return ts.NO_INK;
        if (@max(raster.width, raster.height) > atlas.TILE_SIDE_MAX) return null;
        const bytes_per_pixel: u32 = if (raster.colored != 0) 4 else 1;
        const len = raster.width * raster.height * bytes_per_pixel;
        self.pixels.resize(self.allocator, len) catch return null;
        host.read_glyph(self.pixels.items.ptr);
        self.raster_origin = .{ .x = raster.left, .y = raster.top };
        return .{
            .width = raster.width,
            .height = raster.height,
            .data = self.pixels.items,
            .is_colored = raster.colored != 0,
        };
    }

    // Only ever asked for the glyph rasterized just before.
    fn glyph_raster_bounds(ptr: *anyopaque, _: ts.RenderGlyphParams) geometry.Bounds(i32) {
        const self: *WebTextSystem = @ptrCast(@alignCast(ptr));
        return .{ .origin = self.raster_origin, .size = .{ .width = 0, .height = 0 } };
    }
};

test "text cut inside a character still decodes, one character for each byte left" {
    const kanji = "\u{65e5}";
    const emoji = "\u{1f600}";
    const cases = [_]struct { text: []const u8, chars: usize }{
        .{ .text = "a" ++ kanji, .chars = 2 },
        .{ .text = "a" ++ kanji[0..2], .chars = 3 },
        .{ .text = emoji[0..3], .chars = 3 },
        .{ .text = kanji[0..1] ++ "b", .chars = 2 },
        .{ .text = "\xff\x80", .chars = 2 },
    };
    for (cases) |case| {
        var at: usize = 0;
        var chars: usize = 0;
        while (at < case.text.len) : (chars += 1) at += decode_char(case.text[at..]).len;
        try std.testing.expectEqual(case.text.len, at);
        try std.testing.expectEqual(case.chars, chars);
    }
}

test "characters that are drawn as one are one glyph" {
    const cases = [_]struct { text: []const u8, first: usize }{
        .{ .text = "ab", .first = 1 },
        .{ .text = "e\u{301}a", .first = 3 },
        .{ .text = "\u{2764}\u{fe0f}a", .first = 6 },
        .{ .text = "\u{1f44d}\u{1f3fd}\u{1f44d}", .first = 8 },
        .{ .text = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}x", .first = 18 },
        .{ .text = "\u{1f1ee}\u{1f1e9}\u{1f1ee}\u{1f1e9}", .first = 8 },
        .{ .text = "\u{1f1ee}a", .first = 4 },
        .{ .text = "\u{1f468}\u{200d}", .first = 7 },
        .{ .text = "\u{301}", .first = 2 },
        .{ .text = "\u{1112}\u{1161}\u{11ab}\u{1100}", .first = 9 },
    };
    for (cases) |case| try std.testing.expectEqual(case.first, joined_len(case.text));
    var long: [101]u8 = undefined;
    long[0] = 'e';
    for (long[1..], 0..) |*byte, index| byte.* = "\u{301}"[index % 2];
    try std.testing.expectEqual(JOINED_BYTES_MAX - 1, joined_len(&long));
}
