// The iOS segmented control: equal segments in a capsule track, the selected one under a
// raised capsule thumb that slides to the next pick. A tap reports the segment; the caller
// owns the selection. Measured on iOS 27's UISegmentedControl: a 32pt track, segments 2pt
// in from it and 4pt apart, a 28pt thumb (white on a light theme), 13pt labels, the
// selected one semibold.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;

const Node = node.Node;
pub const MAX_SEGMENTS = 8;
const H: f32 = 32;
const INSET: f32 = 2;
const GAP: f32 = 4;
const LABEL: f32 = 13;
const DETAIL: f32 = 12;
const DOT: f32 = 5;
const SLIDE_S: f64 = 0.3;

pub const Segment = struct {
    label: []const u8,
    detail: []const u8 = "", // a short trailing note in the secondary color (a count)
    dot: bool = false, // a small accent dot after the label (the segment holds something)
};

// Kept across frames: where the thumb is and where it slides.
pub const State = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the track as last laid out
    shown: f32 = -1, // the thumb's place in segments (fractional mid-slide); < 0 unset
    from: f32 = 0,
    to: f32 = 0,
    t0: f64 = 0,
};

pub const Options = struct {
    state: *State,
    items: []const Segment,
    selected: usize,
    // Runs at the tap, between frames, with the segment's index; select it there.
    on_select: *const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque = null, // default: the run state
};

pub fn view(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.items.len <= MAX_SEGMENTS);
    std.debug.assert(o.selected < o.items.len);
    slide(o.state, f.time, o.selected);
    const light = t.background.is_light();
    var track = t.foreground;
    track.a = if (light) 0.067 else 0.11;
    const n: f32 = @floatFromInt(o.items.len);
    const seg_w = (o.state.rect[2] - 2 * INSET - GAP * (n - 1)) / n;
    // Until the track has been laid out once the thumb sits in its segment, unmoving.
    const placed = seg_w > 0;
    var kids: Kids(2) = .{};
    if (placed) kids.add(thumb_layer(o.state, seg_w, thumb_fill(light)));
    kids.add(labels(o, if (placed) null else thumb_fill(light)));
    return node.col(fc.arena, .{
        .height = H,
        .shrink = 0,
        .bg = track,
        .radius = H / 2,
        .rect_out = &o.state.rect,
        .name = "segmented",
    }, &.{node.layers(fc.arena, kids.slice())});
}

fn thumb_fill(light: bool) Rgba {
    const t = frame_ctx.get().theme;
    std.debug.assert(t.foreground.a > 0);
    std.debug.assert(t.background.a > 0);
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    return if (light) white else mix(t.background, t.foreground, 0.32);
}

// Moves the thumb toward the selection over SLIDE_S, easing out.
fn slide(st: *State, now: f64, selected: usize) void {
    std.debug.assert(now >= 0);
    std.debug.assert(SLIDE_S > 0);
    const want: f32 = @floatFromInt(selected);
    if (st.shown < 0) {
        st.* = .{ .rect = st.rect, .shown = want, .from = want, .to = want, .t0 = now };
        return;
    }
    if (want != st.to) {
        st.from = st.shown;
        st.to = want;
        st.t0 = now;
    }
    if (st.shown == st.to) return;
    const k: f32 = @floatCast(std.math.clamp((now - st.t0) / SLIDE_S, 0, 1));
    const u = 1 - k;
    st.shown = if (k >= 1) st.to else st.from + (st.to - st.from) * (1 - u * u * u);
    frame_ctx.get().paint.animating = true;
}

fn thumb_layer(st: *const State, seg_w: f32, fill: Rgba) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(seg_w > 0);
    std.debug.assert(st.shown >= 0);
    return node.row(fc.arena, .{ .grow = 1, .cross = .center }, &.{
        node.col(fc.arena, .{ .width = INSET + st.shown * (seg_w + GAP), .shrink = 0 }, &.{}),
        node.col(fc.arena, .{
            .width = seg_w,
            .height = H - 2 * INSET,
            .shrink = 0,
            .bg = fill,
            .radius = (H - 2 * INSET) / 2,
        }, &.{}),
    });
}

const Pick = struct {
    index: usize,
    count: usize,
    on_select: *const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
};

// The segments' labels, each its own tap target; `fill` paints the selected one's thumb
// in place while the sliding thumb has no width to go by.
fn labels(o: Options, fill: ?Rgba) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.selected < o.items.len);
    var kids: Kids(2 * MAX_SEGMENTS) = .{};
    for (o.items, 0..) |it, i| {
        if (i > 0) kids.add(node.col(fc.arena, .{ .width = GAP, .shrink = 0 }, &.{}));
        const p = fc.arena.create(Pick) catch @panic("node arena oom");
        p.* = .{
            .index = i,
            .count = o.items.len,
            .on_select = o.on_select,
            .ctx = o.ctx orelse fc.state,
        };
        const on = i == o.selected;
        kids.add(node.row(fc.arena, .{
            .grow = 1,
            .basis = 0,
            .min_width = 0,
            .height = H - 2 * INSET,
            .justify = .center,
            .cross = .center,
            .gap = .{ .px = 4 },
            .bg = if (on) fill else null,
            .radius = (H - 2 * INSET) / 2,
            .on_click = pick,
            .click_ctx = p,
        }, segment(it, on)));
    }
    const pad = node.Cfg{ .grow = 1, .cross = .center, .pad = .{ .px = INSET } };
    return node.row(fc.arena, pad, kids.slice());
}

fn segment(it: Segment, on: bool) []const *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(it.label.len > 0);
    std.debug.assert(DOT > 0);
    var kids: Kids(3) = .{};
    kids.add(node.text(fc.arena, it.label, .{
        .size = LABEL,
        .weight = if (on) .semi_bold else .normal,
        .color = t.foreground,
        .truncate = true,
    }));
    if (it.detail.len > 0) kids.add(node.text(fc.arena, it.detail, .{
        .size = DETAIL,
        .color = t.muted_foreground,
    }));
    if (it.dot) kids.add(node.col(fc.arena, .{
        .width = DOT,
        .height = DOT,
        .shrink = 0,
        .radius = DOT / 2,
        .bg = t.primary,
    }, &.{}));
    return fc.arena.dupe(*Node, kids.slice()) catch @panic("node arena oom");
}

fn pick(ctx: ?*anyopaque) void {
    const p: *const Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.count <= MAX_SEGMENTS);
    std.debug.assert(p.index < p.count);
    p.on_select(p.ctx, p.index);
}

const TestFrame = struct { time: f64 = 0 };

var test_picked: ?usize = null;
fn test_select(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    test_picked = index;
}

test "segmented: the thumb sits on the selection, slides to a new one, a tap reports" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only `animating` is set
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]Segment{ .{ .label = "All" }, .{ .label = "Failed", .detail = "3" } };
    var st = State{};
    var o = Options{ .state = &st, .items = &items, .selected = 0, .on_select = test_select };
    _ = view(TestFrame{}, o);
    try std.testing.expect(st.shown == 0);
    st.rect = .{ 16, 0, 370, H }; // as layout would have written it
    o.selected = 1;
    _ = view(TestFrame{ .time = 1 }, o); // the slide starts
    _ = view(TestFrame{ .time = 1.15 }, o);
    try std.testing.expect(st.shown > 0);
    try std.testing.expect(st.shown < 1);
    _ = view(TestFrame{ .time = 2 }, o);
    try std.testing.expect(st.shown == 1);
    var p = Pick{ .index = 0, .count = 2, .on_select = test_select, .ctx = null };
    pick(&p);
    try std.testing.expect(test_picked.? == 0);
}
