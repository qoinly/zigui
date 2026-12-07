// The iOS inset-grouped list (Settings): rounded cards of 52pt rows with dividers that start
// at the label, quiet section headers, and the capsule switch. Measured on Settings, iOS 27.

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

const MARGIN: f32 = 16; // card to screen edge
const RADIUS: f32 = 26;
const ROW_H: f32 = 52;
// A row with a subtitle: UIKit's subtitle cell, 17pt over 15pt (iOS 27, 69.33pt).
const ROW_H_TWO_LINE: f32 = 208.0 / 3.0;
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
// A section's rows: a day of an app's history fits (the rows and dividers sit on the stack).
const MAX_TILES = 128;

// The page behind the cards: a dimmed surface on a light theme, the plain background on a
// dark one, where the cards are the lifted layer.
pub fn grouped_background(t: *const Theme) Rgba {
    std.debug.assert(t.background.a >= 0);
    std.debug.assert(t.muted.a >= 0);
    return if (t.background.is_light()) mix(t.background, t.muted, 0.5) else t.background;
}

// A card on the plain page rather than the dimmed grouped one (a form under a screen's own
// controls): lifted toward white on a light theme, where the plain card would vanish into
// the page; on a dark theme the plain card already lifts.
pub fn raised_color(t: *const Theme) Rgba {
    std.debug.assert(t.foreground.a >= 0);
    std.debug.assert(t.background.a >= 0);
    return if (t.background.is_light()) mix(t.background, WHITE, 0.8) else card_color(t);
}

pub fn card_color(t: *const Theme) Rgba {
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
    // A row that is a setting: the interactive switch at its end (it takes the taps, the
    // row does not, as in Settings), calling on_click to flip the value.
    switch_state: ?*@import("switch.zig").State = null,
    switch_on: bool = false,
    // 0..1: the row stays selected while the page it opened slides back over or off it,
    // fading as that page leaves (pass NavStack.above's `shown` when it is this row's page).
    highlight: f32 = 0,
    on_click: ?callbacks.ClickFn = null,
    // A long press on the row (its context menu), with the same ctx; rect_out reports the
    // row's frame so the menu can lift the row out of the page.
    on_long_press: ?callbacks.ClickFn = null,
    rect_out: ?*[4]f32 = null,
    // The record this row stands for (its id), for screen readers: an action held on the row
    // keeps its target when rows are inserted. 0: keyed by the title.
    key: u64 = 0,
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
        .bg = if (o.highlight > 0) selected(t, o.highlight) else null,
        .hover_bg = if (o.on_click != null) mix(card_color(t), t.foreground, 0.08) else null,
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

// The pressed row's color at `amount` strength over the card.
fn selected(t: *const Theme, amount: f32) Rgba {
    std.debug.assert(amount > 0);
    std.debug.assert(!std.math.isNan(amount));
    var c = mix(card_color(t), t.foreground, 0.08);
    c.a = std.math.clamp(amount, 0, 1);
    return c;
}

fn labels(a: A, t: *const Theme, title: []const u8, subtitle: []const u8) *Node {
    std.debug.assert(title.len > 0);
    std.debug.assert(t.foreground.a >= 0);
    const hs = node.Txt{ .size = TITLE_SIZE, .color = t.foreground, .truncate = true };
    const head = node.text(a, title, hs);
    if (subtitle.len == 0) return node.col(a, .{ .grow = 1 }, &.{head});
    // One line, as a list's detail line (a URL or a path) would otherwise wrap out of the row.
    const ss = node.Txt{ .size = SUBTITLE_SIZE, .color = t.muted_foreground, .truncate = true };
    const sub = node.text(a, subtitle, ss);
    return node.col(a, .{ .grow = 1, .min_width = 0, .gap = .{ .px = 2 } }, &.{ head, sub });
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
        .bg = legible_fill(color),
    }, &.{kit_nodes.icon(a, ic, .{ .size = 17, .color = WHITE })});
}

// The white glyph must read on any theme's hue: a light or pastel fill is darkened in OKLCH
// lightness, its hue kept and its chroma lifted to a floor so it does not go dull, to the
// lightest shade where white on it reaches the 3:1 contrast WCAG asks of graphics. A gray
// has no hue to keep (its hue angle is rounding noise), so it only darkens.
const MIN_CONTRAST: f32 = 3.0;
const CHROMA_FLOOR: f32 = 0.15;
const NEUTRAL: f32 = 0.02; // below this chroma a color reads as gray
const L_MIN: f32 = 0.2;

// Tiles redraw every frame with the same few theme colors, so each fill is solved once and
// kept: a small direct-mapped table keyed by the color's 8-bit RGB. A miss only re-solves.
const CACHE_SLOTS = 32;
const Slot = struct {
    key: u32 = 0,
    used: bool = false,
    kept: bool = false, // already legible: the caller's exact color is used
    fill: [3]f32 = .{ 0, 0, 0 },
};
threadlocal var fill_cache: [CACHE_SLOTS]Slot = @splat(.{});

fn legible_fill(c: Rgba) Rgba {
    std.debug.assert(!std.math.isNan(c.r));
    std.debug.assert(!std.math.isNan(c.g));
    const key = rgb8(c);
    const slot = &fill_cache[(key *% 0x9E3779B1) >> (32 - 5)];
    if (!slot.used or slot.key != key) {
        // Solve from the key's color, so a hit and a miss give the same fill.
        const q = Rgba.from_hex(key);
        const kept = contrast_with_white(q) >= MIN_CONTRAST;
        slot.* = .{ .key = key, .used = true, .kept = kept, .fill = solve_fill(q) };
    }
    if (slot.kept) return c;
    return .{ .r = slot.fill[0], .g = slot.fill[1], .b = slot.fill[2], .a = c.a };
}

fn rgb8(c: Rgba) u32 {
    std.debug.assert(!std.math.isNan(c.b));
    comptime std.debug.assert(CACHE_SLOTS == 1 << 5);
    std.debug.assert(c.a >= 0);
    const r: u32 = @intFromFloat(@round(std.math.clamp(c.r, 0, 1) * 255));
    const g: u32 = @intFromFloat(@round(std.math.clamp(c.g, 0, 1) * 255));
    const b: u32 = @intFromFloat(@round(std.math.clamp(c.b, 0, 1) * 255));
    return r << 16 | g << 8 | b;
}

fn solve_fill(c: Rgba) [3]f32 {
    std.debug.assert(c.r >= 0);
    std.debug.assert(c.r <= 1);
    if (contrast_with_white(c) >= MIN_CONTRAST) return .{ c.r, c.g, c.b };
    const lab = to_oklab(c);
    const hue = std.math.atan2(lab[2], lab[1]);
    const own = std.math.hypot(lab[1], lab[2]);
    const chroma = if (own < NEUTRAL) own else @max(own, CHROMA_FLOOR);
    // Contrast with white rises as lightness falls, so bisect for the lightest passing shade.
    var lo = L_MIN;
    var hi = @max(lab[0], L_MIN);
    var out = in_gamut(lo, chroma, hue);
    var step: u32 = 0;
    while (step < 12) : (step += 1) {
        const mid = (lo + hi) / 2;
        const cand = in_gamut(mid, chroma, hue);
        if (contrast_with_white(cand) >= MIN_CONTRAST) {
            lo = mid;
            out = cand;
        } else hi = mid;
    }
    return .{ out.r, out.g, out.b };
}

// The most chroma up to `chroma` that the sRGB gamut holds at this lightness and hue.
fn in_gamut(l: f32, chroma: f32, hue: f32) Rgba {
    std.debug.assert(l > 0);
    std.debug.assert(l <= 1);
    std.debug.assert(chroma >= 0);
    const ca = @cos(hue);
    const sa = @sin(hue);
    if (from_oklab(l, chroma * ca, chroma * sa)) |rgb| return rgb;
    var best = from_oklab(l, 0, 0) orelse Rgba{ .r = l, .g = l, .b = l, .a = 1 };
    var lo: f32 = 0;
    var hi = chroma;
    var step: u32 = 0;
    while (step < 8) : (step += 1) {
        const mid = (lo + hi) / 2;
        if (from_oklab(l, mid * ca, mid * sa)) |rgb| {
            lo = mid;
            best = rgb;
        } else hi = mid;
    }
    return best;
}

fn contrast_with_white(c: Rgba) f32 {
    std.debug.assert(c.r >= 0);
    std.debug.assert(c.r <= 1);
    const y = 0.2126 * to_linear(c.r) + 0.7152 * to_linear(c.g) + 0.0722 * to_linear(c.b);
    std.debug.assert(y >= 0);
    return 1.05 / (y + 0.05);
}

fn to_linear(v: f32) f32 {
    std.debug.assert(!std.math.isNan(v));
    std.debug.assert(v >= -0.01);
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn to_srgb(v: f32) f32 {
    std.debug.assert(!std.math.isNan(v));
    std.debug.assert(v >= 0);
    return if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

fn to_oklab(c: Rgba) [3]f32 {
    std.debug.assert(c.g >= 0);
    std.debug.assert(c.g <= 1);
    std.debug.assert(c.b >= 0);
    std.debug.assert(c.b <= 1);
    const r = to_linear(c.r);
    const g = to_linear(c.g);
    const b = to_linear(c.b);
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    };
}

// Null when the color falls outside sRGB.
fn from_oklab(l: f32, a: f32, b: f32) ?Rgba {
    std.debug.assert(!std.math.isNan(l));
    std.debug.assert(!std.math.isNan(a));
    std.debug.assert(!std.math.isNan(b));
    const lr = l + 0.3963377774 * a + 0.2158037573 * b;
    const mr = l - 0.1055613458 * a - 0.0638541728 * b;
    const sr = l - 0.0894841775 * a - 1.2914855480 * b;
    const lc = lr * lr * lr;
    const mc = mr * mr * mr;
    const sc = sr * sr * sr;
    const lin = [3]f32{
        4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc,
        -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc,
        -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc,
    };
    for (lin) |v| if (v < -0.001 or v > 1.001) return null;
    const r = to_srgb(std.math.clamp(lin[0], 0, 1));
    const g = to_srgb(std.math.clamp(lin[1], 0, 1));
    return .{ .r = r, .g = g, .b = to_srgb(std.math.clamp(lin[2], 0, 1)), .a = 1 };
}

pub const Section = struct {
    header: ?[]const u8 = null,
    // The first section on a page starts right where the page content starts.
    first: bool = false,
    // Where the dividers start, from the card's left edge: at the label. The default (60)
    // fits icon-tile rows; rows with no leading view pass 20 (EDGE), and rows with a
    // custom leading view pass their own label start.
    divider_inset: f32 = ICON_X + ICON + ICON_GAP,
    // The section sits on the plain page, not list_background: its card is raised_color.
    raised: bool = false,
};

pub fn section(a: A, t: *const Theme, o: Section, tiles: []const *Node) *Node {
    std.debug.assert(tiles.len > 0);
    std.debug.assert(tiles.len <= MAX_TILES);
    std.debug.assert(o.divider_inset >= 0);
    const fill = if (o.raised) raised_color(t) else card_color(t);
    var rows: Kids(2 * MAX_TILES - 1) = .{};
    for (tiles, 0..) |r, i| {
        if (i > 0) rows.add(divider(a, t, fill, o.divider_inset));
        rows.add(r);
    }
    const card_cfg = node.Cfg{ .bg = fill, .radius = RADIUS, .clip = true };
    const card = node.col(a, card_cfg, rows.slice());
    var kids: Kids(4) = .{};
    if (o.header) |h| {
        if (!o.first) kids.add(vgap(a, HEADER_ABOVE));
        const sty = node.Txt{
            .size = TITLE_SIZE,
            .weight = .semi_bold,
            .color = t.muted_foreground,
            .heading = true, // a screen reader jumps between sections by it
        };
        kids.add(node.row(a, .{}, &.{ gap(a, MARGIN + EDGE), node.text(a, h, sty) }));
        kids.add(vgap(a, HEADER_BELOW));
    } else if (!o.first) kids.add(vgap(a, SECTION_GAP));
    const body = node.col(a, .{ .grow = 1 }, &.{card});
    kids.add(node.row(a, .{}, &.{ gap(a, MARGIN), body, gap(a, MARGIN) }));
    return node.col(a, .{}, kids.slice());
}

fn divider(a: A, t: *const Theme, fill: Rgba, inset: f32) *Node {
    std.debug.assert(inset >= 0);
    std.debug.assert(t.foreground.a >= 0);
    const c = mix(fill, t.foreground, 0.12);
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

test "icon tiles keep a white glyph legible on any hue" {
    const pastels = [_]u24{ 0xcba6f7, 0x89b4fa, 0x89dceb, 0xa6e3a1, 0xfab387, 0xf38ba8 };
    for (pastels) |h| {
        const c = Rgba.from_hex(h);
        try std.testing.expect(contrast_with_white(c) < MIN_CONTRAST);
        try std.testing.expect(contrast_with_white(legible_fill(c)) >= MIN_CONTRAST);
    }
    const vivid = Rgba.from_hex(0x155dfc); // already legible: left as is
    const kept = legible_fill(vivid);
    try std.testing.expectApproxEqAbs(vivid.r, kept.r, 0.0001);
    // A second call is served from the cache and gives the same fill.
    const first = legible_fill(Rgba.from_hex(0x89b4fa));
    const again = legible_fill(Rgba.from_hex(0x89b4fa));
    try std.testing.expect(again.r == first.r);
    try std.testing.expect(again.b == first.b);
    const grays = [_]u24{ 0xffffff, 0xf2f2f7, 0xe5e5ea, 0xd1d1d6, 0xc7c7cc, 0xaeaeb2 };
    for (grays) |h| {
        const g = legible_fill(Rgba.from_hex(h));
        try std.testing.expect(contrast_with_white(g) >= MIN_CONTRAST);
        // Still a gray: no channel strays from the others.
        try std.testing.expect(@abs(g.r - g.b) < 0.04);
        try std.testing.expect(@abs(g.g - g.b) < 0.04);
    }
}
