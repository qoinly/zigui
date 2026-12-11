// The Material 3 navigation bar: full width, docked to the bottom edge on a surface container,
// each destination an icon over a label with a pill behind the active icon. On a frame whose
// body runs to the bottom edge (extend_body_to_bottom) the bar fills the gesture inset with its
// own surface, so the items sit above the inset while the color reaches the screen edge. The
// flag is the caller's, not the bar's: it moves every page drawn that frame, a sliding one too.

const std = @import("std");
const node = @import("../node.zig");
const kit_nodes = @import("../kit_nodes.zig");
const frame_ctx = @import("../frame_ctx.zig");
const types = @import("../window/types.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Kids = @import("../kit/kids.zig").Kids;
const tab_kit = @import("../kit/floating_tab_bar.zig");

const Node = node.Node;
const Rgba = @import("../color.zig").Rgba;
const Theme = types.Theme;
const MAX_TABS = 8;

// The M3 Expressive flexible bar: 64dp tall, a 56x32 pill 6dp from the top, a 24dp icon in
// it, a 12sp medium label 4dp below.
pub const HEIGHT: f32 = 64;
const PILL_W: f32 = 56;
const PILL_H: f32 = 32;
const PILL_TOP: f32 = 6;
const ICON: f32 = 24;
const LABEL: f32 = 12;
const LABEL_GAP: f32 = 4;
const GROW_S: f64 = 0.2; // the pill widens out from the icon's center when a tab is picked

pub const geometry = tab_kit.Geometry{ .height = HEIGHT, .lift = 0 };

// A scroll view under the bar ends with this much, measured from the safe area's bottom.
// Every term is a constant, so the checks are comptime: no runtime state reaches it.
pub fn clearance() f32 {
    comptime std.debug.assert(HEIGHT > PILL_TOP + PILL_H + LABEL_GAP);
    comptime std.debug.assert(HEIGHT + CLEAR_GAP > geometry.height + geometry.lift);
    comptime std.debug.assert(HEIGHT + CLEAR_GAP < 2 * HEIGHT); // a gap, not a second bar
    return HEIGHT + CLEAR_GAP;
}
const CLEAR_GAP: f32 = 8;

const Pick = struct {
    on_select: *const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
    index: usize,
};

fn tap(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < MAX_TABS);
    std.debug.assert(p.ctx != null); // the app's ctx, or the run state when none was given
    p.on_select(p.ctx, p.index);
}

// A tap on the bar between items lands here instead of on the content beneath.
fn swallow(ctx: ?*anyopaque) void {
    std.debug.assert(ctx != null);
    const st: *tab_kit.State = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(st.started);
}

// The surface container and the secondary container the pill takes, from the theme's own
// background, foreground and primary, as the other material surfaces derive theirs.
fn surface(t: *const Theme) Rgba {
    const base = mix(t.background, t.foreground, if (t.background.is_light()) 0.04 else 0.07);
    const c = mix(base, t.primary, 0.05);
    // Tinted toward the ink, never past it: the bar stays a surface, not a fill.
    std.debug.assert(near(c, t.background, 0.13));
    std.debug.assert(c.a >= @min(t.background.a, t.foreground.a, t.primary.a));
    return c;
}

// Whether every color channel of `c` is within `d` of `of`'s.
fn near(c: Rgba, of: Rgba, d: f32) bool {
    return @abs(c.r - of.r) <= d and @abs(c.g - of.g) <= d and @abs(c.b - of.b) <= d;
}

// The active destination's indicator, shared with an M3 rail so the two cannot drift.
pub fn pill_color(t: *const Theme) Rgba {
    const k: f32 = if (t.background.is_light()) 0.24 else 0.3;
    const c = mix(t.background, t.primary, k);
    std.debug.assert(@abs(c.g - t.background.g) <= @abs(t.primary.g - t.background.g) * k + 0.01);
    std.debug.assert(c.a >= @min(t.background.a, t.primary.a));
    return c;
}

// A full-size layer for `layers`: transparent above the bar, so taps there reach the content.
pub fn overlay(f: anytype, o: tab_kit.Options) *Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.items.len <= MAX_TABS);
    std.debug.assert(o.active < o.items.len);
    const fc = frame_ctx.get();
    const sys = @max(f.size.height - (f.body.origin.y + f.body.size.height), 0);
    const inset = if (fc.paint.body_to_bottom) sys else 0;
    // The Android body is carved at the sides (a cutout, 3-button nav in landscape).
    const w = @min(o.room_width orelse f.body.size.width, f.body.size.width);
    std.debug.assert(w > 0);
    const grow = widen(f.time, o.state, o.active);
    var cells: Kids(MAX_TABS) = .{};
    for (o.items, 0..) |it, i| cells.add(cell(fc, o, it, i, grow));
    const bar = node.col(fc.arena, .{
        .name = "tab_bar",
        .width = w,
        .shrink = 0,
        .bg = if (o.in_pane) fc.theme.background else surface(fc.theme),
        .backdrop_mask = true, // text is drawn after every fill, so the page's would show through
        .on_click = swallow,
        .click_ctx = o.state,
        .semantics = &.{ .role = .tab_bar, .merge = false },
    }, &.{
        rule(fc, o.in_pane),
        node.row(fc.arena, .{ .height = HEIGHT, .shrink = 0 }, cells.slice()),
        node.col(fc.arena, .{ .height = inset, .shrink = 0 }, &.{}),
    });
    return node.col(fc.arena, .{ .grow = 1, .justify = .flex_end }, &.{bar});
}

// The hairline over a bar on its page's ground: one device pixel, as WhatsApp parts its list
// from its bar; a faint mix of ink, a touch less on a light ground, where it shows more.
fn rule(fc: *frame_ctx.FrameCtx, on: bool) *Node {
    const t = fc.theme;
    std.debug.assert(fc.paint.scale_factor >= 1);
    const px = 1 / fc.paint.scale_factor;
    const c = mix(t.background, t.foreground, if (t.background.is_light()) 0.1 else 0.08);
    std.debug.assert(c.a >= @min(t.background.a, t.foreground.a));
    return node.col(fc.arena, .{ .height = if (on) px else 0, .shrink = 0, .bg = c }, &.{});
}

fn cell(fc: *frame_ctx.FrameCtx, o: tab_kit.Options, it: tab_kit.Item, i: usize, grow: f32) *Node {
    const t = fc.theme;
    std.debug.assert(i < o.items.len);
    std.debug.assert(grow >= 0);
    std.debug.assert(grow <= 1);
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .on_select = o.on_select, .ctx = o.ctx orelse fc.state, .index = i };
    const on = i == o.active;
    const ink = if (on) t.foreground else t.muted_foreground;
    const pw = if (on) PILL_W * (0.5 + 0.5 * grow) else 0;
    const pill = node.row(fc.arena, .{
        .width = PILL_W,
        .height = PILL_H,
        .shrink = 0,
        .justify = .center,
    }, &.{node.col(fc.arena, .{
        .name = "nav_pill",
        .width = pw,
        .height = PILL_H,
        .shrink = 0,
        .radius = PILL_H / 2,
        .bg = if (on) pill_color(t) else null,
    }, &.{})});
    const glyph = node.row(fc.arena, .{
        .name = "nav_glyph",
        .width = PILL_W,
        .height = PILL_H,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
    }, &.{
        kit_nodes.icon(fc.arena, it.icon, .{ .size = ICON, .color = ink, .filled = on }),
    });
    return node.col(fc.arena, .{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .cross = .center,
        .on_click = tap,
        .click_ctx = p,
        .semantics = &.{
            .role = .tab,
            .key = @as(u64, i) + 1,
            .key_derived = true,
            .flags = .{ .selected = on },
        },
    }, &.{
        node.col(fc.arena, .{ .height = PILL_TOP, .shrink = 0 }, &.{}),
        // Held to the pill's box: a layers box grows, and the cell's spare height would
        // stretch the glyph row and center the icon below the pill.
        node.col(fc.arena, .{ .width = PILL_W, .height = PILL_H, .shrink = 0 }, &.{
            node.layers(fc.arena, &.{ pill, glyph }),
        }),
        node.col(fc.arena, .{ .height = LABEL_GAP, .shrink = 0 }, &.{}),
        node.text(fc.arena, it.label, .{
            .size = LABEL,
            .weight = if (on) .semi_bold else .medium,
            .color = ink,
            .truncate = true,
        }),
    });
}

// How far the active pill has widened since its tab was picked, 0 to 1, eased.
fn widen(now: f64, st: *tab_kit.State, active: usize) f32 {
    std.debug.assert(active < MAX_TABS);
    std.debug.assert(now >= 0);
    const tgt: f32 = @floatFromInt(active);
    if (!st.started) {
        st.* = .{ .pos = tgt, .from = tgt, .to = tgt, .started = true };
        return 1;
    }
    if (tgt != st.to) {
        st.from = st.to;
        st.to = tgt;
        st.t0 = now;
    }
    const k: f32 = @floatCast(std.math.clamp((now - st.t0) / GROW_S, 0, 1));
    st.pos = if (k >= 1) st.to else st.from;
    if (k < 1) frame_ctx.get().paint.animating = true;
    const inv = 1 - k;
    return 1 - inv * inv * inv;
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 412, .height = 915 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 24 }, .size = .{ .width = 412, .height = 867 } },
};

fn test_select(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    _ = index;
}

test "navigation bar: the body's width, the gesture inset filled only when run to the bottom" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]tab_kit.Item{
        .{ .icon = .folder, .label = "Collections" },
        .{ .icon = .clock, .label = "History" },
    };
    var st = tab_kit.State{ .started = true };
    const o = tab_kit.Options{
        .items = &items,
        .active = 0,
        .state = &st,
        .on_select = test_select,
        .room_width = 500, // wider than the body: held to it
    };
    pc.scale_factor = 2.5;
    for ([_]bool{ false, true }) |to_bottom| {
        pc.body_to_bottom = to_bottom;
        const bar = overlay(TestFrame{}, o).children[0];
        try std.testing.expect(pc.body_to_bottom == to_bottom); // the bar never sets it
        try std.testing.expectEqual(@as(usize, 3), bar.children.len);
        try std.testing.expectEqual(@as(f32, 412), bar.style.width.px);
        try std.testing.expectEqual(@as(f32, 0), bar.children[0].style.height.px); // no rule
        const fill: f32 = if (to_bottom) 24 else 0; // 915 - 891
        try std.testing.expectEqual(fill, bar.children[2].style.height.px);
        try std.testing.expect(bar.ext().backdrop_mask);
    }
    // Set into a pane: the pane's ground under a one-pixel rule.
    var in_pane = o;
    in_pane.in_pane = true;
    const bar = overlay(TestFrame{}, in_pane).children[0];
    try std.testing.expectEqual(@as(f32, 1.0 / 2.5), bar.children[0].style.height.px);
    try std.testing.expect(std.meta.eql(theme.background, bar.bg.?));
    const own = overlay(TestFrame{}, o).children[0]; // across the window: its own surface
    try std.testing.expect(!std.meta.eql(theme.background, own.bg.?));
    try std.testing.expect(clearance() > geometry.height);
}

test "navigation bar: the active icon sits in the middle of its pill" {
    const testing = @import("../testing.zig");
    var t = testing.Layout.init(std.testing.allocator, 412, 200);
    defer t.deinit();
    t.begin(null);
    const items = [_]tab_kit.Item{.{ .icon = .folder, .label = "Collections" }};
    var st = tab_kit.State{ .started = true };
    const o = tab_kit.Options{
        .items = &items,
        .active = 0,
        .state = &st,
        .on_select = test_select,
    };
    // A cell as tall as the bar, so the label leaves spare height under the pill.
    try t.layout(node.col(t.fc.arena, .{ .height = HEIGHT }, &.{cell(&t.fc, o, items[0], 0, 1)}));
    const pill = try t.get("nav_pill");
    const glyph = try t.get("nav_glyph");
    try std.testing.expectEqual(PILL_TOP, pill.y);
    try std.testing.expectEqual(PILL_H, pill.h);
    try std.testing.expectEqual(pill.y, glyph.y);
    try std.testing.expectEqual(pill.h, glyph.h);
}

test "navigation bar: a tab bar of tabs, the active one selected" {
    const testing = @import("../testing.zig");
    var t = testing.Layout.init(std.testing.allocator, 412, 915);
    defer t.deinit();
    const items = [_]tab_kit.Item{
        .{ .icon = .folder, .label = "Collections" },
        .{ .icon = .clock, .label = "History" },
    };
    var st = tab_kit.State{ .started = true };
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 2.5;
    pc.body_to_bottom = false;
    var ids: [2][3]u32 = undefined;
    for ([_]usize{ 0, 1 }) |active| {
        t.begin(null);
        t.fc.paint = &pc;
        try t.layout(overlay(TestFrame{}, .{
            .items = &items,
            .active = active,
            .state = &st,
            .on_select = test_select,
        }));
        _ = try t.collect_semantics();
        const s = t.semantics_state.snapshot().?;
        try std.testing.expectEqual(@as(u16, 3), s.count);
        try std.testing.expect(s.elements[0].role == .tab_bar);
        for (s.elements[0..3], 0..) |e, i| ids[active][i] = e.id;
        for (items, 1..) |it, i| {
            const e = s.elements[i];
            try std.testing.expect(e.role == .tab);
            try std.testing.expectEqual(@as(u16, 0), e.parent);
            try std.testing.expectEqualStrings(it.label, s.string(e.label));
            try std.testing.expectEqual(i - 1 == active, e.flags.selected);
        }
    }
    // A tab is the same element whichever one is active: a reader on it stays on it.
    try std.testing.expectEqualSlices(u32, &ids[0], &ids[1]);
    try std.testing.expect(ids[0][1] != ids[0][2]);
}
