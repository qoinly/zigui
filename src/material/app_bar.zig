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
const semantics = @import("../semantics.zig");
const geometry = @import("../geometry.zig");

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
// With a subtitle, the small bar keeps its 64dp and stacks the title's 28dp line over a 16dp
// one in Label Medium (12sp medium) in the muted on-surface color (AppBarSmallTokens).
const TITLE_LINE: f32 = 28;
const SUBTITLE_LINE: f32 = 16;
const SUBTITLE_SIZE: f32 = 12;

// An action icon at the bar's end; rect_out reports its slot, where a menu it opens anchors.
pub const Action = struct {
    icon: icon_render.Icon,
    on_click: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque = null,
    rect_out: ?*[4]f32 = null,
    label: []const u8 = "", // what a screen reader calls it; empty reads the icon's name
};

pub const AppBarOptions = struct {
    show_back: bool = false,
    subtitle: []const u8 = "", // a line under the title (M3 Expressive's small bar subtitle)
    actions: []const Action = &.{}, // icon buttons at the end, in order
    end_room: f32 = 0, // kept clear past the actions, for a control the caller places there
    paint: ?*custom_paint.PaintContext = null,
    // Make the title a menu trigger (e.g. a workspace or account switcher): a chevron
    // follows it and a tap on either fires this with title_ctx.
    on_title: ?*const fn (ctx: ?*anyopaque) void = null,
    title_ctx: ?*anyopaque = null,
    back_label: []const u8 = "", // the back arrow's name for a screen reader (else "Back")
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
    const two = opts.subtitle.len > 0;
    const lines_top = y + (BAR_H - TITLE_LINE - SUBTITLE_LINE) / 2;
    const top = if (two)
        lines_top + (TITLE_LINE - (m.ascent + m.descent)) / 2
    else
        y + (BAR_H - (m.ascent + m.descent)) / 2;
    const n_actions: f32 = @floatFromInt(opts.actions.len);
    std.debug.assert(opts.end_room >= 0);
    const actions_w = if (opts.actions.len > 0) SLOT * n_actions + SLOT_INSET else 0;
    // Material keeps 16dp at the end when no action takes it.
    const end_w = opts.end_room + if (opts.actions.len > 0) actions_w else TITLE_X;
    if (opts.on_title) |cb| if (opts.paint) |p| {
        // Its wash and chevron center on the title's line, which a subtitle lifts.
        const mid = if (two) lines_top + TITLE_LINE / 2 else y + BAR_H / 2;
        const tm = TitleMenu{ .bar_end = x + w - end_w, .y = y, .mid = mid, .x = title_x };
        try title_menu(b, p, tm, m.width, cb, theme, opts.title_ctx);
    };
    _ = try label.render_clamped(b, title_x, top, title, x + w - end_w - title_x, ls);
    if (two) {
        const room = x + w - end_w - title_x;
        try subtitle_line(b, title_x, lines_top + TITLE_LINE, room, opts.subtitle, theme);
    }
    for (opts.actions, 0..) |a, i| {
        const ax = x + w - opts.end_room - actions_w + SLOT * @as(f32, @floatFromInt(i));
        try action_slot(b, ax, y + (BAR_H - SLOT) / 2, a, theme, opts);
    }
}

// The subtitle in its 16dp line under the title's, clamped to the title's room.
fn subtitle_line(
    b: *RenderBuilder,
    x: f32,
    line_top: f32,
    room: f32,
    text: []const u8,
    theme: *const Theme,
) RenderError!void {
    std.debug.assert(text.len > 0);
    std.debug.assert(!std.math.isNan(line_top));
    const ss = label.Style{
        .font_size = SUBTITLE_SIZE,
        .weight = .medium,
        .color = theme.muted_foreground,
    };
    const sm = label.measure(b, text, ss);
    const top = line_top + (SUBTITLE_LINE - (sm.ascent + sm.descent)) / 2;
    _ = try label.render_clamped(b, x, top, text, room, ss);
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

// Where a tappable title sits: the bar's top and the end of its room, the title's x and the
// middle of its line.
const TitleMenu = struct { bar_end: f32, y: f32, mid: f32, x: f32 };

// A tappable title: the down chevron after its ink and a hit area around both, the bar's
// height; the wash and chevron are centered on the title's line.
fn title_menu(
    b: *RenderBuilder,
    p: *custom_paint.PaintContext,
    at: TitleMenu,
    title_w: f32,
    cb: *const fn (ctx: ?*anyopaque) void,
    theme: *const Theme,
    ctx: ?*anyopaque,
) RenderError!void {
    std.debug.assert(title_w >= 0);
    std.debug.assert(at.bar_end > at.x);
    const y = at.y;
    const chevron_x = at.x + title_w + TITLE_GAP;
    const hit_x = at.x - TITLE_HIT_PAD;
    const hit_w = @min(chevron_x + TITLE_CHEVRON + TITLE_HIT_PAD, at.bar_end) - hit_x;
    if (p.is_hovered(hit_x, y, hit_w, BAR_H)) {
        var wash = Quad.init(hit_x, at.mid - TITLE_WASH_H / 2, hit_w, TITLE_WASH_H);
        _ = wash.set_background(.{ .r = 1, .g = 1, .b = 1, .a = 0.06 }).set_corner_radius(8);
        try b.append_quad(wash);
    }
    try p.add_hitbox(.{ .x = hit_x, .y = y, .w = hit_w, .h = BAR_H, .on_click = cb, .ctx = ctx });
    const glyph = icon_render.Style{ .point_size = TITLE_CHEVRON, .color = theme.muted_foreground };
    const ic = icon_render.Icon.chevron_down;
    const box_y = at.mid - TITLE_CHEVRON / 2;
    const c = TITLE_CHEVRON;
    _ = try icon_render.render_icon_centered_xy(b, chevron_x, box_y, c, c, ic, glyph);
}

// What a screen reader gets from the bar, from the geometry `render` draws: the back arrow,
// the title (a heading, or a button when it opens a menu), the subtitle and the actions.
pub fn emit(
    sink: *semantics.Sink,
    r: geometry.BoundsF,
    title: []const u8,
    opts: AppBarOptions,
) void {
    std.debug.assert(r.size.width >= 0);
    std.debug.assert(opts.end_room >= 0);
    const x = r.origin.x;
    const y = r.origin.y;
    const w = r.size.width;
    const slot_y = y + (BAR_H - SLOT) / 2;
    var title_x = x + TITLE_X;
    if (opts.show_back) if (opts.paint) |p| {
        sink.add(&.{
            .role = .button,
            .label = if (opts.back_label.len > 0) opts.back_label else "Back",
            .actions = .{ .activate = request_back, .ctx = p },
        }, bounds(x + SLOT_INSET, slot_y, SLOT, SLOT));
        title_x = x + TITLE_X_BACK;
    };
    const n_actions: f32 = @floatFromInt(opts.actions.len);
    const actions_w = if (opts.actions.len > 0) SLOT * n_actions + SLOT_INSET else 0;
    const end_w = opts.end_room + if (opts.actions.len > 0) actions_w else TITLE_X;
    const room = @max(x + w - end_w - title_x, 0);
    const two = opts.subtitle.len > 0;
    const lines_top = y + (BAR_H - TITLE_LINE - SUBTITLE_LINE) / 2;
    const title_y = if (two) lines_top else y;
    const title_h = if (two) TITLE_LINE else BAR_H;
    if (opts.on_title) |cb| {
        sink.add(&.{
            .role = .button,
            .label = title,
            .actions = .{ .activate = cb, .ctx = opts.title_ctx },
        }, bounds(title_x, title_y, room, title_h));
    } else if (title.len > 0) {
        sink.add(&.{ .role = .heading, .label = title }, bounds(title_x, title_y, room, title_h));
    }
    if (two) {
        const line = bounds(title_x, lines_top + TITLE_LINE, room, SUBTITLE_LINE);
        sink.add(&.{ .role = .text, .label = opts.subtitle }, line);
    }
    for (opts.actions, 0..) |a, i| {
        const ax = x + w - opts.end_room - actions_w + SLOT * @as(f32, @floatFromInt(i));
        sink.add(&.{
            .role = .button,
            .label = a.label,
            .fallback = @tagName(a.icon),
            .actions = .{ .activate = a.on_click, .ctx = a.ctx },
        }, bounds(ax, slot_y, SLOT, SLOT));
    }
}

fn bounds(x: f32, y: f32, w: f32, h: f32) geometry.BoundsF {
    std.debug.assert(w >= 0 and h >= 0);
    std.debug.assert(!std.math.isNan(x) and !std.math.isNan(y));
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}
