// The Material 3 settings list: accent section labels over soft rounded cards, rows with a
// tinted glyph, the title and optional supporting text that wraps, and the M3 switch.

const std = @import("std");
const node = @import("../node.zig");
const semantics = @import("../semantics.zig");
const kit_nodes = @import("../kit_nodes.zig");
const types = @import("../window/types.zig");
const callbacks = @import("../callbacks.zig");
const Icon = @import("../icon.zig").Icon;
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;

const A = std.mem.Allocator;
const Node = node.Node;
const Theme = types.Theme;

const RADIUS: f32 = 22; // the card
const ROW_RADIUS: f32 = 14; // a row's press highlight
// Row metrics from the Material 3 list item spec: 56dp rows (72dp with supporting text,
// taller when it wraps, as a three-line item), 16dp before the content and 24dp after it,
// a 24dp leading glyph 16dp from the text, a 16sp headline (Body Large) over 14sp
// supporting text (Body Medium), and an 11sp trailing value (Label Small).
const ROW_H: f32 = 56;
const ROW_H_TWO_LINE: f32 = 72;
const ROW_PAD_V: f32 = 12; // above and below a three-line item's text
const EDGE: f32 = 16;
const EDGE_END: f32 = 24;
const ICON_BOX: f32 = 24;
const ICON_GAP: f32 = 16;
const TRAILING_GAP: f32 = 16;
const HEADLINE_SIZE: f32 = 16;
const SUPPORTING_SIZE: f32 = 14;
const VALUE_SIZE: f32 = 11;
const HEADER_SIZE: f32 = 14; // a section label, Title Small, as Android Settings sets it
const LABEL_ABOVE: f32 = 20;
const LABEL_BELOW: f32 = 8;
// A section's rows, as cupertino's.
const MAX_TILES = 128;

// Material lists sit on the plain surface.
pub fn grouped_background(t: *const Theme) Rgba {
    std.debug.assert(t.background.a >= 0);
    std.debug.assert(t.foreground.a >= 0);
    return t.background;
}

// A subtle raised surface: the theme's card on a light theme, where a darker tint would look
// muddy, a faint lift on a dark one.
fn card_color(t: *const Theme) Rgba {
    std.debug.assert(t.card.a >= 0);
    std.debug.assert(t.background.a >= 0);
    return if (t.background.is_light()) t.card else mix(t.background, t.foreground, 0.04);
}

pub const Tile = struct {
    title: []const u8,
    subtitle: []const u8 = "", // the supporting text under the title; wraps when long
    icon: ?Icon = null, // a glyph tinted with icon_color, no backing shape
    icon_color: Rgba = .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 },
    leading: ?*Node = null, // a custom leading view instead of the icon
    value: []const u8 = "", // a muted trailing value
    trailing: ?*Node = null, // a trailing control (a switch, a stepper)
    on_click: ?callbacks.ClickFn = null,
    on_long_press: ?callbacks.ClickFn = null, // its context menu, with the same ctx
    rect_out: ?*[4]f32 = null, // the row's frame, where that menu anchors
    // The record this row stands for (its id), for screen readers: an action held on the row
    // keeps its target when rows are inserted. 0: keyed by the title.
    key: u64 = 0,
    ctx: ?*anyopaque = null,
};

pub fn tile(a: A, t: *const Theme, o: Tile) *Node {
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null); // one leading view
    var kids: Kids(10) = .{};
    kids.add(gap(a, EDGE));
    // A zero-width strut holds the two-line row's 72dp; a wrapped summary grows past it.
    if (o.subtitle.len > 0) kids.add(node.col(a, .{ .width = 0, .height = ROW_H_TWO_LINE }, &.{}));
    if (o.icon) |ic| {
        kids.add(glyph(a, ic, o.icon_color));
        kids.add(gap(a, ICON_GAP));
    } else if (o.leading) |l| {
        kids.add(l);
        kids.add(gap(a, ICON_GAP));
    }
    kids.add(labels(a, t, o.title, o.subtitle));
    if (o.value.len > 0) {
        kids.add(gap(a, TRAILING_GAP));
        const vs = node.Txt{ .size = VALUE_SIZE, .weight = .medium, .color = t.muted_foreground };
        kids.add(node.text(a, o.value, vs));
    }
    if (o.trailing) |tr| {
        kids.add(gap(a, TRAILING_GAP));
        kids.add(tr);
    }
    kids.add(gap(a, EDGE_END));
    return node.row(a, .{
        .height = if (o.subtitle.len > 0) null else ROW_H,
        .cross = .center,
        .radius = ROW_RADIUS,
        .hover_bg = if (o.on_click != null) mix(t.background, t.muted, 0.4) else null,
        .on_click = o.on_click,
        .on_long_press = o.on_long_press,
        .click_ctx = o.ctx,
        .rect_out = o.rect_out,
        .semantics = &.{
            .key = if (o.key != 0) o.key else semantics.key_of(o.title),
            .key_derived = o.key == 0,
        },
    }, kids.slice());
}

fn labels(a: A, t: *const Theme, title: []const u8, subtitle: []const u8) *Node {
    std.debug.assert(title.len > 0);
    std.debug.assert(t.foreground.a >= 0);
    const head = node.text(a, title, .{ .size = HEADLINE_SIZE, .color = t.foreground });
    if (subtitle.len == 0) return node.col(a, .{ .grow = 1, .min_width = 0 }, &.{head});
    // M3 lets supporting text run to a second line (a three-line item) instead of an
    // ellipsis cutting off the explanation.
    const sub = node.text(a, subtitle, .{ .size = SUPPORTING_SIZE, .color = t.muted_foreground });
    return node.col(a, .{ .grow = 1, .min_width = 0, .gap = .{ .px = 1 } }, &.{
        vgap(a, ROW_PAD_V), head, sub, vgap(a, ROW_PAD_V),
    });
}

// Modern Android Settings drops the backing shape for a plain tinted glyph; the fixed box
// keeps the text column aligned whatever the glyph's width.
fn glyph(a: A, ic: Icon, color: Rgba) *Node {
    std.debug.assert(color.a >= 0);
    std.debug.assert(ICON_BOX > 0);
    return node.col(a, .{
        .width = ICON_BOX,
        .height = ICON_BOX,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
    }, &.{kit_nodes.icon(a, ic, .{ .size = ICON_BOX, .color = color })});
}

pub const Section = struct {
    header: ?[]const u8 = null,
    first: bool = false, // the page's first section, 16dp below the page's top edge
    flush: bool = false, // with first: the caller sets the space above it, so none is added
    // The section sits on a screen's plain background, not list_background: its card is
    // raised_color.
    raised: bool = false,
};

// A card on a screen's plain background: lifted toward white on a light theme (a light
// theme's card can be its background), a tone up on a dark one, as Material's surface
// containers.
pub fn raised_color(t: *const Theme) Rgba {
    std.debug.assert(t.foreground.a >= 0);
    std.debug.assert(t.background.a >= 0);
    if (t.background.is_light()) return mix(t.background, Rgba.white, 0.8);
    return mix(t.background, t.foreground, 0.08);
}

pub fn section(a: A, t: *const Theme, o: Section, tiles: []const *Node) *Node {
    std.debug.assert(tiles.len > 0);
    std.debug.assert(tiles.len <= MAX_TILES);
    std.debug.assert(o.header == null or o.header.?.len > 0);
    const fill = if (o.raised) raised_color(t) else card_color(t);
    const card_cfg = node.Cfg{ .bg = fill, .radius = RADIUS, .clip = true };
    const card = node.col(a, card_cfg, tiles);
    var kids: Kids(4) = .{};
    // The first section sits the M3 list's 16dp below the page's top edge; the 20dp
    // section gap above it as well would leave 36dp under the app bar, over twice what
    // Android uses.
    kids.add(vgap(a, if (o.first and o.flush) 0 else if (o.first) EDGE else LABEL_ABOVE));
    if (o.header) |h| {
        const sty = node.Txt{
            .size = HEADER_SIZE,
            .weight = .medium,
            .color = t.primary,
            .heading = true, // a screen reader jumps between sections by it
        };
        kids.add(node.row(a, .{}, &.{ gap(a, EDGE + 4), node.text(a, h, sty) }));
        kids.add(vgap(a, LABEL_BELOW));
    }
    const body = node.col(a, .{ .grow = 1 }, &.{card});
    kids.add(node.row(a, .{}, &.{ gap(a, EDGE), body, gap(a, EDGE) }));
    return node.col(a, .{}, kids.slice());
}

// The Material 3 switch: an outlined track with a small thumb when off, a filled track with a
// large thumb when on. Visual only; the row takes the tap. Measured on Android 16 Settings:
// a 52x32dp track with a 2dp outline, a 16dp thumb off and a 24dp one on, each centered
// 16dp from its end.
const SWITCH_W: f32 = 52;
const SWITCH_H: f32 = 32;
const THUMB_OFF: f32 = 16;
const THUMB_ON: f32 = 24;

pub fn toggle(a: A, t: *const Theme, on: bool) *Node {
    std.debug.assert(t.primary.a >= 0);
    std.debug.assert(t.foreground.a >= 0);
    if (on) return node.row(a, .{
        .width = SWITCH_W,
        .height = SWITCH_H,
        .radius = SWITCH_H / 2,
        .shrink = 0,
        .bg = t.primary,
        .cross = .center,
        .justify = .flex_end,
        .pad = .{ .px = (SWITCH_H - THUMB_ON) / 2 },
    }, &.{on_thumb(a, t)});
    const thumb = mix(t.background, t.foreground, 0.4);
    const off_thumb = node.Cfg{
        .width = THUMB_OFF,
        .height = THUMB_OFF,
        .radius = THUMB_OFF / 2,
        .bg = thumb,
    };
    return node.row(a, .{
        .width = SWITCH_W,
        .height = SWITCH_H,
        .radius = SWITCH_H / 2,
        .shrink = 0,
        .bg = mix(t.background, t.foreground, 0.08),
        // M3's outline token: dark enough to hold the track's edge on a tinted bar too.
        .border = mix(t.background, t.foreground, 0.5),
        .border_width = 2,
        .cross = .center,
        .justify = .flex_start,
        .pad = .{ .px = (SWITCH_H - THUMB_OFF) / 2 },
    }, &.{node.col(a, off_thumb, &.{})});
}

fn on_thumb(a: A, t: *const Theme) *Node {
    std.debug.assert(t.primary_foreground.a >= 0);
    std.debug.assert(t.primary.a >= 0);
    const cfg = node.Cfg{
        .width = THUMB_ON,
        .height = THUMB_ON,
        .radius = THUMB_ON / 2,
        .bg = t.primary_foreground,
    };
    return node.col(a, cfg, &.{});
}

fn gap(a: A, w: f32) *Node {
    std.debug.assert(w >= 0);
    std.debug.assert(w < 1000);
    return node.col(a, .{ .width = w, .shrink = 0 }, &.{});
}

fn vgap(a: A, h: f32) *Node {
    std.debug.assert(h >= 0);
    std.debug.assert(h < 1000);
    return node.col(a, .{ .height = h, .shrink = 0 }, &.{});
}

test "material list: tiles, a section and both switches build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ Theme.default_dark(), Theme.default_light() }) |th| {
        const t = &th;
        const plain = tile(a, t, .{ .title = "Theme", .icon = .eclipse, .value = "Dark" });
        const on = toggle(a, t, true);
        const two = tile(a, t, .{ .title = "Night Mode", .subtitle = "Dark", .trailing = on });
        const off = tile(a, t, .{ .title = "Send cookies", .trailing = toggle(a, t, false) });
        try std.testing.expect(plain.style.height.px == ROW_H);
        try std.testing.expect(two.style.height == .auto);
        try std.testing.expect(two.children[1].style.height.px == ROW_H_TWO_LINE);
        const sec = section(a, t, .{ .header = "Network" }, &.{ plain, two, off });
        try std.testing.expect(sec.children.len > 0);
        try std.testing.expect(sec.children[0].style.height.px == LABEL_ABOVE);
        const top = section(a, t, .{ .first = true }, &.{plain});
        try std.testing.expect(top.children[0].style.height.px == EDGE);
        const flush = section(a, t, .{ .first = true, .flush = true }, &.{plain});
        try std.testing.expect(flush.children[0].style.height.px == 0);
        try std.testing.expect(grouped_background(t).a > 0);
    }
}

test "material list: a long summary wraps and grows the row, a short one keeps 72dp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const th = Theme.default_light();
    var eng = @import("../layout.zig").LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    var rects: std.ArrayList(node.Rect) = .empty;
    const long = "Store Set-Cookie and replay on later requests to the same host and path";
    var heights: [2]f32 = undefined;
    const subs = [_][]const u8{ "Reject invalid certificates.", long };
    for (subs, 0..) |sub, i| {
        rects.clearRetainingCapacity();
        const row = tile(a, &th, .{ .title = "Send cookies", .subtitle = sub, .icon = .eclipse });
        try node.layout_rects(&eng, a, row, .{ .width = 360, .height = 400 }, &rects);
        heights[i] = rects.items[0].h;
    }
    try std.testing.expectEqual(ROW_H_TWO_LINE, heights[0]);
    try std.testing.expect(heights[1] > ROW_H_TWO_LINE);
}
