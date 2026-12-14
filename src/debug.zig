// Development-only UI debugging. Two tools over the laid-out node tree:
//   - a self-describing overlay (a border per node, optionally each node's x,y,w,h printed
//     on it), so a single screenshot carries its own measurements;
//   - a layout dump to the log (one JSON line per node), so geometry can be checked as
//     numbers instead of eyeballed pixels.
//
// Compiled only in Debug builds; a release build (ReleaseSmall) strips every byte. Toggled
// live, no rebuild:
//   Android:  adb shell setprop debug.zigui "boxes labels"   // or "dump", "all", "off"
//   desktop:  ZIGUI_DEBUG="boxes labels" ./app
// `dump` is a one-shot: it covers every region of the next frame (body, overlay, hud) once
// each time the toggle string changes, so re-arm it by setting a different value first
// (e.g. "off" then "dump"). Adding `input` also dumps the frame after every click or key,
// which is the only way to re-arm on desktop, where the environment never changes.
// `semantics` collects the screen-reader tree even with no screen reader running, outlines
// each element with its role and label, and dumps it (plus lint warnings) like `dump`.
const std = @import("std");
const builtin = @import("builtin");

const is_android = builtin.abi == .android;

// The overlay, dumps and lint: in Debug builds, and in any build made with -Ddev_tools (an iOS
// simulator build is never Debug).
pub const tools = builtin.mode == .debug or @import("zigui_options").dev_tools;

pub const Mode = struct {
    boxes: bool = false,
    labels: bool = false,
    dump: bool = false,
    // The semantics tree: collected even with no screen reader running, outlined on screen,
    // and dumped to the log once per toggle change (or input, with `input`).
    semantics: bool = false,
};

var semantics_dump_pending: bool = false;

pub inline fn semantics_on() bool {
    if (comptime !tools) return false;
    return mode.semantics;
}

// True once per armed dump; the frame's end consumes it.
pub fn semantics_dump_due() bool {
    if (comptime !tools) return false;
    defer semantics_dump_pending = false;
    return semantics_dump_pending and mode.semantics;
}

pub var mode: Mode = .{};

var prev: [96]u8 = undefined;
var prev_len: usize = 0;
// The frame clock when a dump was armed; the regions of that same frame all dump.
var dump_at: f64 = -1;
// Clicks and keys seen, and how many had been seen at the last dump.
var inputs: u32 = 0;
var inputs_dumped: u32 = 0;

// Called by the input dispatch for every press and key.
pub fn note_input() void {
    if (comptime !tools) return;
    inputs +%= 1;
}

pub inline fn overlay_on() bool {
    if (comptime !tools) return false;
    return mode.boxes or mode.labels;
}

pub inline fn any_on() bool {
    if (comptime !tools) return false;
    return mode.boxes or mode.labels or mode.dump;
}

// Read the platform toggle (cheap) and apply it. Call once per region render, with the
// frame clock (null outside a running window).
pub fn poll(now: ?f64) void {
    if (comptime !tools) return;
    var buf: [96]u8 = undefined;
    const raw = read(&buf);
    const changed = !std.mem.eql(u8, raw, prev[0..prev_len]);
    apply(raw, changed);
    // A click or key since the last dump re-arms it.
    if (inputs != inputs_dumped and has(raw, "input")) {
        mode.dump = true;
        semantics_dump_pending = mode.semantics;
        inputs_dumped = inputs;
    }
    if (now) |t| {
        if (mode.dump) {
            dump_at = t;
        } else if (t == dump_at and (has(raw, "dump") or has(raw, "all") or has(raw, "input"))) {
            mode.dump = true;
        }
    }
    prev_len = @min(raw.len, prev.len);
    @memcpy(prev[0..prev_len], raw[0..prev_len]);
}

fn apply(raw: []const u8, changed: bool) void {
    if (has(raw, "off")) {
        mode = .{};
        semantics_dump_pending = false;
        return;
    }
    const all = has(raw, "all");
    mode.boxes = all or has(raw, "box");
    mode.labels = all or has(raw, "label");
    // dump only on the rising edge of the toggle string, else it spams every frame.
    mode.dump = changed and (all or has(raw, "dump"));
    mode.semantics = has(raw, "semantics");
    if (changed and mode.semantics) semantics_dump_pending = true;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

// The press script (docs/debugging.md): ZIGUI_PRESS, or debug.zigui.press on Android. Labels
// separated by '|', each activated in turn through the semantics tree.
pub fn press_script(buf: []u8) []const u8 {
    if (comptime !tools) return "";
    std.debug.assert(buf.len >= 92);
    if (comptime is_android) {
        const n = __system_property_get("debug.zigui.press", @ptrCast(buf.ptr));
        return if (n <= 0) "" else buf[0..@intCast(n)];
    }
    std.debug.assert(buf.len == SCRIPT_MAX);
    if (scripts_refused()) return "";
    return env_var(buf, "ZIGUI_PRESS");
}

// A script longer than its room is not run, and then neither script is: a cut script does
// its first steps and stops, and a press script that goes on without the typing it was
// written with presses things the typing was meant to set up first. Said once in the log.
var scripts_checked = false;
var scripts_over = false;

// The room both scripts have: the size of the buffers their callers hold.
pub const SCRIPT_MAX = 256;

fn scripts_refused() bool {
    const room: usize = SCRIPT_MAX;
    if (comptime is_android) return false; // a property cannot be longer than its own limit
    if (scripts_checked) return scripts_over;
    scripts_checked = true;
    inline for (.{ "ZIGUI_PRESS", "ZIGUI_TYPE" }) |name| {
        const len = env_len(name);
        if (over_room(len, room)) {
            scripts_over = true;
            std.log.scoped(.zigui_debug).err(
                "{s} is {d} bytes, over the {d} a script may be: no press or type script is run",
                .{ name, len, room },
            );
        }
    }
    return scripts_over;
}

fn over_room(len: usize, room: usize) bool {
    return len > room;
}

test "a script fits its room up to the last byte" {
    try std.testing.expect(!over_room(0, 256));
    try std.testing.expect(!over_room(256, 256));
    try std.testing.expect(over_room(257, 256));
}

// How long an environment variable's value is as UTF-8, whole, however long. 0 when unset.
fn env_len(name: [*:0]const u8) usize {
    if (comptime builtin.os.tag == .windows) return env_len_windows(name);
    if (comptime builtin.link_libc) {
        return std.mem.span(std.c.getenv(name) orelse return 0).len;
    }
    return 0;
}

fn env_len_windows(name: [*:0]const u8) usize {
    const ascii = std.mem.span(name);
    std.debug.assert(ascii.len > 0);
    std.debug.assert(ascii.len < ENV_NAME_MAX);
    var wide_name: [ENV_NAME_MAX:0]u16 = undefined;
    for (ascii, 0..) |c, i| wide_name[i] = c;
    wide_name[ascii.len] = 0;
    var wide: [ENV_WIDE_MAX]u16 = undefined;
    const n = GetEnvironmentVariableW(@ptrCast(&wide_name), &wide, ENV_WIDE_MAX);
    if (n == 0) return 0;
    // A value that does not fit reports the room it needs, in units: at least that many bytes.
    if (n >= ENV_WIDE_MAX) return n;
    var len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(wide[0..n]);
    // A unit that is no text stops the walk; what is left then counts three bytes a unit, the
    // most one can take, so a broken value is never judged shorter than it is.
    var units: usize = 0;
    while (it.nextCodepoint() catch null) |cp| {
        len += std.unicode.utf8CodepointSequenceLength(cp) catch 1;
        units += if (cp > 0xFFFF) 2 else 1;
    }
    std.debug.assert(units <= n);
    return len + (n - units) * 3;
}

// The type script (dev_type.zig): ZIGUI_TYPE, or debug.zigui.type on Android (an Android
// property holds at most 91 bytes).
pub fn type_script(buf: []u8) []const u8 {
    if (comptime !tools) return "";
    std.debug.assert(buf.len >= 92);
    std.debug.assert(buf.len == SCRIPT_MAX);
    if (scripts_refused()) return "";
    const out = setting(buf, "debug.zigui.type", "ZIGUI_TYPE");
    std.debug.assert(out.len <= buf.len);
    return out;
}

// The scroll script (dev_scroll.zig): ZIGUI_SCROLL, or debug.zigui.scroll on Android.
pub fn scroll_setting(buf: []u8) []const u8 {
    if (comptime !tools) return "";
    std.debug.assert(buf.len >= 92);
    const out = setting(buf, "debug.zigui.scroll", "ZIGUI_SCROLL");
    std.debug.assert(out.len <= buf.len);
    return out;
}

// Frame timing (frame_stats.zig): ZIGUI_FRAME_STATS, or debug.zigui.frame_stats on Android.
pub fn frame_stats_setting(buf: []u8) []const u8 {
    if (comptime !tools) return "";
    std.debug.assert(buf.len >= 92);
    const out = setting(buf, "debug.zigui.frame_stats", "ZIGUI_FRAME_STATS");
    std.debug.assert(out.len <= buf.len);
    return out;
}

// The first window's size in points, WxH: ZIGUI_WINDOW_SIZE, so a measured run has the same
// window every time. Null when unset or not two numbers from 100 to 16384.
pub fn window_size() ?[2]f32 {
    if (comptime !tools) return null;
    var buf: [92]u8 = undefined;
    const value = setting(&buf, "debug.zigui.window_size", "ZIGUI_WINDOW_SIZE");
    const raw = std.mem.trim(u8, value, " ");
    const x = std.mem.indexOfScalar(u8, raw, 'x') orelse return null;
    const w = std.fmt.parseInt(u16, raw[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u16, raw[x + 1 ..], 10) catch return null;
    if (w < 100 or h < 100 or w > 16384 or h > 16384) return null;
    std.debug.assert(x < raw.len);
    return .{ @floatFromInt(w), @floatFromInt(h) };
}

// The pause between typed keys: ZIGUI_TYPE_MS (debug.zigui.type_ms on Android), 80 ms by default.
pub fn type_interval_s() f64 {
    return ms_setting("debug.zigui.type_ms", "ZIGUI_TYPE_MS", 80, 10, 5000);
}

// The wait before the first key, after the press script if any: ZIGUI_TYPE_WAIT_MS
// (debug.zigui.type_wait_ms on Android), 1 s by default, time to focus the field by hand.
pub fn type_wait_s() f64 {
    return ms_setting("debug.zigui.type_wait_ms", "ZIGUI_TYPE_WAIT_MS", 1000, 0, 120000);
}

fn ms_setting(prop: [*:0]const u8, env: [*:0]const u8, default: u32, lo: u32, hi: u32) f64 {
    std.debug.assert(lo <= default and default <= hi);
    var b: [92]u8 = undefined;
    const raw = if (comptime tools) setting(&b, prop, env) else "";
    const ms = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " "), 10) catch default;
    const clamped = @min(@max(ms, lo), hi);
    std.debug.assert(clamped >= lo and clamped <= hi);
    return @as(f64, @floatFromInt(clamped)) / 1000;
}

// A dev setting: an Android system property, else an environment variable.
fn setting(buf: []u8, prop: [*:0]const u8, env: [*:0]const u8) []const u8 {
    std.debug.assert(buf.len >= 92);
    if (comptime is_android) {
        const n = __system_property_get(prop, @ptrCast(buf.ptr));
        return if (n <= 0) "" else buf[0..@intCast(n)];
    }
    return env_var(buf, env);
}

// An environment variable's value, cut to `buf`. Windows is asked itself: the C library's
// getenv finds nothing in a program that starts at Zig's own entry point.
fn env_var(buf: []u8, name: [*:0]const u8) []const u8 {
    if (comptime builtin.os.tag == .windows) return env_var_windows(buf, name);
    if (comptime builtin.link_libc) {
        const v = std.mem.span(std.c.getenv(name) orelse return "");
        const n = @min(v.len, buf.len);
        @memcpy(buf[0..n], v[0..n]);
        return buf[0..n];
    }
    return "";
}

const ENV_NAME_MAX = 48;
const ENV_WIDE_MAX = 1024;

extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, value: [*]u16, size: u32) callconv(.winapi) u32;

fn env_var_windows(buf: []u8, name: [*:0]const u8) []const u8 {
    const ascii = std.mem.span(name);
    std.debug.assert(ascii.len > 0 and ascii.len < ENV_NAME_MAX);
    var wide_name: [ENV_NAME_MAX:0]u16 = undefined;
    for (ascii, 0..) |c, i| wide_name[i] = c;
    wide_name[ascii.len] = 0;
    var wide: [ENV_WIDE_MAX]u16 = undefined;
    // The count leaves the terminator out; a value that doesn't fit reports the room it needs.
    const n = GetEnvironmentVariableW(@ptrCast(&wide_name), &wide, ENV_WIDE_MAX);
    if (n == 0 or n >= ENV_WIDE_MAX) return "";
    return utf8_from_wide(buf, wide[0..n]);
}

// `wide` as UTF-8 into `buf`, ending before the first unit that isn't text or doesn't fit.
fn utf8_from_wide(buf: []u8, wide: []const u16) []const u8 {
    var it = std.unicode.Utf16LeIterator.init(wide);
    var len: usize = 0;
    while (it.nextCodepoint() catch null) |cp| {
        var enc: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(cp, &enc) catch break;
        if (len + k > buf.len) break;
        @memcpy(buf[len..][0..k], enc[0..k]);
        len += k;
    }
    std.debug.assert(len <= buf.len);
    return buf[0..len];
}

test "a wide value becomes UTF-8, cut at a whole character when the room runs out" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Orders, 8 requests \u{b7} 2 folders|Send", utf8_from_wide(&buf, L("Orders, 8 requests \u{b7} 2 folders|Send")));
    try std.testing.expectEqualStrings("\u{1f600}", utf8_from_wide(&buf, L("\u{1f600}")));
    try std.testing.expectEqualStrings("a", utf8_from_wide(buf[0..2], L("a\u{b7}\u{b7}")));
    try std.testing.expectEqualStrings("", utf8_from_wide(buf[0..0], L("a")));
    try std.testing.expectEqualStrings("a", utf8_from_wide(&buf, &[_]u16{ 'a', 0xd800, 'b' }));
}

// Dump the semantics tree again at the next frame's end (a press script step landed).
pub fn arm_semantics_dump() void {
    if (comptime !tools) return;
    semantics_dump_pending = mode.semantics;
}

fn read(buf: []u8) []const u8 {
    if (comptime is_android) return read_prop(buf);
    return env_var(buf, "ZIGUI_DEBUG");
}

extern fn __system_property_get(name: [*:0]const u8, value: [*:0]u8) c_int;

fn read_prop(buf: []u8) []const u8 {
    if (buf.len < 92) return ""; // PROP_VALUE_MAX
    const n = __system_property_get("debug.zigui", @ptrCast(buf.ptr));
    if (n <= 0) return "";
    return buf[0..@intCast(n)];
}
