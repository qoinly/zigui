const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");
const host = @import("host.zig");
const atlas = @import("atlas.zig");

const GLYPHS_MAX: usize = 4096;
const FONTS_MAX: usize = 64;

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

// The host keeps every font it is given, so the list outlives an app that is started again.
var g_fonts: [FONTS_MAX]u64 = undefined;
var g_fonts_len: usize = 0;
var g_fonts_full_logged = false;

// A glyph's id is its code point: the browser gives no glyph ids, and draws each on its own,
// so there is no kerning, no ligature and no joined script.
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
            const char = decode_char(text[at..]);
            self.glyphs.append(self.allocator, .{
                .id = char.code_point,
                .position = .{ .x = width, .y = 0 },
                .index = at,
            }) catch break;
            var extent: host.Extent = undefined;
            host.measure_glyph(id, font_size, char.code_point, &extent);
            width += extent.advance;
            ink_ascent = @max(ink_ascent, extent.ink_ascent);
            ink_descent = @max(ink_descent, extent.ink_descent);
            at += char.len;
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
