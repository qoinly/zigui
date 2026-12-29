// Dev tools: frame timing (docs/debugging.md). With ZIGUI_FRAME_STATS set (debug.zigui.frame_stats
// on Android), every drawn frame records how long the views took to build and lay out, how long
// the backend took to encode and submit it, and the time since the frame before. On Metal the
// backend's wait for a free drawable is its own figure, apart from the encode. A summary of min,
// p50, p95, p99 and max goes to the log every N frames, when a burst of at least 10 frames is
// followed by half a second without one, and at exit. On Metal it also times each key the UI
// handles, from its arrival to the moment the first frame drawn after it reached the screen.
//
// The value is a list of words: a number from 10 to 4096 sets N (300 by default), and `each` logs
// one line per frame as well.

const std = @import("std");
const builtin = @import("builtin");
const debug = @import("debug.zig");
const web = @import("web.zig");

const log = std.log.scoped(.zigui_frames);

pub const window_frames_max = 4096;
pub const key_samples_max = 1024;
const window_frames_default = 300;
const window_frames_min = 10;
// A gap this long ends a burst: its frames get their summary before the next one starts, and it
// counts as idle time rather than as a frame interval.
const pause_ns: u64 = std.time.ns_per_s / 2;

const Settings = struct { on: bool, each: bool, window: u32 };

var settings: ?Settings = null;

// One window of samples, in microseconds. Main thread only.
var build_us: [window_frames_max]u32 = undefined;
var draw_us: [window_frames_max]u32 = undefined;
var wait_us: [window_frames_max]u32 = undefined;
var interval_us: [window_frames_max]u32 = undefined;
var key_us: [key_samples_max]u32 = undefined;
var frame_count: u32 = 0;
var interval_count: u32 = 0;
var key_count: u32 = 0;
var window_start_ns: u64 = 0;
var last_begin_ns: u64 = 0;
var last_end_ns: u64 = 0;
// The first frame's begin, so a frame line says when it ran.
var run_start_ns: u64 = 0;
// Keys that found no free watch, or arrived while an earlier one was still not on screen.
var key_untimed: u32 = 0;

// When the backend got its drawable this frame; 0 when it has no such wait.
var drawable_ns: u64 = 0;

// The arrival of the key waiting to be seen on screen; 0 when none waits. Every frame submitted
// meanwhile is watched, and the first one presented closes it: a frame the compositor skipped
// (two submitted within one refresh) never shows the key, the next one does.
var key_open_ns: u64 = 0;

pub fn on() bool {
    if (comptime !debug.tools) return false;
    if (settings == null) settings = read_settings();
    return settings.?.on;
}

fn read_settings() Settings {
    var buf: [92]u8 = undefined;
    const raw = debug.frame_stats_setting(&buf);
    std.debug.assert(raw.len <= buf.len);
    var out: Settings = .{ .on = raw.len > 0, .each = false, .window = window_frames_default };
    var words = std.mem.tokenizeAny(u8, raw, " ,|");
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "each")) out.each = true;
        const n = std.fmt.parseInt(u32, word, 10) catch continue;
        if (n >= window_frames_min) out.window = @min(n, window_frames_max);
    }
    std.debug.assert(out.window >= window_frames_min and out.window <= window_frames_max);
    if (out.on) {
        log.info("frames: a summary every {d} frames, times in ms", .{out.window});
        register_exit_summary();
    }
    return out;
}

extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;

fn register_exit_summary() void {
    const desktop_libc = builtin.link_libc and !builtin.abi.isAndroid() and
        builtin.os.tag != .ios and builtin.os.tag != .windows;
    if (comptime !desktop_libc) return;
    _ = atexit(&summary_at_exit);
}

fn summary_at_exit() callconv(.c) void {
    harvest_keys();
    if (frame_count > 0) flush();
}

// The clock Metal reports presents on (mach_absolute_time), so a key's arrival and its present
// compare directly. Elsewhere the monotonic clock.
const timespec = extern struct { tv_sec: isize, tv_nsec: isize };
extern "c" fn clock_gettime(clk: c_int, tp: *timespec) c_int;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) i32;

pub fn now_ns() u64 {
    if (comptime web.is_web) return @intFromFloat(web.now_ms() * std.time.ns_per_ms);
    if (builtin.os.tag == .windows) {
        var freq: i64 = 0;
        var count: i64 = 0;
        _ = QueryPerformanceFrequency(&freq);
        _ = QueryPerformanceCounter(&count);
        if (freq <= 0) return 0;
        const ticks: u128 = @intCast(@max(count, 0));
        return @intCast(ticks * std.time.ns_per_s / @as(u128, @intCast(freq)));
    }
    const clock_uptime_raw = 8;
    const clock_monotonic = 1;
    const darwin = builtin.os.tag == .macos or builtin.os.tag == .ios;
    var ts: timespec = undefined;
    _ = clock_gettime(if (darwin) clock_uptime_raw else clock_monotonic, &ts);
    std.debug.assert(ts.tv_sec >= 0);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

// Display-link ticks, drawn or not, and when they were last reported: an idle or hidden window
// should take next to none, and a frame count alone cannot show the empty ones.
var tick_count: u32 = 0;
var ticks_since_ns: u64 = 0;
const ticks_report_ns: u64 = 2 * std.time.ns_per_s;

// A tick of the paint loop. With `each`, every 2 s or more it logs how many came in between.
pub fn note_tick() void {
    comptime std.debug.assert(debug.tools);
    const now = now_ns();
    if (ticks_since_ns == 0) ticks_since_ns = now;
    tick_count +|= 1;
    const span_ns = now -| ticks_since_ns;
    if (span_ns < ticks_report_ns or !settings.?.each) return;
    const span_s = @as(f64, @floatFromInt(span_ns)) / std.time.ns_per_s;
    log.info("ticks: {d} in {d:.1} s", .{ tick_count, span_s });
    tick_count = 0;
    ticks_since_ns = now;
    std.debug.assert(tick_count == 0);
}

// A frame drawn: `begin` before its build, `built` once the views were laid out, `end` once the
// backend submitted it.
pub fn record(begin_ns: u64, built_ns: u64, end_ns: u64) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(begin_ns <= built_ns and built_ns <= end_ns);
    const s = settings.?;
    harvest_keys();
    // Saturating: a resize step paints inside a frame, so a frame can begin before the last ended.
    const idle = frame_count > 0 and begin_ns -| last_end_ns >= pause_ns;
    if ((idle and frame_count >= window_frames_min) or frame_count >= s.window) flush();
    if (frame_count == 0) window_start_ns = begin_ns;
    std.debug.assert(frame_count < window_frames_max);
    // The drawable wait is apart from the encode; a backend without one (or a frame that never
    // got one) counts it all as draw.
    const waited = drawable_ns >= built_ns and drawable_ns <= end_ns;
    const ready_ns = if (waited) drawable_ns else built_ns;
    drawable_ns = 0;
    build_us[frame_count] = micros(built_ns - begin_ns);
    wait_us[frame_count] = micros(ready_ns - built_ns);
    draw_us[frame_count] = micros(end_ns - ready_ns);
    if (frame_count > 0 and !idle) {
        interval_us[interval_count] = micros(begin_ns -| last_begin_ns);
        interval_count += 1;
    }
    frame_count += 1;
    if (run_start_ns == 0) run_start_ns = begin_ns;
    if (s.each) log.info("frame: at {d:.4} s build {d:.3} wait {d:.3} draw {d:.3} ms", .{
        @as(f64, @floatFromInt(begin_ns -| run_start_ns)) / std.time.ns_per_s,
        millis(build_us[frame_count - 1]),
        millis(wait_us[frame_count - 1]),
        millis(draw_us[frame_count - 1]),
    });
    last_begin_ns = begin_ns;
    last_end_ns = end_ns;
    std.debug.assert(interval_count < frame_count);
}

fn micros(ns: u64) u32 {
    return @intCast(@min(ns / std.time.ns_per_us, std.math.maxInt(u32)));
}

fn millis(us: u32) f64 {
    return @as(f64, @floatFromInt(us)) / 1000;
}

fn flush() void {
    std.debug.assert(frame_count > 0);
    std.debug.assert(frame_count <= window_frames_max);
    const span_ns = last_end_ns - window_start_ns;
    log.info("frames: {d} frames over {d:.2} s", .{
        frame_count,
        @as(f64, @floatFromInt(span_ns)) / std.time.ns_per_s,
    });
    summarize("build", build_us[0..frame_count]);
    summarize("wait", wait_us[0..frame_count]);
    summarize("draw", draw_us[0..frame_count]);
    summarize("interval", interval_us[0..interval_count]);
    summarize("key to present", key_us[0..key_count]);
    if (key_untimed > 0) log.info("frames: {d} keys not timed", .{key_untimed});
    if (atlases) |a| log.info("frames: atlas glyphs {d} px {d} tiles, color {d} px {d} tiles, " ++
        "{d} rebuilt", .{ a.glyph_px, a.glyph_tiles, a.color_px, a.color_tiles, take_rebuilds() });
    frame_count = 0;
    interval_count = 0;
    key_count = 0;
    key_untimed = 0;
}

// The atlases of the window drawn last (docs/rendering.md): each one's side in pixels and the
// tiles it holds. Two summaries in a row with the same tile counts and no rebuild cover frames
// that placed no tile.
pub const Atlases = struct {
    glyph_px: u32,
    glyph_tiles: u32,
    color_px: u32,
    color_tiles: u32,
};
var atlases: ?Atlases = null;
// Frames dropped for an atlas rebuild, in any window, since the last summary.
var rebuilds: u32 = 0;

pub fn note_atlases(a: Atlases) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(a.glyph_px > 0);
    std.debug.assert(a.color_px > 0);
    atlases = a;
}

pub fn note_rebuild() void {
    comptime std.debug.assert(debug.tools);
    rebuilds +|= 1;
    std.debug.assert(rebuilds > 0);
}

// The rebuilds since the last summary, which this call ends.
fn take_rebuilds() u32 {
    const n = rebuilds;
    rebuilds = 0;
    std.debug.assert(rebuilds == 0);
    return n;
}

pub const Summary = struct { count: u32, min: u32, p50: u32, p95: u32, p99: u32, max: u32 };

// Nearest rank on the sorted samples. Sorts in place: the window is spent once summarized.
pub fn summary_of(samples: []u32) Summary {
    std.debug.assert(samples.len > 0);
    std.debug.assert(samples.len <= window_frames_max);
    std.mem.sort(u32, samples, {}, std.sort.asc(u32));
    const n: u32 = @intCast(samples.len);
    return .{
        .count = n,
        .min = samples[0],
        .p50 = samples[rank(n, 50)],
        .p95 = samples[rank(n, 95)],
        .p99 = samples[rank(n, 99)],
        .max = samples[n - 1],
    };
}

fn rank(n: u32, percent: u32) u32 {
    std.debug.assert(n > 0);
    std.debug.assert(percent > 0 and percent <= 100);
    return (n * percent + 99) / 100 - 1;
}

fn summarize(comptime name: []const u8, samples: []u32) void {
    if (samples.len == 0) return;
    const s = summary_of(samples);
    log.info("frames: " ++ name ++ " n {d} min {d:.3} p50 {d:.3} p95 {d:.3} p99 {d:.3} " ++
        "max {d:.3}", .{
        s.count, millis(s.min), millis(s.p50), millis(s.p95), millis(s.p99), millis(s.max),
    });
}

// The backend holds a drawable to encode into: what came before was waiting, not drawing.
pub fn mark_drawable() void {
    comptime std.debug.assert(debug.tools);
    if (!on()) return;
    drawable_ns = now_ns();
    std.debug.assert(drawable_ns != 0);
}

// A key reached the UI. Only the first since the last one seen on screen is timed: the frame
// that shows it shows the ones behind it too.
pub fn note_key() void {
    if (comptime !debug.tools) return;
    if (!on()) return;
    // The last key's present may be back already: harvest it before deciding this one waits.
    harvest_keys();
    if (key_open_ns != 0) {
        key_untimed +|= 1;
        return;
    }
    key_open_ns = now_ns();
    std.debug.assert(key_open_ns != 0);
}

// The backend is about to submit a frame: the arrival of the key it may show, if one waits.
pub fn open_key() ?u64 {
    comptime std.debug.assert(debug.tools);
    return if (key_open_ns == 0) null else key_open_ns;
}

// A frame drawn after a key, waiting for the platform to report its present (on its own thread).
// The main thread moves a watch from free to waiting and from done to free; the present callback
// moves it from waiting to done.
const WatchState = enum(u8) { free, waiting, done };
const Watch = struct {
    state: std.atomic.Value(WatchState) = .init(.free),
    drawable: usize = 0,
    arrival_ns: u64 = 0,
    presented_ns: u64 = 0,
};
const watches_max = 8;
var watches: [watches_max]Watch = @splat(.{});

// False when every watch is taken (presents stopped coming back, e.g. a hidden window).
pub fn watch(drawable: usize, arrival_ns: u64) bool {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(drawable != 0);
    std.debug.assert(arrival_ns != 0);
    for (&watches) |*w| {
        if (w.state.load(.acquire) != .free) continue;
        w.drawable = drawable;
        w.arrival_ns = arrival_ns;
        w.presented_ns = 0;
        w.state.store(.waiting, .release);
        return true;
    }
    return false;
}

// Called on the platform's present thread. `presented_ns` is 0 for a frame never shown.
pub fn presented(drawable: usize, presented_ns: u64) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(drawable != 0);
    for (&watches) |*w| {
        if (w.state.load(.acquire) != .waiting) continue;
        if (w.drawable != drawable) continue;
        w.presented_ns = presented_ns;
        w.state.store(.done, .release);
        return;
    }
}

// The open key's first present among the watches done so far closes it. Presents come back in
// order, but the watches are not kept in order, so the earliest is looked for.
fn harvest_keys() void {
    var first_ns: u64 = std.math.maxInt(u64);
    for (&watches) |*w| {
        if (w.state.load(.acquire) != .done) continue;
        const shown = w.presented_ns != 0 and w.presented_ns >= w.arrival_ns;
        if (shown and w.arrival_ns == key_open_ns) first_ns = @min(first_ns, w.presented_ns);
        w.state.store(.free, .release);
    }
    if (first_ns == std.math.maxInt(u64)) return;
    std.debug.assert(key_open_ns != 0 and first_ns >= key_open_ns);
    const latency_us = micros(first_ns - key_open_ns);
    key_open_ns = 0;
    if (key_count >= key_samples_max) return;
    key_us[key_count] = latency_us;
    key_count += 1;
    if (settings.?.each) log.info("key: {d:.3} ms to present", .{millis(latency_us)});
}

const testing = std.testing;

test "the summary ranks samples by nearest rank" {
    var samples: [100]u32 = undefined;
    for (&samples, 0..) |*s, i| s.* = @intCast(100 - i);
    const s = summary_of(&samples);
    try testing.expectEqual(@as(u32, 100), s.count);
    try testing.expectEqual(@as(u32, 1), s.min);
    try testing.expectEqual(@as(u32, 50), s.p50);
    try testing.expectEqual(@as(u32, 95), s.p95);
    try testing.expectEqual(@as(u32, 99), s.p99);
    try testing.expectEqual(@as(u32, 100), s.max);
    var one = [_]u32{7};
    try testing.expectEqual(@as(u32, 7), summary_of(&one).p99);
}

test "a summary counts the atlas rebuilds since the one before it, whichever window they were in" {
    defer rebuilds = 0;
    note_rebuild();
    note_rebuild();
    note_rebuild();
    try testing.expectEqual(@as(u32, 3), take_rebuilds());
    try testing.expectEqual(@as(u32, 0), take_rebuilds());
    note_rebuild();
    try testing.expectEqual(@as(u32, 1), take_rebuilds());
}

test "a key is timed to the first frame after it that reached the screen" {
    settings = .{ .on = true, .each = false, .window = window_frames_default };
    defer settings = null;
    defer key_count = 0;
    key_open_ns = 1_000_000;
    try testing.expect(watch(0xa0, open_key().?));
    try testing.expect(watch(0xb0, open_key().?));
    try testing.expect(watch(0xc0, open_key().?));
    presented(0xa0, 0); // skipped by the compositor
    presented(0xc0, 9_000_000);
    presented(0xb0, 5_000_000);
    harvest_keys();
    try testing.expectEqual(@as(u32, 1), key_count);
    try testing.expectEqual(@as(u32, 4000), key_us[0]);
    try testing.expectEqual(@as(?u64, null), open_key());
    key_open_ns = 2_000_000;
    try testing.expect(watch(0xd0, open_key().?));
    presented(0xd0, 3_000_000);
    note_key(); // the present is back before the next frame: this key is timed too
    try testing.expectEqual(@as(u32, 2), key_count);
    try testing.expect(open_key() != null);
    key_open_ns = 0;
    for (&watches) |*w| try testing.expectEqual(WatchState.free, w.state.load(.acquire));
}
