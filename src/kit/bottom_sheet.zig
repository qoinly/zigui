// The modal bottom sheet: a panel that rises from the bottom edge over a dimmed page, sized to
// its content. A tap on the page or a drag down on its grabber strip dismisses it; a short or
// slow drag springs back. The design languages differ only in their metrics (cupertino
// measured on iOS 27's share sheet, material from the M3 modal bottom sheet).

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const custom_shell = @import("../custom_shell.zig");
const mix = @import("theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("kids.zig").Kids;

const Node = node.Node;
const FLICK: f32 = 800; // pt/s down: a release this fast dismisses whatever the distance
const DISMISS_FRAC: f32 = 0.3; // a release this far down (of the panel's height) dismisses
const SETTLE_S: f64 = 0.24;

pub const Metrics = struct {
    inset: f32, // the gap to the screen's sides and bottom (0: flush to them)
    radius_top: f32,
    radius_bottom: f32,
    max_w: f32,
    top_gap: f32, // the least gap between the safe area's top and the panel
    grabber_w: f32,
    grabber_h: f32,
    grabber_top: f32,
    header: f32, // the drag strip at the panel's top, the grabber in it
    scrim: f32, // the page dim at full open, as black's alpha
    glass: bool, // a frosted translucent panel instead of a solid one
    open_s: f64,
    // The close's length (0: four fifths of the open), and the curves both run on.
    close_s: f64 = 0,
    open_curve: Curve = .out_cubic,
    close_curve: Curve = .out_cubic,
    // A release dismisses past this fraction of the panel's height, or faster down than this
    // (points per second, or with `flick_px` pixels per second, as Android's sheets compare it).
    // With `tracked_release` the speed is the touch's own release velocity (the fling's
    // tracker) instead of the drag's per-frame estimate.
    dismiss_frac: f32 = DISMISS_FRAC,
    flick: f32 = FLICK,
    flick_px: bool = false,
    tracked_release: bool = false,
    // Shrinks under Android's predictive back gesture (Material's bottom container motion).
    predictive_back: bool = false,
};

// How an open or a close moves over its time.
pub const Curve = enum {
    out_cubic,
    // Material 3's emphasized decelerate and accelerate as MDC-Android runs them
    // (lib/java/com/google/android/material/motion/res/values/tokens.xml: 0.1, 0.7, 0.1, 1 and
    // 0.3, 0, 0.8, 0.2; the M3 site lists slightly different ones): a fast start that lands
    // softly, for an entrance, and a gentle start that leaves quickly, for an exit.
    emphasized_decelerate,
    emphasized_accelerate,
};

pub const Phase = enum { start, opening, open, settling, closing, closed };

pub const State = struct {
    phase: Phase = .start,
    t: f32 = 0, // 0 hidden .. 1 shown
    from: f32 = 0, // t (or drag, while settling) when the running animation began
    t0: f64 = 0,
    restamp: bool = false, // a callback began an animation; render stamps its start time
    drag: f32 = 0, // the live drag down, in points
    grab_y: f32 = 0,
    dragging: bool = false,
    released: bool = false,
    vel: f32 = 0,
    last_drag: f32 = 0,
    last_time: f64 = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the panel's rect as last drawn
    // What the last build placed the panel with: its height (rect lags a frame, measured
    // while drawing) and the bottom pad (the keyboard), so a change draws once more.
    placed_h: f32 = 0,
    placed_pad: f32 = 0,
    dismissed: bool = false, // on_dismiss has run
    // Android's predictive back, eased: how far the open sheet has shrunk under the gesture.
    // A close that the gesture commits keeps it as it was let go.
    back: f32 = 0,
};

pub const Options = struct {
    state: *State,
    content: *Node,
    on_dismiss: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque = null, // default: the run state
};

// Starts the close; `on_dismiss` runs once the panel is gone. A row that acts on a tap calls
// this and acts in `on_dismiss`, the way a native sheet acts after it leaves.
pub fn dismiss(st: *State) void {
    std.debug.assert(st.t >= 0);
    std.debug.assert(st.t <= 1);
    if (st.phase == .closing or st.phase == .closed) return;
    st.phase = .closing;
    st.from = st.t;
    st.dragging = false;
    st.released = false; // a release queued before this frame must not undo the close
    st.restamp = true;
}

// How far the panel's top stands above the screen's bottom edge, as last drawn: what sits
// in that band is behind the panel (a tab bar can stop drawing there).
pub fn cover(st: *const State, m: Metrics) f32 {
    std.debug.assert(st.rect[3] >= 0);
    std.debug.assert(m.inset >= 0);
    const span = st.rect[3] + m.inset;
    if (st.rect[3] == 0) return 0;
    return @max(span - ((1 - st.t) * span + st.drag), 0);
}

// The tallest content the panel holds on this screen; content past it should scroll.
pub fn room(f: anytype, m: Metrics) f32 {
    std.debug.assert(f.size.height >= 0);
    std.debug.assert(m.header >= 0);
    const safe_top = f.body.origin.y;
    const used = safe_top + m.top_gap + m.header + bottom_pad(f, m) + m.inset;
    // A short window still gets a usable list, never more than the window itself.
    return @min(@max(f.size.height - used, 120), @max(f.size.height, 1));
}

// The panel's width on this screen: the window less its side insets, up to the widest panel.
pub fn width(f: anytype, m: Metrics) f32 {
    std.debug.assert(m.inset >= 0);
    std.debug.assert(m.max_w > 0);
    return @max(0, @min(f.size.width - 2 * m.inset, m.max_w));
}

fn bottom_pad(f: anytype, m: Metrics) f32 {
    std.debug.assert(!std.math.isNan(f.size.height));
    std.debug.assert(m.inset >= 0);
    // The body's bottom can overshoot the window by a rounding step on fractional densities.
    const safe = @max(f.size.height - (f.body.origin.y + f.body.size.height), 0);
    return @max(@max(safe - m.inset, 12), custom_shell.keyboard_inset() - m.inset);
}

// A full-size layer for `layers`: the dimmed page and the panel at the bottom.
pub fn overlay(f: anytype, m: Metrics, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(m.open_s > 0);
    std.debug.assert(f.size.width > 0);
    // Once on_dismiss has run the caller may have dropped the state: build nothing on it.
    if (advance(st, f.time, m, o)) return node.col(fc.arena, .{ .grow = 1 }, &.{});
    const travel = travel_of(f, m, st);
    const hidden = std.math.clamp((1 - st.t) + st.drag / travel, 0, 1);
    const h = st.rect[3];
    // The panel is placed with last frame's height. When that or the keyboard pad moved, the
    // panel measures anew this frame and needs one more to sit at the bottom; with no input
    // to bring it (the keyboard going down after Return), it would stay lifted.
    const pad = bottom_pad(f, m);
    if (h != st.placed_h or pad != st.placed_pad) fc.paint.animating = true;
    st.placed_h = h;
    st.placed_pad = pad;
    const top = f.size.height - m.inset - h + (1 - st.t) * travel + st.drag;
    var kids: Kids(2) = .{};
    kids.add(node.col(fc.arena, .{ .height = @max(top, 0), .shrink = 0 }, &.{}));
    if (m.predictive_back) follow_back(st);
    var body = panel(f, m, o);
    if (st.back > 0 and h > 0) {
        const k = @import("navigator.zig").sheet_scale(st.back, width(f, m), h);
        body = node.scaled(fc.arena, body, .{
            .sx = k[0],
            .sy = k[1],
            .px = 0.5,
            .py = 1,
            .keep_content = true,
        });
    }
    kids.add(node.row(fc.arena, .{ .justify = .center, .shrink = 0 }, &.{body}));
    const black = Rgba{ .r = 0, .g = 0, .b = 0, .a = m.scrim * (1 - hidden) };
    const page = node.col(fc.arena, .{
        .grow = 1,
        .bg = black,
        .layer = true,
        .clip = true,
        .on_click = scrim_tap,
        .click_ctx = st,
        .semantics = &.{
            .role = .dialog,
            .merge = false,
            .flags = .{ .modal = true },
            .actions = .{ .dismiss = scrim_tap },
        },
    }, kids.slice());
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: rows under the finger must not act a second time.
    const block = node.col(fc.arena, .{
        .grow = 1,
        .on_click = swallow,
        .click_ctx = st,
        .semantics = &.{ .hidden = true },
    }, &.{});
    return node.layers(fc.arena, &.{ page, block });
}

// An open sheet follows the back gesture as it runs and as a cancel eases it back. When the
// gesture ends in Back the close starts this frame or the next: the shrink stays as it was.
fn follow_back(st: *State) void {
    const fc = frame_ctx.get();
    if (st.phase != .open or st.dragging) return;
    const g = &fc.paint.back_gesture;
    if (g.shown(fc.paint.now_s)) |raw| {
        st.back = @import("navigator.zig").peek_ease(raw);
        fc.paint.move();
    } else if (!g.committed) st.back = 0;
    std.debug.assert(st.back >= 0);
    std.debug.assert(st.back <= 1);
}

// How far the panel moves to hide: its height and the gap under it (the screen's height
// before the first frame has measured it).
fn travel_of(f: anytype, m: Metrics, st: *const State) f32 {
    std.debug.assert(st.rect[3] >= 0);
    std.debug.assert(m.inset >= 0);
    return if (st.rect[3] > 0) st.rect[3] + m.inset else f.size.height;
}

fn panel(f: anytype, m: Metrics, o: Options) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(m.radius_top >= 0);
    std.debug.assert(m.radius_bottom >= 0);
    const light = t.background.is_light();
    var fill = mix(t.background, t.foreground, if (m.glass) (if (light) 0.04 else 0.14) else 0.06);
    if (m.glass) fill.a = if (light) 0.9 else 0.86;
    var rim = t.foreground;
    rim.a = 0.1;
    var grab = t.foreground;
    grab.a = if (m.glass) 0.3 else 0.4;
    const strip = node.col(fc.arena, .{
        .height = m.header,
        .shrink = 0,
        .cross = .center,
        .on_drag = drag_to,
        .on_drag_end = drag_end,
        .click_ctx = o.state,
    }, &.{
        node.col(fc.arena, .{ .height = m.grabber_top, .shrink = 0 }, &.{}),
        node.col(fc.arena, .{
            .width = m.grabber_w,
            .height = m.grabber_h,
            .radius = m.grabber_h / 2,
            .bg = grab,
        }, &.{}),
    });
    const pad = node.col(fc.arena, .{ .height = bottom_pad(f, m), .shrink = 0 }, &.{});
    const r = m.radius_top;
    const rb = m.radius_bottom;
    return node.col(fc.arena, .{
        .width = width(f, m),
        .shrink = 0,
        .bg = fill,
        .border = if (m.glass) rim else null,
        // The radii shape the frost too: node.zig frosts the top and bottom parts each with
        // its own radius. `radius` is the larger, for whatever reads one radius.
        .radius = @max(r, rb),
        .radii = .{ r, r, rb, rb },
        .frost = m.glass,
        .rect_out = &o.state.rect,
        .on_click = swallow,
        .click_ctx = o.state,
        .name = "bottom_sheet",
        .semantics = &.{ .role = .none },
    }, &.{ strip, o.content, pad });
}

// Steps the animation for this frame. The frame after the close ends runs `on_dismiss`,
// before anything is built on the state, and returns true: the sheet is gone.
fn advance(st: *State, now: f64, m: Metrics, o: Options) bool {
    std.debug.assert(now >= 0);
    std.debug.assert(m.open_s > 0);
    if (st.phase == .closed) {
        if (!st.dismissed) {
            st.dismissed = true;
            o.on_dismiss(o.ctx orelse frame_ctx.get().state);
        }
        return true;
    }
    if (st.restamp) {
        st.t0 = now;
        st.restamp = false;
    }
    if (st.dragging) track(st, now);
    if (st.released) release(st, now, m);
    switch (st.phase) {
        .start => {
            st.* = .{ .phase = .opening, .t0 = now, .rect = st.rect };
        },
        .opening => st.t = ease_on(m.open_curve, st.from, 1, now - st.t0, m.open_s),
        .settling => st.drag = ease(st.from, 0, now - st.t0, SETTLE_S),
        .closing => st.t = ease_on(m.close_curve, st.from, 0, now - st.t0, close_s(m)),
        .open, .closed => {},
    }
    const done = switch (st.phase) {
        .opening => st.t >= 1,
        .settling => st.drag == 0,
        .closing => st.t <= 0,
        else => false,
    };
    // The frame after a close ends must come, to run on_dismiss.
    if (!done or st.phase == .closing) {
        if (st.phase != .open) frame_ctx.get().paint.move();
    }
    if (done) st.phase = if (st.phase == .closing) .closed else .open;
    return false;
}

fn close_s(m: Metrics) f64 {
    std.debug.assert(m.close_s >= 0);
    return if (m.close_s > 0) m.close_s else m.open_s * 0.8;
}

// From `a` to `b` over `dur` seconds along `curve`, landing exactly on `b`.
fn ease_on(curve: Curve, a: f32, b: f32, elapsed: f64, dur: f64) f32 {
    std.debug.assert(dur > 0);
    std.debug.assert(elapsed >= 0);
    const k: f32 = @floatCast(std.math.clamp(elapsed / dur, 0, 1));
    if (k >= 1) return b;
    const y = switch (curve) {
        .out_cubic => 1 - (1 - k) * (1 - k) * (1 - k),
        .emphasized_decelerate => cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, k),
        .emphasized_accelerate => cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, k),
    };
    return a + (b - a) * y;
}

// The CSS cubic-bezier(x1, y1, x2, y2) at progress x: the curve's parameter for x by Newton's
// method, bisection holding it inside [0, 1], then its y.
pub fn cubic_bezier(c: [4]f32, x: f32) f32 {
    std.debug.assert(x >= 0);
    std.debug.assert(x <= 1);
    // The control points' x stay in [0, 1], so x along the curve only grows.
    std.debug.assert(c[0] >= 0);
    std.debug.assert(c[0] <= 1);
    std.debug.assert(c[2] >= 0);
    std.debug.assert(c[2] <= 1);
    const bx = struct {
        fn at(p1: f32, p2: f32, s: f32) f32 {
            const r = 1 - s;
            return 3 * r * r * s * p1 + 3 * r * s * s * p2 + s * s * s;
        }
        fn slope(p1: f32, p2: f32, s: f32) f32 {
            const r = 1 - s;
            return 3 * r * r * p1 + 6 * r * s * (p2 - p1) + 3 * s * s * (1 - p2);
        }
    };
    var lo: f32 = 0;
    var hi: f32 = 1;
    var s: f32 = x;
    for (0..24) |_| {
        const err = bx.at(c[0], c[2], s) - x;
        if (@abs(err) < 1e-5) break;
        if (err > 0) hi = s else lo = s;
        const d = bx.slope(c[0], c[2], s);
        const next = if (@abs(d) > 1e-6) s - err / d else (lo + hi) / 2;
        s = if (next > lo and next < hi) next else (lo + hi) / 2;
    }
    std.debug.assert(s >= 0);
    std.debug.assert(s <= 1);
    return bx.at(c[1], c[3], s);
}

// Eases out from `a` to `b` over `dur` seconds, landing exactly on `b`.
fn ease(a: f32, b: f32, elapsed: f64, dur: f64) f32 {
    std.debug.assert(dur > 0);
    std.debug.assert(elapsed >= 0);
    const k: f32 = @floatCast(std.math.clamp(elapsed / dur, 0, 1));
    if (k >= 1) return b;
    const inv = 1 - k;
    return a + (b - a) * (1 - inv * inv * inv);
}

// The drag's speed, smoothed over the frames it spans, for the flick on release.
fn track(st: *State, now: f64) void {
    std.debug.assert(st.dragging);
    std.debug.assert(now >= st.last_time);
    if (st.last_time < 0) {
        st.last_time = now;
        st.last_drag = st.drag;
        return;
    }
    const dt: f32 = @floatCast(now - st.last_time);
    if (dt < 0.001) return;
    const v = (st.drag - st.last_drag) / dt;
    st.vel = st.vel * 0.4 + v * 0.6;
    st.last_drag = st.drag;
    st.last_time = now;
}

fn release(st: *State, now: f64, m: Metrics) void {
    std.debug.assert(st.released);
    const inset = m.inset;
    std.debug.assert(inset >= 0);
    st.released = false;
    // A finger held still sends no moves, so the last speed is stale by now: no flick.
    if (st.last_time < 0 or now - st.last_time > 0.1) st.vel = 0;
    // The touch's own release velocity when the platform tracks one (Android), as its sheets
    // read it; down is positive.
    if (m.tracked_release) {
        const p = frame_ctx.get().paint;
        if (p.release_seq == p.touch_seq) st.vel = p.release_v[1];
    }
    const h = @max(st.rect[3], 1);
    const scale = @max(frame_ctx.get().paint.scale_factor, 1);
    const flick = if (m.flick_px) m.flick / scale else m.flick;
    if (st.drag > h * m.dismiss_frac or st.vel > flick) {
        // Hand the drag over to the close, so the panel leaves from where the finger let go.
        st.t = std.math.clamp(st.t - st.drag / (h + inset), 0, 1);
        st.drag = 0;
        dismiss(st);
        st.t0 = now;
        st.restamp = false;
        return;
    }
    st.phase = .settling;
    st.from = st.drag;
    st.t0 = now;
}

fn drag_to(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = x;
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.t >= 0);
    std.debug.assert(!std.math.isNan(y));
    if (st.phase != .open and st.phase != .settling) return;
    if (!st.dragging) {
        st.dragging = true;
        st.released = false; // a re-grab before the frame takes over the queued release
        st.phase = .open;
        st.grab_y = y - st.drag;
        st.vel = 0;
        st.last_drag = st.drag;
        st.last_time = -1; // the next frame stamps the drag's first sample
    }
    const d = y - st.grab_y;
    // Upward the sheet has nowhere to go: it gives a little and resists.
    st.drag = if (d >= 0) d else -@sqrt(-d);
}

fn drag_end(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.t >= 0);
    std.debug.assert(st.t <= 1);
    if (!st.dragging) return;
    st.dragging = false;
    st.released = true;
}

fn scrim_tap(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.t >= 0);
    std.debug.assert(st.t <= 1);
    dismiss(st);
}

// The panel eats its own taps, so a tap between its rows does not reach the page.
fn swallow(ctx: ?*anyopaque) void {
    std.debug.assert(ctx != null);
    const st: *const State = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(st.t >= 0);
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 402, .height = 874 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 62 }, .size = .{ .width = 402, .height = 778 } },
};

var test_dismissed: u32 = 0;
fn test_dismiss(ctx: ?*anyopaque) void {
    _ = ctx;
    test_dismissed += 1;
}

test "bottom sheet: opens, springs back from a short drag, closes once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_dark();
    // The sheet reads only scale_factor (at a release) and sets animating and motion.
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var st = State{};
    const content = node.col(fc.arena, .{ .height = 200 }, &.{});
    const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
    test_dismissed = 0;
    var f = TestFrame{};
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .opening);
    st.rect = .{ 9, 600, 384, 265 };
    f.time = 1;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .open);
    try std.testing.expect(st.t == 1);
    // A short, slow drag springs back.
    drag_to(&st, 0, 600);
    drag_to(&st, 0, 640);
    drag_end(&st);
    f.time = 2;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .settling);
    f.time = 3;
    _ = overlay(f, m, o);
    try std.testing.expect(st.drag == 0);
    // A long drag dismisses; on_dismiss runs once.
    drag_to(&st, 0, 600);
    drag_to(&st, 0, 760);
    drag_end(&st);
    f.time = 4;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .closing);
    f.time = 5;
    _ = overlay(f, m, o);
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .closed);
    try std.testing.expect(test_dismissed == 1);
    try std.testing.expect(room(f, m) > 0);
}

test "bottom sheet: queued input between frames never trips or loses the close" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_light();
    // The sheet reads only scale_factor (at a release) and sets animating and motion.
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var m = test_metrics();
    m.inset = 0;
    var st = State{ .phase = .open, .t = 1, .rect = .{ 0, 600, 402, 274 } };
    const content = node.col(fc.arena, .{ .height = 200 }, &.{});
    const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
    var f = TestFrame{ .time = 1 };
    // Lift and re-grab before the next frame.
    drag_to(&st, 0, 600);
    drag_end(&st);
    drag_to(&st, 0, 610);
    _ = overlay(f, m, o);
    try std.testing.expect(st.dragging);
    // A release and a row's dismiss queued for the same frame: the close wins.
    drag_end(&st);
    dismiss(&st);
    f.time = 1.1;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .closing);
    // A fast drag held still, then let go short of the threshold, springs back.
    st = State{ .phase = .open, .t = 1, .rect = .{ 0, 600, 402, 274 } };
    drag_to(&st, 0, 600);
    f.time = 2;
    _ = overlay(f, m, o);
    drag_to(&st, 0, 660);
    f.time = 2.016;
    _ = overlay(f, m, o);
    try std.testing.expect(st.vel > FLICK);
    drag_end(&st);
    f.time = 3;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .settling);
    // A window shorter than the least list still gets a room inside it.
    var tiny = TestFrame{};
    tiny.size.height = 100;
    tiny.body.size.height = 90;
    tiny.body.origin.y = 0;
    try std.testing.expect(room(tiny, m) <= 100);
}

test "a sheet is the window less its insets on a phone, and stops at its widest on a tablet" {
    const m = test_metrics();
    var phone = TestFrame{};
    phone.size.width = 393;
    try std.testing.expectEqual(@as(f32, 375), width(phone, m)); // 9 off each side
    var tablet = TestFrame{};
    tablet.size.width = 1024;
    try std.testing.expectEqual(@as(f32, 560), width(tablet, m));
}

fn test_metrics() Metrics {
    std.debug.assert(@sizeOf(Metrics) > 0);
    std.debug.assert(SETTLE_S > 0);
    return .{
        .inset = 9,
        .radius_top = 30,
        .radius_bottom = 52,
        .max_w = 560,
        .top_gap = 10,
        .grabber_w = 36,
        .grabber_h = 5,
        .grabber_top = 5,
        .header = 18,
        .scrim = 0.25,
        .glass = true,
        .open_s = 0.38,
    };
}

test "the emphasized curves start and land on their ends, and lean the way Material's do" {
    try std.testing.expectApproxEqAbs(@as(f32, 0), cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 1), 1e-4);
    // Decelerate is most of the way there by a quarter of the time; accelerate has barely left.
    try std.testing.expect(cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, 0.25) > 0.75);
    try std.testing.expect(cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, 0.25) < 0.06);
    var prev: f32 = 0;
    var i: u32 = 1;
    while (i <= 20) : (i += 1) {
        const y = cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, @as(f32, @floatFromInt(i)) / 20);
        try std.testing.expect(y >= prev - 1e-4); // monotonic
        prev = y;
    }
    try std.testing.expectEqual(@as(f32, 1), ease_on(.emphasized_accelerate, 0, 1, 1, 0.2));
}
