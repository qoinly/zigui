// A vertical list that builds only the rows its scroll viewport shows (plus an overscan),
// with spacers standing in for the rest: a frame costs the visible rows, not the count. This
// is the fixed row height mode: which rows show is index math on the scroll offset.
//
// Rows are built by a callback with the caller's context, so per-row state stays the
// caller's (by index), never in a node: a row scrolled away is not built. A row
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
    // The top row as last built, for `hold_position`. An app that sets scroll.y itself in the
    // same frame as it changes the items sets this to null, or the hold moves y again.
    anchor: ?Anchor = null,
    built: ?Built = null, // what the last frame was built from
    to_end: bool = false, // virtual_scroll_to_bottom, until the next build
    prepended: bool = false, // virtual_prepend, until the next build

    const Anchor = struct { key: u64, index: usize, count: usize };
    const Built = struct { count: usize, row_height: f32 };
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
    // Rows inserted or removed above the top visible row leave what is on screen where it is.
    // Needs `key`. Off by default: a list that is sorted or filtered should not chase a row.
    hold_position: bool = false,
    // Open at the end and follow new rows until the user scrolls up; again once back there.
    stick_to_bottom: bool = false,
    grow: f32 = 1,
    height: ?f32 = null,
    bar: node.ScrollBar = .auto,
    bg: ?color.Rgba = null,
};

// How far from its expected place a held row is looked for, so a lost one costs little.
const ANCHOR_SEARCH_MAX: usize = 2048;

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
    const at = @min(y, @max(content - view, 0));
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
    sync_scroll(state, &o);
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
                .key_derived = o.key == null,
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

// A row this little past the edge counts as in view: the laid-out end can be rounded a little
// short of it, and a call on every frame would ask for another each time.
const ROUNDING: f32 = 0.5;

// Scrolls just enough that `index` is fully in view (a keyboard move off the edge). Before the
// list has been laid out once (viewport_h 0) the viewport is unknown, so it only scrolls up
// to a row above the offset; a row below waits for a call after the first frame.
pub fn ensure_visible(state: *VirtualListState, index: usize, row_height: f32) void {
    std.debug.assert(state.scroll.viewport_h >= 0);
    std.debug.assert(!std.math.isNan(state.scroll.viewport_h));
    if (!(row_height > 0)) return;
    const top = @as(f32, @floatFromInt(index)) * row_height;
    // Above the keyboard, once the list has been drawn, unless it leaves no room for the row.
    const st = &state.scroll;
    const view = if (st.usable_h > 0)
        @min(st.viewport_h, @max(st.usable_h, row_height))
    else
        st.viewport_h;
    if (top < state.scroll.y) {
        state.scroll.y = top;
    } else if (view > 0 and top + row_height > state.scroll.y + view + ROUNDING) {
        state.scroll.y = top + row_height - view;
    }
    state.scroll.vel = 0; // a jump, not a fling
    state.scroll.fling.active = false;
    state.anchor = null; // `index` is a row of the items as they are now
    state.scroll.jumped = true; // rows that come with the jump don't pull it to the end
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

fn end_of(state: *const VirtualListState, count: usize, row_height: f32) f32 {
    const view = if (state.scroll.usable_h > 0) state.scroll.usable_h else FIRST_VIEWPORT;
    return @max(0, @as(f32, @floatFromInt(count)) * row_height - view);
}

// Moves the offset to where the draw will put it, so the rows built are the ones shown. The
// draw settles it against the laid-out height.
fn sync_scroll(state: *VirtualListState, o: *const VirtualListOpts) void {
    const st = &state.scroll;
    const first = state.built == null;
    st.follow_end = o.stick_to_bottom or state.to_end;
    if (first and st.follow_end) {
        st.at_end = true;
        st.seen_y = st.y;
        st.jumped = false;
    }
    state.to_end = false;
    if (!(o.row_height > 0) or o.count == 0) {
        state.anchor = null;
        state.prepended = false;
        state.built = .{ .count = 0, .row_height = o.row_height };
        return;
    }
    const was = state.built orelse VirtualListState.Built{ .count = 0, .row_height = 0 };
    const changed = was.count != o.count or was.row_height != o.row_height;
    if (st.follow_end and node.scroll_at_end(st)) {
        // Only on a change: this end can be a rounding away from the drawn one, and moving
        // to it every frame would keep the list drawing.
        if (changed) node.scroll_follow_end(st, end_of(state, o.count, o.row_height));
    } else {
        const held = o.hold_position and hold(state, o);
        // The rows left below may not fill the viewport: stop at the end, which iOS would
        // otherwise show as an overscroll. One already in progress is left to spring back.
        if ((held or state.prepended) and st.y <= st.end_y) {
            const end = end_of(state, o.count, o.row_height);
            if (st.y > end) node.scroll_shift(st, end - st.y);
        }
    }
    state.prepended = false;
    state.built = .{ .count = o.count, .row_height = o.row_height };
    state.anchor = null;
    if (o.hold_position) if (o.key) |key| {
        const top = @min(row_at(@max(st.y, 0), o.row_height), o.count - 1);
        state.anchor = .{ .key = key(o.key_ctx, top), .index = top, .count = o.count };
    };
}

// Moves the offset by as many rows as the held one moved; false when it stayed or is gone.
fn hold(state: *VirtualListState, o: *const VirtualListOpts) bool {
    const at = state.anchor orelse return false;
    std.debug.assert(at.index < at.count);
    const i = find_row(o, at) orelse return false;
    std.debug.assert(i < o.count);
    if (i == at.index) return false;
    const h = o.row_height;
    const by = if (i > at.index)
        @as(f32, @floatFromInt(i - at.index)) * h
    else
        -@as(f32, @floatFromInt(at.index - i)) * h;
    node.scroll_shift(&state.scroll, by);
    state.scroll.end_y = @max(0, state.scroll.end_y + by);
    return true;
}

// Where the held row is now: where it was, or moved by the change in count (a prepend, a trim),
// or near there.
fn find_row(o: *const VirtualListOpts, at: VirtualListState.Anchor) ?usize {
    const key = o.key orelse return null;
    std.debug.assert(o.count > 0);
    const last = o.count - 1;
    if (at.index <= last and key(o.key_ctx, at.index) == at.key) return at.index;
    const from = @min(last, if (o.count >= at.count)
        at.index +| (o.count - at.count)
    else
        at.index -| (at.count - o.count));
    if (key(o.key_ctx, from) == at.key) return from;
    for (1..ANCHOR_SEARCH_MAX + 1) |step| {
        if (step > from and step > last - from) return null;
        if (step <= last - from and key(o.key_ctx, from + step) == at.key) return from + step;
        if (step <= from and key(o.key_ctx, from - step) == at.key) return from - step;
    }
    return null;
}

// For a list without keys: `added` rows were just put on top, keep what is on screen in place.
pub fn prepend(state: *VirtualListState, added: usize, row_height: f32) void {
    if (added == 0 or !(row_height > 0)) return;
    std.debug.assert(state.scroll.end_y >= 0);
    const by = @as(f32, @floatFromInt(added)) * row_height;
    node.scroll_shift(&state.scroll, by);
    state.scroll.end_y += by;
    state.prepended = true;
    if (state.anchor) |*at| {
        at.index +|= added; // already moved: the hold finds the row in place
        at.count +|= added;
    }
}

// Whether the list was at its end (within 2 pt) when last drawn. One that fits always is.
pub fn at_bottom(state: *const VirtualListState) bool {
    return state.scroll.at_end;
}

// Jump to the end, counting rows added before the next frame.
pub fn scroll_to_bottom(state: *VirtualListState) void {
    const st = &state.scroll;
    std.debug.assert(st.end_y >= 0);
    st.y = st.end_y;
    st.seen_y = st.y;
    st.at_end = true;
    st.jumped = false;
    st.vel = 0;
    st.fling.active = false;
    st.edge = .{};
    state.to_end = true;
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
    // Row 5000 at the top of a 100 view, the wheel 30000 up.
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

const Chat = struct {
    first: u64 = 1000,
    fn key(ctx: ?*const anyopaque, i: usize) u64 {
        const self: *const Chat = @ptrCast(@alignCast(ctx.?));
        return self.first + i;
    }
};

// One frame as a window runs it on the desktop: the build's offset, then the draw's.
fn test_frame(st: *VirtualListState, o: VirtualListOpts, viewport_h: f32) void {
    sync_scroll(st, &o);
    const content = @as(f32, @floatFromInt(o.count)) * o.row_height;
    st.scroll.viewport_h = viewport_h;
    st.scroll.usable_h = viewport_h;
    node.scroll_follow_end(&st.scroll, @max(0, content - viewport_h));
    st.scroll.y = std.math.clamp(st.scroll.y, 0, st.scroll.end_y);
    node.scroll_note_end(&st.scroll);
}

test "a held list keeps its rows in place when rows come and go above them" {
    var chat: Chat = .{};
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{
        .count = 100,
        .row_height = 20,
        .key = Chat.key,
        .key_ctx = &chat,
        .hold_position = true,
    };
    test_frame(&st, o, 100);
    st.scroll.y = 207.5;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 207.5), st.scroll.y);

    chat.first -= 50; // older rows on top
    o.count += 50;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 1207.5), st.scroll.y);

    o.count += 25; // newer ones below
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 1207.5), st.scroll.y);

    chat.first += 30; // the oldest dropped
    o.count -= 30;
    st.scroll.fling = .{ .active = true, .from = 1000 };
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 607.5), st.scroll.y);
    try std.testing.expectEqual(@as(f32, 400), st.scroll.fling.from);

    chat.first = 50_000; // every row replaced: the offset stays
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 607.5), st.scroll.y);

    chat.first -= 10; // a jump to a row of the new items wins over the hold
    o.count += 10;
    ensure_visible(&st, 0, o.row_height);
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 0), st.scroll.y);
}

test "a held list pulled past its top keeps the pull, and few rows stop at the end" {
    var chat: Chat = .{};
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{
        .count = 3,
        .row_height = 20,
        .key = Chat.key,
        .key_ctx = &chat,
        .hold_position = true,
    };
    test_frame(&st, o, 600);
    st.scroll.y = -30; // iOS leaves it there between frames
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, -30), st.scroll.y);

    st.scroll.y = 0;
    chat.first -= 50;
    o.count += 50;
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, 460), st.scroll.y);
}

test "keys alone never move the offset" {
    var chat: Chat = .{};
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 100, .row_height = 20, .key = Chat.key, .key_ctx = &chat };
    test_frame(&st, o, 100);
    st.scroll.y = 40;
    chat.first -= 5;
    o.count += 5;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 40), st.scroll.y);
}

test "prepend moves an unkeyed list, once even when it is held too" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 100, .row_height = 20 };
    test_frame(&st, o, 100);
    st.scroll.y = 40;
    prepend(&st, 15, 20);
    o.count += 15;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 340), st.scroll.y);

    var chat: Chat = .{};
    st = .{};
    o.count = 100;
    o.key = Chat.key;
    o.key_ctx = &chat;
    o.hold_position = true;
    test_frame(&st, o, 100);
    st.scroll.y = 200;
    test_frame(&st, o, 100);
    prepend(&st, 20, 20);
    chat.first -= 20;
    o.count += 20;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 600), st.scroll.y);

    st = .{}; // fits: there is no more to show than the end
    o = .{ .count = 3, .row_height = 20 };
    test_frame(&st, o, 600);
    prepend(&st, 50, 20);
    o.count += 50;
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, 460), st.scroll.y);
}

test "a sticking list opens at the end, follows, lets go and comes back" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 50, .row_height = 20, .stick_to_bottom = true };
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 900), st.scroll.y);
    o.count = 51;
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, 920), st.scroll.y); // built for where it is drawn
    test_frame(&st, o, 100);
    test_frame(&st, o, 60); // the viewport shrinks, then grows as a row arrives
    try std.testing.expectEqual(@as(f32, 960), st.scroll.y);
    test_frame(&st, o, 200);
    o.count = 53;
    test_frame(&st, o, 200);
    try std.testing.expectEqual(@as(f32, 860), st.scroll.y);
    o.row_height = 24; // larger text
    test_frame(&st, o, 200);
    try std.testing.expectEqual(@as(f32, 1072), st.scroll.y);

    st.scroll.y = 500;
    test_frame(&st, o, 200);
    try std.testing.expect(!at_bottom(&st));
    o.count = 60;
    test_frame(&st, o, 200);
    try std.testing.expectEqual(@as(f32, 500), st.scroll.y);
    st.scroll.y = 1239; // back within 2 pt of the end
    test_frame(&st, o, 200);
    o.count = 61;
    test_frame(&st, o, 200);
    try std.testing.expect(at_bottom(&st));

    st.scroll.y = 0;
    test_frame(&st, o, 200);
    o.count = 0; // cleared while scrolled away: a list that fits is at its end
    test_frame(&st, o, 200);
    o.count = 30;
    test_frame(&st, o, 200);
    try std.testing.expectEqual(@as(f32, 520), st.scroll.y);
}

test "a jump to a row of a sticking list goes to that row, also with new rows" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 50, .row_height = 20, .stick_to_bottom = true };
    test_frame(&st, o, 100);
    o.count = 100;
    ensure_visible(&st, 99, o.row_height);
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, 1900), st.scroll.y);
    test_frame(&st, o, 100);
    try std.testing.expect(at_bottom(&st)); // the last row is the end: it sticks again
    o.count = 101;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 1920), st.scroll.y);

    st = .{}; // a short list grows, and opens at its first unread row
    o.count = 2;
    test_frame(&st, o, 100);
    o.count = 60;
    ensure_visible(&st, 30, o.row_height);
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 520), st.scroll.y);
    o.count = 61;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 520), st.scroll.y);

    st = .{}; // to a row in view already: nothing to move, and nothing may move it
    o.count = 0;
    test_frame(&st, o, 100);
    o.count = 60;
    ensure_visible(&st, 2, o.row_height);
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 0), st.scroll.y);
    scroll_to_bottom(&st);
    test_frame(&st, o, 100);
    o.count = 110;
    ensure_visible(&st, 56, o.row_height);
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 1100), st.scroll.y);
}

test "a jump to a row clears the part the keyboard covers" {
    var st: VirtualListState = .{};
    st.scroll.viewport_h = 600;
    st.scroll.usable_h = 300;
    ensure_visible(&st, 69, 20);
    try std.testing.expectEqual(@as(f32, 1100), st.scroll.y);

    st.scroll = .{ .y = 100, .viewport_h = 300, .usable_h = 1 }; // covered whole
    ensure_visible(&st, 10, 20);
    ensure_visible(&st, 5, 20);
    try std.testing.expectEqual(@as(f32, 100), st.scroll.y);
}

test "a jump within view leaves the end reported until it is drawn away from" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 50, .row_height = 20, .stick_to_bottom = true };
    ensure_visible(&st, 3, o.row_height); // before the first frame: it opens at the end
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 900), st.scroll.y);
    ensure_visible(&st, 47, o.row_height);
    try std.testing.expect(at_bottom(&st));
    test_frame(&st, o, 100);
    o.count = 51; // it was still at its end, so it follows
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 920), st.scroll.y);
}

test "a jump to the bottom counts rows added with it and leaves a plain list free" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 50, .row_height = 20 };
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 0), st.scroll.y);
    scroll_to_bottom(&st);
    o.count = 52;
    sync_scroll(&st, &o);
    try std.testing.expectEqual(@as(f32, 940), st.scroll.y);
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 940), st.scroll.y);
    o.count = 60;
    test_frame(&st, o, 100);
    try std.testing.expectEqual(@as(f32, 940), st.scroll.y);
}

test "a long sticking list with fractional rows keeps following and comes to rest" {
    var st: VirtualListState = .{};
    var o: VirtualListOpts = .{ .count = 100_000, .row_height = 20.3, .stick_to_bottom = true };
    const off: f32 = 6; // the laid-out height, summed row by row, rounds another way
    for (0..20) |_| {
        o.count += 1;
        sync_scroll(&st, &o);
        const end = @as(f32, @floatFromInt(o.count)) * o.row_height - 400 + off;
        st.scroll.usable_h = 400;
        node.scroll_follow_end(&st.scroll, end);
        node.scroll_note_end(&st.scroll);
        try std.testing.expectEqual(end, st.scroll.y);
        sync_scroll(&st, &o); // nothing new: nothing moves, so nothing redraws
        try std.testing.expectEqual(end, st.scroll.y);
    }
}
