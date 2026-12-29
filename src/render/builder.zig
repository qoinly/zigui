const std = @import("std");
const primitives = @import("../primitives.zig");
const text_system = @import("../text_system.zig");
const icon_system = @import("../icon.zig");
const app_icon = @import("../app_icon.zig");

const Allocator = std.mem.Allocator;

// Named + exported so the whole library boundary stays RenderError!T, never an
// inferred or anyerror union.
pub const RenderError = error{OutOfMemory};

pub const RenderBuilder = struct {
    prims: *std.ArrayListUnmanaged(primitives.Primitive),
    sprites: *std.ArrayListUnmanaged(primitives.MonochromeSprite),
    color_sprites: *std.ArrayListUnmanaged(primitives.PolychromeSprite),
    color_atlas: *text_system.ColorAtlas,
    text_system: *text_system.TextSystem,
    icon_system: ?*icon_system.IconSystem = null,
    app_icon_resolver: ?*app_icon.AppIconResolver = null,
    allocator: Allocator,
    scale_factor: f32,

    pub fn append_quad(self: *RenderBuilder, q: primitives.Quad) !void {
        var qq = q;
        // Crisp 1px borders at 1x: a bordered box on a fractional pixel position
        // anti-aliases its 1px edges into a faint line (worst on the bottom edge).
        // Snap bordered quads to the device grid, the same way text sprites round
        // at 1x. Fills (no border) are left alone, and at 2x+ subpixel placement is
        // finer than the border so no snapping is needed.
        const bw = qq.border_widths;
        if (self.scale_factor == 1.0 and (bw[0] > 0 or bw[1] > 0 or bw[2] > 0 or bw[3] > 0)) {
            const x0 = @round(qq.bounds[0]);
            const y0 = @round(qq.bounds[1]);
            const x1 = @round(qq.bounds[0] + qq.bounds[2]);
            const y1 = @round(qq.bounds[1] + qq.bounds[3]);
            qq.bounds = .{ x0, y0, x1 - x0, y1 - y0 };
        }
        try self.prims.append(self.allocator, .{ .quad = qq });
    }

    pub fn append_polyline(self: *RenderBuilder, seg: primitives.Polyline) !void {
        try self.prims.append(self.allocator, .{ .polyline = seg });
    }

    pub fn append_line(self: *RenderBuilder, seg: primitives.LineSegment) !void {
        try self.prims.append(self.allocator, .{ .line_segment = seg });
    }

    pub fn append_ring(self: *RenderBuilder, ring: primitives.RingChart) !void {
        try self.prims.append(self.allocator, .{ .ring_chart = ring });
    }

    pub fn append_frame(self: *RenderBuilder, f: primitives.Frame) !void {
        try self.prims.append(self.allocator, .{ .frame = f });
    }

    // Hide the text-sprites in [from, end) (plain, color) that fall under `rect`, so a
    // box drawn over them reads as on top: quads all paint before any text.
    pub fn mask_under(self: *RenderBuilder, from: [2]usize, end: [2]usize, rect: [4]f32) void {
        std.debug.assert(from[0] <= end[0]);
        std.debug.assert(from[1] <= end[1]);
        std.debug.assert(end[0] <= self.sprites.items.len);
        std.debug.assert(end[1] <= self.color_sprites.items.len);
        const plain = self.sprites.items[from[0]..end[0]];
        const color = self.color_sprites.items[from[1]..end[1]];
        const runs = .{ plain, color };
        inline for (runs) |run| for (run) |*s| {
            const sx0 = s.position[0];
            const sy0 = s.position[1];
            const sx1 = sx0 + s.size[0];
            const sy1 = sy0 + s.size[1];
            const rx1 = rect[0] + rect[2];
            const ry1 = rect[1] + rect[3];
            if (sx1 <= rect[0] or sx0 >= rx1 or sy1 <= rect[1] or sy0 >= ry1) continue;
            // A glyph only partly under the box keeps the part outside it, else a letter
            // whose top touches a panel's edge vanishes whole. Keep the largest strip that
            // lies outside the box; a glyph covered on every side is hidden.
            const strips = [4][4]f32{
                .{ sx0, sy0, s.size[0], @max(0, rect[1] - sy0) }, // above the box
                .{ sx0, ry1, s.size[0], @max(0, sy1 - ry1) }, // below it
                .{ sx0, sy0, @max(0, rect[0] - sx0), s.size[1] }, // left of it
                .{ rx1, sy0, @max(0, sx1 - rx1), s.size[1] }, // right of it
            };
            var best: [4]f32 = .{ 0, 0, 0, 0 };
            for (strips) |st| {
                if (st[2] * st[3] > best[2] * best[3]) best = st;
            }
            s.clip_bounds = clip_intersect(s.clip_bounds, best);
        };
    }

    pub fn clear_frame(self: *RenderBuilder) void {
        self.prims.clearRetainingCapacity();
        self.sprites.clearRetainingCapacity();
        self.color_sprites.clearRetainingCapacity();
    }
};

// Empty result (w/h <= 0) means nothing shows.
pub fn clip_intersect(a: [4]f32, c: [4]f32) [4]f32 {
    const x0 = @max(a[0], c[0]);
    const y0 = @max(a[1], c[1]);
    const x1 = @min(a[0] + a[2], c[0] + c[2]);
    const y1 = @min(a[1] + a[3], c[1] + c[3]);
    return .{ x0, y0, @max(0, x1 - x0), @max(0, y1 - y0) };
}

test "a box that masks what is behind it hides color glyphs as well" {
    const gpa = std.testing.allocator;
    var plain: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty;
    defer plain.deinit(gpa);
    var emoji: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty;
    defer emoji.deinit(gpa);
    const black = @import("../color.zig").Rgba.from_hex(0);
    try plain.append(gpa, .init(10, 10, 8, 8, 0, 0, 0, 0, black));
    try emoji.appendNTimes(gpa, .init(10, 10, 8, 8, 0, 0, 0, 0), 2);
    var b: RenderBuilder = undefined;
    b.sprites = &plain;
    b.color_sprites = &emoji;
    b.mask_under(.{ 0, 0 }, .{ 1, 1 }, .{ 0, 0, 50, 50 });
    try std.testing.expectEqual(@as(f32, 0), plain.items[0].clip_bounds[2]);
    try std.testing.expectEqual(@as(f32, 0), emoji.items[0].clip_bounds[2]);
    try std.testing.expect(emoji.items[1].clip_bounds[2] > 0); // drawn after the box
}
