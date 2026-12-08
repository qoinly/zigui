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
const semantics = @import("../semantics.zig");
const primitives = @import("../primitives.zig");
const Quad = primitives.Quad;

pub const RenderBuilder = builder.RenderBuilder;
pub const Theme = types.Theme;
const SizeF = @import("../geometry.zig").SizeF;
const Rgba = @import("../color.zig").Rgba;
pub const ScrollState = node.ScrollState;

// Measured on the built-in iOS 27 apps (Settings): a 44pt nav row under the safe area for
// the buttons, the large title on its own 52pt row below it, content 10pt below that.
pub const IOS_NAV_H: f32 = 44; // the nav row, below the status bar
// The large-title row. Scrolling moves the title up with the content; once it has climbed
// the whole row into the nav row it gives way to the small centered title and the band.
const IOS_LARGE_ROW: f32 = 52;
const IOS_LARGE_GAP: f32 = 10; // between the large-title row and the content
const IOS_LARGE_BASELINE: f32 = 45; // the large title's baseline, below its row's top
const IOS_SWAP_RAMP: f32 = 6; // the points over which the large title hands over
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
    inline_, // a small centered title; the band shows once content scrolls under it
    large, // a large title that collapses to the small one as the body scrolls
    large_sticky, // a large title that stays put; a frost ramps in as content scrolls under
    large_hide, // a large title that fades away entirely as the body scrolls down
};

pub const Icon = icon_render.Icon;

// A bar button in the trailing group: several share one glass capsule, as UIKit groups a
// navigation item's right bar buttons. rect_out reports the button's frame, where a menu it
// opens grows from.
pub const Action = struct {
    icon: Icon,
    // What a screen reader says for it ("Add", "Share"); empty reads the icon's name and the
    // semantics lint reports it.
    label: []const u8 = "",
    on_click: callbacks.ClickFn,
    ctx: ?*anyopaque = null, // defaults to the bar's ctx
    rect_out: ?*[4]f32 = null,
};

pub const MAX_ACTIONS = 3;

pub const Options = struct {
    title: []const u8,
    // A second line under the inline title (iOS 26's navigationItem.subtitle): the title
    // steps down to 16pt and the subtitle sits under it at 12pt. Empty: the one-line title.
    subtitle: []const u8 = "",
    style: Style = .inline_,
    scroll: ?*ScrollState = null, // the scrolled body; drives the collapse
    frost: bool = true, // a full-width frosted nav background (the scroll edge effect)
    search: ?[]const u8 = null, // a sticky search field below the nav (placeholder text)
    show_back: bool = false, // a circle glass back button raising the back request
    on_back: ?callbacks.ClickFn = null, // or one calling this (an app without a NavStack)
    on_action: ?callbacks.ClickFn = null, // an optional circle glass action button, right
    action_icon: ?Icon = null, // the action button's glyph
    actions: []const Action = &.{}, // the trailing group (instead of on_action)
    // What a screen reader says for the back and the single action button, in the app's words.
    back_label: []const u8 = "",
    action_label: []const u8 = "",
    // Points kept clear at the bar's end, past the trailing buttons: room for a control the
    // caller places there itself (adaptive.page's `trailing` beside its `actions`).
    end_room: f32 = 0,
    ctx: ?*anyopaque = null,
    theme: *const Theme,
    paint: ?*custom_paint.PaintContext = null,
};

const CIRCLE_D: f32 = 44; // the glass circle buttons' diameter (the iOS nav touch target)
// A group's capsule, measured on iOS 27: each glyph's center 23pt in from the capsule's end,
// neighbors 54pt apart (two buttons: a 100pt capsule, 44pt tall like the circles).
const GROUP_END: f32 = 23;
const GROUP_PITCH: f32 = 54;
const TITLE_GAP: f32 = 12; // an inline title's text box to a button beside it
// Measured on iOS 27 (navigationItem.subtitle): a 16pt semibold title on a baseline 20.33pt
// below the nav row's top, and a 12pt secondary subtitle on one 35.33pt below it.
const SUB_TITLE_SIZE: f32 = 16;
const SUB_TITLE_BASELINE: f32 = 61.0 / 3.0;
const SUB_SIZE: f32 = 12;
const SUB_BASELINE: f32 = 106.0 / 3.0;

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
        .large, .large_sticky, .large_hide => IOS_NAV_H + IOS_LARGE_ROW + IOS_LARGE_GAP,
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
    // A collapsing title never rests half way: its scroll snaps across the title row.
    if (opts.scroll) |s| s.snap_top = if (opts.style == .large) IOS_LARGE_ROW else 0;
    const collapse = std.math.clamp(offset / IOS_LARGE_ROW, 0, 1); // 0 expanded, 1 collapsed
    const swap = swap_of(offset);
    const frost_strength: f32 = switch (opts.style) {
        .none => 0,
        .inline_, .large_sticky => std.math.clamp(offset / IOS_BAND_RAMP, 0, 1),
        .large => swap,
        .large_hide => 0,
    };
    const small_a = small_alpha(opts.style, swap);
    const large_a = large_alpha(opts.style, swap, collapse);
    const lift = lift_of(opts.style, offset);
    // The search field fades with the bar in the hide style; otherwise it stays put (pinned).
    const search_a: f32 = if (opts.style == .large_hide) large_a else 1;
    // The scroll edge band (configurable); a search field extends it over the field's row.
    const one_row = opts.style == .none or opts.style == .inline_;
    const search_y = top + IOS_NAV_H + (if (one_row) 0 else IOS_LARGE_ROW);
    const bar_bottom = if (opts.search != null) search_y + SEARCH_H else top + IOS_NAV_H;
    const band_h = bar_bottom + IOS_BAND_PAD;
    if (opts.frost and frost_strength > 0.01) {
        if (opts.paint) |p| try scroll_edge(b, p, x, w, band_h, frost_strength, opts.theme);
    }
    const large_y = top + IOS_NAV_H - lift;
    const lead = controls_lead(x, w);
    const room = title_room(x + lead, w - lead, opts);
    try render_titles(b, x, w, top, large_y, opts, small_a, large_a, room);
    if (opts.search) |hint| {
        if (search_a > 0.01) try render_search(b, x, w, search_y, hint, search_a, opts.theme);
    }
    // Circle glass buttons (additive, any style): back at the left, optional action right.
    // Placed by `geometry`, which the screen reader's elements read too.
    const geo = geometry(x + lead, w - lead, top, opts);
    if (geo.back) |at| {
        if (opts.show_back) {
            const back = navigator.request_back;
            if (opts.paint) |p| try circle_button(b, at[0], at[1], .chevron_left, back, p, opts);
        } else if (opts.on_back) |cb| {
            try circle_button(b, at[0], at[1], .chevron_left, cb, opts.ctx, opts);
        }
    }
    if (geo.single) |at| if (opts.on_action) |cb| if (opts.action_icon) |ic| {
        try circle_button(b, at[0], at[1], ic, cb, opts.ctx, opts);
    };
    if (opts.actions.len > 0) try action_group(b, geo, opts);
    return SizeF.init(w, 0);
}

// The collapsing large title rides up with the content until it has crossed its row, then
// hands over to the small title and the band, so the two never show together. Sticky keeps the
// large title and ramps the band in on any scroll; hide fades the bar away.
fn swap_of(offset: f32) f32 {
    std.debug.assert(!std.math.isNan(offset));
    std.debug.assert(IOS_SWAP_RAMP > 0);
    return std.math.clamp((offset - (IOS_LARGE_ROW - IOS_SWAP_RAMP)) / IOS_SWAP_RAMP, 0, 1);
}

fn small_alpha(style: Style, swap: f32) f32 {
    std.debug.assert(swap >= 0 and swap <= 1);
    return switch (style) {
        .inline_ => 1,
        .none, .large_sticky, .large_hide => 0,
        .large => swap,
    };
}

fn large_alpha(style: Style, swap: f32, collapse: f32) f32 {
    std.debug.assert(swap >= 0 and swap <= 1);
    std.debug.assert(collapse >= 0 and collapse <= 1);
    return switch (style) {
        .none, .inline_ => 0,
        .large_sticky => 1,
        .large => 1 - swap,
        .large_hide => 1 - collapse,
    };
}

// Only the collapsing title moves with the content; the others hold their row.
fn lift_of(style: Style, offset: f32) f32 {
    std.debug.assert(!std.math.isNan(offset));
    return if (style == .large) @min(@max(offset, 0), IOS_LARGE_ROW) else 0;
}

// Where the bar's controls sit, for its drawing and its screen-reader elements alike: one
// source, so a VoiceOver cursor lands on what is drawn. Rects are x, y, w, h in window points.
pub const Geometry = struct {
    back: ?[4]f32 = null,
    title: ?[4]f32 = null, // the large title's row, or the inline title's room in the nav row
    single: ?[4]f32 = null, // on_action's circle
    slots: [MAX_ACTIONS][4]f32 = undefined, // each of `actions`, in order
    slot_count: u8 = 0,
    group_x: f32 = 0, // the actions' capsule starts here (glyphs are placed from it)
};

pub fn geometry(x: f32, w: f32, top: f32, opts: Options) Geometry {
    std.debug.assert(w > 0);
    std.debug.assert(opts.actions.len <= MAX_ACTIONS);
    var g: Geometry = .{};
    const y = top + (IOS_NAV_H - CIRCLE_D) / 2;
    if (opts.show_back or opts.on_back != null) g.back = .{ x + IOS_EDGE, y, CIRCLE_D, CIRCLE_D };
    if (opts.style != .none and opts.title.len > 0) g.title = title_rect(x, w, top, opts);
    const right = x + w - IOS_EDGE - opts.end_room;
    if (opts.on_action != null and opts.action_icon != null) {
        g.single = .{ right - CIRCLE_D, y, CIRCLE_D, CIRCLE_D };
    }
    const n = opts.actions.len;
    if (n == 0) return g;
    const gw = if (n == 1) CIRCLE_D else group_width(n);
    const slot = gw / @as(f32, @floatFromInt(n));
    g.group_x = right - gw;
    for (0..n) |i| {
        g.slots[i] = .{ g.group_x + slot * @as(f32, @floatFromInt(i)), y, slot, CIRCLE_D };
    }
    g.slot_count = @intCast(n);
    std.debug.assert(g.slot_count <= MAX_ACTIONS);
    return g;
}

// The large title while it shows more than the inline one; else the inline title's room.
fn title_rect(x: f32, w: f32, top: f32, opts: Options) [4]f32 {
    std.debug.assert(w > 0);
    std.debug.assert(top >= 0);
    const offset = if (opts.scroll) |sc| sc.y else 0;
    const collapse = std.math.clamp(offset / IOS_LARGE_ROW, 0, 1);
    const swap = swap_of(offset);
    const large = large_alpha(opts.style, swap, collapse) >= small_alpha(opts.style, swap);
    if (large) {
        const large_top = top + IOS_NAV_H - lift_of(opts.style, offset);
        return .{ x + IOS_EDGE, large_top, w - 2 * IOS_EDGE, IOS_LARGE_ROW };
    }
    const room = title_room(x, w, opts);
    return .{ room[0], top, room[1] - room[0], IOS_NAV_H };
}

// Unnamed, the back button reads "Back", as material's arrow does and UIKit's would.
pub fn back_words(opts: Options) []const u8 {
    std.debug.assert(opts.back_label.len < 1 << 16);
    return if (opts.back_label.len > 0) opts.back_label else "Back";
}

// The bar to a screen reader, in reading order: the back button, the title (a heading), the
// trailing buttons; at the places render draws them. `back_ctx` is the paint context the
// navigator's back request takes.
pub fn emit_semantics(
    sink: *semantics.Sink,
    x: f32,
    w: f32,
    opts: Options,
    back_ctx: ?*anyopaque,
) void {
    std.debug.assert(w > 0);
    std.debug.assert(opts.actions.len <= MAX_ACTIONS);
    if (builtin.os.tag != .ios) return;
    const top: f32 = @floatCast(custom_shell.safe_area_insets().top);
    const lead = controls_lead(x, w);
    emit_at(sink, geometry(x + lead, w - lead, top, opts), opts, back_ctx);
}

// How far the nav row's leading items move right to clear an iPad window's system controls,
// which sit in that row at the window's top left corner. 0 for a bar away from that corner.
fn controls_lead(x: f32, w: f32) f32 {
    std.debug.assert(w > 0);
    const controls = custom_shell.window_controls_inset();
    std.debug.assert(controls.left >= 0);
    if (controls.left == 0) return 0;
    const clear = custom_shell.safe_area_insets().left + controls.left;
    const lead = @max(clear - (x + IOS_EDGE), 0);
    return @min(lead, w / 2);
}

// What emit_semantics writes for a placed bar, on any host: tests read it there.
pub fn emit_at(sink: *semantics.Sink, g: Geometry, opts: Options, back_ctx: ?*anyopaque) void {
    std.debug.assert(g.slot_count == opts.actions.len);
    std.debug.assert(g.back == null or opts.show_back or opts.on_back != null);
    if (g.back) |at| {
        const go_back = BarButton{ .words = back_words(opts), .icon = .chevron_left };
        if (opts.show_back) {
            add_button(sink, at, go_back, navigator.request_back, back_ctx);
        } else if (opts.on_back) |cb| add_button(sink, at, go_back, cb, opts.ctx);
    }
    if (g.title) |rect| {
        sink.add(&.{ .role = .heading, .label = opts.title, .value = opts.subtitle }, bounds(rect));
    }
    if (g.single) |at| if (opts.on_action) |cb| {
        const button = BarButton{ .words = opts.action_label, .icon = opts.action_icon.? };
        add_button(sink, at, button, cb, opts.ctx);
    };
    for (opts.actions, 0..) |a, i| {
        const button = BarButton{ .words = a.label, .icon = a.icon };
        add_button(sink, g.slots[i], button, a.on_click, a.ctx orelse opts.ctx);
    }
}

const BarButton = struct { words: []const u8, icon: Icon };

// One bar button at (x, y) and `w` wide: its words, else its icon's name (the lint reports it).
fn add_button(
    sink: *semantics.Sink,
    at: [4]f32,
    button: BarButton,
    cb: callbacks.ClickFn,
    ctx: ?*anyopaque,
) void {
    std.debug.assert(at[2] > 0);
    std.debug.assert(at[1] >= 0);
    const name = if (button.words.len > 0) button.words else @tagName(button.icon);
    sink.add(&.{
        .role = .button,
        .label = button.words,
        .fallback = @tagName(button.icon),
        .key = semantics.key_of(name),
        .key_derived = true,
        .actions = .{ .activate = cb, .ctx = ctx },
    }, bounds(at));
}

fn bounds(r: [4]f32) @import("../geometry.zig").BoundsF {
    std.debug.assert(r[2] >= 0 and r[3] >= 0);
    return .{ .origin = .{ .x = r[0], .y = r[1] }, .size = .{ .width = r[2], .height = r[3] } };
}

// The trailing group's width: one button is the circle, more share a capsule.
fn group_width(n: usize) f32 {
    std.debug.assert(n > 0);
    std.debug.assert(n <= MAX_ACTIONS);
    if (n == 1) return CIRCLE_D;
    return 2 * GROUP_END + GROUP_PITCH * @as(f32, @floatFromInt(n - 1));
}

// The span an inline title may use: clear of the back button and of the trailing buttons.
fn title_room(x: f32, w: f32, opts: Options) [2]f32 {
    std.debug.assert(w > 0);
    std.debug.assert(opts.actions.len <= MAX_ACTIONS);
    const has_back = opts.show_back or opts.on_back != null;
    const left = x + IOS_EDGE + (if (has_back) CIRCLE_D + TITLE_GAP else 0);
    std.debug.assert(opts.end_room >= 0);
    var right = x + w - IOS_EDGE - opts.end_room;
    if (opts.actions.len > 0) right -= group_width(opts.actions.len) + TITLE_GAP;
    if (opts.on_action != null) right -= CIRCLE_D + TITLE_GAP;
    return .{ left, @max(right, left) };
}

// The trailing buttons in one glass capsule (more than one) at their geometry slots, each
// glyph on its own slot.
fn action_group(b: *RenderBuilder, g: Geometry, opts: Options) RenderError!void {
    std.debug.assert(opts.actions.len <= MAX_ACTIONS);
    std.debug.assert(opts.on_action == null); // one trailing control set
    std.debug.assert(g.slot_count == opts.actions.len);
    const n = opts.actions.len;
    if (n == 1) {
        const a = opts.actions[0];
        const at = g.slots[0];
        if (a.rect_out) |r| r.* = at;
        return circle_button(b, at[0], at[1], a.icon, a.on_click, a.ctx orelse opts.ctx, opts);
    }
    const y = g.slots[0][1];
    try glass(b, g.group_x, y, group_width(n), opts);
    for (opts.actions, 0..) |a, i| {
        const center = g.group_x + GROUP_END + GROUP_PITCH * @as(f32, @floatFromInt(i));
        const at = g.slots[i];
        if (a.rect_out) |r| r.* = at;
        if (opts.paint) |p| try p.add_hitbox(.{
            .x = at[0],
            .y = at[1],
            .w = at[2],
            .h = at[3],
            .on_click = a.on_click,
            .ctx = a.ctx orelse opts.ctx,
        });
        try glyph(b, center - CIRCLE_D / 2, y, a.icon, opts);
    }
}

// The small centered nav-row title (fades in with the frost) and the large left-aligned
// title (the iOS idiom); each draws only while its alpha is meaningful.
fn render_titles(
    b: *RenderBuilder,
    x: f32,
    w: f32,
    top: f32,
    large_y: f32, // the large-title row's top
    opts: Options,
    small_a: f32,
    large_a: f32,
    room: [2]f32, // the inline title's span, clear of the buttons
) RenderError!void {
    std.debug.assert(top >= 0);
    std.debug.assert(small_a >= 0);
    std.debug.assert(large_a >= 0);
    const theme = opts.theme;
    const title = opts.title;
    if (small_a > 0.01) {
        const c = fade(theme.foreground, small_a);
        if (opts.subtitle.len == 0) {
            const sty = label.Style{ .font_size = 17, .weight = .semi_bold, .color = c };
            const lm = label.measure(b, title, sty);
            const ty = top + (IOS_NAV_H - (lm.ascent + lm.descent)) / 2;
            try inline_line(b, x, w, ty, title, sty, room);
        } else {
            const sz = SUB_TITLE_SIZE;
            const sty = label.Style{ .font_size = sz, .weight = .semi_bold, .color = c };
            const lm = label.measure(b, title, sty);
            try inline_line(b, x, w, top + SUB_TITLE_BASELINE - lm.ascent, title, sty, room);
            const sc = fade(theme.muted_foreground, small_a);
            const ssty = label.Style{ .font_size = SUB_SIZE, .color = sc };
            const sm = label.measure(b, opts.subtitle, ssty);
            try inline_line(b, x, w, top + SUB_BASELINE - sm.ascent, opts.subtitle, ssty, room);
        }
    }
    if (large_a > 0.01) {
        const c = fade(theme.foreground, large_a);
        const sty = label.Style{ .font_size = IOS_LARGE_SIZE, .weight = .bold, .color = c };
        const lm = label.measure(b, title, sty);
        _ = try label.render(b, x + IOS_EDGE, large_y + IOS_LARGE_BASELINE - lm.ascent, title, sty);
    }
}

// One centered line of the inline title: centered on the bar while that clears the buttons;
// else it starts after the back button and truncates before the trailing ones, as UIKit's.
fn inline_line(
    b: *RenderBuilder,
    x: f32,
    w: f32,
    ty: f32,
    s: []const u8,
    sty: label.Style,
    room: [2]f32,
) RenderError!void {
    std.debug.assert(w > 0);
    std.debug.assert(room[1] >= room[0]);
    const lm = label.measure(b, s, sty);
    const centered = x + w / 2 - lm.width / 2;
    const fits = centered >= room[0] and centered + lm.width <= room[1];
    const tx = if (fits) centered else room[0];
    _ = try label.render_clamped(b, tx, ty, s, room[1] - tx, sty);
}

// A sticky search field below the nav row (over the frost): the search-tab idiom. Its
// alpha lets it fade out with the bar in the hide style.
fn render_search(
    b: *RenderBuilder,
    x: f32,
    w: f32,
    row_y: f32, // the search row's top
    placeholder: []const u8,
    alpha: f32,
    theme: *const Theme,
) RenderError!void {
    std.debug.assert(w > IOS_EDGE * 2);
    std.debug.assert(alpha > 0);
    std.debug.assert(alpha <= 1);
    const sy = row_y + 6;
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
    std.debug.assert(!(opts.show_back and opts.on_back != null)); // one back control only
    std.debug.assert(cy >= 0);
    if (opts.paint) |p| try p.add_hitbox(
        .{ .x = cx, .y = cy, .w = CIRCLE_D, .h = CIRCLE_D, .on_click = cb, .ctx = ctx },
    );
    try glass(b, cx, cy, CIRCLE_D, opts);
    try glyph(b, cx, cy, icon, opts);
}

// The glass shape of a circle (w = CIRCLE_D) or a group's capsule. The frost alone vanishes
// into a same-colored page: native glass lifts it a little toward white on both themes
// (iOS 27: 247 on a 242 page, 32 on black) with a faint rim.
fn glass(b: *RenderBuilder, gx: f32, gy: f32, gw: f32, opts: Options) RenderError!void {
    std.debug.assert(gw >= CIRCLE_D);
    std.debug.assert(gy >= 0);
    if (opts.paint) |p| p.add_frost(b, .{ gx, gy, gw, CIRCLE_D, CIRCLE_D / 2, 1 });
    const lift: f32 = if (opts.theme.background.is_light()) 0.55 else 0.12;
    var disc = Quad.init(gx, gy, gw, CIRCLE_D);
    _ = disc.set_background(fade(Rgba.white, lift));
    _ = disc.set_corner_radius(CIRCLE_D / 2);
    _ = disc.set_border_color(fade(opts.theme.foreground, 0.06));
    _ = disc.set_border_width(1);
    try b.append_quad(disc);
}

// A bar glyph centered in a CIRCLE_D square at (cx, cy).
fn glyph(b: *RenderBuilder, cx: f32, cy: f32, icon: Icon, opts: Options) RenderError!void {
    std.debug.assert(cy >= 0);
    std.debug.assert(!std.math.isNan(cx)); // negative mid slide: a parent page parallaxes left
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
