// The iOS segmented control: equal segments in a capsule track, the selected one under a
// raised capsule thumb. A tap picks a segment as the finger lifts. A press on the thumb
// turns it into a glass lens that follows the finger along the track; let go, it settles
// into the segment under it. The caller owns the selection. Measured on iOS 27's
// UISegmentedControl: a 32pt track, segments 2pt in from it and 4pt apart, a 28pt thumb
// (white on a light theme) that grows 11pt across and 8.5pt up and down as a lens, 13pt
// labels, the selected one semibold.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;
const geometry = @import("../geometry.zig");
const builder = @import("../render/builder.zig");
const Quad = @import("../primitives.zig").Quad;

const Node = node.Node;
pub const MAX_SEGMENTS = 8;
const H: f32 = 32;
const INSET: f32 = 2;
const GAP: f32 = 4;
const THUMB_H: f32 = H - 2 * INSET;
const LENS_X: f32 = 11; // the lens past the thumb on each side
const LENS_Y: f32 = 8.5;
const LABEL: f32 = 13;
const DETAIL: f32 = 12;
const DOT: f32 = 5;
const AWAY: f32 = 44; // a finger let go this far above or below the track picks nothing
const SLIDE_S: f64 = 0.3;
const LENS_S: f64 = 0.1;

pub const Segment = struct {
    label: []const u8,
    detail: []const u8 = "", // a short trailing note in the secondary color (a count)
    dot: bool = false, // an accent dot after the label (it holds something); not with a detail
};

pub const SelectFn = *const fn (ctx: ?*anyopaque, index: usize) void;

// Lives as long as the control is on screen: a press reaches it after the frame that drew
// the control is gone, so nothing here points into a frame's arena.
pub const State = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the track as last laid out
    shown: f32 = -1, // the thumb's place in segments (fractional mid-slide); < 0 unset
    from: f32 = 0,
    to: f32 = 0,
    t0: f64 = 0,
    lens: f32 = 0, // 0 the thumb .. 1 the glass lens
    lens_from: f32 = 0,
    lens_t0: f64 = 0,
    lens_want: f32 = 0,
    down: bool = false, // a finger is on the track
    dragging: bool = false, // it pressed the thumb, which now follows it
    finger_x: f32 = 0,
    away: bool = false, // it is well above or below the track: its lift picks nothing
    count: usize = 0, // the segments, the selection and the handler, refreshed each frame
    selected: usize = 0,
    on_select: ?SelectFn = null,
    ctx: ?*anyopaque = null,
};

pub const Options = struct {
    state: *State,
    items: []const Segment,
    selected: usize,
    // Runs as the finger lifts on a new segment, between frames: select it there.
    on_select: SelectFn,
    ctx: ?*anyopaque = null, // default: the run state
};

pub fn view(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.items.len <= MAX_SEGMENTS);
    std.debug.assert(o.selected < o.items.len);
    st.count = o.items.len;
    st.selected = o.selected;
    st.on_select = o.on_select;
    st.ctx = o.ctx orelse fc.state;
    const seg_w = segment_width(st);
    slide(st, f.time, if (st.dragging and seg_w > 0) follow(st, seg_w) else null);
    step_lens(st, f.time);
    const light = fc.theme.background.is_light();
    var track = fc.theme.foreground;
    track.a = if (light) 0.067 else 0.11;
    // Until the track has been laid out once the thumb sits in its segment, unmoving.
    var kids: Kids(2) = .{};
    if (seg_w > 0) kids.add(thumb_layer(st, light));
    kids.add(labels(o, if (seg_w > 0) null else thumb_fill(light)));
    return node.col(fc.arena, .{
        .height = H,
        .shrink = 0,
        .bg = track,
        .radius = H / 2,
        .rect_out = &st.rect,
        .on_drag = press,
        .on_drag_end = release,
        .on_drag_cancel = cancel,
        .yield_vertical = true,
        .click_ctx = st,
        .name = "segmented",
    }, &.{node.layers(fc.arena, kids.slice())});
}

fn segment_width(st: *const State) f32 {
    std.debug.assert(st.count >= 2);
    std.debug.assert(st.rect[2] >= 0);
    const n: f32 = @floatFromInt(st.count);
    return (st.rect[2] - 2 * INSET - GAP * (n - 1)) / n;
}

// The thumb's place under a dragging finger, in segments.
fn follow(st: *const State, seg_w: f32) f32 {
    std.debug.assert(seg_w > 0);
    std.debug.assert(st.count >= 2);
    const at = (st.finger_x - st.rect[0] - INSET - seg_w / 2) / (seg_w + GAP);
    return std.math.clamp(at, 0, @as(f32, @floatFromInt(st.count - 1)));
}

// The segment under x.
fn index_at(st: *const State, x: f32) usize {
    const seg_w = segment_width(st);
    std.debug.assert(st.count >= 2);
    std.debug.assert(!std.math.isNan(x));
    if (seg_w <= 0) return st.selected;
    const at = (x - st.rect[0] - INSET + GAP / 2) / (seg_w + GAP);
    const last: f32 = @floatFromInt(st.count - 1);
    return @intFromFloat(@floor(std.math.clamp(at, 0, last)));
}

// The thumb sits under a dragging finger (`held`), or else eases to the selection.
fn slide(st: *State, now: f64, held: ?f32) void {
    std.debug.assert(now >= 0);
    std.debug.assert(st.selected < st.count);
    if (held) |at| {
        st.shown = at;
        st.to = at;
        return;
    }
    const want: f32 = @floatFromInt(st.selected);
    if (st.shown < 0) {
        st.shown = want;
        st.to = want;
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

// The lens grows while the thumb is held and shrinks back once it is let go.
fn step_lens(st: *State, now: f64) void {
    std.debug.assert(st.lens >= 0);
    std.debug.assert(st.lens <= 1);
    const want: f32 = if (st.dragging) 1 else 0;
    if (want != st.lens_want) {
        st.lens_want = want;
        st.lens_from = st.lens;
        st.lens_t0 = now;
    }
    if (st.lens == want) return;
    const k: f32 = @floatCast(std.math.clamp((now - st.lens_t0) / LENS_S, 0, 1));
    st.lens = if (k >= 1) want else st.lens_from + (want - st.lens_from) * k;
    frame_ctx.get().paint.animating = true;
}

fn thumb_fill(light: bool) Rgba {
    const t = frame_ctx.get().theme;
    std.debug.assert(t.foreground.a > 0);
    std.debug.assert(t.background.a > 0);
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    return if (light) white else mix(t.background, t.foreground, 0.32);
}

// The thumb, or as it is held the lens: a clear wash with a hairline rim and a soft shadow,
// reaching past the track. It paints itself from the track's rect, since a lens over the
// first segment starts left of the track, where no layout box can place it.
const Thumb = struct {
    shown: f32,
    lens: f32,
    count: usize,
    fill: Rgba,
    rim: Rgba,
    shade: Rgba,

    fn measure(b: *builder.RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *const Thumb = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.count >= 2);
        std.debug.assert(self.shown >= 0);
        return geometry.SizeF.init(0, H);
    }

    fn draw(
        b: *builder.RenderBuilder,
        ctx: *anyopaque,
        r: geometry.BoundsF,
    ) builder.RenderError!void {
        const self: *const Thumb = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.lens >= 0);
        std.debug.assert(self.lens <= 1);
        const n: f32 = @floatFromInt(self.count);
        const seg_w = (r.size.width - 2 * INSET - GAP * (n - 1)) / n;
        if (seg_w <= 0) return;
        const l = self.lens;
        const w = seg_w + 2 * LENS_X * l;
        const h = THUMB_H + 2 * LENS_Y * l;
        const x = r.origin.x + INSET + self.shown * (seg_w + GAP) - LENS_X * l;
        const y = r.origin.y + (H - h) / 2;
        if (l > 0) {
            const blur: f32 = 10;
            var sh = Quad.init(x - blur, y + 3 - blur, w + 2 * blur, h + 2 * blur);
            _ = sh.set_background(self.shade).set_shadow(blur, 3).set_corner_radius(h / 2);
            try b.append_quad(sh);
        }
        var q = Quad.init(x, y, w, h);
        _ = q.set_background(self.fill).set_corner_radius(h / 2);
        if (l > 0) _ = q.set_border_color(self.rim).set_border_width(0.5);
        try b.append_quad(q);
    }
};

fn thumb_layer(st: *const State, light: bool) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(st.shown >= 0);
    std.debug.assert(st.count >= 2);
    const l = st.lens;
    var glass = if (light) Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 } else fc.theme.foreground;
    glass.a = if (light) 0.55 else 0.12;
    var rim = fc.theme.foreground;
    rim.a = 0.18 * l;
    const spec = fc.arena.create(Thumb) catch @panic("node arena oom");
    spec.* = .{
        .shown = st.shown,
        .lens = l,
        .count = st.count,
        .fill = lerp(thumb_fill(light), glass, l),
        .rim = rim,
        .shade = .{ .r = 0, .g = 0, .b = 0, .a = 0.12 * l },
    };
    const thumb = node.leaf(fc.arena, Thumb.measure, Thumb.draw, spec);
    return node.col(fc.arena, .{ .grow = 1 }, &.{thumb});
}

fn lerp(a: Rgba, b: Rgba, k: f32) Rgba {
    std.debug.assert(k >= 0);
    std.debug.assert(k <= 1);
    return .{
        .r = a.r + (b.r - a.r) * k,
        .g = a.g + (b.g - a.g) * k,
        .b = a.b + (b.b - a.b) * k,
        .a = a.a + (b.a - a.a) * k,
    };
}

// The segments' labels; `fill` paints the selected one's thumb in place while the thumb
// layer has no width to go by. A dragged thumb's segment reads as the selected one.
fn labels(o: Options, fill: ?Rgba) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.selected < o.items.len);
    const bold = if (st.dragging) @as(usize, @intFromFloat(@round(st.shown))) else o.selected;
    var kids: Kids(2 * MAX_SEGMENTS) = .{};
    for (o.items, 0..) |it, i| {
        if (i > 0) kids.add(node.col(fc.arena, .{ .width = GAP, .shrink = 0 }, &.{}));
        kids.add(node.row(fc.arena, .{
            .grow = 1,
            .basis = 0,
            .min_width = 0,
            .height = THUMB_H,
            .justify = .center,
            .cross = .center,
            .gap = .{ .px = 4 },
            .bg = if (i == o.selected) fill else null,
            .radius = THUMB_H / 2,
            .semantics = &.{
                .role = .tab,
                .key = @as(u64, i) + 1,
                .key_derived = true,
                .merge = true,
                .flags = .{ .selected = i == o.selected },
            },
        }, segment(it, i == bold)));
    }
    const pad = node.Cfg{ .grow = 1, .cross = .center, .pad = .{ .px = INSET } };
    return node.row(fc.arena, pad, kids.slice());
}

fn segment(it: Segment, on: bool) []const *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(it.label.len > 0);
    // A segment carries a note or a dot, not both.
    std.debug.assert(@intFromBool(it.dot) + @intFromBool(it.detail.len > 0) <= 1);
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

// The press, then each move of the finger: a press on the thumb picks it up; any move
// tracks the finger, and one well above or below the track marks its lift as no pick.
fn press(ctx: ?*anyopaque, x: f32, y: f32) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.count >= 2);
    std.debug.assert(!std.math.isNan(x));
    const mid = st.rect[1] + st.rect[3] / 2;
    st.away = @abs(y - mid) > st.rect[3] / 2 + AWAY;
    st.finger_x = x;
    if (st.down) return;
    st.down = true;
    st.dragging = index_at(st, x) == st.selected;
}

// The lift: a held thumb settles in the segment under it, a tap picks the one under it.
fn release(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.count >= 2);
    std.debug.assert(st.selected < st.count);
    const pick = index_at(st, st.finger_x);
    const live = st.down and !st.away and pick != st.selected;
    end(st);
    if (!live) return;
    if (st.on_select) |run| run(st.ctx, pick);
}

// The touch went to the scroll (or the system): nothing is picked.
fn cancel(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.count >= 2);
    std.debug.assert(st.selected < st.count);
    end(st);
}

fn end(st: *State) void {
    std.debug.assert(st.count >= 2);
    std.debug.assert(st.lens >= 0);
    st.down = false;
    st.dragging = false;
    st.away = false;
}

const TestFrame = struct { time: f64 = 0 };

var test_picked: ?usize = null;
fn test_select(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    test_picked = index;
}

test "segmented: a tap picks on the lift, a held thumb follows and settles, a flick picks none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only `animating` is set
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]Segment{ .{ .label = "A" }, .{ .label = "B" }, .{ .label = "C" } };
    var st = State{};
    var o = Options{ .state = &st, .items = &items, .selected = 0, .on_select = test_select };
    _ = view(TestFrame{}, o);
    try std.testing.expect(st.shown == 0);
    st.rect = .{ 0, 0, 2 * INSET + 3 * 100 + 2 * GAP, H }; // segments 100 wide
    test_picked = null;
    press(&st, 250, H / 2); // on C: a tap
    try std.testing.expect(!st.dragging);
    release(&st);
    try std.testing.expect(test_picked.? == 2);
    test_picked = null;
    press(&st, 50, H / 2); // on the thumb (A): held
    try std.testing.expect(st.dragging);
    press(&st, 160, H / 2);
    _ = view(TestFrame{ .time = 1 }, o);
    try std.testing.expect(st.shown > 0);
    try std.testing.expect(st.shown < 2);
    release(&st);
    try std.testing.expect(test_picked.? == 1);
    o.selected = 1;
    _ = view(TestFrame{ .time = 1.1 }, o); // it settles from where it was let go
    _ = view(TestFrame{ .time = 2 }, o);
    try std.testing.expect(st.shown == 1);
    test_picked = null;
    press(&st, 250, H / 2);
    cancel(&st); // a flick that went to the scroll
    try std.testing.expect(test_picked == null);
    press(&st, 250, H / 2);
    press(&st, 250, H + AWAY + 1); // let go well below
    release(&st);
    try std.testing.expect(test_picked == null);
}
