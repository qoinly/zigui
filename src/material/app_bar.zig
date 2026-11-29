// The Material app bar: a flat themed band with a 1px bottom border, the title, and an
// optional back chevron. It takes layout space (48dp) at the top of the page.

const std = @import("std");
const render_root = @import("../render/root.zig");
const RenderBuilder = render_root.RenderBuilder;
const RenderError = render_root.RenderError;
const types = @import("../window/types.zig");
const Theme = types.Theme;
const label = @import("../render/label.zig");
const icon_render = @import("../render/icon.zig");
const custom_paint = @import("../window/paint.zig");
const Quad = @import("../primitives.zig").Quad;
const request_back = @import("../kit/navigator.zig").request_back;

pub const BAR_H: f32 = 48;

pub const AppBarOptions = struct {
    show_back: bool = false,
    paint: ?*custom_paint.PaintContext = null,
    // Make the title a menu trigger (e.g. a workspace or account switcher): a chevron
    // follows it and a tap on either fires this with title_ctx.
    on_title: ?*const fn (ctx: ?*anyopaque) void = null,
    title_ctx: ?*anyopaque = null,
};

const TITLE_CHEVRON: f32 = 16; // the down chevron after a tappable title
const TITLE_GAP: f32 = 4; // title to chevron
const TITLE_HIT_PAD: f32 = 8; // the tap target reaches this far past the ink

// The flat themed band: theme background + a 1px bottom border (the title-band /
// sidebar idiom), the centered title, and an optional left back-chevron whose
// square slot is hovered + clickable.
pub fn render(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    title: []const u8,
    theme: *const Theme,
    opts: AppBarOptions,
) RenderError!void {
    std.debug.assert(w > 0);
    var bar = Quad.init(x, y, w, BAR_H);
    _ = bar.set_background(theme.background);
    try b.append_quad(bar);
    var sep = Quad.init(x, y + BAR_H - 1, w, 1);
    _ = sep.set_background(theme.border);
    try b.append_quad(sep);

    // The title's ink, not its text box, lands on the 16pt content edge: a 17pt semibold
    // capital starts about 1pt into its advance.
    var title_x = x + 15;
    if (opts.show_back) {
        try back_slot(b, x, y, w, theme, opts);
        title_x = x + BAR_H;
    }
    std.debug.assert(title_x >= x); // the title never sits left of the bar origin

    const ls = label.Style{ .font_size = 17, .weight = .semi_bold, .color = theme.foreground };
    const m = label.measure(b, title, ls);
    const top = y + (BAR_H - (m.ascent + m.descent)) / 2;
    if (opts.on_title) |cb| if (opts.paint) |p| {
        try title_menu(b, p, x + w, y, title_x, m.width, cb, theme, opts.title_ctx);
    };
    _ = try label.render(b, title_x, top, title, ls);
}

// The left back-chevron in a square slot, hovered and clickable; it raises the back request.
fn back_slot(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    theme: *const Theme,
    opts: AppBarOptions,
) RenderError!void {
    std.debug.assert(opts.show_back);
    std.debug.assert(w >= BAR_H); // the bar must seat the square chevron slot
    if (opts.paint) |p| {
        if (p.is_hovered(x, y, BAR_H, BAR_H)) {
            var wash = Quad.init(x, y, BAR_H, BAR_H);
            _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 });
            try b.append_quad(wash);
        }
        try p.add_hitbox(.{
            .x = x,
            .y = y,
            .w = BAR_H,
            .h = BAR_H,
            .on_click = request_back,
            .ctx = p,
        });
    }
    _ = try icon_render.render_icon_centered_xy(b, x, y, BAR_H, BAR_H, .chevron_left, .{
        .point_size = 22,
        .color = theme.foreground,
    });
}

// A tappable title: the down chevron after its ink and a hit area around both.
fn title_menu(
    b: *RenderBuilder,
    p: *custom_paint.PaintContext,
    bar_end: f32,
    y: f32,
    title_x: f32,
    title_w: f32,
    cb: *const fn (ctx: ?*anyopaque) void,
    theme: *const Theme,
    ctx: ?*anyopaque,
) RenderError!void {
    std.debug.assert(title_w >= 0);
    std.debug.assert(bar_end > title_x);
    const chevron_x = title_x + title_w + TITLE_GAP;
    const hit_x = title_x - TITLE_HIT_PAD;
    const hit_w = @min(chevron_x + TITLE_CHEVRON + TITLE_HIT_PAD, bar_end) - hit_x;
    if (p.is_hovered(hit_x, y, hit_w, BAR_H)) {
        var wash = Quad.init(hit_x, y + 6, hit_w, BAR_H - 12);
        _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 }).set_corner_radius(8);
        try b.append_quad(wash);
    }
    try p.add_hitbox(.{ .x = hit_x, .y = y, .w = hit_w, .h = BAR_H, .on_click = cb, .ctx = ctx });
    const glyph = icon_render.Style{ .point_size = TITLE_CHEVRON, .color = theme.muted_foreground };
    const ic = icon_render.Icon.chevron_down;
    _ = try icon_render.render_icon_centered_xy(b, chevron_x, y, TITLE_CHEVRON, BAR_H, ic, glyph);
}
