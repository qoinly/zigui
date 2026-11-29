// Material: the Android (and desktop) design language. Reach for these on a screen that is
// never iOS; zigui.adaptive picks per platform.

const std = @import("std");
const frame_ctx = @import("../frame_ctx.zig");
const node = @import("../node.zig");
const geometry = @import("../geometry.zig");
const builder = @import("../render/builder.zig");
const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const callbacks = @import("../callbacks.zig");
const custom_paint = @import("../window/paint.zig");
const types = @import("../window/types.zig");
const app_bar_kit = @import("app_bar.zig");

// The app bar's height; content below it sizes against it.
pub const app_bar_height = app_bar_kit.BAR_H;

pub const AppBar = struct {
    show_back: bool = false, // a back chevron raising the back request handle_back pops
    on_title: ?callbacks.ClickFn = null, // a tappable title with a chevron (a switcher)
    title_ctx: ?*anyopaque = null, // defaults to the run state
};

const AppBarSpec = struct {
    theme: *const types.Theme,
    paint: *custom_paint.PaintContext,
    title: []const u8,
    o: AppBar,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *AppBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.title.len < std.math.maxInt(u32));
        std.debug.assert(app_bar_kit.BAR_H > 0);
        return geometry.SizeF.init(0, app_bar_kit.BAR_H);
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: geometry.BoundsF) RenderError!void {
        const self: *AppBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        try app_bar_kit.render(b, r.origin.x, r.origin.y, r.size.width, self.title, self.theme, .{
            .show_back = self.o.show_back,
            .paint = self.paint,
            .on_title = self.o.on_title,
            .title_ctx = self.o.title_ctx,
        });
    }
};

// The flat app bar: takes app_bar_height at the top of the page.
pub fn app_bar(title: []const u8, o: AppBar) *node.Node {
    const fc = frame_ctx.get();
    const spec = fc.arena.create(AppBarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = fc.theme, .paint = fc.paint, .title = title, .o = o };
    if (spec.o.title_ctx == null) spec.o.title_ctx = fc.state;
    std.debug.assert(spec.o.title_ctx != null or spec.o.on_title == null);
    return node.leaf(fc.arena, AppBarSpec.measure, AppBarSpec.draw, spec);
}
