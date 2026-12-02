// The Material 3 navigation bar: full width, docked to the bottom edge on a surface container,
// each destination an icon over a label with a pill behind the active icon. The bar runs edge
// to edge: it extends the body to the bottom for the frame and fills the gesture inset with
// its own surface, so the items sit above the inset while the color reaches the screen edge.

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
pub fn clearance() f32 {
    std.debug.assert(HEIGHT > PILL_TOP + PILL_H);
    return HEIGHT + 8;
}

const Pick = struct {
    on_select: *const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
    index: usize,
};

fn tap(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < MAX_TABS);
    std.debug.assert(@intFromPtr(p.on_select) != 0);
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
    std.debug.assert(t.background.a >= 0);
    const base = mix(t.background, t.foreground, if (t.background.is_light()) 0.04 else 0.07);
    return mix(base, t.primary, 0.05);
}

fn pill_color(t: *const Theme) Rgba {
    std.debug.assert(t.primary.a >= 0);
    return mix(t.background, t.primary, if (t.background.is_light()) 0.24 else 0.3);
}

// A full-size layer for `layers`: transparent above the bar, so taps there reach the content.
pub fn overlay(f: anytype, o: tab_kit.Options) *Node {
    std.debug.assert(o.items.len > 0 and o.items.len <= MAX_TABS);
    std.debug.assert(o.active < o.items.len);
    const fc = frame_ctx.get();
    fc.paint.body_to_bottom = true;
    const inset = @max(f.size.height - (f.body.origin.y + f.body.size.height), 0);
    const grow = widen(f.time, o.state, o.active);
    var cells: Kids(MAX_TABS) = .{};
    for (o.items, 0..) |it, i| cells.add(cell(fc, o, it, i, grow));
    const bar = node.col(fc.arena, .{
        .name = "tab_bar",
        .width = o.room_width orelse f.size.width,
        .shrink = 0,
        .bg = surface(fc.theme),
        .backdrop_mask = true, // text is drawn after every fill, so the page's would show through
        .on_click = swallow,
        .click_ctx = o.state,
    }, &.{
        node.row(fc.arena, .{ .height = HEIGHT, .shrink = 0 }, cells.slice()),
        node.col(fc.arena, .{ .height = inset, .shrink = 0 }, &.{}),
    });
    return node.col(fc.arena, .{ .grow = 1, .justify = .flex_end }, &.{bar});
}

fn cell(fc: *frame_ctx.FrameCtx, o: tab_kit.Options, it: tab_kit.Item, i: usize, grow: f32) *Node {
    const t = fc.theme;
    std.debug.assert(i < o.items.len);
    std.debug.assert(grow >= 0 and grow <= 1);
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
        .width = pw,
        .height = PILL_H,
        .shrink = 0,
        .radius = PILL_H / 2,
        .bg = if (on) pill_color(t) else null,
    }, &.{})});
    const glyph = node.row(fc.arena, .{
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
    }, &.{
        node.col(fc.arena, .{ .height = PILL_TOP, .shrink = 0 }, &.{}),
        node.layers(fc.arena, &.{ pill, glyph }),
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

test "navigation bar: full width, items above the gesture inset, the body runs to the bottom" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.body_to_bottom = false;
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
    };
    const layer = overlay(TestFrame{}, o);
    try std.testing.expect(pc.body_to_bottom);
    const bar = layer.children[0];
    try std.testing.expectEqual(@as(usize, 2), bar.children.len);
    try std.testing.expectEqual(@as(f32, 412), bar.style.width.px);
    try std.testing.expectEqual(@as(f32, 24), bar.children[1].style.height.px); // 915 - 891
    try std.testing.expect(bar.backdrop_mask);
    try std.testing.expect(clearance() > geometry.height);
}
