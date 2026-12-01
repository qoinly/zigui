// The iOS 26+ switch, interactive: a press turns the white thumb into a glass lens over the
// track; a tap slides the lens across as the track's color follows, and it settles back into
// the thumb; a drag carries it with the finger and the release keeps the nearer side.
// Measured on Settings, iOS 27: track 63x28, thumb 37x24 inset 2, the lens 59x39 around the
// thumb's center, about 250ms of travel after the release and 100ms to settle.

const std = @import("std");
const types = @import("../window/types.zig");
const builder = @import("../render/builder.zig");
const primitives = @import("../primitives.zig");
const geometry = @import("../geometry.zig");
const callbacks = @import("../callbacks.zig");
const custom_paint = @import("../window/paint.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const card_color = @import("list.zig").card_color;
const Rgba = @import("../color.zig").Rgba;

const RenderBuilder = builder.RenderBuilder;
const RenderError = builder.RenderError;
const Quad = primitives.Quad;
const Theme = types.Theme;

pub const W: f32 = 63;
pub const H: f32 = 28;
const THUMB_W: f32 = 37;
const THUMB_H: f32 = 24;
const INSET: f32 = 2;
const LENS_W: f32 = 59;
const LENS_H: f32 = 39;
const TRAVEL_S: f64 = 0.25;
const LENS_S: f64 = 0.1;
const DRAG_SLOP: f32 = 4; // points the finger may wander and still tap
const TOUCH_PAD: f32 = 8; // the hit area reaches past the track toward a 44pt target
// How far up or down a tap's finger may be at the lift and still count: one let go this far
// off was not tapping the switch (UIKit's touch up outside).
const AWAY: f32 = 44;
const OFF_MIX: f32 = 0.27; // the off track's gray: (90,90,94) on the dark card's (28,28,30)

pub const State = struct {
    pos: f32 = -1, // thumb travel 0 (off) .. 1 (on); < 0 until the first frame
    from: f32 = 0,
    to: f32 = 0,
    t0: f64 = 0,
    lens: f32 = 0, // 0 the white thumb .. 1 the glass lens
    lens_from: f32 = 0,
    lens_t0: f64 = 0,
    lens_want: f32 = 0, // where the lens last headed, so a turn mid-way eases from there
    pressed: bool = false,
    dragged: bool = false,
    press_x: f32 = 0,
    press_y: f32 = 0,
    away: bool = false, // the tap's finger is off up or down: lifted there, it is no tap
    press_pos: f32 = 0,
    restamp: bool = false, // a callback began a slide; the next frame stamps its start
    // The app's handler, refreshed each frame so the input callbacks can reach it.
    on_toggle: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

pub const Options = struct {
    on: bool,
    state: *State,
    on_toggle: callbacks.ClickFn, // flips the app's value; the switch animates to it
    ctx: ?*anyopaque = null,
};

pub const Spec = struct {
    theme: *const Theme,
    paint: *custom_paint.PaintContext,
    o: Options,

    pub fn measure(b: *RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        const self: *Spec = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.o.state.lens >= 0);
        std.debug.assert(W > THUMB_W);
        return geometry.SizeF.init(W, H);
    }

    pub fn draw(b: *RenderBuilder, ctx: *anyopaque, r: geometry.BoundsF) RenderError!void {
        const self: *Spec = @ptrCast(@alignCast(ctx));
        const st = self.o.state;
        std.debug.assert(r.size.width >= 0);
        std.debug.assert(st.lens <= 1);
        const x = r.origin.x + (r.size.width - W) / 2;
        const y = r.origin.y + (r.size.height - H) / 2;
        try self.paint.add_hitbox(.{
            .x = x - TOUCH_PAD,
            .y = y - TOUCH_PAD,
            .w = W + 2 * TOUCH_PAD,
            .h = H + 2 * TOUCH_PAD,
            .on_point = press,
            .on_drag_end = release,
            .on_drag_cancel = cancel,
            .yield_vertical = true, // a thumb landing on it to scroll the list still scrolls
            .ctx = st,
        });
        try paint_switch(b, self.theme, x, y, st);
    }
};

fn paint_switch(
    b: *RenderBuilder,
    t: *const Theme,
    x: f32,
    y: f32,
    st: *const State,
) RenderError!void {
    std.debug.assert(st.pos >= 0);
    std.debug.assert(st.pos <= 1);
    const track_c = mix(mix(card_color(t), t.foreground, OFF_MIX), t.primary, st.pos);
    var track = Quad.init(x, y, W, H);
    _ = track.set_background(track_c).set_corner_radius(H / 2);
    try b.append_quad(track);
    const cx = x + INSET + THUMB_W / 2 + st.pos * (W - 2 * INSET - THUMB_W);
    const cy = y + H / 2;
    if (st.lens < 1) {
        var thumb = Quad.init(cx - THUMB_W / 2, cy - THUMB_H / 2, THUMB_W, THUMB_H);
        const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 - st.lens };
        _ = thumb.set_background(white).set_corner_radius(THUMB_H / 2);
        try b.append_quad(thumb);
    }
    if (st.lens > 0) try paint_lens(b, t, .{ x, y, W, H }, .{ cx, cy }, track_c, st.lens);
}

// The glass lens: a dark refracting rim with a light edge, and through it the track, seen
// only where the lens lies over the track (so its side out past the track stays dark).
fn paint_lens(
    b: *RenderBuilder,
    t: *const Theme,
    track: [4]f32,
    c: [2]f32,
    track_c: Rgba,
    amount: f32,
) RenderError!void {
    std.debug.assert(amount > 0);
    std.debug.assert(amount <= 1);
    const w = THUMB_W + (LENS_W - THUMB_W) * amount;
    const h = THUMB_H + (LENS_H - THUMB_H) * amount;
    var rim = mix(track_c, card_color(t), 0.55);
    rim.a = amount;
    var edge = t.foreground;
    edge.a = 0.25 * amount;
    var outer = Quad.init(c[0] - w / 2, c[1] - h / 2, w, h);
    _ = outer.set_background(rim).set_corner_radius(h / 2);
    _ = outer.set_border_color(edge).set_border_width(1);
    try b.append_quad(outer);
    // Measured: the view spans the lens and the track less 3pt across, 4pt down.
    const x0 = @max(c[0] - w / 2 + 1, track[0] + 3);
    const x1 = @min(c[0] + w / 2 - 1, track[0] + track[2] - 3);
    const y0 = @max(c[1] - h / 2 + 1, track[1] + 4);
    const y1 = @min(c[1] + h / 2 - 1, track[1] + track[3] - 4);
    if (x1 <= x0 or y1 <= y0) return;
    var view = mix(track_c, Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 }, 0.1);
    view.a = amount;
    var inner = Quad.init(x0, y0, x1 - x0, y1 - y0);
    _ = inner.set_background(view).set_corner_radius((y1 - y0) / 2);
    try b.append_quad(inner);
}

// Steps the thumb and the lens for this frame, from the app's value and the finger. Runs
// while the tree builds: the loop decides on another frame before it draws.
pub fn advance(st: *State, p: *custom_paint.PaintContext, on: bool) void {
    const now = p.now_s;
    std.debug.assert(now >= 0);
    std.debug.assert(st.lens >= 0);
    const target: f32 = if (on) 1 else 0;
    if (st.pos < 0) st.* = .{ .pos = target, .from = target, .to = target };
    if (st.restamp) {
        st.t0 = now;
        st.restamp = false;
    }
    if (!st.dragged and target != st.to) {
        st.from = st.pos;
        st.to = target;
        st.t0 = now;
    }
    if (!st.dragged and st.pos != st.to) {
        const k: f32 = @floatCast(std.math.clamp((now - st.t0) / TRAVEL_S, 0, 1));
        // Ease out: the lens leaves at once and slows into place, as the native one does.
        const inv = 1 - k;
        const e = 1 - inv * inv * inv;
        st.pos = if (k >= 1) st.to else st.from + (st.to - st.from) * e;
    }
    const want: f32 = if (st.pressed or st.pos != st.to) 1 else 0;
    step_lens(st, now, want);
    // A finger holding the thumb part way redraws on its own moves, not every frame.
    if ((!st.dragged and st.pos != st.to) or st.lens != want) p.animating = true;
}

fn step_lens(st: *State, now: f64, want: f32) void {
    std.debug.assert(want >= 0);
    std.debug.assert(want <= 1);
    if (want != st.lens_want) {
        st.lens_want = want;
        st.lens_from = st.lens;
        st.lens_t0 = now;
    }
    if (st.lens == want) return;
    const k: f32 = @floatCast(std.math.clamp((now - st.lens_t0) / LENS_S, 0, 1));
    st.lens = if (k >= 1) want else st.lens_from + (want - st.lens_from) * k;
}

// The press and the drag (the paint loop captures the pointer on the press).
fn press(ctx: ?*anyopaque, x: f32, y: f32) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(!std.math.isNan(x));
    std.debug.assert(st.pos >= 0);
    if (!st.pressed) {
        st.* = .{
            .pos = st.pos,
            .from = st.pos,
            .to = st.to,
            .lens = st.lens,
            .lens_from = st.lens_from, // the lens keeps easing where it was headed
            .lens_t0 = st.lens_t0,
            .lens_want = st.lens_want,
            .pressed = true,
            .press_x = x,
            .press_y = y,
            .press_pos = st.pos,
            .restamp = true,
            .on_toggle = st.on_toggle,
            .ctx = st.ctx,
        };
        return;
    }
    const dx = x - st.press_x;
    if (@abs(dx) > DRAG_SLOP) st.dragged = true;
    // Judged where the finger is now: one that comes back counts again, and a drag across
    // keeps the side it is let go nearer to however far it wandered.
    st.away = !st.dragged and @abs(y - st.press_y) > AWAY;
    if (st.dragged) st.pos = std.math.clamp(st.press_pos + dx / (W - 2 * INSET - THUMB_W), 0, 1);
}

// A tap flips the value; a drag keeps the side the thumb was let go nearer to; a tap whose
// finger slid off lifts as a cancel, as UIKit's touch up outside. The app's handler flips
// its value and the next frames slide the thumb there.
fn release(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.pos >= 0);
    std.debug.assert(st.pos <= 1);
    if (!st.pressed) return;
    if (st.away) return cancel(ctx);
    const was_on = st.to >= 0.5;
    const want_on = if (st.dragged) st.pos >= 0.5 else !was_on;
    st.pressed = false;
    st.dragged = false;
    st.from = st.pos;
    st.restamp = true;
    if (want_on == was_on) return; // dragged back to where it was: it settles there
    if (st.on_toggle) |cb| cb(st.ctx);
}

// The touch was not the switch's after all (the system took it, or it became a scroll):
// it settles back where the value is, without a flip.
fn cancel(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.pos >= 0);
    std.debug.assert(st.pos <= 1);
    st.pressed = false;
    st.dragged = false;
    st.away = false;
    st.from = st.pos;
    st.restamp = true;
}

test "switch: a tap flips once, a drag keeps the nearer side" {
    var flips: u32 = 0;
    const Counter = struct {
        fn flip(ctx: ?*anyopaque) void {
            const n: *u32 = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
        }
    };
    var st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    try std.testing.expect(st.pressed);
    release(&st);
    try std.testing.expect(flips == 1);
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 110, 10); // a short drag right: under half way
    release(&st);
    try std.testing.expect(flips == 1); // back where it was
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 130, 10);
    try std.testing.expect(st.pos == 1);
    release(&st);
    try std.testing.expect(flips == 2);
    // A cancelled touch (a scroll took it, or the system) never flips, even dragged across.
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 130, 10);
    cancel(&st);
    try std.testing.expect(!st.pressed);
    release(&st);
    try std.testing.expect(flips == 2);
    // A tap let go well off up or down lifts without a flip.
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 101, 10 + AWAY + 1);
    release(&st);
    try std.testing.expect(!st.pressed);
    try std.testing.expect(flips == 2);
    // Off and back onto the switch before the lift: a tap again.
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 101, 10 + AWAY + 1);
    press(&st, 101, 12);
    release(&st);
    try std.testing.expect(flips == 3);
    // Off, then across: a drag, and its side is kept.
    st = State{ .pos = 0, .to = 0, .on_toggle = Counter.flip, .ctx = &flips };
    press(&st, 100, 10);
    press(&st, 101, 10 + AWAY + 1);
    press(&st, 130, 10 + AWAY + 1);
    release(&st);
    try std.testing.expect(flips == 4);
}
