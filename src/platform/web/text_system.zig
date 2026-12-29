const std = @import("std");
const ts = @import("../../text_system.zig");
const geometry = @import("../../geometry.zig");

const ADVANCE_EM: f32 = 0.5;
const ASCENT_EM: f32 = 0.95;
const DESCENT_EM: f32 = 0.25;
const CAP_EM: f32 = 0.7;
const X_HEIGHT_EM: f32 = 0.5;
const GLYPHS_MAX: usize = 4096;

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

pub const WebTextSystem = struct {
    allocator: std.mem.Allocator,
    glyphs: std.ArrayListUnmanaged(ts.ShapedGlyph) = .empty,
    run: [1]ts.ShapedRun = undefined,

    pub fn init(allocator: std.mem.Allocator) WebTextSystem {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WebTextSystem) void {
        self.glyphs.deinit(self.allocator);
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

    fn font_id(_: *anyopaque, _: []const u8, _: ts.FontWeight) ts.FontId {
        return 0;
    }

    fn font_metrics(_: *anyopaque, _: ts.FontId, font_size: f32) ts.FontMetrics {
        std.debug.assert(font_size > 0);
        return .{
            .units_per_em = 1000,
            .ascent = font_size * ASCENT_EM,
            .descent = font_size * DESCENT_EM,
            .line_gap = 0,
            .cap_height = font_size * CAP_EM,
            .x_height = font_size * X_HEIGHT_EM,
        };
    }

    fn layout_line(
        ptr: *anyopaque,
        text: []const u8,
        font_size: f32,
        id: ts.FontId,
    ) ts.LineLayout {
        const self: *WebTextSystem = @ptrCast(@alignCast(ptr));
        std.debug.assert(font_size > 0);
        std.debug.assert(id == 0);
        const advance = font_size * ADVANCE_EM;
        self.glyphs.clearRetainingCapacity();
        var width: f32 = 0;
        var at: usize = 0;
        while (at < text.len and self.glyphs.items.len < GLYPHS_MAX) {
            const char = decode_char(text[at..]);
            self.glyphs.append(self.allocator, .{
                .id = char.code_point,
                .position = .{ .x = width, .y = 0 },
                .index = at,
            }) catch break;
            width += advance;
            at += char.len;
        }
        std.debug.assert(at <= text.len);
        std.debug.assert(self.glyphs.items.len <= at);
        self.run[0] = .{ .font_id = id, .glyphs = self.glyphs.items };
        return .{
            .width = width,
            .ascent = font_size * ASCENT_EM,
            .descent = font_size * DESCENT_EM,
            .ink_ascent = font_size * CAP_EM,
            .ink_descent = 0,
            .runs = if (self.glyphs.items.len == 0) &.{} else &self.run,
        };
    }

    fn rasterize_glyph(_: *anyopaque, _: ts.RenderGlyphParams) ?ts.GlyphBitmap {
        return null;
    }

    fn glyph_raster_bounds(_: *anyopaque, _: ts.RenderGlyphParams) geometry.Bounds(i32) {
        return geometry.Bounds(i32).init(0, 0, 0, 0);
    }
};

test "text cut inside a character still lays out, one glyph for each byte left" {
    const gpa = std.testing.allocator;
    var system = WebTextSystem.init(gpa);
    defer system.deinit();
    const kanji = "\u{65e5}";
    const emoji = "\u{1f600}";
    const cases = [_]struct { text: []const u8, glyphs: usize }{
        .{ .text = "a" ++ kanji, .glyphs = 2 },
        .{ .text = "a" ++ kanji[0..2], .glyphs = 3 },
        .{ .text = emoji[0..3], .glyphs = 3 },
        .{ .text = kanji[0..1] ++ "b", .glyphs = 2 },
        .{ .text = "\xff\x80", .glyphs = 2 },
    };
    for (cases) |case| {
        const line = system.platform_text_system().layout_line(case.text, 10, 0);
        try std.testing.expectEqual(case.glyphs, line.runs[0].glyphs.len);
        try std.testing.expectEqual(@as(f32, @floatFromInt(case.glyphs)) * 5, line.width);
    }
    const empty = system.platform_text_system().layout_line("", 10, 0);
    try std.testing.expectEqual(@as(usize, 0), empty.runs.len);
}
