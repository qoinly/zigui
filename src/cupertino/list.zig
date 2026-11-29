// The iOS inset-grouped list (Settings): rounded cards of 52pt rows with dividers that start
// at the label, quiet section headers, and the capsule switch. Measured on Settings, iOS 27.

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

const MARGIN: f32 = 16; // card to screen edge
const RADIUS: f32 = 26;
const ROW_H: f32 = 52;
const ROW_H_TWO_LINE: f32 = 64; // a row with a subtitle
const EDGE: f32 = 20; // text, value and chevron inset from the card edges
const ICON_X: f32 = 18; // the icon tile's inset; the label then starts at 60
const ICON: f32 = 28;
const ICON_GAP: f32 = 14;
const TRAIL_EDGE: f32 = 18; // a trailing control (switch) sits a little closer to the edge
const SECTION_GAP: f32 = 35; // between two cards with no header
const HEADER_ABOVE: f32 = 29; // previous card to the header's text box
const HEADER_BELOW: f32 = 6; // header's text box to its card
const TITLE_SIZE: f32 = 17;
const SUBTITLE_SIZE: f32 = 15;
const WHITE = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
const MAX_TILES = 32; // a section's rows

// The page behind the cards: a dimmed surface on a light theme, the plain background on a
// dark one, where the cards are the lifted layer.
pub fn grouped_background(t: *const Theme) Rgba {
    std.debug.assert(t.background.a >= 0);
    std.debug.assert(t.muted.a >= 0);
    return if (t.background.is_light()) mix(t.background, t.muted, 0.5) else t.background;
}

fn card_color(t: *const Theme) Rgba {
    std.debug.assert(t.foreground.a >= 0);
    std.debug.assert(t.background.a >= 0);
    return if (t.background.is_light()) t.background else mix(t.background, t.foreground, 0.08);
}

pub const Tile = struct {
    title: []const u8,
    subtitle: []const u8 = "", // a second, muted line
    icon: ?Icon = null, // a white glyph on a colored rounded tile
    icon_color: Rgba = .{ .r = 0.56, .g = 0.56, .b = 0.58, .a = 1 },
    leading: ?*Node = null, // a custom leading view instead of the icon tile
    value: []const u8 = "", // a muted trailing value
    trailing: ?*Node = null, // a trailing control (a switch, a stepper)
    chevron: bool = false, // the disclosure chevron of a row that drills in
    on_click: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

pub fn tile(a: A, t: *const Theme, o: Tile) *Node {
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.icon == null or o.leading == null); // one leading view
    var kids: Kids(12) = .{};
    if (o.icon) |ic| {
        kids.add(gap(a, ICON_X));
        kids.add(icon_tile(a, ic, o.icon_color));
        kids.add(gap(a, ICON_GAP));
    } else if (o.leading) |l| {
        kids.add(gap(a, EDGE));
        kids.add(l);
        kids.add(gap(a, ICON_GAP));
    } else kids.add(gap(a, EDGE));
    kids.add(labels(a, t, o.title, o.subtitle));
    if (o.value.len > 0) {
        kids.add(gap(a, 8));
        const vs = node.Txt{ .size = TITLE_SIZE, .color = t.muted_foreground };
        kids.add(node.text(a, o.value, vs));
    }
    if (o.chevron) {
        kids.add(gap(a, 8));
        const c = mix(card_color(t), t.foreground, 0.3);
        kids.add(kit_nodes.icon(a, .chevron_right, .{ .size = 14, .color = c }));
    }
    if (o.trailing) |tr| {
        kids.add(gap(a, 12));
        kids.add(tr);
    }
    kids.add(gap(a, if (o.trailing != null and !o.chevron) TRAIL_EDGE else EDGE));
    return node.row(a, .{
        .height = if (o.subtitle.len > 0) ROW_H_TWO_LINE else ROW_H,
        .cross = .center,
        .hover_bg = if (o.on_click != null) mix(card_color(t), t.foreground, 0.08) else null,
        .on_click = o.on_click,
        .click_ctx = o.ctx,
    }, kids.slice());
}

fn labels(a: A, t: *const Theme, title: []const u8, subtitle: []const u8) *Node {
    std.debug.assert(title.len > 0);
    std.debug.assert(t.foreground.a >= 0);
    const hs = node.Txt{ .size = TITLE_SIZE, .color = t.foreground, .truncate = true };
    const head = node.text(a, title, hs);
    if (subtitle.len == 0) return node.col(a, .{ .grow = 1 }, &.{head});
    const sub = node.text(a, subtitle, .{ .size = SUBTITLE_SIZE, .color = t.muted_foreground });
    return node.col(a, .{ .grow = 1, .gap = .{ .px = 2 } }, &.{ head, sub });
}

// Settings' signature icon: a white glyph on a colored rounded square.
pub fn icon_tile(a: A, ic: Icon, color: Rgba) *Node {
    std.debug.assert(color.a >= 0);
    std.debug.assert(ICON > 0);
    return node.col(a, .{
        .width = ICON,
        .height = ICON,
        .radius = 7,
        .shrink = 0,
        .cross = .center,
        .justify = .center,
        .bg = color,
    }, &.{kit_nodes.icon(a, ic, .{ .size = 17, .color = WHITE })});
}

pub const Section = struct {
    header: ?[]const u8 = null,
    // The first section on a page starts right where the page content starts.
    first: bool = false,
    // Where the dividers start, from the card's left edge: at the label. The default (60)
    // fits icon-tile rows; rows with no leading view pass 20 (EDGE), and rows with a
    // custom leading view pass their own label start.
    divider_inset: f32 = ICON_X + ICON + ICON_GAP,
};

pub fn section(a: A, t: *const Theme, o: Section, tiles: []const *Node) *Node {
    std.debug.assert(tiles.len > 0);
    std.debug.assert(tiles.len <= MAX_TILES);
    std.debug.assert(o.divider_inset >= 0);
    var rows: Kids(2 * MAX_TILES - 1) = .{};
    for (tiles, 0..) |r, i| {
        if (i > 0) rows.add(divider(a, t, o.divider_inset));
        rows.add(r);
    }
    const card_cfg = node.Cfg{ .bg = card_color(t), .radius = RADIUS, .clip = true };
    const card = node.col(a, card_cfg, rows.slice());
    var kids: Kids(4) = .{};
    if (o.header) |h| {
        if (!o.first) kids.add(vgap(a, HEADER_ABOVE));
        const sty = node.Txt{
            .size = TITLE_SIZE,
            .weight = .semi_bold,
            .color = t.muted_foreground,
        };
        kids.add(node.row(a, .{}, &.{ gap(a, MARGIN + EDGE), node.text(a, h, sty) }));
        kids.add(vgap(a, HEADER_BELOW));
    } else if (!o.first) kids.add(vgap(a, SECTION_GAP));
    const body = node.col(a, .{ .grow = 1 }, &.{card});
    kids.add(node.row(a, .{}, &.{ gap(a, MARGIN), body, gap(a, MARGIN) }));
    return node.col(a, .{}, kids.slice());
}

fn divider(a: A, t: *const Theme, inset: f32) *Node {
    std.debug.assert(inset >= 0);
    std.debug.assert(t.foreground.a >= 0);
    const c = mix(card_color(t), t.foreground, 0.12);
    const line = node.col(a, .{ .grow = 1, .height = 1, .bg = c }, &.{});
    return node.row(a, .{}, &.{ gap(a, inset), line, gap(a, EDGE) });
}

// The iOS 26+ switch: a 63x28 track with a capsule thumb. Visual only; the row takes the tap.
pub fn toggle(a: A, t: *const Theme, on: bool) *Node {
    std.debug.assert(t.primary.a >= 0);
    std.debug.assert(t.foreground.a >= 0);
    return node.row(a, .{
        .width = 63,
        .height = 28,
        .radius = 14,
        .shrink = 0,
        .bg = if (on) t.primary else mix(card_color(t), t.foreground, 0.25),
        .cross = .center,
        .justify = if (on) .flex_end else .flex_start,
        .pad = .{ .px = 2 },
    }, &.{node.col(a, .{ .width = 37, .height = 24, .radius = 12, .bg = WHITE }, &.{})});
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

test "cupertino list: tiles, a section and both switches build" {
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
