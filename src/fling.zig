// Android's touch fling, as its own widgets have it: the release velocity from the last
// moments of the drag (VelocityTracker's default strategy for touch, a quadratic least squares
// fit), and the coast after it along OverScroller's spline, which decelerates the way every
// Android list does. Pure: times are seconds, distances points (Android's dp), and the caller
// owns the clock, so the numbers are tested against Android's off a device. Further down is the
// same for a finger on an iPhone, as UIScrollView has it.
const std = @import("std");
const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;

// VelocityTracker: how much of the drag counts, and when a still finger has stopped.
pub const HISTORY = 20; // samples kept per touch
const HORIZON_S: f64 = 0.1; // only the last 100 ms of samples count
const STOPPED_S: f64 = 0.04; // a pause this long means the finger stopped (ASSUME_POINTER_STOPPED)

// ViewConfiguration, in dp: below the minimum a release doesn't fling; the maximum caps it.
pub const MIN_VELOCITY: f32 = 50;
pub const MAX_VELOCITY: f32 = 8000;
const SCROLL_FRICTION: f64 = 0.015;

// OverScroller.SplineOverScroller.
const DECELERATION_RATE: f64 = @log(0.78) / @log(0.9);
const INFLEXION: f64 = 0.35;
const START_TENSION: f64 = 0.5;
const END_TENSION: f64 = 1.0;
const P1: f64 = START_TENSION * INFLEXION;
const P2: f64 = 1.0 - END_TENSION * (1.0 - INFLEXION);
const SAMPLES = 100;
// g (m/s^2) * inch/meter * pixels per inch * Android's look and feel tuning. In dp a pixel is a
// point at 160 per inch, and the fling's distance scales with the density, so points work as is.
const PHYSICAL_COEFF: f64 = 9.80665 * 39.37 * 160.0 * 0.84;

// The fraction of the distance covered at each of SAMPLES + 1 even steps of the duration,
// built the way OverScroller's static table is.
const SPLINE_POSITION: [SAMPLES + 1]f32 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [SAMPLES + 1]f32 = undefined;
    var x_min: f64 = 0;
    for (0..SAMPLES) |i| {
        const alpha: f64 = @as(f64, @floatFromInt(i)) / SAMPLES;
        var x_max: f64 = 1;
        var x: f64 = 0;
        var coef: f64 = 0;
        // Bisection: at most 60 halvings reach the tolerance in f64.
        for (0..60) |_| {
            x = x_min + (x_max - x_min) / 2;
            coef = 3 * x * (1 - x);
            const tx = coef * ((1 - x) * P1 + x * P2) + x * x * x;
            if (@abs(tx - alpha) < 1e-5) break;
            if (tx > alpha) x_max = x else x_min = x;
        }
        table[i] = @floatCast(coef * ((1 - x) * START_TENSION + x) + x * x * x);
    }
    table[SAMPLES] = 1;
    break :blk table;
};

comptime {
    std.debug.assert(SPLINE_POSITION[0] >= 0);
    std.debug.assert(SPLINE_POSITION[0] < 1e-4); // bisected, not exact
    std.debug.assert(SPLINE_POSITION[SAMPLES] == 1);
    for (1..SAMPLES + 1) |i| std.debug.assert(SPLINE_POSITION[i] >= SPLINE_POSITION[i - 1]);
}

// The last samples of one touch along both axes, oldest first.
pub const Tracker = struct {
    t: [HISTORY]f64 = undefined,
    x: [HISTORY]f32 = undefined,
    y: [HISTORY]f32 = undefined,
    len: u8 = 0,

    pub fn reset(self: *Tracker) void {
        self.len = 0;
    }

    // A finger position at time t. A sample after a pause starts the history over, and one
    // older than the horizon behind the newest drops out, as VelocityTracker's do.
    pub fn add(self: *Tracker, t: f64, x: f32, y: f32) void {
        std.debug.assert(self.len <= HISTORY);
        if (self.len > 0) {
            const last = self.t[self.len - 1];
            if (t < last) return; // out of order: Android's input never sends it
            if (t - last > STOPPED_S) self.len = 0;
        }
        var keep: usize = 0;
        while (keep < self.len and t - self.t[keep] > HORIZON_S) keep += 1;
        if (self.len == HISTORY and keep == 0) keep = 1; // full: the oldest goes
        const n = self.len - keep;
        std.mem.copyForwards(f64, self.t[0..n], self.t[keep..self.len]);
        std.mem.copyForwards(f32, self.x[0..n], self.x[keep..self.len]);
        std.mem.copyForwards(f32, self.y[0..n], self.y[keep..self.len]);
        self.t[n] = t;
        self.x[n] = x;
        self.y[n] = y;
        self.len = @intCast(n + 1);
        std.debug.assert(self.len <= HISTORY);
    }

    // The velocity at a release at time `up`, points per second; zero when the finger had
    // stopped before it lifted.
    pub fn velocity(self: *const Tracker, up: f64) [2]f32 {
        std.debug.assert(self.len <= HISTORY);
        if (self.len < 2) return .{ 0, 0 };
        const newest = self.t[self.len - 1];
        if (up - newest > STOPPED_S) return .{ 0, 0 };
        return .{
            lsq2_slope(self.t[0..self.len], self.x[0..self.len]),
            lsq2_slope(self.t[0..self.len], self.y[0..self.len]),
        };
    }
};

// The slope at the newest sample of the least squares quadratic through the samples (a line
// when there are only two), unweighted, as VelocityTracker's LSQ2 has it. Time is measured from
// the newest sample, so the slope at 0 is the fit's linear term.
fn lsq2_slope(ts: []const f64, ps: []const f32) f32 {
    std.debug.assert(ts.len == ps.len);
    std.debug.assert(ts.len >= 2);
    std.debug.assert(ts.len <= HISTORY);
    const t0 = ts[ts.len - 1];
    var s: [5]f64 = @splat(0); // sums of t^0..t^4
    var sp: [3]f64 = @splat(0); // sums of p*t^0..p*t^2
    for (ts, ps) |t_abs, p_f| {
        const t = t_abs - t0;
        const p: f64 = p_f;
        var tk: f64 = 1;
        for (0..5) |k| {
            s[k] += tk;
            if (k < 3) sp[k] += p * tk;
            tk *= t;
        }
    }
    if (ts.len >= 3) {
        // Normal equations for p = a + b t + c t^2, solved for b by Cramer's rule.
        const det = s[0] * (s[2] * s[4] - s[3] * s[3]) - s[1] * (s[1] * s[4] - s[2] * s[3]) +
            s[2] * (s[1] * s[3] - s[2] * s[2]);
        if (@abs(det) > 1e-18) {
            const det_b = s[0] * (sp[1] * s[4] - s[3] * sp[2]) -
                sp[0] * (s[1] * s[4] - s[2] * s[3]) +
                s[2] * (s[1] * sp[2] - sp[1] * s[2]);
            return @floatCast(det_b / det);
        }
    }
    // A line: two samples, or three a quadratic can't separate.
    const den = s[0] * s[2] - s[1] * s[1];
    if (@abs(den) < 1e-18) return 0;
    return @floatCast((s[0] * sp[1] - s[1] * sp[0]) / den);
}

// What of a drag a frame scrolls: no more than a finger at its pace moves in that frame, `usual`
// points, and a share of what earlier frames held back.
const CATCH_UP_SLACK: f32 = 1.25;
const CATCH_UP_SHARE: f32 = 0.3;
const CATCH_UP_REST: f32 = 4; // points, given back at once

pub fn catch_up(wanted: f32, held: f32, usual: f32) struct { delta: f32, held: f32 } {
    std.debug.assert(!std.math.isNan(wanted));
    std.debug.assert(usual >= 0);
    const share = if (@abs(held) < CATCH_UP_REST) held else held * CATCH_UP_SHARE;
    const most = usual * CATCH_UP_SLACK + 1;
    const now = std.math.clamp(wanted, -most, most);
    return .{ .delta = now + share, .held = (held - share) + (wanted - now) };
}

test "a drag told of late is spread over frames, and all of it arrives" {
    const first = catch_up(100, 0, 30);
    try std.testing.expectEqual(38.5, first.delta);
    var moved = first.delta;
    var held = first.held;
    var before = first.delta;
    for (0..20) |i| {
        const step = catch_up(if (i < 5) 30 else 0, held, 30);
        try std.testing.expect(step.delta <= 30 + 100 * CATCH_UP_SHARE);
        if (i >= 5) try std.testing.expect(step.delta <= @max(before, CATCH_UP_REST));
        before = step.delta;
        moved += step.delta;
        held = step.held;
    }
    try std.testing.expectEqual(0, held);
    try std.testing.expectApproxEqAbs(250, moved, 0.01);
    // A finger at its own pace is not held back.
    try std.testing.expectEqual(0, catch_up(-30, 0, 30).held);
}

// One coast: where it set off, how far and how long it runs, and when it began.
pub const Fling = struct {
    active: bool = false,
    law: enum { spline, decay, spring } = .spline,
    from: f32 = 0,
    distance: f32 = 0, // signed, in the direction of the velocity
    duration_s: f32 = 0,
    velocity: f32 = 0, // the spring's, as it set off
    t0: f64 = 0,
};

// The coast a release at `velocity` (points per second, signed) sets off at time `now`, from
// `from`; inactive when the release is too slow to fling.
pub fn start(from: f32, velocity: f32, now: f64) Fling {
    const v = std.math.clamp(velocity, -MAX_VELOCITY, MAX_VELOCITY);
    if (@abs(v) < MIN_VELOCITY) return .{};
    const l = @log(INFLEXION * @abs(v) / (SCROLL_FRICTION * PHYSICAL_COEFF));
    const decel_minus_one = DECELERATION_RATE - 1;
    const duration = @exp(l / decel_minus_one);
    const reach = @exp(DECELERATION_RATE / decel_minus_one * l);
    const distance = SCROLL_FRICTION * PHYSICAL_COEFF * reach;
    std.debug.assert(duration > 0);
    std.debug.assert(duration < 10); // seconds, even at the maximum velocity
    std.debug.assert(distance > 0);
    return .{
        .active = true,
        .from = from,
        .distance = @floatCast(if (v > 0) distance else -distance),
        .duration_s = @floatCast(duration),
        .t0 = now,
    };
}

pub const Step = struct {
    pos: f32,
    velocity: f32, // points per second at this moment, for the edge to absorb
    done: bool,
};

pub fn at(f: Fling, now: f64) Step {
    std.debug.assert(f.active);
    // Only a browser sets off the others, so an Android app is built without them.
    if (comptime !is_web and !builtin.is_test) return spline_at(f, now);
    return switch (f.law) {
        .spline => spline_at(f, now),
        .decay => decay_at(f, now),
        .spring => spring_at(f, now),
    };
}

// Where the coast is at time `now`, along OverScroller's spline.
fn spline_at(f: Fling, now: f64) Step {
    std.debug.assert(f.duration_s > 0);
    const t: f32 = @floatCast(@max(0, now - f.t0) / f.duration_s);
    const index: usize = @intFromFloat(@min(@as(f32, SAMPLES), @floor(t * SAMPLES)));
    if (index >= SAMPLES) return .{ .pos = f.from + f.distance, .velocity = 0, .done = true };
    const t_inf: f32 = @as(f32, @floatFromInt(index)) / SAMPLES;
    const t_sup: f32 = @as(f32, @floatFromInt(index + 1)) / SAMPLES;
    const d_inf = SPLINE_POSITION[index];
    const d_sup = SPLINE_POSITION[index + 1];
    const velocity_coef = (d_sup - d_inf) / (t_sup - t_inf);
    const distance_coef = d_inf + (t - t_inf) * velocity_coef;
    return .{
        .pos = f.from + distance_coef * f.distance,
        .velocity = velocity_coef * f.distance / f.duration_s,
        .done = false,
    };
}

// UIScrollView: the speed drops to 0.998 of itself each millisecond (DecelerationRate.normal),
// what is pulled past an end follows the finger ever less, and a spring that does not swing takes
// it back. Rates are per second.
const DECAY: f64 = -1000 * @log(0.998);
const SPRING: f64 = 10.95; // read off Safari's own list on an iPhone
const RUBBER: f32 = 0.55;
const REST_PT: f32 = 0.25; // less than a pixel left to go
const SPRING_MAX_S: f64 = 3;
// Safari's list came into its end at 11100: Android's maximum is not an iPhone's.
const MAX_DECAY_VELOCITY: f32 = 12000;

// The coast of a release at `velocity` on an iPhone, as `start` is Android's.
pub fn start_decay(from: f32, velocity: f32, now: f64) Fling {
    const v = std.math.clamp(velocity, -MAX_DECAY_VELOCITY, MAX_DECAY_VELOCITY);
    if (@abs(v) < MIN_VELOCITY) return .{};
    const distance: f32 = @floatCast(v / DECAY);
    std.debug.assert(@abs(distance) > REST_PT);
    return .{
        .active = true,
        .law = .decay,
        .from = from,
        .distance = distance,
        .duration_s = @floatCast(@log(@abs(distance) / REST_PT) / DECAY),
        .t0 = now,
    };
}

fn decay_at(f: Fling, now: f64) Step {
    const t = @max(0, now - f.t0);
    if (t >= f.duration_s) return .{ .pos = f.from + f.distance, .velocity = 0, .done = true };
    const left: f32 = @floatCast(@exp(-DECAY * t));
    return .{
        .pos = f.from + f.distance * (1 - left),
        .velocity = f.distance * @as(f32, @floatCast(DECAY)) * left,
        .done = false,
    };
}

// When a coast that `start_decay` set off runs into `end`, and no sooner than it set off.
pub fn end_time(f: Fling, end: f32) f64 {
    std.debug.assert(f.law == .decay);
    std.debug.assert(f.distance != 0);
    const left = (f.from + f.distance - end) / f.distance;
    if (left <= 0 or left >= 1) return f.t0;
    return f.t0 - @log(@as(f64, left)) / DECAY;
}

// From `from`, moving at `velocity`, back to `end`.
pub fn start_spring(from: f32, end: f32, velocity: f32, now: f64) Fling {
    std.debug.assert(!std.math.isNan(from));
    std.debug.assert(!std.math.isNan(velocity));
    return .{
        .active = true,
        .law = .spring,
        .from = from,
        .distance = end - from,
        .velocity = velocity,
        .t0 = now,
    };
}

fn spring_at(f: Fling, now: f64) Step {
    const t = @max(0, now - f.t0);
    const end = f.from + f.distance;
    const off: f64 = -f.distance;
    const push = f.velocity + SPRING * off;
    const decay = @exp(-SPRING * t);
    const pos: f32 = @floatCast((off + push * t) * decay);
    const velocity: f32 = @floatCast((push - SPRING * (off + push * t)) * decay);
    const rest: f32 = @floatCast(REST_PT * SPRING);
    if ((@abs(pos) < REST_PT and @abs(velocity) < rest) or t > SPRING_MAX_S) {
        return .{ .pos = end, .velocity = 0, .done = true };
    }
    return .{ .pos = end + pos, .velocity = velocity, .done = false };
}

fn past(pos: f32, max: f32) f32 {
    std.debug.assert(max >= 0);
    return pos - std.math.clamp(pos, 0, max);
}

// Where a scroll `len` points long goes from `pos` as the finger moves it by `delta`: past either
// end of 0 to `max` it lags behind the finger, and it never leaves by its whole length.
pub fn pull_rubber(pos: f32, delta: f32, max: f32, len: f32) f32 {
    std.debug.assert(len > 0);
    const over = std.math.clamp(past(pos, max), -len * 0.99, len * 0.99);
    // Back to where the finger is, on from there, and what shows of that.
    const finger = pos - past(pos, max) + over * len / (RUBBER * (len - @abs(over)));
    const want = finger + delta;
    const beyond = past(want, max);
    return want - beyond + beyond * len * RUBBER / (len + @abs(beyond) * RUBBER);
}

// What is left of the finger's speed there.
pub fn rubber_velocity(pos: f32, velocity: f32, max: f32, len: f32) f32 {
    std.debug.assert(len > 0);
    const over = past(pos, max);
    if (over == 0) return velocity;
    const share = 1 - @min(@abs(over) / len, 1);
    return velocity * RUBBER * share * share;
}

test "an iPhone's coast loses its speed as UIScrollView's does" {
    const f = start_decay(100, 1000, 5);
    try std.testing.expectApproxEqAbs(499.5, f.distance, 0.1);
    const second = at(f, 6);
    const share = std.math.pow(f32, 0.998, 1000);
    try std.testing.expectApproxEqRel(1000 * share, second.velocity, 0.001);
    try std.testing.expect(!second.done);
    const last = at(f, 5 + f.duration_s - 0.001);
    const end = at(f, 5 + f.duration_s);
    try std.testing.expect(end.done);
    try std.testing.expectApproxEqAbs(last.pos, end.pos, REST_PT * 1.01);
    try std.testing.expect(!start_decay(0, MIN_VELOCITY - 1, 0).active);
}

test "past an end the content lags behind the finger, and back it meets it again" {
    const out = pull_rubber(-0.0, -100, 1000, 700);
    try std.testing.expectApproxEqAbs(-100.0 * 700 * 0.55 / (700 + 55.0), out, 0.01);
    // In steps or at once, the same place.
    var steps: f32 = 0;
    for (0..10) |_| steps = pull_rubber(steps, -10, 1000, 700);
    try std.testing.expectApproxEqAbs(out, steps, 0.05);
    try std.testing.expectApproxEqAbs(5, pull_rubber(out, 105, 1000, 700), 0.05);
    try std.testing.expect(pull_rubber(1000, 1e6, 1000, 700) < 1700);
    try std.testing.expect(rubber_velocity(out, -500, 1000, 700) > -500 * RUBBER);
    try std.testing.expectEqual(-500, rubber_velocity(10, -500, 1000, 700));
}

test "the spring takes an end back without swinging past it" {
    const still = start_spring(-80, 0, 0, 1);
    try std.testing.expectEqual(-80, at(still, 1).pos);
    var before: f32 = -80;
    for (1..200) |i| {
        const step = at(still, 1 + @as(f64, @floatFromInt(i)) / 60);
        try std.testing.expect(step.pos >= before and step.pos <= 0);
        before = step.pos;
        if (step.done) break;
    } else return error.NeverRests;
    try std.testing.expectEqual(0, before);
    // Run into the end at speed, it goes on past it first.
    const hit = start_spring(1000, 1000, 3000, 0);
    try std.testing.expectApproxEqAbs(1100.79, at(hit, 1.0 / 10.95).pos, 0.05);
    try std.testing.expectApproxEqAbs(1048.55, at(hit, 0.25).pos, 0.05);
}

test "a coast meets the end at its own moment, between two frames" {
    const f = start_decay(100, -4000, 2);
    const t = end_time(f, 0);
    try std.testing.expectApproxEqAbs(0, at(f, t).pos, 0.01);
    try std.testing.expect(t > 2 and t < 2.1);
    // Already past the end as it sets off, or going away from it.
    try std.testing.expectEqual(2, end_time(f, 150));
    try std.testing.expectEqual(2, end_time(start_decay(100, 4000, 2), 50));
    // Stops short of it.
    try std.testing.expectEqual(2, end_time(start_decay(100, 1000, 2), 5000));
    const fastest = start_decay(0, 12000, 0).distance;
    try std.testing.expect(start_decay(0, 11900, 0).distance < fastest);
    try std.testing.expectEqual(fastest, start_decay(0, 12100, 0).distance);
}

// Reference values from OverScroller's own formulas run in Java's arithmetic (double for the
// distance and duration, the table in float), at density 1 so a pixel is a point.
test "a fling's duration and distance are OverScroller's" {
    const cases = [_]struct { v: f32, duration_ms: f32, distance: f32 }{
        .{ .v = 1000, .duration_ms = 555.18, .distance = 194.31 },
        .{ .v = 4000, .duration_ms = 1540.68, .distance = 2156.95 },
        .{ .v = 8000, .duration_ms = 2566.56, .distance = 7186.36 },
    };
    for (cases) |c| {
        const f = start(0, c.v, 0);
        try std.testing.expect(f.active);
        try std.testing.expectApproxEqRel(c.duration_ms, f.duration_s * 1000, 0.002);
        try std.testing.expectApproxEqRel(c.distance, f.distance, 0.002);
        const back = start(0, -c.v, 0);
        try std.testing.expectApproxEqRel(-c.distance, back.distance, 0.002);
    }
    // Past the maximum it flings as the maximum; under the minimum not at all.
    try std.testing.expectApproxEqRel(@as(f32, 7186.36), start(0, 20000, 0).distance, 0.002);
    try std.testing.expect(!start(0, 49, 0).active);
}

test "the coast follows the spline: fast at first, slower each step, ending on the distance" {
    const f = start(100, 4000, 10);
    const quarter = at(f, 10 + f.duration_s * 0.25);
    const half = at(f, 10 + f.duration_s * 0.5);
    // OverScroller's table: a quarter of the time covers 0.584 of the way, half 0.858.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5838), (quarter.pos - 100) / f.distance, 0.003);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8584), (half.pos - 100) / f.distance, 0.003);
    try std.testing.expect(quarter.velocity > half.velocity);
    // The release speed and the spline's first step agree to within the table's resolution.
    try std.testing.expectApproxEqRel(@as(f32, 4000), at(f, 10).velocity, 0.01);
    const end = at(f, 10 + f.duration_s + 0.001);
    try std.testing.expect(end.done);
    try std.testing.expectEqual(100 + f.distance, end.pos);
}

test "the tracker reads a steady drag's speed, and none from a finger that stopped" {
    var tr: Tracker = .{};
    // 60 Hz move samples, the finger going down at 2000 pt/s.
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / 120.0;
        tr.add(t, 5, @floatCast(t * 2000));
    }
    try std.testing.expect(tr.len <= HISTORY);
    const last = 29.0 / 120.0;
    const v = tr.velocity(last + 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0), v[0], 0.5);
    try std.testing.expectApproxEqRel(@as(f32, 2000), v[1], 0.001);
    // Lifted 50 ms after the last move: it had stopped.
    try std.testing.expectEqual([2]f32{ 0, 0 }, tr.velocity(last + 0.05));
    // A slowing drag reads its speed at the end, not its average.
    tr.reset();
    i = 0;
    while (i < 10) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / 100.0;
        tr.add(t, 0, @floatCast(3000 * t - 10000 * t * t)); // speed 3000 - 20000 t
    }
    const slow = tr.velocity(0.09);
    try std.testing.expectApproxEqRel(@as(f32, 3000 - 20000 * 0.09), slow[1], 0.01);
}

test "the tracker keeps at most 100 ms and starts over after a pause" {
    var tr: Tracker = .{};
    tr.add(0, 0, 0);
    tr.add(0.01, 0, 10);
    tr.add(0.2, 0, 20); // 190 ms later: a stop, the history starts over
    try std.testing.expectEqual(@as(u8, 1), tr.len);
    try std.testing.expectEqual([2]f32{ 0, 0 }, tr.velocity(0.2));
    var i: usize = 1;
    while (i <= 40) : (i += 1) tr.add(0.2 + @as(f64, @floatFromInt(i)) * 0.008, 0, 0);
    try std.testing.expect(tr.len <= HISTORY);
    try std.testing.expect(tr.t[tr.len - 1] - tr.t[0] <= HORIZON_S + 1e-9);
}

// Android 12's stretch at a scroll's end, as EdgeEffect has it: pulling past the end stretches
// the content toward it, and letting go (or a fling that runs into the end) springs it back.
// `distance` is the pull as a fraction of the scroll's length along the axis, signed: negative
// at the start, positive at the end, never past 1 either way.
pub const Edge = struct {
    distance: f32 = 0,
    receding: bool = false,
    // The spring, in points along the axis: where it set off, how fast, and when.
    from: f32 = 0,
    velocity: f32 = 0,
    t0: f64 = 0,

    // EdgeEffect's spring, underdamped, and the stretch intensities.
    const NATURAL_FREQUENCY: f64 = 24.657;
    const DAMPING_RATIO: f64 = 0.98;
    const ABSORB_VELOCITY: f32 = 13; // ON_ABSORB_VELOCITY_ADJUSTMENT
    const VELOCITY_REST: f64 = 0.01;
    const VALUE_REST: f64 = 0.001;
    const LINEAR_INTENSITY: f32 = 0.016;
    const EXP_INTENSITY: f32 = 0.016;
    const EXP_REACH: f32 = 0.33; // SCROLL_DIST_AFFECTED_BY_EXP_STRETCH

    pub fn active(self: Edge) bool {
        return self.distance != 0 or self.receding;
    }

    // A drag of `delta` points past the end (or back from it), on a scroll `len` points long.
    // Returns the part of the delta the stretch took; the rest moves the content.
    pub fn pull(self: *Edge, delta: f32, len: f32) f32 {
        std.debug.assert(len > 0);
        std.debug.assert(@abs(self.distance) <= 1);
        self.receding = false;
        const before = self.distance;
        var after = before + delta / len;
        // Back from a stretch, it unwinds to rest first; it never crosses to the other end.
        if (before < 0) after = @min(after, 0);
        if (before > 0) after = @max(after, 0);
        after = std.math.clamp(after, -1, 1);
        self.distance = after;
        return (after - before) * len;
    }

    // The finger let go of a stretch: it springs back from where it is.
    pub fn release(self: *Edge, len: f32, now: f64) void {
        std.debug.assert(len > 0);
        if (self.distance == 0 or self.receding) return;
        self.recede(self.distance * len, 0, now);
    }

    // A fling ran into the end at `v` points per second (signed toward that end).
    pub fn absorb(self: *Edge, v: f32, now: f64) void {
        self.recede(0, v * ABSORB_VELOCITY, now); // from the end itself, where the coast stopped
    }

    fn recede(self: *Edge, from: f32, velocity: f32, now: f64) void {
        self.receding = true;
        self.from = from;
        self.velocity = velocity;
        self.t0 = now;
    }

    // Advances the spring to `now`; the stretch rests at 0 once the spring has settled.
    pub fn step(self: *Edge, len: f32, now: f64) void {
        std.debug.assert(len > 0);
        if (!self.receding) return;
        const t = @max(0, now - self.t0);
        const wn = NATURAL_FREQUENCY;
        const z = DAMPING_RATIO;
        const wd = wn * @sqrt(1 - z * z);
        const a: f64 = self.from;
        const bc = (z * wn * a + self.velocity) / wd;
        const decay = @exp(-z * wn * t);
        const disp = decay * (a * @cos(wd * t) + bc * @sin(wd * t));
        const cos_k = bc * wd - z * wn * a;
        const sin_k = a * wd + z * wn * bc;
        const vel = decay * (cos_k * @cos(wd * t) - sin_k * @sin(wd * t));
        // At rest, or past it (an underdamped spring crosses 0 once): the stretch is gone.
        const sign: f64 = if (a != 0) std.math.sign(a) else std.math.sign(self.velocity);
        const crossed = t > 0 and disp * sign < 0;
        const settled = @abs(vel) < VELOCITY_REST * len and @abs(disp) < VALUE_REST * len;
        if (crossed or settled or t > 2) {
            self.distance = 0;
            self.receding = false;
            return;
        }
        self.distance = @floatCast(std.math.clamp(disp / len, -1, 1));
    }

    // How far the content stretches, as a fraction of the scroll's length (dampStretchVector).
    pub fn stretch(self: Edge) f32 {
        const over = @abs(self.distance);
        const linear = LINEAR_INTENSITY * over;
        const exp = EXP_INTENSITY * (1 - @exp(-over * (std.math.e / EXP_REACH)));
        return linear + exp;
    }
};

test "a pull past the end stretches, unwinds before the content moves back, and never past 1" {
    var e: Edge = .{};
    try std.testing.expectEqual(@as(f32, 100), e.pull(100, 1000));
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), e.distance, 1e-6);
    // Back the other way: the stretch takes it until it is at rest, the rest is left over.
    try std.testing.expectApproxEqAbs(@as(f32, -100), e.pull(-300, 1000), 1e-3);
    try std.testing.expectEqual(@as(f32, 0), e.distance);
    _ = e.pull(5000, 1000);
    try std.testing.expectEqual(@as(f32, 1), e.distance);
    // EdgeEffect's intensity at a full pull: 0.016 + 0.016 * (1 - e^(-e / 0.33)).
    try std.testing.expectApproxEqAbs(@as(f32, 0.031996), e.stretch(), 1e-5);
}

test "let go, the stretch springs back to rest; a fling into the end stretches then settles" {
    var e: Edge = .{};
    _ = e.pull(200, 1000);
    e.release(1000, 1);
    e.step(1000, 1.05);
    try std.testing.expect(e.distance > 0 and e.distance < 0.2);
    e.step(1000, 1.6);
    try std.testing.expect(!e.active());
    var f: Edge = .{};
    f.absorb(3000, 0);
    f.step(1000, 0.02);
    try std.testing.expect(f.distance > 0);
    f.step(1000, 2.5);
    try std.testing.expect(!f.active());
}
