// A QR code drawn as filled rects: each row's runs of dark modules become one quad, sized to
// whole device pixels so every module edge is crisp. The app encodes the matrix once
// (zigui.qr.encode) and keeps it; the node only draws it.
const std = @import("std");
const builder = @import("../render/builder.zig");
const primitives = @import("../primitives.zig");
const geometry = @import("../geometry.zig");
const node = @import("../node.zig");
const color = @import("../color.zig");
const qr = @import("../qr/qr.zig");

const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const Quad = primitives.Quad;
const SizeF = geometry.SizeF;
const BoundsF = geometry.BoundsF;
const Rgba = color.Rgba;

pub const Options = struct {
    // The side, quiet zone included, in points. The modules take the largest whole number
    // of device pixels that fits, so the drawn code can be a little smaller, centered.
    size: f32 = 200,
    // Light modules around the code. Scanners want 4; 2 still reads on a plain background.
    quiet: u8 = 4,
    // Dark on light, whatever the theme: scanners expect it, and an inverted code fails on
    // many of them.
    fg: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    bg: Rgba = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
};

const Spec = struct {
    m: *const qr.Matrix,
    opts: Options,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) SizeF {
        _ = b;
        const self: *Spec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.opts.size > 0);
        std.debug.assert(self.m.size >= 21);
        return SizeF.init(self.opts.size, self.opts.size);
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: BoundsF) RenderError!void {
        const self: *Spec = @ptrCast(@alignCast(ctx));
        std.debug.assert(b.scale_factor > 0);
        std.debug.assert(r.size.width >= 0);
        std.debug.assert(r.size.height >= 0);
        try render(b, self.m, self.opts, r);
    }
};

// Where each module lands: its side and the code's top-left, both on the device pixel grid.
pub const Grid = struct { module: f32, x: f32, y: f32 };

pub fn grid(scale: f32, n: u8, quiet: u8, r: BoundsF) Grid {
    std.debug.assert(scale > 0);
    std.debug.assert(n >= 21);
    const side = @min(r.size.width, r.size.height);
    const across: f32 = @floatFromInt(@as(u32, n) + 2 * @as(u32, quiet));
    // At least one device pixel a module: smaller than that cannot be read anyway.
    const px = @max(1, @floor(side * scale / across));
    const module = px / scale;
    const used = module * @as(f32, @floatFromInt(n));
    const x = @round((r.origin.x + (r.size.width - used) / 2) * scale) / scale;
    const y = @round((r.origin.y + (r.size.height - used) / 2) * scale) / scale;
    return .{ .module = module, .x = x, .y = y };
}

pub fn render(b: *RenderBuilder, m: *const qr.Matrix, o: Options, r: BoundsF) RenderError!void {
    std.debug.assert(m.size >= 21);
    std.debug.assert(m.size <= qr.max_size);
    std.debug.assert(o.size > 0);
    var bg = Quad.init(r.origin.x, r.origin.y, r.size.width, r.size.height);
    _ = bg.set_background(o.bg);
    try b.append_quad(bg);
    const g = grid(b.scale_factor, m.size, o.quiet, r);
    // The quad shader softens a fill's outermost device pixel, so two runs that meet leave a
    // faint line between them. Half a pixel more on every side closes it.
    const bleed = 0.5 / b.scale_factor;
    for (0..m.size) |y| {
        var x: usize = 0;
        while (x < m.size) {
            if (!m.get(x, y)) {
                x += 1;
                continue;
            }
            const start = x;
            while (x < m.size and m.get(x, y)) x += 1;
            const fx = g.x + g.module * @as(f32, @floatFromInt(start));
            const fy = g.y + g.module * @as(f32, @floatFromInt(y));
            const run = g.module * @as(f32, @floatFromInt(x - start));
            var q = Quad.init(fx - bleed, fy - bleed, run + 2 * bleed, g.module + 2 * bleed);
            _ = q.set_background(o.fg);
            try b.append_quad(q);
        }
    }
}

pub fn view(a: std.mem.Allocator, m: *const qr.Matrix, opts: Options) *node.Node {
    std.debug.assert(m.size >= 21);
    std.debug.assert(opts.size > 0);
    const spec = a.create(Spec) catch @panic("node arena oom");
    spec.* = .{ .m = m, .opts = opts };
    return node.leaf(a, Spec.measure, Spec.draw, spec);
}

test "qr_code: modules land on whole device pixels, centered in the box" {
    const r = BoundsF{
        .origin = .{ .x = 10.3, .y = 20 },
        .size = .{ .width = 200, .height = 200 },
    };
    // 2.625 is a common Android density; version 1 with a 4-module quiet zone is 29 across.
    const g = grid(2.625, 21, 4, r);
    const px = g.module * 2.625;
    try std.testing.expectApproxEqAbs(@round(px), px, 1e-4);
    try std.testing.expectEqual(@as(f32, 18), @round(px)); // floor(525 / 29)
    try std.testing.expectApproxEqAbs(@round(g.x * 2.625), g.x * 2.625, 1e-3);
    const used = g.module * 21;
    try std.testing.expect(@abs((g.x - r.origin.x) - (r.size.width - used) / 2) < 1);
    // A box too small still gives every module a pixel.
    const small = BoundsF{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 10, .height = 10 } };
    const tiny = grid(1, 57, 4, small);
    try std.testing.expectEqual(@as(f32, 1), tiny.module);
}
