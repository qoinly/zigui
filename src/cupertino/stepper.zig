// The iOS stepper: a capsule split into minus and plus by a hairline. A tap steps once as
// the finger lifts; held, the side starts stepping after a pause and keeps on until the
// finger lifts or slides off. A flick up or down in its first 0.15s scrolls the list instead,
// as UIKit's scroll views hold a touch back; past that it keeps the touch. A side at its
// limit dims and ignores presses.
// Measured on iOS 27's UIStepper: 93 x 31pt, a 0.67pt divider 24pt tall, 12.67pt glyphs
// drawn 1.67pt thick.

const std = @import("std");
const node = @import("../node.zig");
const semantics = @import("../semantics.zig");
const frame_ctx = @import("../frame_ctx.zig");
const callbacks = @import("../callbacks.zig");
const Rgba = @import("../color.zig").Rgba;

const Node = node.Node;
const W: f32 = 93;
const H: f32 = 31;
const RULE_W: f32 = 0.67;
const RULE_H: f32 = 24;
const GLYPH: f32 = 12.67;
const STROKE: f32 = 1.67;
const SLOP: f32 = 24; // how far a held finger may slide off before the repeat stops
const DELAY_S: f64 = 0.5; // the first repeat after the press
const REPEAT_S: f64 = 0.1;

pub const Side = enum { none, dec, inc };

// Lives as long as the stepper is on screen: a press reaches it after the frame that drew
// the stepper is gone, so nothing here points into a frame's arena.
pub const State = struct {
    down: bool = false, // a finger is on the capsule
    held: Side = .none, // the side it steps; none once it slid off or hit the limit
    armed: bool = false, // a press began; the next frame stamps when
    stepped: bool = false, // the hold has stepped, so its release does not step again
    changed: bool = false, // this press stepped at all: its end reports it
    next: f64 = 0, // when the held side steps again
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the capsule as last drawn
    can_dec: bool = false,
    can_inc: bool = false,
    on_dec: ?callbacks.ClickFn = null,
    on_inc: ?callbacks.ClickFn = null,
    on_end: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

pub const Options = struct {
    state: *State,
    can_dec: bool = true, // false at the lower limit: minus dims and ignores presses
    can_inc: bool = true,
    // A held side's steps run while the tree builds: keep these to changing the value.
    on_dec: callbacks.ClickFn,
    on_inc: callbacks.ClickFn,
    // Runs once a press that stepped is over, between frames: persist the value here
    // rather than on every step of a hold.
    on_end: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null, // default: the run state
    // What a screen reader says: the setting it steps ("Request timeout") and its value
    // ("30s"). Swipes up and down step it.
    label: []const u8 = "",
    value: []const u8 = "",
};

pub fn view(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    const st = o.state;
    std.debug.assert(f.time >= 0);
    std.debug.assert(st.next >= 0);
    st.can_dec = o.can_dec;
    st.can_inc = o.can_inc;
    st.on_dec = o.on_dec;
    st.on_inc = o.on_inc;
    st.on_end = o.on_end;
    st.ctx = o.ctx orelse fc.state;
    repeat(st, f.time);
    const light = t.background.is_light();
    var fill = t.foreground;
    fill.a = 0.07;
    var faint = t.foreground;
    faint.a = if (light) 0.22 else 0.27;
    return node.row(fc.arena, .{
        .width = W,
        .height = H,
        .shrink = 0,
        .cross = .center,
        .bg = fill,
        .radius = H / 2,
        .rect_out = &st.rect,
        .on_drag = press,
        .on_drag_end = release,
        .on_drag_cancel = cancel,
        .yield_vertical = true,
        .click_ctx = st,
        .name = "stepper",
        .semantics = &.{
            .role = .slider,
            .label = o.label,
            .value = o.value,
            .key = @intFromPtr(st),
            .key_derived = true,
            .actions = .{ .increment = step_up, .decrement = step_down, .ctx = st },
        },
    }, &.{
        half(st, .dec, faint),
        node.col(fc.arena, .{ .width = RULE_W, .height = RULE_H, .shrink = 0, .bg = faint }, &.{}),
        half(st, .inc, faint),
    });
}

// A screen reader's step: one press of a side, then its end, as a tap would make.
fn step_up(ctx: ?*anyopaque) void {
    step_once(ctx, .inc);
}

fn step_down(ctx: ?*anyopaque) void {
    step_once(ctx, .dec);
}

fn step_once(ctx: ?*anyopaque, side: Side) void {
    const st: *State = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(side != .none);
    std.debug.assert(!st.down or st.held != side);
    const live = if (side == .dec) st.can_dec else st.can_inc;
    const run = (if (side == .dec) st.on_dec else st.on_inc) orelse return;
    if (!live) return;
    run(st.ctx);
    if (st.on_end) |finish| finish(st.ctx);
}

// Steps the held side when its time comes, and asks for the frame that steps it next (or,
// after a step, for one right away).
fn repeat(st: *State, now: f64) void {
    std.debug.assert(now >= 0);
    std.debug.assert(REPEAT_S > 0);
    if (st.held == .none) return;
    if (st.armed) {
        st.armed = false;
        st.next = now + DELAY_S;
    }
    var wait = st.next - now;
    if (now >= st.next) {
        if (!fire(st, st.held)) return;
        st.stepped = true;
        st.next = now + REPEAT_S;
        // The value beside the stepper was built before this step: draw it again now.
        wait = 0;
    }
    frame_ctx.get().paint.request_redraw_after(wait);
}

// Runs the side's step if it is live; false (and the hold ends) when it is at its limit.
fn fire(st: *State, side: Side) bool {
    std.debug.assert(side != .none);
    std.debug.assert(st.down);
    const live = if (side == .dec) st.can_dec else st.can_inc;
    const run = (if (side == .dec) st.on_dec else st.on_inc) orelse return false;
    if (!live) {
        st.held = .none;
        return false;
    }
    run(st.ctx);
    st.changed = true;
    return true;
}

fn half(st: *const State, side: Side, faint: Rgba) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(side != .none);
    std.debug.assert(faint.a > 0);
    const live = if (side == .dec) st.can_dec else st.can_inc;
    const ink = if (live) t.foreground else faint;
    var pressed = t.foreground;
    pressed.a = 0.08;
    const bar = node.col(fc.arena, .{
        .width = GLYPH,
        .height = STROKE,
        .shrink = 0,
        .bg = ink,
        .radius = STROKE / 2,
    }, &.{});
    const glyph = if (side == .dec) bar else node.layers(fc.arena, &.{
        node.col(fc.arena, .{ .grow = 1, .justify = .center, .cross = .center }, &.{bar}),
        node.col(fc.arena, .{ .grow = 1, .justify = .center, .cross = .center }, &.{
            node.col(fc.arena, .{
                .width = STROKE,
                .height = GLYPH,
                .shrink = 0,
                .bg = ink,
                .radius = STROKE / 2,
            }, &.{}),
        }),
    });
    return node.col(fc.arena, .{
        .grow = 1,
        .height = H,
        .justify = .center,
        .cross = .center,
        .bg = if (st.held == side and live) pressed else null,
        // The press fills the half out to the capsule's round end (tl, tr, bl, br).
        .radii = if (side == .dec) .{ H / 2, 0, H / 2, 0 } else .{ 0, H / 2, 0, H / 2 },
    }, &.{node.col(fc.arena, .{
        .width = GLYPH,
        .height = GLYPH,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
    }, &.{glyph})});
}

// The press, then each move of the held finger: the press holds the side under it (steps
// wait for the release or the pause), and a finger slid well off the capsule ends the hold.
fn press(ctx: ?*anyopaque, x: f32, y: f32) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    const r = st.rect;
    std.debug.assert(r[2] >= 0);
    std.debug.assert(!std.math.isNan(x));
    if (st.down) {
        const off = x < r[0] - SLOP or x > r[0] + r[2] + SLOP or
            y < r[1] - SLOP or y > r[1] + r[3] + SLOP;
        if (off) st.held = .none;
        return;
    }
    const side: Side = if (x < r[0] + r[2] / 2) .dec else .inc;
    const live = if (side == .dec) st.can_dec else st.can_inc;
    st.down = true;
    st.held = if (live) side else .none;
    st.armed = live;
    st.stepped = false;
}

// The lift: a tap that never reached the pause steps once now.
fn release(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.next >= 0);
    std.debug.assert(st.rect[2] >= 0);
    if (st.down and st.held != .none and !st.stepped) _ = fire(st, st.held);
    end(st);
}

// The touch went to the scroll (or the system): nothing steps.
fn cancel(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.next >= 0);
    std.debug.assert(st.rect[2] >= 0);
    end(st);
}

fn end(st: *State) void {
    std.debug.assert(st.next >= 0);
    std.debug.assert(st.rect[2] >= 0);
    const changed = st.changed;
    st.down = false;
    st.held = .none;
    st.armed = false;
    st.stepped = false;
    st.changed = false;
    if (changed) if (st.on_end) |run| run(st.ctx);
}

const TestFrame = struct { time: f64 = 0 };

var test_steps: i32 = 0;
var test_ends: u32 = 0;
fn test_end(ctx: ?*anyopaque) void {
    _ = ctx;
    test_ends += 1;
}
fn test_dec(ctx: ?*anyopaque) void {
    _ = ctx;
    test_steps -= 1;
}
fn test_inc(ctx: ?*anyopaque) void {
    _ = ctx;
    test_steps += 1;
}

test "stepper: a tap steps on the lift, a hold repeats, a flick or the limit stops it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only the redraw time
    pc.now_s = 0;
    pc.redraw_at = null;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var st = State{};
    var o = Options{ .state = &st, .on_dec = test_dec, .on_inc = test_inc, .on_end = test_end };
    test_steps = 0;
    test_ends = 0;
    _ = view(TestFrame{}, o);
    st.rect = .{ 0, 0, W, H }; // as layout would have written it
    press(&st, W - 10, H / 2);
    try std.testing.expect(test_steps == 0);
    release(&st); // a tap
    try std.testing.expect(test_steps == 1);
    press(&st, W - 10, H / 2);
    cancel(&st); // a flick that went to the scroll
    try std.testing.expect(test_steps == 1);
    press(&st, W - 10, H / 2);
    _ = view(TestFrame{ .time = 1 }, o); // stamps the hold
    _ = view(TestFrame{ .time = 1.2 }, o); // inside the pause
    try std.testing.expect(test_steps == 1);
    _ = view(TestFrame{ .time = 1.6 }, o);
    _ = view(TestFrame{ .time = 1.75 }, o);
    try std.testing.expect(test_steps == 3);
    o.can_inc = false; // at the limit: the hold ends
    _ = view(TestFrame{ .time = 2 }, o);
    try std.testing.expect(st.held == .none);
    press(&st, W - 10, H / 2); // a move of the same finger is not a new press
    release(&st);
    try std.testing.expect(test_steps == 3);
    try std.testing.expect(test_ends == 2); // the tap and the hold; the flick stepped nothing
    press(&st, W - 10, H / 2); // a press on a dimmed side
    release(&st);
    try std.testing.expect(test_steps == 3);
    press(&st, 10, H / 2);
    press(&st, 10, H + SLOP + 1); // slid off
    release(&st);
    try std.testing.expect(test_steps == 3);
}
