// A vertical list that builds only the rows its scroll viewport shows (plus an overscan),
// with spacers standing in for the rest: a frame costs the visible rows, not the count. This
// is the fixed row height mode: which rows show is index math on the scroll offset.
//
// Rows are built by a callback with the caller's context, so per-row state stays the
// caller's (by index), never in a node: a row scrolled away is simply not built. A row
// that must stay alive off screen (a focused field, a menu anchored to it) is named in
// `keep`, and is built at its place between split spacers.
const std = @import("std");
const node = @import("node.zig");
const frame_ctx = @import("frame_ctx.zig");
const color = @import("color.zig");

const Node = node.Node;
const A = std.mem.Allocator;

pub const VirtualListState = struct {
    scroll: node.ScrollState = .{},
};

pub const VirtualListOpts = struct {
    count: usize,
    row_height: f32, // every row is this tall; the row's node is held to it
    // Rows built past each edge of the viewport, in points, so a fling or a wheel step
    // shows rows that are already laid out. The window also reaches ahead by the wheel step
    // and fling distance pending this frame, so a step past the overscan leaves no blank strip.
    overscan_px: f32 = 200,
    // Rows built wherever the scroll is (focus, an anchored menu). Out of range or repeated
    // indices are ignored.
    keep: []const usize = &.{},
    // The item behind row i, for screen readers: a row keeps its id and an action held on it
    // keeps its target when rows are inserted above. Null keys rows by index, which is right
    // only for a list that never inserts. `key_ctx` is handed back as the first argument.
    key: ?*const fn (key_ctx: ?*const anyopaque, index: usize) u64 = null,
    key_ctx: ?*const anyopaque = null,
    grow: f32 = 1,
    height: ?f32 = null,
    bar: node.ScrollBar = .auto,
    bg: ?color.Rgba = null,
};

// Until the viewport has been laid out once (viewport_h 0), plan for a tall screen; the next
// frame narrows to the real height.
const FIRST_VIEWPORT: f32 = 2400;
// A fling's coast is planned over this long a frame: two at 60 Hz, so a dropped frame is covered.
const COAST_FRAME_S: f32 = 1.0 / 30.0;
// A flex container lays out at most 128 children (layout MAX_FLEX_CHILDREN): built rows and
// spacers go in columns of this many, nested as deep as needed.
const GROUP = 100;
// A hard cap on rows built in one frame, whatever the viewport and row height say: tiny
// rows in a huge viewport must not build an unbounded tree.
pub const MAX_BUILT = 1024;

// The rows to build, ascending and unique: the window around the scroll offset, then the
// kept ones. `lead` is how far the offset will move this frame (positive is down), and the
// window stretches that way by it. `out` is cleared first.
pub fn plan(
    a: A,
    o: *const VirtualListOpts,
    y: f32,
    viewport_h: f32,
    lead: f32,
    out: *std.ArrayList(usize),
) A.Error!void {
    out.clearRetainingCapacity();
    // A row height of 0 or NaN (a metric not known yet) builds nothing rather than divide.
    if (o.count == 0 or !(o.row_height > 0)) return;
    const view = if (viewport_h > 0) viewport_h else FIRST_VIEWPORT;
    // Past the end after the count shrank: the scroll will clamp to the last page this
    // frame, so plan for that page, not for the stale offset.
    const content = @as(f32, @floatFromInt(o.count)) * o.row_height;
    const at = if (viewport_h > 0) @min(y, @max(content - viewport_h, 0)) else y;
    const over = @max(o.overscan_px, 0); // a negative or NaN overscan is none
    // The window holds at most MAX_BUILT rows, cut from its far end. A lead longer than the
    // room left past the viewport and overscan would push the viewport's own rows past the
    // cut (a long step up), so it stretches only that far. Two rows spare for rounding.
    const room = @max(@as(f32, MAX_BUILT - 2) * o.row_height - view - 2 * over, 0);
    const ahead = if (std.math.isFinite(lead)) std.math.clamp(lead, -room, room) else 0;
    const top = @max(at - over + @min(ahead, 0), 0);
    const bottom = @max(at + view + over + @max(ahead, 0), 0);
    const first: usize = @min(row_at(top, o.row_height), o.count - 1);
    const end: usize = @min(row_at(bottom, o.row_height) + 1, o.count, first + MAX_BUILT);
    try out.ensureTotalCapacity(a, end - first + o.keep.len);
    for (first..end) |i| out.appendAssumeCapacity(i);
    for (o.keep) |k| if (k < o.count and (k < first or k >= end)) out.appendAssumeCapacity(k);
    std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
    // Dedupe repeated keeps in place: the window itself has no repeats.
    var w: usize = 0;
    for (out.items) |i| {
        if (w > 0 and out.items[w - 1] == i) continue;
        out.items[w] = i;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
    std.debug.assert(out.items.len <= MAX_BUILT + o.keep.len);
    std.debug.assert(out.items.len == 0 or out.items[out.items.len - 1] < o.count);
}

// The row a y offset falls in; huge offsets saturate rather than overflow.
fn row_at(y: f32, h: f32) usize {
    std.debug.assert(h > 0);
    std.debug.assert(y >= 0);
    const r = @floor(y / h);
    if (!(r < 1e15)) return std.math.maxInt(u32); // NaN and huge alike: past any real count
    return @intFromFloat(r);
}

// The list: a scroll viewport around a column of [spacer, row, spacer, row, ..., spacer].
pub fn virtual_list(
    state: *VirtualListState,
    o: VirtualListOpts,
    ctx: anytype,
    comptime row: fn (@TypeOf(ctx), usize) *Node,
) *Node {
    const fc = frame_ctx.get();
    const a = fc.arena;
    state.scroll.windowed = true;
    var built: std.ArrayList(usize) = .empty;
    const lead = pending_move(fc.paint.wheel_dy, state.scroll.vel);
    const sy = state.scroll.y;
    plan(a, &o, sy, state.scroll.viewport_h, lead, &built) catch @panic("node arena oom");
    var kids: std.ArrayList(*Node) = .empty;
    kids.ensureTotalCapacity(a, built.items.len * 2 + 1) catch @panic("node arena oom");
    var next: usize = 0; // the first row not yet placed
    for (built.items) |i| {
        std.debug.assert(i >= next);
        if (i > next) kids.appendAssumeCapacity(gap(a, i - next, o.row_height));
        // Keyed by item (or index): a row keeps its screen-reader id while the window slides.
        const cell: node.Cfg = .{
            .height = o.row_height,
            .shrink = 0,
            .clip = true,
            .semantics = &.{
                .key = if (o.key) |k| k(o.key_ctx, i) else @as(u64, i) + 1,
                .key_is_position = o.key == null,
            },
        };
        kids.appendAssumeCapacity(node.col(a, cell, &.{row(ctx, i)}));
        next = i + 1;
    }
    if (o.count > next and o.row_height > 0) {
        kids.appendAssumeCapacity(gap(a, o.count - next, o.row_height));
    }
    std.debug.assert(kids.items.len <= built.items.len * 2 + 1);
    const body = grouped(a, kids.items);
    const so: node.ScrollOpts = .{ .grow = o.grow, .height = o.height, .bar = o.bar, .bg = o.bg };
    return node.scroll(a, &state.scroll, so, body);
}

// How far the scroll will move when it is drawn this frame: the wheel step not yet applied
// (draw_scroll subtracts it from y) and a touch fling's coast over a slow frame. It may be
// for another scroll under the pointer; then the window is only a little wider this frame.
fn pending_move(wheel_dy: f32, vel: f32) f32 {
    comptime std.debug.assert(COAST_FRAME_S > 0 and COAST_FRAME_S < 1);
    const coast = vel * COAST_FRAME_S;
    std.debug.assert(std.math.isNan(coast) or vel == 0 or (coast > 0) == (vel > 0));
    return -wheel_dy + coast;
}

// Rows [.. n) not built, as one box of their height.
fn gap(a: A, n: usize, h: f32) *Node {
    std.debug.assert(n > 0);
    std.debug.assert(h > 0);
    return node.col(a, .{ .height = @as(f32, @floatFromInt(n)) * h, .shrink = 0 }, &.{});
}

// A column of `kids`, nested in columns of GROUP so no box holds more than the layout cap.
fn grouped(a: A, kids: []const *Node) *Node {
    comptime std.debug.assert(GROUP > 1 and GROUP <= 128); // each pass shrinks, under the cap
    if (kids.len <= GROUP) return node.col(a, .{ .shrink = 0 }, kids);
    const groups = (kids.len + GROUP - 1) / GROUP;
    const outer = a.alloc(*Node, groups) catch @panic("node arena oom");
    for (outer, 0..) |*g, i| {
        const from = i * GROUP;
        g.* = node.col(a, .{ .shrink = 0 }, kids[from..@min(from + GROUP, kids.len)]);
    }
    std.debug.assert(groups < kids.len);
    return grouped(a, outer);
}

// Scrolls just enough that `index` is fully in view (a keyboard move off the edge). Before the
// list has been laid out once (viewport_h 0) the viewport is unknown, so it only scrolls up
// to a row above the offset; a row below waits for a call after the first frame.
pub fn ensure_visible(state: *VirtualListState, index: usize, row_height: f32) void {
    std.debug.assert(state.scroll.viewport_h >= 0);
    std.debug.assert(!std.math.isNan(state.scroll.viewport_h));
    if (!(row_height > 0)) return;
    const top = @as(f32, @floatFromInt(index)) * row_height;
    const view = state.scroll.viewport_h;
    if (top < state.scroll.y) {
        state.scroll.y = top;
    } else if (view > 0 and top + row_height > state.scroll.y + view) {
        state.scroll.y = top + row_height - view;
    }
    state.scroll.vel = 0; // a jump, not a fling
}

// The row under a y inside the list's viewport, or null past the last.
pub fn index_at(state: *const VirtualListState, count: usize, row_height: f32, y: f32) ?usize {
    std.debug.assert(state.scroll.viewport_h >= 0);
    std.debug.assert(!std.math.isNan(state.scroll.viewport_h));
    if (!(row_height > 0)) return null;
    const at = state.scroll.y + y;
    if (!(at >= 0)) return null; // above the list, or a NaN point
    const i = row_at(at, row_height);
    return if (i < count) i else null;
}

fn test_plan(o: VirtualListOpts, y: f32, viewport_h: f32) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    try plan(std.testing.allocator, &o, y, viewport_h, 0, &out);
    return out.toOwnedSlice(std.testing.allocator);
}

test "the window covers the viewport plus overscan and no more" {
    const got = try test_plan(.{ .count = 1000, .row_height = 20, .overscan_px = 40 }, 400, 100);
    defer std.testing.allocator.free(got);
    // 360..540 px: rows 18 through 27.
    try std.testing.expectEqual(@as(usize, 18), got[0]);
    try std.testing.expectEqual(@as(usize, 27), got[got.len - 1]);
    try std.testing.expectEqual(@as(usize, 10), got.len);
}

test "keep adds far rows once, in order, and drops ones past the count" {
    const keep = [_]usize{ 900, 5, 900, 20, 5000 };
    const o: VirtualListOpts = .{
        .count = 1000,
        .row_height = 20,
        .overscan_px = 0,
        .keep = &keep,
    };
    const got = try test_plan(o, 400, 100);
    defer std.testing.allocator.free(got);
    // The window 20..25 already holds 20; 5 and 900 come once each; 5000 is gone.
    try std.testing.expectEqualSlices(usize, &.{ 5, 20, 21, 22, 23, 24, 25, 900 }, got);
}

test "a list scrolled past a shrunk count builds the last page the scroll clamps to" {
    // 10 rows of 20 in a 100 view: the scroll clamps 5000 to 100, which shows rows 5..9.
    const got = try test_plan(.{ .count = 10, .row_height = 20, .overscan_px = 0 }, 5000, 100);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(usize, &.{ 5, 6, 7, 8, 9 }, got);
    const none = try test_plan(.{ .count = 0, .row_height = 20 }, 0, 100);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "tiny rows in a huge viewport stop at the build cap" {
    const got = try test_plan(.{ .count = 1_000_000, .row_height = 0.5 }, 0, 100_000);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(usize, MAX_BUILT), got.len);
}

test "ensure_visible scrolls a row below or above the viewport just into it" {
    var st: VirtualListState = .{};
    st.scroll.viewport_h = 100;
    ensure_visible(&st, 10, 20); // rows 10 ends at 220: scroll to 120
    try std.testing.expectEqual(@as(f32, 120), st.scroll.y);
    ensure_visible(&st, 7, 20); // row 7 starts at 140: already in view
    try std.testing.expectEqual(@as(f32, 120), st.scroll.y);
    ensure_visible(&st, 2, 20);
    try std.testing.expectEqual(@as(f32, 40), st.scroll.y);
    try std.testing.expectEqual(@as(?usize, 3), index_at(&st, 50, 20, 25));
    try std.testing.expectEqual(@as(?usize, null), index_at(&st, 3, 20, 25));
}

test "a row height of 0 or NaN builds nothing and a negative overscan counts as none" {
    const zero = try test_plan(.{ .count = 100, .row_height = 0 }, 0, 100);
    defer std.testing.allocator.free(zero);
    try std.testing.expectEqual(@as(usize, 0), zero.len);
    const nan = try test_plan(.{ .count = 100, .row_height = std.math.nan(f32) }, 0, 100);
    defer std.testing.allocator.free(nan);
    try std.testing.expectEqual(@as(usize, 0), nan.len);
    const neg = try test_plan(.{ .count = 100, .row_height = 20, .overscan_px = -500 }, 400, 100);
    defer std.testing.allocator.free(neg);
    try std.testing.expectEqualSlices(usize, &.{ 20, 21, 22, 23, 24, 25 }, neg);
    var st: VirtualListState = .{};
    ensure_visible(&st, 3, 0);
    try std.testing.expectEqual(@as(f32, 0), st.scroll.y);
    try std.testing.expectEqual(@as(?usize, null), index_at(&st, 10, 20, std.math.nan(f32)));
}

test "the window reaches ahead by the pending move in its direction only" {
    var out: std.ArrayList(usize) = .empty;
    defer out.deinit(std.testing.allocator);
    const o: VirtualListOpts = .{ .count = 1000, .row_height = 20, .overscan_px = 0 };
    // A 300 pt wheel step down from 400 in a 100 view: rows 20 through 40, none above 20.
    try plan(std.testing.allocator, &o, 400, 100, 300, &out);
    try std.testing.expectEqual(@as(usize, 20), out.items[0]);
    try std.testing.expectEqual(@as(usize, 40), out.items[out.items.len - 1]);
    // The same step up: rows 5 through 25.
    try plan(std.testing.allocator, &o, 400, 100, -300, &out);
    try std.testing.expectEqual(@as(usize, 5), out.items[0]);
    try std.testing.expectEqual(@as(usize, 25), out.items[out.items.len - 1]);
    try plan(std.testing.allocator, &o, 400, 100, std.math.nan(f32), &out);
    try std.testing.expectEqual(@as(usize, 6), out.items.len); // a NaN move is none
    try std.testing.expectEqual(@as(f32, -120), pending_move(120, 0)); // wheel up moves y up
    try std.testing.expectApproxEqAbs(@as(f32, 30), pending_move(0, 900), 0.001); // 1/30 s
}

test "a long step up still builds the rows in the viewport" {
    var out: std.ArrayList(usize) = .empty;
    defer out.deinit(std.testing.allocator);
    const o: VirtualListOpts = .{ .count = 100_000, .row_height = 20 };
    // The audit's case: row 5000 at the top of a 100 view, the wheel 30000 up.
    try plan(std.testing.allocator, &o, 100_000, 100, -30_000, &out);
    try std.testing.expect(std.mem.indexOfScalar(usize, out.items, 5000) != null);
    try std.testing.expect(std.mem.indexOfScalar(usize, out.items, 5004) != null);
}

test "for any lead the viewport's rows are inside the window" {
    var out: std.ArrayList(usize) = .empty;
    defer out.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const rng = prng.random();
    for (0..2000) |_| {
        const h: f32 = @floatFromInt(rng.intRangeAtMost(u32, 8, 60));
        const count = rng.intRangeAtMost(usize, 1, 200_000);
        const view: f32 = @floatFromInt(rng.intRangeAtMost(u32, 50, 2000));
        const total = @as(f32, @floatFromInt(count)) * h;
        const y = rng.float(f32) * @max(total - view, 0);
        const lead = (rng.float(f32) * 2 - 1) * 1e6;
        const o: VirtualListOpts = .{ .count = count, .row_height = h };
        try plan(std.testing.allocator, &o, y, view, lead, &out);
        const seen_first = @min(row_at(y, h), count - 1);
        const seen_last = @min(row_at(y + view, h), count - 1);
        try std.testing.expect(out.items[0] <= seen_first);
        try std.testing.expect(out.items[out.items.len - 1] >= seen_last);
    }
}
