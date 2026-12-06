// The floating tab bar, iOS's: a frosted capsule centered above the bottom edge, sized to its
// tabs rather than the screen, with the active pill sliding between them. Content scrolls
// under it, so a scroll view under the bar ends with `clearance` of empty space. Its metrics
// are cupertino's (measured on iOS 27's Files and Photos); Material has a docked bar instead
// (material/navigation_bar.zig), which shares this file's Options, Item and State.

const std = @import("std");
const node = @import("../node.zig");
const kit_nodes = @import("../kit_nodes.zig");
const frame_ctx = @import("../frame_ctx.zig");
const types = @import("../window/types.zig");
const Icon = @import("../icon.zig").Icon;
const mix = @import("theme_resolve.zig").mix;
const Kids = @import("kids.zig").Kids;

const Node = node.Node;
const Theme = types.Theme;
const MAX_TABS = 8;
const SLIDE_S: f64 = 0.26;

pub const Metrics = struct {
    height: f32, // the capsule
    pad: f32, // the pill's inset from the capsule
    side: f32, // the pill's room on each side of a tab's widest line
    min_w: f32, // the narrowest tab
    label: f32, // label size, semibold on every tab
    icon: f32,
    icon_gap: f32,
    edge: f32, // the least side margin the capsule keeps from the room's edges
    lift: f32, // the capsule's bottom above the room's bottom
};

// The capsule's height and its lift off the room's bottom, for a control that should sit on
// the same line (a bottom action bar on a screen without the tab bar).
pub const Geometry = struct {
    height: f32,
    lift: f32,
};

pub fn geometry(m: Metrics) Geometry {
    std.debug.assert(m.height > 0);
    std.debug.assert(m.lift >= 0);
    return .{ .height = m.height, .lift = m.lift };
}

pub const Item = struct {
    icon: Icon,
    label: []const u8,
};

pub const State = struct {
    pos: f32 = 0,
    from: f32 = 0,
    to: f32 = 0,
    t0: f64 = 0,
    started: bool = false,
};

pub const Options = struct {
    items: []const Item,
    active: usize,
    state: *State,
    on_select: *const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque = null, // default: the run state
    room_width: ?f32 = null, // the width the capsule centers in (default: the window's)
    // Material: the bar takes the ground of what it sits under (a phone's page, or a list
    // pane on an unfolded foldable) under a hairline, so it reads as that page's foot, not a
    // surface laid over it, as WhatsApp sets its bar. The floating capsule ignores it.
    in_pane: bool = false,
};

// The empty space a scroll view under the bar ends with, so its last row can scroll clear.
pub fn clearance(m: Metrics) f32 {
    std.debug.assert(m.height > 0);
    std.debug.assert(m.lift >= 0);
    return m.height + m.lift + 12;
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

// A tap on the capsule between tabs lands here instead of on the content beneath.
fn swallow(ctx: ?*anyopaque) void {
    std.debug.assert(ctx != null);
    const st: *State = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(st.started);
}

// A full-size layer for `layers`: transparent except the capsule, so taps elsewhere reach
// the content beneath.
pub fn overlay(f: anytype, m: Metrics, o: Options) *Node {
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.items.len <= MAX_TABS);
    std.debug.assert(o.active < o.items.len);
    const a = frame_ctx.get().arena;
    const room = o.room_width orelse f.size.width;
    return node.col(a, .{ .grow = 1, .justify = .flex_end }, &.{
        node.row(a, .{ .justify = .center }, &.{capsule(f, m, o, room)}),
        node.col(a, .{ .height = m.lift, .shrink = 0 }, &.{}),
    });
}

fn capsule(f: anytype, m: Metrics, o: Options, room_w: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(room_w > 0);
    std.debug.assert(o.items.len <= MAX_TABS);
    const pos = slide(f.time, o.state, o.active);
    var ws: [MAX_TABS]f32 = undefined;
    const total = widths(f, m, o.items, room_w, &ws);
    const n = o.items.len;
    const lo: usize = @min(@as(usize, @intFromFloat(@floor(pos))), n - 1);
    const hi = @min(lo + 1, n - 1);
    const frac = pos - @as(f32, @floatFromInt(lo));
    var x0: f32 = 0;
    for (ws[0..lo]) |w| x0 += w;
    var glass = mix(t.background, t.foreground, 0.07);
    glass.a = 0.9;
    var rim = mix(t.background, t.foreground, 0.16);
    rim.a = 0.7;
    const pill = node.col(fc.arena, .{
        .width = ws[lo] + (ws[hi] - ws[lo]) * frac,
        .shrink = 0,
        .radius = (m.height - 2 * m.pad) / 2,
        .bg = mix(glass, t.primary, 0.16),
    }, &.{});
    const pill_row = node.row(fc.arena, .{ .pad = .{ .px = m.pad } }, &.{
        node.col(fc.arena, .{ .width = x0 + ws[lo] * frac, .shrink = 0 }, &.{}),
        pill,
    });
    var tabs: Kids(MAX_TABS) = .{};
    cells(m, o, ws[0..n], pos, &tabs);
    const items_row = node.row(fc.arena, .{ .pad = .{ .px = m.pad } }, tabs.slice());
    return node.col(fc.arena, .{
        .name = "tab_bar",
        .width = total + 2 * m.pad,
        .height = m.height,
        .radius = m.height / 2,
        .bg = glass,
        .border = rim,
        .frost = true,
        .on_click = swallow,
        .click_ctx = o.state,
        .semantics = &.{ .role = .tab_bar, .merge = false },
    }, &.{node.layers(fc.arena, &.{ pill_row, items_row })});
}

// Each tab hugs its label, so a long one keeps the same breathing room as a short one; a
// bar wider than the room shrinks every tab alike. Returns the tabs' total width.
fn widths(f: anytype, m: Metrics, items: []const Item, room_w: f32, ws: *[MAX_TABS]f32) f32 {
    std.debug.assert(items.len <= MAX_TABS);
    std.debug.assert(m.min_w > 0);
    var total: f32 = 0;
    for (items, 0..) |it, i| {
        const tw = f.text_width(it.label, .{ .size = m.label, .weight = .semi_bold });
        ws[i] = @max(m.min_w, tw + 2 * m.side);
        total += ws[i];
    }
    const room = room_w - 2 * m.edge - 2 * m.pad;
    if (total > room and room > 0) {
        for (ws[0..items.len]) |*w| w.* *= room / total;
        total = room;
    }
    return total;
}

fn cells(m: Metrics, o: Options, ws: []const f32, pos: f32, out: *Kids(MAX_TABS)) void {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(ws.len == o.items.len);
    std.debug.assert(ws.len <= MAX_TABS);
    for (o.items, 0..) |it, i| {
        const p = fc.arena.create(Pick) catch @panic("node arena oom");
        p.* = .{ .on_select = o.on_select, .ctx = o.ctx orelse fc.state, .index = i };
        // Crossfade by distance to the sliding pill, so the tint travels with it.
        const near = std.math.clamp(1 - @abs(pos - @as(f32, @floatFromInt(i))), 0, 1);
        const tint = mix(t.foreground, t.primary, near);
        const cell = node.col(fc.arena, .{
            .width = ws[i],
            .shrink = 0,
            .cross = .center,
            .justify = .center,
            .on_click = tap,
            .click_ctx = p,
            .semantics = &.{
                .role = .tab,
                .key = @as(u64, i) + 1,
                .key_derived = true,
                .flags = .{ .selected = i == o.active },
            },
        }, &.{
            // The label's line box keeps room for descenders it never draws; this evens the ink.
            node.col(fc.arena, .{ .height = 3, .shrink = 0 }, &.{}),
            kit_nodes.icon(fc.arena, it.icon, .{
                .size = m.icon,
                .color = tint,
                .filled = near > 0.5,
            }),
            node.col(fc.arena, .{ .height = m.icon_gap, .shrink = 0 }, &.{}),
            node.text(fc.arena, it.label, .{
                .size = m.label,
                .weight = .semi_bold,
                .color = tint,
            }),
        });
        out.add(cell);
    }
}

// The pill's live fractional position: eases from where it is to the active tab, and a tap
// mid-slide retargets from there.
fn slide(now: f64, st: *State, active: usize) f32 {
    std.debug.assert(active < MAX_TABS);
    std.debug.assert(now >= 0);
    const tgt: f32 = @floatFromInt(active);
    if (!st.started) {
        st.* = .{ .pos = tgt, .from = tgt, .to = tgt, .started = true };
        return tgt;
    }
    if (tgt != st.to) {
        st.from = st.pos;
        st.to = tgt;
        st.t0 = now;
    }
    if (st.pos != st.to) {
        const k: f32 = @floatCast(@min((now - st.t0) / SLIDE_S, 1.0));
        const inv = 1 - k;
        st.pos = st.from + (st.to - st.from) * (1 - inv * inv * inv);
        if (k >= 1) st.pos = st.to else frame_ctx.get().paint.animating = true;
    }
    return st.pos;
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32 } = .{ .width = 402 },

    fn text_width(self: TestFrame, s: []const u8, o: node.Txt) f32 {
        _ = self;
        return @as(f32, @floatFromInt(s.len)) * o.size * 0.55;
    }
};

fn test_select(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    _ = index;
}

test "floating tab bar: a capsule the width of its tabs, shrunk alike in a narrow room" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // never read: no slide runs
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]Item{
        .{ .icon = .folder, .label = "Collections" },
        .{ .icon = .layers, .label = "Envs" },
        .{ .icon = .clock, .label = "History" },
        .{ .icon = .gear, .label = "Settings" },
    };
    const ios = Metrics{
        .height = 62,
        .pad = 4,
        .side = 12,
        .min_w = 86,
        .label = 11,
        .icon = 27,
        .icon_gap = 1,
        .edge = 21,
        .lift = 21,
    };
    // A roomy phone, and a narrow one where every tab shrinks alike to fit.
    for ([_]f32{ 402, 320 }) |room| {
        const m = ios;
        var st = State{ .pos = 0, .from = 0, .to = 0, .started = true };
        const o = Options{
            .items = &items,
            .active = 0,
            .state = &st,
            .on_select = test_select,
            .room_width = room,
        };
        const layer = overlay(TestFrame{}, m, o);
        try std.testing.expect(layer.children.len == 2);
        var ws: [MAX_TABS]f32 = undefined;
        const total = widths(TestFrame{}, m, &items, room, &ws);
        const fit = room - 2 * m.edge - 2 * m.pad;
        try std.testing.expect(total <= fit + 0.01);
        try std.testing.expect(clearance(m) > m.height);
        if (room > 400) continue;
        // Too narrow for the natural widths: the bar takes the room exactly, every tab by the
        // same factor.
        var natural: [MAX_TABS]f32 = undefined;
        const want = widths(TestFrame{}, m, &items, 10_000, &natural);
        try std.testing.expect(want > fit);
        try std.testing.expectApproxEqAbs(fit, total, 0.01);
        for (ws[0..items.len], natural[0..items.len]) |w, n|
            try std.testing.expectApproxEqAbs(fit / want, w / n, 0.0001);
    }
}
