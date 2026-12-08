// Dev tools: the scroll script (docs/debugging.md). ZIGUI_SCROLL, or debug.zigui.scroll on
// Android, is "x y dy count": once the press and type scripts are done, and a second later, the
// pointer sits at x,y (points) and one wheel step of dy points arrives each frame, count times,
// the way a trackpad delivers a steady scroll. A negative dy scrolls the content up, toward its
// end.

const std = @import("std");
const debug = @import("debug.zig");
const paint = @import("window/paint.zig");

const log = std.log.scoped(.zigui_scroll);

const count_max = 100_000;
const wait_s: f64 = 1;

pub const Script = struct { x: f32, y: f32, dy: f32, count: u32 };

// "x y dy count"; null when malformed, so a typo scrolls nothing instead of somewhere else.
pub fn parse(text: []const u8) ?Script {
    var words = std.mem.tokenizeAny(u8, text, " ,");
    const x = std.fmt.parseFloat(f32, words.next() orelse return null) catch return null;
    const y = std.fmt.parseFloat(f32, words.next() orelse return null) catch return null;
    const dy = std.fmt.parseFloat(f32, words.next() orelse return null) catch return null;
    const count = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
    if (words.next() != null) return null;
    if (count == 0 or count > count_max) return null;
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(dy)) return null;
    std.debug.assert(count <= count_max);
    return .{ .x = x, .y = y, .dy = dy, .count = count };
}

// Run state: one app-wide script, read once.
var script: ?Script = null;
var loaded = false;
var sent: u32 = 0;
var start_s: f64 = -1;

// Start of a frame, before the views read the wheel: send the next step when one is due.
// `others_done` holds it back until the press and type scripts have finished.
pub fn step(pc: *paint.PaintContext, others_done: bool) void {
    if (comptime !debug.tools) return;
    if (!loaded) {
        loaded = true;
        var buf: [92]u8 = undefined;
        const raw = debug.scroll_setting(&buf);
        script = parse(raw);
        if (raw.len > 0 and script == null) log.info("scroll: \"{s}\" is not x y dy count", .{raw});
    }
    const s = script orelse return;
    if (sent >= s.count) return;
    if (!others_done) return;
    if (start_s < 0) start_s = pc.now_s + wait_s;
    if (pc.now_s < start_s) return pc.request_redraw_after(start_s - pc.now_s);
    if (sent == 0) log.info("scroll: {d} steps of {d} pt at {d},{d}", .{ s.count, s.dy, s.x, s.y });
    pc.on_mouse_moved(s.x, s.y);
    pc.on_scroll(0, s.dy);
    // The step lands in the frame it is sent in, so the next one needs a frame of its own, as a
    // trackpad's next event asks for one.
    pc.request_redraw_after(0);
    sent += 1;
    std.debug.assert(sent <= s.count);
    if (sent == s.count) log.info("scroll: done", .{});
}

const testing = std.testing;

test "the scroll script reads x y dy count and refuses anything else" {
    const s = parse("700 500 -20 400").?;
    try testing.expectEqual(@as(f32, 700), s.x);
    try testing.expectEqual(@as(f32, -20), s.dy);
    try testing.expectEqual(@as(u32, 400), s.count);
    try testing.expectEqual(@as(?Script, null), parse("700 500 -20"));
    try testing.expectEqual(@as(?Script, null), parse("700 500 -20 0"));
    try testing.expectEqual(@as(?Script, null), parse("700 500 -20 4 9"));
    try testing.expectEqual(@as(?Script, null), parse("a b c d"));
}
