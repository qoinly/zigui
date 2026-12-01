// The Material 3 settings list: accent section labels over soft rounded cards, rows with a
// tinted glyph, the title and an optional summary line, and the M3 switch.

const std = @import("std");
const node = @import("../node.zig");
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
const ROW_H: f32 = 48;
const ROW_H_TWO_LINE: f32 = 54;
const EDGE: f32 = 16;
const ICON_BOX: f32 = 24;
const ICON_GAP: f32 = 14;
const LABEL_ABOVE: f32 = 20;
const LABEL_BELOW: f32 = 8;
const MAX_TILES = 32; // a section's rows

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
    subtitle: []const u8 = "", // the summary line under the title
    icon: ?Icon = null, // a glyph tinted with icon_color, no backing shape
    icon_color: Rgba = .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 },
    leading: ?*Node = null, // a custom leading view instead of the icon
    value: []const u8 = "", // a muted trailing value
    trailing: ?*Node = null, // a trailing control (a switch, a stepper)
    on_click: ?callbacks.ClickFn = null,
    on_long_press: ?callbacks.ClickFn = null, // its context menu, with the same ctx
    rect_out: ?*[4]f32 = null, // the row's frame, where that menu anchors
    ctx: ?*anyopaque = null,
};

pub fn tile(a: A, t: *const Theme, o: Tile) *Node {
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null); // one leading view
    var kids: Kids(10) = .{};
    kids.add(gap(a, EDGE));
    if (o.icon) |ic| {
        kids.add(glyph(a, ic, o.icon_color));
        kids.add(gap(a, ICON_GAP));
    } else if (o.leading) |l| {
        kids.add(l);
        kids.add(gap(a, ICON_GAP));
    }
    kids.add(labels(a, t, o.title, o.subtitle));
    if (o.value.len > 0) {
        kids.add(gap(a, 12));
        const vs = node.Txt{ .size = 13, .color = t.muted_foreground };
        kids.add(node.text(a, o.value, vs));
    }
    if (o.trailing) |tr| {
        kids.add(gap(a, 12));
        kids.add(tr);
    }
    kids.add(gap(a, EDGE));
    return node.row(a, .{
        .height = if (o.subtitle.len > 0) ROW_H_TWO_LINE else ROW_H,
        .cross = .center,
        .radius = ROW_RADIUS,
        .hover_bg = if (o.on_click != null) mix(t.background, t.muted, 0.4) else null,
        .on_click = o.on_click,
        .on_long_press = o.on_long_press,
        .click_ctx = o.ctx,
        .rect_out = o.rect_out,
    }, kids.slice());
}

fn labels(a: A, t: *const Theme, title: []const u8, subtitle: []const u8) *Node {
    std.debug.assert(title.len > 0);
    std.debug.assert(t.foreground.a >= 0);
    const head = node.text(a, title, .{ .size = 13, .color = t.foreground });
    if (subtitle.len == 0) return node.col(a, .{ .grow = 1 }, &.{head});
    const ss = node.Txt{ .size = 11, .color = t.muted_foreground, .truncate = true };
    const sub = node.text(a, subtitle, ss);
    return node.col(a, .{ .grow = 1, .min_width = 0, .gap = .{ .px = 1 } }, &.{ head, sub });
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
    }, &.{kit_nodes.icon(a, ic, .{ .size = 20, .color = color })});
}

pub const Section = struct {
    header: ?[]const u8 = null,
    first: bool = false, // the page's first section, which also clears the page edge
};

pub fn section(a: A, t: *const Theme, o: Section, tiles: []const *Node) *Node {
    std.debug.assert(tiles.len > 0);
    std.debug.assert(tiles.len <= MAX_TILES);
    std.debug.assert(o.header == null or o.header.?.len > 0);
    const card_cfg = node.Cfg{ .bg = card_color(t), .radius = RADIUS, .clip = true };
    const card = node.col(a, card_cfg, tiles);
    var kids: Kids(4) = .{};
    // The first section also clears the page edge above it.
    kids.add(vgap(a, if (o.first) LABEL_ABOVE + EDGE else LABEL_ABOVE));
    if (o.header) |h| {
        const sty = node.Txt{ .size = 12, .weight = .medium, .color = t.primary };
        kids.add(node.row(a, .{}, &.{ gap(a, EDGE + 4), node.text(a, h, sty) }));
        kids.add(vgap(a, LABEL_BELOW));
    }
    const body = node.col(a, .{ .grow = 1 }, &.{card});
    kids.add(node.row(a, .{}, &.{ gap(a, EDGE), body, gap(a, EDGE) }));
    return node.col(a, .{}, kids.slice());
}

// The Material 3 switch: an outlined track with a small thumb when off, a filled track with a
// large thumb when on. Visual only; the row takes the tap.
pub fn toggle(a: A, t: *const Theme, on: bool) *Node {
    std.debug.assert(t.primary.a >= 0);
    std.debug.assert(t.foreground.a >= 0);
    if (on) return node.row(a, .{
        .width = 46,
        .height = 28,
        .radius = 14,
        .shrink = 0,
        .bg = t.primary,
        .cross = .center,
        .justify = .flex_end,
        .pad = .{ .px = 3 },
    }, &.{on_thumb(a, t)});
    const thumb = mix(t.background, t.foreground, 0.4);
    return node.row(a, .{
        .width = 46,
        .height = 28,
        .radius = 14,
        .shrink = 0,
        .bg = mix(t.background, t.foreground, 0.08),
        .border = mix(t.background, t.foreground, 0.3),
        .border_width = 2,
        .cross = .center,
        .justify = .flex_start,
        .pad = .{ .px = 7 },
    }, &.{node.col(a, .{ .width = 14, .height = 14, .radius = 7, .bg = thumb }, &.{})});
}

fn on_thumb(a: A, t: *const Theme) *Node {
    std.debug.assert(t.primary_foreground.a >= 0);
    std.debug.assert(t.primary.a >= 0);
    const cfg = node.Cfg{ .width = 22, .height = 22, .radius = 11, .bg = t.primary_foreground };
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
        const two = tile(a, t, .{ .title = "Dover Dark", .subtitle = "Dark", .trailing = on });
        const off = tile(a, t, .{ .title = "Send cookies", .trailing = toggle(a, t, false) });
        try std.testing.expect(plain.style.height.px == ROW_H);
        try std.testing.expect(two.style.height.px == ROW_H_TWO_LINE);
        const sec = section(a, t, .{ .header = "Network" }, &.{ plain, two, off });
        try std.testing.expect(sec.children.len > 0);
        try std.testing.expect(grouped_background(t).a > 0);
    }
}
