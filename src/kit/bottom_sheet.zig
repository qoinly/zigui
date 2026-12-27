// The modal bottom sheet: a panel that rises from the bottom edge over a dimmed page, sized to
// its content. A tap on the page or a drag down on its grabber strip dismisses it; a short or
// slow drag springs back. The design languages differ only in their metrics (cupertino
// measured on iOS 27's share sheet, material from the M3 modal bottom sheet).

const std = @import("std");
const builtin = @import("builtin");
const motion = @import("motion.zig");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const custom_shell = @import("../custom_shell.zig");
const mix = @import("theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("kids.zig").Kids;
const geometry = @import("../geometry.zig");
const builder = @import("../render/builder.zig");

const Node = node.Node;
const FLICK: f32 = 800; // pt/s down: a release this fast dismisses whatever the distance
const DISMISS_FRAC: f32 = 0.3; // a release this far down (of the panel's height) dismisses
const SETTLE_S: f64 = 0.24;
const RESIZE_EPS: f32 = 0.5; // a content height change smaller than this is not followed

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
    // How the open panel follows its content to a new height.
    resize_s: f64 = 0.25,
    resize_curve: Curve = .out_cubic,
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
    // The content's own rect as last drawn, and how much of its height the panel shows: on a
    // change it eases from `resize_from` to `resize_to`, begun at `resize_t0`.
    content_rect: [4]f32 = .{ 0, 0, 0, 0 },
    shown: f32 = 0,
    resize_from: f32 = 0,
    resize_to: f32 = 0,
    resize_t0: f64 = 0,
    room_h: f32 = 0, // room() at the last build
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
    const still = resize_pending(st) and holds_still();
    resize(st, st.content_rect[3], f.time, m, still);
    fit_room(st, room(f, m));
    // Placed with the height it draws at this frame; before its first draw the content's
    // height is unknown and the panel starts a screen's height down.
    const pad = bottom_pad(f, m);
    const h = m.header + st.shown + pad;
    const travel = travel_of(f, m, st, h);
    const hidden = std.math.clamp((1 - st.t) + st.drag / travel, 0, 1);
    const top = f.size.height - m.inset - h + (1 - st.t) * travel + st.drag;
    var kids: Kids(2) = .{};
    kids.add(node.col(fc.arena, .{ .height = @max(top, 0), .shrink = 0 }, &.{}));
    if (m.predictive_back) follow_back(st);
    var body = panel(f, m, o, pad);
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

// How far the panel moves to hide: its height `h` and the gap under it (the screen's height
// before the first frame has measured it).
fn travel_of(f: anytype, m: Metrics, st: *const State, h: f32) f32 {
    std.debug.assert(st.rect[3] >= 0);
    std.debug.assert(h >= 0);
    std.debug.assert(m.inset >= 0);
    return if (st.rect[3] > 0) h + m.inset else f.size.height;
}

// Moves the shown content height toward the content's natural one, as measured by the last
// draw. An open sheet eases there; an opening or closing one snaps, and so does one told to
// hold `still` (Reduce Motion, or a moving keyboard: content that fits itself to the room it
// leaves must follow the pad at once, or the panel's top bounces).
fn resize(st: *State, natural: f32, now: f64, m: Metrics, still: bool) void {
    std.debug.assert(natural >= 0);
    std.debug.assert(m.resize_s > 0);
    std.debug.assert(now >= st.resize_t0);
    if (@abs(natural - st.resize_to) > RESIZE_EPS) {
        const open = st.phase == .open or st.phase == .settling;
        const eases = open and st.resize_to > 0 and !still;
        st.resize_from = if (eases) st.shown else natural;
        st.resize_to = natural;
        st.resize_t0 = now;
    }
    const low = @min(st.resize_from, st.resize_to);
    const high = @max(st.resize_from, st.resize_to);
    const elapsed = now - st.resize_t0;
    const eased = ease_on(m.resize_curve, st.resize_from, st.resize_to, elapsed, m.resize_s);
    st.shown = std.math.clamp(eased, low, high);
    if (st.shown != st.resize_to) frame_ctx.get().paint.move();
    std.debug.assert(st.shown >= 0);
}

// Whether the last draw measured the content at a height the panel does not follow yet.
fn resize_pending(st: *const State) bool {
    std.debug.assert(st.content_rect[3] >= 0);
    std.debug.assert(st.resize_to >= 0);
    return @abs(st.content_rect[3] - st.resize_to) > RESIZE_EPS;
}

// When the room changes (the keyboard), content that filled the old room, or fitted it and
// no longer fits the new one, takes the new room this frame: it is measured a frame late, but
// the pad moves now. Content that never kept to the room is left as it is.
fn fit_room(st: *State, room_h: f32) void {
    std.debug.assert(room_h > 0);
    std.debug.assert(st.shown >= 0);
    const old = st.room_h;
    st.room_h = room_h;
    if (old == 0 or old == room_h) return;
    if (st.shown > old + RESIZE_EPS) return;
    // Content a constant short of the room is not told apart from content that just fits.
    const filled = @abs(st.shown - old) <= RESIZE_EPS;
    if (!filled and st.shown <= room_h) return;
    st.shown = room_h;
    st.resize_from = room_h;
    st.resize_to = room_h;
    std.debug.assert(st.shown == st.resize_to);
}

// Tests answer for the system, so they do not depend on the host's settings.
const holds_still = if (builtin.is_test) test_holds_still else system_holds_still;
var test_still = false;

fn system_holds_still() bool {
    return custom_shell.keyboard_moving() or custom_shell.reduce_motion();
}

fn test_holds_still() bool {
    return test_still;
}

// Drawn right after the content: the content's height is known only while drawing, so a
// change found there asks for the frame that starts the panel's resize, with no input to
// bring one.
const Probe = struct {
    fn measure(b: *builder.RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const st: *const State = @ptrCast(@alignCast(ctx));
        std.debug.assert(st.shown >= 0);
        std.debug.assert(st.content_rect[3] >= 0);
        return geometry.SizeF.init(0, 0);
    }

    fn draw(
        b: *builder.RenderBuilder,
        ctx: *anyopaque,
        r: geometry.BoundsF,
    ) builder.RenderError!void {
        _ = b;
        const st: *const State = @ptrCast(@alignCast(ctx));
        std.debug.assert(r.size.height >= 0);
        std.debug.assert(st.shown >= 0);
        if (!resize_pending(st)) return;
        if (frame_ctx.active()) |fc| fc.paint.move();
    }
};

fn panel(f: anytype, m: Metrics, o: Options, pad_h: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    const st = o.state;
    std.debug.assert(m.radius_top >= 0);
    std.debug.assert(pad_h >= 0);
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
    // The content at its own height, top-anchored in a box of the shown height that clips it.
    const natural = node.col(fc.arena, .{
        .shrink = 0,
        .rect_out = &st.content_rect,
        .name = "bottom_sheet_content",
    }, &.{o.content});
    const probe = node.leaf(fc.arena, Probe.measure, Probe.draw, st);
    const view = node.col(fc.arena, .{
        .height = if (st.rect[3] > 0) st.shown else null,
        .shrink = 0,
        .clip = true,
    }, &.{ natural, probe });
    const pad = node.col(fc.arena, .{ .height = pad_h, .shrink = 0 }, &.{});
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
    }, &.{ strip, view, pad });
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
            st.* = .{
                .phase = .opening,
                .t0 = now,
                .rect = st.rect,
                .content_rect = st.content_rect,
            };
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
        .emphasized_decelerate => motion.cubic_bezier(.{ 0.1, 0.7, 0.1, 1 }, k),
        .emphasized_accelerate => motion.cubic_bezier(.{ 0.3, 0, 0.8, 0.2 }, k),
    };
    return a + (b - a) * y;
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

test "bottom sheet: an open sheet eases to its content's new height, then asks no frames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var st = State{ .phase = .open, .t = 1, .rect = .{ 9, 600, 384, 265 } };
    st.content_rect[3] = 200;
    const short = node.col(fc.arena, .{ .height = 200 }, &.{});
    const tall = node.col(fc.arena, .{ .height = 500 }, &.{});
    var f = TestFrame{ .time = 1 };
    pc.animating = false;
    _ = overlay(f, m, .{ .state = &st, .content = short, .on_dismiss = test_dismiss });
    try std.testing.expectEqual(@as(f32, 200), st.shown);
    try std.testing.expect(!pc.animating);
    try std.testing.expect(!resize_pending(&st));
    // The taller content's first draw measures it: the probe asks for the next frame.
    st.content_rect[3] = 500;
    try std.testing.expect(resize_pending(&st));
    var rb: builder.RenderBuilder = undefined; // the probe draws nothing
    const spot = geometry.BoundsF{
        .origin = .{ .x = 9, .y = 818 },
        .size = .{ .width = 384, .height = 0 },
    };
    try Probe.draw(&rb, &st, spot);
    try std.testing.expect(pc.animating);
    const o = Options{ .state = &st, .content = tall, .on_dismiss = test_dismiss };
    var frames: u32 = 0;
    var last = st.shown;
    f.time = 2;
    while (frames < 120 and st.shown != 500) : (frames += 1) {
        pc.animating = false;
        const root = overlay(f, m, o);
        try std.testing.expect(st.shown >= last);
        last = st.shown;
        if (st.shown != 500) try std.testing.expect(pc.animating);
        if (frames == 6) {
            const box = try test_layout(arena_state.allocator(), root);
            try std.testing.expectEqual(@as(f32, 500), box[1]);
            try std.testing.expect(box[0] < m.header + 500 + bottom_pad(f, m));
            try std.testing.expect(box[0] > m.header + 200 + bottom_pad(f, m));
        }
        f.time += 1.0 / 120.0;
    }
    try std.testing.expect(frames > 20);
    try std.testing.expect(frames < 40);
    try std.testing.expectEqual(@as(f32, 500), st.shown);
    pc.animating = false;
    f.time += 1;
    const root = overlay(f, m, o);
    try Probe.draw(&rb, &st, spot);
    try std.testing.expect(!pc.animating);
    const box = try test_layout(arena_state.allocator(), root);
    try std.testing.expectEqual(m.header + 500 + bottom_pad(f, m), box[0]);
    try std.testing.expectEqual(@as(f32, 500), box[1]);
}

test "bottom sheet: an opening sheet takes its content's height at once, a shrink eases down" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_light();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var st = State{};
    const content = node.col(fc.arena, .{ .height = 300 }, &.{});
    const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
    test_dismissed = 0;
    var f = TestFrame{};
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .opening);
    st.rect = .{ 9, 600, 384, 343 };
    st.content_rect = .{ 9, 618, 384, 300 };
    f.time = 0.05;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .opening);
    try std.testing.expectEqual(@as(f32, 300), st.shown);
    try std.testing.expect(st.t > 0);
    try std.testing.expect(st.t < 1);
    f.time = 1;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .open);
    try std.testing.expect(cover(&st, m) > 0);
    st.content_rect[3] = 100;
    f.time = 2;
    _ = overlay(f, m, o);
    try std.testing.expectEqual(@as(f32, 300), st.shown);
    f.time = 2 + m.resize_s / 2;
    _ = overlay(f, m, o);
    try std.testing.expect(st.shown < 300);
    try std.testing.expect(st.shown > 100);
    f.time = 3;
    _ = overlay(f, m, o);
    try std.testing.expectEqual(@as(f32, 100), st.shown);
    // The close runs as before, and on_dismiss once.
    dismiss(&st);
    f.time = 4;
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .closing);
    f.time = 5;
    _ = overlay(f, m, o);
    _ = overlay(f, m, o);
    try std.testing.expect(st.phase == .closed);
    try std.testing.expect(test_dismissed == 1);
}

test "bottom sheet: content capped at the room keeps the panel's top put as the keyboard moves" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var st = State{ .phase = .open, .t = 1, .rect = .{ 9, 100, 384, 765 } };
    var f = TestFrame{ .time = 1 };
    st.content_rect[3] = room(f, m);
    // The keyboard covers more, then less, of the body: the pad follows it the same frame.
    const bodies = [_]f32{ 778, 578, 378, 578, 778 };
    var tops: [bodies.len]f32 = undefined;
    for (bodies, 0..) |body_h, i| {
        f.body.size.height = body_h;
        f.time += 1.0 / 120.0;
        const content = node.col(fc.arena, .{ .height = room(f, m) }, &.{});
        const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
        const root = overlay(f, m, o);
        const box = try test_layout(arena_state.allocator(), root);
        try std.testing.expectEqual(room(f, m), st.shown);
        try std.testing.expectEqual(room(f, m), box[1]);
        tops[i] = m.header + st.shown + bottom_pad(f, m);
        try std.testing.expectEqual(tops[i], box[0]);
        st.content_rect[3] = box[1]; // what this frame's draw measures
    }
    for (tops) |top| try std.testing.expectEqual(tops[0], top);
}

test "bottom sheet: content past the room, or just short of it, rests without frames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var f = TestFrame{ .time = 1 };
    const heights = [_]f32{ room(f, m) + 100, room(f, m) - 0.3 };
    var rb: builder.RenderBuilder = undefined; // the probe draws nothing
    const spot = geometry.BoundsF{
        .origin = .{ .x = 9, .y = 818 },
        .size = .{ .width = 384, .height = 0 },
    };
    for (heights) |content_h| {
        var st = State{ .phase = .open, .t = 1, .rect = .{ 9, 100, 384, 765 } };
        st.content_rect[3] = content_h;
        const content = node.col(fc.arena, .{ .height = content_h }, &.{});
        const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
        var frame: u32 = 0;
        while (frame < 4) : (frame += 1) {
            pc.animating = false;
            f.time += 1.0 / 120.0;
            const root = overlay(f, m, o);
            try Probe.draw(&rb, &st, spot);
            try std.testing.expectEqual(content_h, st.shown);
            try std.testing.expect(!pc.animating);
            const box = try test_layout(arena_state.allocator(), root);
            try std.testing.expectEqual(content_h, box[1]);
            try std.testing.expectEqual(m.header + content_h + bottom_pad(f, m), box[0]);
        }
    }
}

test "bottom sheet: told to hold still, an open sheet takes a new height at once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Theme = @import("../window/types.zig").Theme;
    const theme = Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.scale_factor = 1;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const m = test_metrics();
    var st = State{ .phase = .open, .t = 1, .rect = .{ 9, 600, 384, 265 } };
    st.content_rect[3] = 200;
    const content = node.col(fc.arena, .{ .height = 200 }, &.{});
    const o = Options{ .state = &st, .content = content, .on_dismiss = test_dismiss };
    var f = TestFrame{ .time = 1 };
    _ = overlay(f, m, o);
    st.content_rect[3] = 400;
    test_still = true;
    defer test_still = false;
    pc.animating = false;
    f.time = 2;
    _ = overlay(f, m, o);
    try std.testing.expectEqual(@as(f32, 400), st.shown);
    try std.testing.expect(!pc.animating);
}

// The laid-out heights of the panel and of its content.
fn test_layout(a: std.mem.Allocator, root: *Node) ![2]f32 {
    var eng = @import("../layout.zig").LayoutEngine.init(std.testing.allocator);
    defer eng.deinit();
    var rects: std.ArrayList(node.Rect) = .empty;
    try node.layout_rects(&eng, a, root, .{ .width = 402, .height = 874 }, &rects);
    var out: [2]f32 = .{ -1, -1 };
    for (rects.items) |r| {
        if (std.mem.eql(u8, r.name, "bottom_sheet")) out[0] = r.h;
        if (std.mem.eql(u8, r.name, "bottom_sheet_content")) out[1] = r.h;
    }
    std.debug.assert(rects.items.len > 0);
    std.debug.assert(rects.items.len < 1000);
    return out;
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

test "the emphasized close lands exactly on its end" {
    try std.testing.expectEqual(@as(f32, 1), ease_on(.emphasized_accelerate, 0, 1, 1, 0.2));
}
