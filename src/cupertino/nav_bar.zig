// The Cupertino nav bar. Content scrolls under it (edge-to-edge per Apple's HIG);
// the frost is the scroll edge effect. It floats (reserves no flow space). Several
// native styles via `style`: a small inline title, or a large title that either
// collapses to the inline one as the body scrolls, stays put while a frost ramps in, or
// fades away entirely as the body scrolls down.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../window/types.zig");
const builder = @import("../render/builder.zig");
const RenderError = builder.RenderError;
const label = @import("../render/label.zig");
const icon_render = @import("../render/icon.zig");
const callbacks = @import("../callbacks.zig");
const custom_paint = @import("../window/paint.zig");
const custom_shell = @import("../custom_shell.zig");
const navigator = @import("../kit/navigator.zig");
const node = @import("../node.zig");
const primitives = @import("../primitives.zig");
const Quad = primitives.Quad;

pub const RenderBuilder = builder.RenderBuilder;
pub const Theme = types.Theme;
const SizeF = @import("../geometry.zig").SizeF;
const Rgba = @import("../color.zig").Rgba;
pub const ScrollState = node.ScrollState;

// Measured on the built-in iOS 26 apps (Photos): a 44pt nav row under the safe area, its
// buttons and the large title sharing that row, content starting 10pt below it.
pub const IOS_NAV_H: f32 = 44; // the nav row, below the status bar
const IOS_LARGE_H: f32 = 48; // the scroll distance over which the large title collapses
const IOS_LARGE_GAP: f32 = 10; // between a large-title row and the content
// Between a pushed page's nav row and its content (Settings > General: 27.7pt on iOS 26).
const IOS_INLINE_GAP: f32 = 24;
// The scroll edge (Settings > Appearance, iOS 27): once content scrolls under the bar, a frost
// band covers it down to 10pt below the nav row and ends on a one-pixel hairline. At rest it
// is gone. It ramps in over the first points of scroll.
const IOS_BAND_PAD: f32 = 10;
const IOS_BAND_RAMP: f32 = 12;
const IOS_LARGE_SIZE: f32 = 34;
const IOS_EDGE: f32 = 16; // the title's and the buttons' inset from the screen edges
const SEARCH_H: f32 = 52; // the sticky search-field row, below the nav row

pub const Style = enum {
    none, // no nav title (the page supplies its own, e.g. inside the content)
    inline_, // a small centered title, always frosted
    large, // a large title that collapses to the small one as the body scrolls
    large_sticky, // a large title that stays put; a frost ramps in as content scrolls under
    large_hide, // a large title that fades away entirely as the body scrolls down
};

pub const Icon = icon_render.Icon;

pub const Options = struct {
    title: []const u8,
    style: Style = .inline_,
    scroll: ?*ScrollState = null, // the scrolled body; drives the collapse
    frost: bool = true, // a full-width frosted nav background (the scroll edge effect)
    search: ?[]const u8 = null, // a sticky search field below the nav (placeholder text)
    show_back: bool = false, // a circle glass back button raising the back request
    on_back: ?callbacks.ClickFn = null, // or one calling this (an app without a NavStack)
    on_action: ?callbacks.ClickFn = null, // an optional circle glass action button, right
    action_icon: ?Icon = null, // the action button's glyph
    ctx: ?*anyopaque = null,
    theme: *const Theme,
    paint: ?*custom_paint.PaintContext = null,
};

const CIRCLE_D: f32 = 44; // the glass circle buttons' diameter (the iOS nav touch target)

// iOS floats the bar (no flow space); other platforms reserve the nav row.
pub fn height() f32 {
    return if (builtin.os.tag == .ios) 0 else IOS_NAV_H;
}

// Where a body under the bar starts its content, below the safe-area top: it scrolls under
// the frosted bar from there.
pub fn content_inset(style: Style, search: bool) f32 {
    const rows: f32 = switch (style) {
        .none => IOS_NAV_H,
        .inline_ => IOS_NAV_H + IOS_INLINE_GAP,
        .large, .large_sticky, .large_hide => IOS_NAV_H + IOS_LARGE_GAP,
    };
    return rows + if (search) SEARCH_H else 0;
}

pub fn render(b: *RenderBuilder, x: f32, y: f32, w: f32, opts: Options) RenderError!SizeF {
    std.debug.assert(w > 0);
    if (builtin.os.tag != .ios) return SizeF.init(w, IOS_NAV_H);
    _ = y;
    const top: f32 = @floatCast(custom_shell.safe_area_insets().top);
    std.debug.assert(top >= 0);
    const offset = if (opts.scroll) |s| s.y else 0;
    const collapse = std.math.clamp(offset / IOS_LARGE_H, 0, 1); // 0 expanded, 1 collapsed
    // For the collapsing large title: it fades over the first part of the scroll; the frost
    // + small title ramp in only after it is gone, so a visible large title never sits on a
    // card. Sticky keeps the large title and ramps the frost in on any scroll; hide fades
    // the whole bar (and its frost) away.
    const frost_strength: f32 = switch (opts.style) {
        .none => 1,
        .inline_, .large_sticky => std.math.clamp(offset / IOS_BAND_RAMP, 0, 1),
        .large => std.math.clamp((collapse - 0.6) / 0.4, 0, 1),
        .large_hide => 0,
    };
    const small_a: f32 = switch (opts.style) {
        .inline_ => 1,
        .none, .large_sticky, .large_hide => 0,
        .large => frost_strength,
    };
    const large_a: f32 = switch (opts.style) {
        .none, .inline_ => 0,
        .large_sticky => 1,
        .large => std.math.clamp(1 - collapse / 0.6, 0, 1),
        .large_hide => std.math.clamp(1 - collapse, 0, 1),
    };
    // The search field fades with the bar in the hide style; otherwise it stays put (pinned).
    const search_a: f32 = if (opts.style == .large_hide) large_a else 1;
    // The scroll edge band (configurable); a search field extends it over the field's row.
    const band_h = top + IOS_NAV_H + IOS_BAND_PAD + (if (opts.search != null) SEARCH_H else 0);
    if (opts.frost and frost_strength > 0.01) {
        if (opts.paint) |p| try scroll_edge(b, p, x, w, band_h, frost_strength, opts.theme);
    }
    try render_titles(b, x, w, top, opts.title, small_a, large_a, opts.theme);
    if (opts.search) |placeholder| {
        if (search_a > 0.01) try render_search(b, x, w, top, placeholder, search_a, opts.theme);
    }
    // Circle glass buttons (additive, any style): back at the left, optional action right.
    const button_y = top + (IOS_NAV_H - CIRCLE_D) / 2;
    const back_x = x + IOS_EDGE;
    if (opts.show_back) {
        const back = navigator.request_back;
        if (opts.paint) |p| try circle_button(b, back_x, button_y, .chevron_left, back, p, opts);
    } else if (opts.on_back) |cb| {
        try circle_button(b, back_x, button_y, .chevron_left, cb, opts.ctx, opts);
    }
    if (opts.on_action) |cb| {
        const ax = x + w - IOS_EDGE - CIRCLE_D;
        if (opts.action_icon) |ic| try circle_button(b, ax, button_y, ic, cb, opts.ctx, opts);
    }
    return SizeF.init(w, 0);
}

// The small centered nav-row title (fades in with the frost) and the large left-aligned
// title (the iOS idiom); each draws only while its alpha is meaningful.
fn render_titles(
    b: *RenderBuilder,
    x: f32,
    w: f32,
    top: f32,
    title: []const u8,
    small_a: f32,
    large_a: f32,
    theme: *const Theme,
) RenderError!void {
    if (small_a > 0.01) {
        const c = fade(theme.foreground, small_a);
        const sty = label.Style{ .font_size = 17, .weight = .semi_bold, .color = c };
        const lm = label.measure(b, title, sty);
        const ty = top + (IOS_NAV_H - (lm.ascent + lm.descent)) / 2;
        _ = try label.render(b, x + w / 2 - lm.width / 2, ty, title, sty);
    }
    if (large_a > 0.01) {
        const c = fade(theme.foreground, large_a);
        const sty = label.Style{ .font_size = IOS_LARGE_SIZE, .weight = .bold, .color = c };
        const lm = label.measure(b, title, sty);
        const ty = top + (IOS_NAV_H - (lm.ascent + lm.descent)) / 2;
        _ = try label.render(b, x + IOS_EDGE, ty, title, sty);
    }
}

// A sticky search field below the nav row (over the frost): the search-tab idiom. Its
// alpha lets it fade out with the bar in the hide style.
fn render_search(
    b: *RenderBuilder,
    x: f32,
    w: f32,
    top: f32,
    placeholder: []const u8,
    alpha: f32,
    theme: *const Theme,
) RenderError!void {
    const sy = top + IOS_NAV_H + 6;
    const fh: f32 = SEARCH_H - 16;
    var field = Quad.init(x + IOS_EDGE, sy, w - IOS_EDGE * 2, fh);
    _ = field.set_background(fade(theme.foreground, 0.14 * alpha));
    _ = field.set_corner_radius(10);
    try b.append_quad(field);
    const isz: f32 = 18;
    const muted = fade(theme.muted_foreground, alpha);
    const iy = sy + (fh - isz) / 2;
    _ = try icon_render.render_icon_centered_xy(b, x + 24, iy, isz, isz, .search, .{
        .point_size = 16,
        .color = muted,
    });
    const sty = label.Style{ .font_size = 15, .weight = .medium, .color = muted };
    const lm = label.measure(b, placeholder, sty);
    const ty = sy + (fh - (lm.ascent + lm.descent)) / 2;
    _ = try label.render(b, x + 24 + isz + 8, ty, placeholder, sty);
}

// The frost band under the bar and the hairline that closes it, both at `strength`.
fn scroll_edge(
    b: *RenderBuilder,
    p: *custom_paint.PaintContext,
    x: f32,
    w: f32,
    h: f32,
    strength: f32,
    theme: *const Theme,
) RenderError!void {
    std.debug.assert(h > 0);
    std.debug.assert(strength > 0 and strength <= 1);
    // Edge to edge, past the side safe insets a landscape body leaves.
    const sides = custom_shell.safe_area_insets();
    const bx = x - sides.left;
    const bw = w + sides.left + sides.right;
    p.add_frost(b, .{ bx, 0, bw, h, 0, strength });
    const px = 1 / @max(p.scale_factor, 1);
    var line = Quad.init(bx, h - px, bw, px);
    _ = line.set_background(fade(theme.foreground, 0.12 * strength));
    try b.append_quad(line);
}

// A circle Liquid-Glass button (the modern iOS nav idiom): a frosted disc + a glyph,
// sticky over the scrolling content.
fn circle_button(
    b: *RenderBuilder,
    cx: f32,
    cy: f32,
    icon: Icon,
    cb: callbacks.ClickFn,
    ctx: ?*anyopaque,
    opts: Options,
) RenderError!void {
    std.debug.assert(CIRCLE_D > 0);
    if (opts.paint) |p| {
        p.add_frost(b, .{ cx, cy, CIRCLE_D, CIRCLE_D, CIRCLE_D / 2, 1 });
        try p.add_hitbox(
            .{ .x = cx, .y = cy, .w = CIRCLE_D, .h = CIRCLE_D, .on_click = cb, .ctx = ctx },
        );
    }
    // The frost alone vanishes into a same-colored page. Native glass lifts the disc a little
    // toward white on both themes (iOS 27: 247 on a 242 page, 32 on black) with a faint rim.
    const lift: f32 = if (opts.theme.background.is_light()) 0.55 else 0.12;
    var disc = Quad.init(cx, cy, CIRCLE_D, CIRCLE_D);
    _ = disc.set_background(fade(Rgba.white, lift));
    _ = disc.set_corner_radius(CIRCLE_D / 2);
    _ = disc.set_border_color(fade(opts.theme.foreground, 0.06));
    _ = disc.set_border_width(1);
    try b.append_quad(disc);
    const isz: f32 = 24;
    const iy = cy + (CIRCLE_D - isz) / 2;
    _ = try icon_render.render_icon_centered_xy(b, cx, iy, CIRCLE_D, isz, icon, .{
        .point_size = 21,
        .color = opts.theme.foreground,
    });
}

fn fade(c: Rgba, a: f32) Rgba {
    std.debug.assert(a >= 0);
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * a };
}
