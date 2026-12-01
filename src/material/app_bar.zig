// The Material app bar: a flat themed band with a 1px bottom border, the title, and an
// optional back arrow. It takes layout space (64dp) at the top of the page.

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

// The Material 3 small top app bar: a 64dp band, a 22sp regular title (Title Large) 16dp
// from the start, or 72dp past a back arrow; the arrow and the end actions are 24dp icons
// in 48dp targets, 4dp in from the bar's ends.
pub const BAR_H: f32 = 64;
const SLOT: f32 = 48;
const SLOT_INSET: f32 = 4;
const ICON_SIZE: f32 = 24;
const TITLE_SIZE: f32 = 22;
const TITLE_X: f32 = 16;
const TITLE_X_BACK: f32 = 72;

// An action icon at the bar's end; rect_out reports its slot, where a menu it opens anchors.
pub const Action = struct {
    icon: icon_render.Icon,
    on_click: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque = null,
    rect_out: ?*[4]f32 = null,
};

pub const AppBarOptions = struct {
    show_back: bool = false,
    actions: []const Action = &.{}, // icon buttons at the end, in order
    paint: ?*custom_paint.PaintContext = null,
    // Make the title a menu trigger (e.g. a workspace or account switcher): a chevron
    // follows it and a tap on either fires this with title_ctx.
    on_title: ?*const fn (ctx: ?*anyopaque) void = null,
    title_ctx: ?*anyopaque = null,
};

const TITLE_CHEVRON: f32 = 16; // the down chevron after a tappable title
const TITLE_GAP: f32 = 4; // title to chevron
const TITLE_HIT_PAD: f32 = 8; // the tap target reaches this far past the ink
const TITLE_WASH_H: f32 = 40; // the title's hover pill, sized to the line, not the bar

// The flat themed band: theme background + a 1px bottom border (the title-band /
// sidebar idiom), the title at the start, and an optional back arrow whose 48dp
// target is hovered + clickable.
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

    var title_x = x + TITLE_X;
    if (opts.show_back) {
        try back_slot(b, x, y, w, theme, opts);
        title_x = x + TITLE_X_BACK;
    }
    std.debug.assert(title_x >= x); // the title never sits left of the bar origin

    const ls = label.Style{ .font_size = TITLE_SIZE, .color = theme.foreground };
    const m = label.measure(b, title, ls);
    const top = y + (BAR_H - (m.ascent + m.descent)) / 2;
    const n_actions: f32 = @floatFromInt(opts.actions.len);
    const actions_w = if (opts.actions.len > 0) SLOT * n_actions + SLOT_INSET else 0;
    // Material keeps 16dp at the end when no action takes it.
    const end_w = if (opts.actions.len > 0) actions_w else TITLE_X;
    if (opts.on_title) |cb| if (opts.paint) |p| {
        try title_menu(b, p, x + w - end_w, y, title_x, m.width, cb, theme, opts.title_ctx);
    };
    _ = try label.render_clamped(b, title_x, top, title, x + w - end_w - title_x, ls);
    for (opts.actions, 0..) |a, i| {
        const ax = x + w - actions_w + SLOT * @as(f32, @floatFromInt(i));
        try action_slot(b, ax, y + (BAR_H - SLOT) / 2, a, theme, opts);
    }
}

// An action's 48dp target at the bar's end, hovered and clickable, as the back slot. Android
// draws its overflow as vertical dots, so a horizontal ellipsis turns upright here.
fn action_slot(
    b: *RenderBuilder,
    ax: f32,
    y: f32,
    a: Action,
    theme: *const Theme,
    opts: AppBarOptions,
) RenderError!void {
    std.debug.assert(!std.math.isNan(ax)); // negative mid slide, as a page leaves
    std.debug.assert(a.ctx != null); // app_bar defaults it to the run state
    if (a.rect_out) |r| r.* = .{ ax, y, SLOT, SLOT };
    if (opts.paint) |p| {
        if (p.is_hovered(ax, y, SLOT, SLOT)) {
            var wash = Quad.init(ax, y, SLOT, SLOT);
            _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 });
            try b.append_quad(wash);
        }
        try p.add_hitbox(.{
            .x = ax,
            .y = y,
            .w = SLOT,
            .h = SLOT,
            .on_click = a.on_click,
            .ctx = a.ctx,
        });
    }
    const glyph: icon_render.Icon = if (a.icon == .ellipsis) .ellipsis_vertical else a.icon;
    _ = try icon_render.render_icon_centered_xy(b, ax, y, SLOT, SLOT, glyph, .{
        .point_size = ICON_SIZE,
        .color = theme.foreground,
    });
}

// The back arrow in its 48dp target at the start, hovered and clickable; it raises the back
// request.
fn back_slot(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    theme: *const Theme,
    opts: AppBarOptions,
) RenderError!void {
    std.debug.assert(opts.show_back);
    std.debug.assert(w >= TITLE_X_BACK); // the bar must seat the arrow and the title after it
    const sx = x + SLOT_INSET;
    const sy = y + (BAR_H - SLOT) / 2;
    if (opts.paint) |p| {
        if (p.is_hovered(sx, sy, SLOT, SLOT)) {
            var wash = Quad.init(sx, sy, SLOT, SLOT);
            _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 });
            try b.append_quad(wash);
        }
        try p.add_hitbox(.{
            .x = sx,
            .y = sy,
            .w = SLOT,
            .h = SLOT,
            .on_click = request_back,
            .ctx = p,
        });
    }
    _ = try icon_render.render_icon_centered_xy(b, sx, sy, SLOT, SLOT, .arrow_left, .{
        .point_size = ICON_SIZE,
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
        var wash = Quad.init(hit_x, y + (BAR_H - TITLE_WASH_H) / 2, hit_w, TITLE_WASH_H);
        _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 }).set_corner_radius(8);
        try b.append_quad(wash);
    }
    try p.add_hitbox(.{ .x = hit_x, .y = y, .w = hit_w, .h = BAR_H, .on_click = cb, .ctx = ctx });
    const glyph = icon_render.Style{ .point_size = TITLE_CHEVRON, .color = theme.muted_foreground };
    const ic = icon_render.Icon.chevron_down;
    _ = try icon_render.render_icon_centered_xy(b, chevron_x, y, TITLE_CHEVRON, BAR_H, ic, glyph);
}
