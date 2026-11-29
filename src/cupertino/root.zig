// Cupertino: the iOS design language, drawn the way the built-in iOS apps look (measured on
// them). Reach for these on an iOS-only screen; zigui.adaptive picks per platform.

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
const nav_bar_kit = @import("nav_bar.zig");

pub const NavBarStyle = nav_bar_kit.Style;
// Where content under the nav bar starts, below f.body.origin.y: it floats over the body.
pub const nav_bar_inset = nav_bar_kit.content_inset;
// The nav row's height (its buttons and inline title center in it), below f.body.origin.y.
pub const nav_row_height = nav_bar_kit.IOS_NAV_H;

pub const NavBar = struct {
    style: NavBarStyle = .inline_,
    scroll: ?*nav_bar_kit.ScrollState = null, // the body under it: collapse + scroll edge
    frost: bool = true,
    search: ?[]const u8 = null,
    show_back: bool = false, // a glass back button raising the back request handle_back pops
    on_back: ?callbacks.ClickFn = null, // or one calling the app's own handler (no NavStack)
    on_action: ?callbacks.ClickFn = null,
    action_icon: ?nav_bar_kit.Icon = null,
    ctx: ?*anyopaque = null, // for on_back / on_action; defaults to the run state
};

const NavBarSpec = struct {
    theme: *const types.Theme,
    paint: *custom_paint.PaintContext,
    title: []const u8,
    o: NavBar,

    fn measure(b: *RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *NavBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(!(self.o.show_back and self.o.on_back != null));
        std.debug.assert(nav_bar_kit.height() >= 0);
        return geometry.SizeF.init(0, nav_bar_kit.height());
    }

    fn draw(b: *RenderBuilder, ctx: *anyopaque, r: geometry.BoundsF) RenderError!void {
        const self: *NavBarSpec = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        if (r.size.width <= 0) return;
        _ = try nav_bar_kit.render(b, r.origin.x, r.origin.y, r.size.width, .{
            .title = self.title,
            .style = self.o.style,
            .scroll = self.o.scroll,
            .frost = self.o.frost,
            .search = self.o.search,
            .show_back = self.o.show_back,
            .on_back = self.o.on_back,
            .on_action = self.o.on_action,
            .action_icon = self.o.action_icon,
            .ctx = self.o.ctx,
            .theme = self.theme,
            .paint = self.paint,
        });
    }
};

// The iOS nav bar: floats over the body (no layout space) with a frosted scroll edge.
pub fn nav_bar(title: []const u8, o: NavBar) *node.Node {
    std.debug.assert(!(o.show_back and o.on_back != null)); // one back button, one handler
    const fc = frame_ctx.get();
    const spec = fc.arena.create(NavBarSpec) catch @panic("node arena oom");
    spec.* = .{ .theme = fc.theme, .paint = fc.paint, .title = title, .o = o };
    if (spec.o.ctx == null) spec.o.ctx = fc.state;
    return node.leaf(fc.arena, NavBarSpec.measure, NavBarSpec.draw, spec);
}
