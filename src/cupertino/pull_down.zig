// The iOS pull-down menu: a frosted panel that grows out of the button that opened it and
// covers it, with the button's edge kept (top and trailing for a button high on the screen,
// bottom for one low on it). A tap on a row closes it and then reports the row; a tap
// anywhere else closes it with none. Measured on iOS 27's Files and Safari menus: 250pt
// wide, 32pt corners, 42pt rows, groups 21pt apart with a 1pt rule inset 24pt.

const std = @import("std");
const node = @import("../node.zig");
const kit_nodes = @import("../kit_nodes.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Icon = @import("../icon.zig").Icon;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;

const Node = node.Node;
pub const MAX_ITEMS = 32;
pub const W: f32 = 250;
const ROW_H: f32 = 42;
const PAD_V: f32 = 10; // above the first row and below the last
const GROUP_H: f32 = 21; // a group break: 10pt, the 1pt rule, 10pt
const RULE_INSET: f32 = 24;
const RADIUS: f32 = 32;
pub const EDGE: f32 = 16; // the least gap to the screen's sides
pub const SAFE_GAP: f32 = 8; // the least gap to the safe area's top and bottom
const LABEL: f32 = 17;
const LABEL_PAD: f32 = 10; // above and below a label: a wrapped one's row grows by its lines
const ICON: f32 = 20;
const GLASS: f32 = 0.5; // the wash over the frost
const HAIRLINE: f32 = 0.5;
const SHADOW_BLUR: f32 = 28;
const SHADOW_Y: f32 = 10;
const OPEN_S: f64 = 0.42;
const CLOSE_S: f64 = 0.22;
const OVERSHOOT: f32 = 0.6; // the open's spring: about 2% past full, then back

pub const Item = struct {
    label: []const u8,
    icon: ?Icon = null,
    checked: bool = false, // a check in the leading column (a choice among the group)
    destructive: bool = false,
    disabled: bool = false,
    group_start: bool = false, // a rule above it, starting a new group
};

pub const Phase = enum { start, opening, open, closing, closed };

pub const State = struct {
    phase: Phase = .start,
    k: f32 = 0, // the running animation's progress, 0 .. 1
    from: f32 = 0, // the shape when the close began
    t0: f64 = 0,
    restamp: bool = false, // a callback began the close; the next frame stamps its start
    rows_rect: [4]f32 = .{ 0, 0, 0, 0 }, // the rows as last laid out (their natural height)
    picked: ?usize = null,
    reported: bool = false, // on_close has run
    // An alert's field editor on its second id: its clear swaps ids, so the native editor
    // re-seeds from the emptied text while the keyboard stays up.
    alt: bool = false,
    scroll: node.ScrollState = .{},
};

pub const Options = struct {
    state: *State,
    anchor: [4]f32, // the button's rect (x, y, w, h), as it was drawn
    items: []const Item,
    // Runs once the menu is gone, with the row tapped (null: closed from outside).
    on_close: CloseFn,
    ctx: ?*anyopaque = null, // default: the run state
};

// Starts the close without a pick; on_close runs once the panel is gone.
pub fn dismiss(st: *State) void {
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    if (st.phase == .closing or st.phase == .closed) return;
    st.from = shape(st);
    st.phase = .closing;
    st.k = 0;
    st.restamp = true;
}

// A full-size layer for `layers`: the page stays as it is, the panel over the button.
pub fn overlay(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.items.len <= MAX_ITEMS);
    if (advance(st, f.time, o)) return node.col(fc.arena, .{ .grow = 1 }, &.{});
    const want = if (st.rows_rect[3] > 0) st.rows_rect[3] else estimate(o.items);
    const end = place(f, o.anchor, want);
    const s = shape(st);
    const r = lerp_rect(o.anchor, end.rect, s);
    var kids: Kids(2) = .{};
    kids.add(node.col(fc.arena, .{ .height = @max(r[1], 0), .shrink = 0 }, &.{}));
    kids.add(node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .width = @max(r[0], 0), .shrink = 0 }, &.{}),
        panel(o, r, end, s),
    }));
    const page = node.col(fc.arena, .{
        .grow = 1,
        .layer = true,
        .on_click = outside,
        .click_ctx = st,
    }, kids.slice());
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: rows under the finger must not act a second time.
    const block = node.col(fc.arena, .{ .grow = 1, .on_click = swallow, .click_ctx = st }, &.{});
    return node.layers(fc.arena, &.{ page, block });
}

pub const Place = struct {
    rect: [4]f32,
    up: bool, // the bottom edge is kept: the panel grows upward
    right: bool, // the trailing edge is kept
};

// Where the open panel sits: over the button, keeping the edges nearer the screen's, and
// inside the safe area; a panel taller than that room scrolls.
fn place(f: anytype, a: [4]f32, want: f32) Place {
    std.debug.assert(want > 0);
    std.debug.assert(f.size.width > 0);
    const top = f.body.origin.y + SAFE_GAP;
    const bottom = f.body.origin.y + f.body.size.height - SAFE_GAP;
    const w = @min(W, @max(f.size.width - 2 * EDGE, 1));
    const right = a[0] + a[2] / 2 > f.size.width / 2;
    const x0 = if (right) a[0] + a[2] - w else a[0];
    const x = std.math.clamp(x0, EDGE, @max(f.size.width - EDGE - w, EDGE));
    const up = a[1] + a[3] / 2 > (top + bottom) / 2;
    const room = if (up) a[1] + a[3] - top else bottom - a[1];
    const h = @min(want, @max(room, ROW_H + 2 * PAD_V));
    const y0 = if (up) a[1] + a[3] - h else a[1];
    const y = std.math.clamp(y0, top, @max(bottom - h, top));
    return .{ .rect = .{ x, y, w, h }, .up = up, .right = right };
}

// The rows' height before they have been laid out once (labels on one line).
pub fn estimate(items: []const Item) f32 {
    std.debug.assert(items.len > 0);
    std.debug.assert(items.len <= MAX_ITEMS);
    var h: f32 = 2 * PAD_V;
    for (items, 0..) |it, i| h += ROW_H + (if (it.group_start and i > 0) GROUP_H else 0);
    return h;
}

pub fn lerp_rect(a: [4]f32, b: [4]f32, s: f32) [4]f32 {
    std.debug.assert(!std.math.isNan(s));
    std.debug.assert(b[2] > 0);
    var r: [4]f32 = undefined;
    for (0..4) |i| r[i] = a[i] + (b[i] - a[i]) * s;
    r[2] = @max(r[2], 1);
    r[3] = @max(r[3], 1);
    return r;
}

// How far from the button to the open panel the shape is (past 1 in the open's spring).
pub fn shape(st: *const State) f32 {
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    return switch (st.phase) {
        .start => 0,
        .opening => back_out(st.k),
        .open => 1,
        .closing => st.from * (1 - st.k) * (1 - st.k),
        .closed => 0,
    };
}

// Eases out past the end and settles back onto it, as the native menu's spring does.
fn back_out(k: f32) f32 {
    std.debug.assert(k >= 0);
    std.debug.assert(k <= 1);
    const c3 = OVERSHOOT + 1;
    const u = k - 1;
    return 1 + c3 * u * u * u + OVERSHOOT * u * u;
}

// How visible the rows are: they arrive once the panel has mostly grown, and leave first.
fn content_alpha(st: *const State) f32 {
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    return switch (st.phase) {
        .start, .closed => 0,
        .opening => std.math.clamp((st.k - 0.3) / 0.4, 0, 1),
        .open => 1,
        .closing => std.math.clamp(1 - st.k * 2.5, 0, 1),
    };
}

pub fn panel(o: Options, r: [4]f32, end: Place, s: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(r[2] > 0);
    std.debug.assert(end.rect[3] > 0);
    const light = t.background.is_light();
    const solid = std.math.clamp(s * 2, 0, 1);
    // Glass: the blurred page shows through a thin wash, whiter than a light page and
    // lighter than a dark one, inside a hairline rim (as measured on Files).
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    var fill = if (light) white else mix(t.background, t.foreground, 0.24);
    fill.a = GLASS * solid;
    var rim = t.foreground;
    rim.a = @as(f32, if (light) 0.22 else 0.16) * solid;
    // A wide soft shadow lifts it off a light page; on a dark one it only deepens the edge.
    const shade = Rgba{ .r = 0, .g = 0, .b = 0, .a = @as(f32, if (light) 0.12 else 0.3) * solid };
    const body = node.col(fc.arena, .{ .width = end.rect[2], .shrink = 0 }, &.{
        node.scroll(fc.arena, &o.state.scroll, .{ .height = end.rect[3] }, rows(o)),
    });
    return node.col(fc.arena, .{
        .width = r[2],
        .height = r[3],
        .shrink = 0,
        // The rows keep the open panel's place while the panel grows over them.
        .justify = if (end.up) .flex_end else .flex_start,
        .cross = if (end.right) .flex_end else .flex_start,
        .bg = fill,
        .border = rim,
        .border_width = HAIRLINE,
        .radius = @min(RADIUS, @min(r[2], r[3]) / 2),
        .shadow = .{ .color = shade, .blur = SHADOW_BLUR, .y = SHADOW_Y },
        .frost = true,
        .clip = true,
        .on_click = swallow,
        .click_ctx = o.state,
        .name = "pull_down",
    }, &.{body});
}

fn rows(o: Options) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.items.len <= MAX_ITEMS);
    std.debug.assert(o.items.len > 0);
    var any_check = false;
    for (o.items) |it| any_check = any_check or it.checked;
    const alpha = content_alpha(o.state);
    var kids: Kids(2 * MAX_ITEMS + 2) = .{};
    kids.add(node.col(fc.arena, .{ .height = PAD_V, .shrink = 0 }, &.{}));
    for (o.items, 0..) |it, i| {
        if (it.group_start and i > 0) kids.add(rule(alpha));
        kids.add(row(o, i, any_check, alpha));
    }
    kids.add(node.col(fc.arena, .{ .height = PAD_V, .shrink = 0 }, &.{}));
    return node.col(fc.arena, .{ .rect_out = &o.state.rows_rect }, kids.slice());
}

fn rule(alpha: f32) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(alpha >= 0);
    std.debug.assert(alpha <= 1);
    var c = fc.theme.foreground;
    c.a = 0.1 * alpha;
    return node.col(fc.arena, .{
        .height = GROUP_H,
        .shrink = 0,
        .justify = .center,
    }, &.{node.row(fc.arena, .{ .height = 1 }, &.{
        node.col(fc.arena, .{ .width = RULE_INSET, .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .bg = c }, &.{}),
        node.col(fc.arena, .{ .width = RULE_INSET, .shrink = 0 }, &.{}),
    })});
}

const Pick = struct { st: *State, index: usize };

// Columns measured on Files (a check column, then icons) and Safari (icons only): the
// check centered 27pt in, the icon 55pt (39pt without checks), the label 80pt (64pt), or
// 44pt (20pt) on a row with no icon. A long label wraps and the row grows; the glyphs
// stay centered on it.
fn row(o: Options, i: usize, any_check: bool, alpha: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    const it = o.items[i];
    std.debug.assert(i < o.items.len);
    std.debug.assert(it.label.len > 0);
    var ink = if (it.destructive) t.destructive else t.foreground;
    ink.a *= alpha * @as(f32, if (it.disabled) 0.3 else 1);
    const shift: f32 = if (any_check) 16 else 0;
    var line = Line{};
    line.add(0, 0, node.col(fc.arena, .{ .height = ROW_H, .shrink = 0 }, &.{}));
    if (it.checked) line.add(27 - 8, 16, kit_nodes.icon(fc.arena, .check, .{
        .size = 16,
        .color = ink,
    }));
    if (it.icon) |ic| line.add(39 + shift - ICON / 2, ICON, kit_nodes.icon(fc.arena, ic, .{
        .size = ICON,
        .color = ink,
    }));
    const text_x = @as(f32, if (it.icon != null) 64 else 20) + shift;
    line.gap_to(text_x);
    line.kids.add(node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{
        node.col(fc.arena, .{ .height = LABEL_PAD, .shrink = 0 }, &.{}),
        node.text(fc.arena, it.label, .{ .size = LABEL, .color = ink }),
        node.col(fc.arena, .{ .height = LABEL_PAD, .shrink = 0 }, &.{}),
    }));
    line.kids.add(node.col(fc.arena, .{ .width = 20, .shrink = 0 }, &.{}));
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .st = o.state, .index = i };
    var press = t.foreground;
    press.a = 0.1;
    return node.row(fc.arena, .{
        .shrink = 0,
        .cross = .center,
        .hover_bg = if (it.disabled) null else press,
        // A disabled row is inert: its tap stays in the panel.
        .on_click = if (it.disabled) swallow else pick,
        .click_ctx = if (it.disabled) @as(*anyopaque, o.state) else @as(*anyopaque, p),
    }, line.kids.slice());
}

// A row's children laid left to right at fixed offsets from its leading edge.
const Line = struct {
    kids: Kids(8) = .{},
    x: f32 = 0,

    fn gap_to(self: *Line, x: f32) void {
        std.debug.assert(x >= self.x);
        std.debug.assert(x < W);
        if (x > self.x) self.kids.add(node.col(frame_ctx.get().arena, .{
            .width = x - self.x,
            .shrink = 0,
        }, &.{}));
        self.x = x;
    }

    fn add(self: *Line, x: f32, w: f32, glyph: *Node) void {
        std.debug.assert(w >= 0);
        std.debug.assert(x >= self.x);
        self.gap_to(x);
        self.kids.add(glyph);
        self.x = x + w;
    }
};

// Steps the animation for this frame. The frame after the close ends runs on_close, before
// anything is built on the state, and returns true: the menu is gone.
pub fn advance(st: *State, now: f64, o: Options) bool {
    std.debug.assert(now >= 0);
    std.debug.assert(o.items.len > 0);
    return step(st, now, .{ .open_s = OPEN_S, .close_s = CLOSE_S }, o.on_close, o.ctx);
}

pub const Timing = struct { open_s: f64, close_s: f64 };
pub const CloseFn = *const fn (ctx: ?*anyopaque, picked: ?usize) void;

// `advance` with the caller's durations, for another overlay on the same state machine.
pub fn step(st: *State, now: f64, tm: Timing, on_close: CloseFn, ctx: ?*anyopaque) bool {
    std.debug.assert(now >= 0);
    std.debug.assert(st.k >= 0);
    std.debug.assert(tm.open_s > 0);
    std.debug.assert(tm.close_s > 0);
    if (st.phase == .closed) {
        if (!st.reported) {
            st.reported = true;
            on_close(ctx orelse frame_ctx.get().state, st.picked);
        }
        return true;
    }
    if (st.restamp) {
        st.t0 = now;
        st.restamp = false;
    }
    if (st.phase == .start) st.* = .{ .phase = .opening, .t0 = now, .rows_rect = st.rows_rect };
    const dur = if (st.phase == .closing) tm.close_s else tm.open_s;
    if (st.phase != .open) {
        st.k = @floatCast(std.math.clamp((now - st.t0) / dur, 0, 1));
        // The frame after a close ends must come, to run on_close.
        frame_ctx.get().paint.animating = true;
    }
    if (st.k >= 1) switch (st.phase) {
        .opening => st.phase = .open,
        .closing => st.phase = .closed,
        else => {},
    };
    return false;
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < MAX_ITEMS);
    std.debug.assert(p.st.k >= 0);
    if (p.st.phase == .closing or p.st.phase == .closed) return;
    p.st.picked = p.index;
    dismiss(p.st);
}

pub fn outside(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    dismiss(st);
}

// The panel eats its own taps, so a tap between rows does not reach the page.
pub fn swallow(ctx: ?*anyopaque) void {
    std.debug.assert(ctx != null);
    const st: *const State = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(st.k >= 0);
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 402, .height = 874 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 62 }, .size = .{ .width = 402, .height = 778 } },
};

var test_closed: u32 = 0;
var test_picked: ?usize = null;
fn test_close(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    test_closed += 1;
    test_picked = picked;
}

test "pull-down: grows from its button, reports the picked row once it has gone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only `animating` is set
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]Item{
        .{ .label = "Rename", .icon = .pencil },
        .{ .label = "Delete", .icon = .trash, .destructive = true, .group_start = true },
        .{ .label = "Move", .disabled = true },
    };
    var st = State{};
    const o = Options{
        .state = &st,
        .anchor = .{ 342, 62, 44, 44 },
        .items = &items,
        .on_close = test_close,
    };
    test_closed = 0;
    var f = TestFrame{};
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .opening);
    f.time = 1;
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .open);
    // High on the right: the panel keeps the button's top and trailing edges.
    const p = place(f, o.anchor, estimate(&items));
    try std.testing.expect(!p.up and p.right);
    try std.testing.expect(p.rect[0] + p.rect[2] == 386);
    // Low on the left: it keeps the bottom and leading edges, inside the safe area.
    const low = place(f, .{ 10, 800, 44, 44 }, 2000);
    try std.testing.expect(low.up and !low.right);
    try std.testing.expect(low.rect[0] == EDGE);
    try std.testing.expect(low.rect[1] >= 62 + SAFE_GAP);
    // A disabled row is inert: its tap never reaches pick.
    try std.testing.expect(row(o, 2, false, 1).on_click.? == swallow);
    try std.testing.expect(row(o, 1, false, 1).on_click.? == pick);
    var pk = Pick{ .st = &st, .index = 1 };
    pick(&pk);
    outside(&st); // a second tap while it leaves changes nothing
    f.time = 2;
    _ = overlay(f, o); // stamps the close's start
    f.time = 3;
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .closed);
    _ = overlay(f, o);
    try std.testing.expect(test_closed == 1);
    try std.testing.expect(test_picked.? == 1);
}
