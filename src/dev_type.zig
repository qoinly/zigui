// Dev tools: the type script (docs/debugging.md). ZIGUI_TYPE, or debug.zigui.type on Android, is
// typed into whatever has keyboard focus, one key per interval, through the platform's own text
// path (custom_shell.dev_inject_key), the way a person at the keyboard would: a focused native
// field edits through its editor, a multi-line editor gets key events. It starts once the press
// script (ZIGUI_PRESS) has finished, so a press can focus the field first.
//
// Syntax: the text as typed, with {enter} {tab} {backspace} {esc} {left} {right} {up} {down}
// for those keys, and {{ for a literal {. A brace that names no key is typed as written.
// {next} ends a part: typing stops there until the press script reaches its next {type} step,
// so a run can type, press something, and type on.

const std = @import("std");
const debug = @import("debug.zig");
const custom_shell = @import("custom_shell.zig");
const paint = @import("window/paint.zig");

const log = std.log.scoped(.zigui_type);

pub const KeyCode = custom_shell.KeyCode;
pub const Token = union(enum) { char: u21, key: KeyCode, pause };
const pause_name = "next";
pub const Step = struct { token: Token, end: usize };

const specials = [_]struct { name: []const u8, code: KeyCode }{
    .{ .name = "enter", .code = .enter },
    .{ .name = "tab", .code = .tab },
    .{ .name = "backspace", .code = .backspace },
    .{ .name = "esc", .code = .escape },
    .{ .name = "left", .code = .left },
    .{ .name = "right", .code = .right },
    .{ .name = "up", .code = .up },
    .{ .name = "down", .code = .down },
};

// The token at `pos` and where the next one starts; null at the end (or on invalid UTF-8, which
// ends the script rather than typing garbage).
pub fn next(text: []const u8, pos: usize) ?Step {
    std.debug.assert(pos <= text.len);
    if (pos == text.len) return null;
    if (text[pos] == '{') {
        const doubled = pos + 1 < text.len and text[pos + 1] == '{';
        if (doubled) return .{ .token = .{ .char = '{' }, .end = pos + 2 };
        if (std.mem.indexOfScalarPos(u8, text, pos, '}')) |close| {
            const name = text[pos + 1 .. close];
            if (std.mem.eql(u8, name, pause_name)) return .{ .token = .pause, .end = close + 1 };
            for (specials) |s| {
                if (!std.mem.eql(u8, s.name, name)) continue;
                return .{ .token = .{ .key = s.code }, .end = close + 1 };
            }
        }
    }
    const n = std.unicode.utf8ByteSequenceLength(text[pos]) catch return null;
    if (pos + n > text.len) return null;
    const cp = std.unicode.utf8Decode(text[pos .. pos + n]) catch return null;
    std.debug.assert(n >= 1 and n <= 4);
    return .{ .token = .{ .char = cp }, .end = pos + n };
}

pub fn event_of(t: Token) custom_shell.KeyEvent {
    const ev: custom_shell.KeyEvent = switch (t) {
        .char => |cp| if (cp == '\n') .{ .code = .enter } else .{ .code = .char, .ch = cp },
        .key => |k| .{ .code = k },
        .pause => unreachable, // a part's end is no key
    };
    std.debug.assert(ev.code != .char or ev.ch != 0 or t.char == 0);
    std.debug.assert(t != .key or ev.code == t.key);
    return ev;
}

// Run state: one app-wide script, read once.
var script_buf: [debug.SCRIPT_MAX]u8 = undefined;
var script: []const u8 = "";
var loaded = false;
var at: usize = 0;
var interval_s: f64 = 0.08;
var wait_s: f64 = 1; // before the first key, after the press script
var next_s: f64 = -1;
// A {next} was reached: the rest waits for the press script's next {type} step.
var held = false;
// The {type} step the held part was typed for: the rest goes on at another one.
var held_step: ?usize = null;

// Whether the type script has typed its last key (or has none): a press script's {type} step
// waits for it.
pub fn done() bool {
    std.debug.assert(at <= script.len);
    std.debug.assert(loaded or at == 0);
    return loaded and (held or at >= script.len);
}

// Whether a held part goes on at this frame: when the press script stands at a {type} step
// other than the one the part before it was typed for. The same step, still waiting on that
// part, is not a new one, and with no {type} step to stand at nothing goes on.
pub fn resumes(held_now: bool, typed_for: ?usize, step_now: ?usize) bool {
    const now = step_now orelse return false;
    if (!held_now) return false;
    return typed_for == null or typed_for.? != now;
}

// Start of a frame, before the views read the key queue: type the next key when it is due.
// `press_pending` holds typing back while a press script is still running.
pub fn step(pc: *paint.PaintContext, press_pending: bool, type_step: ?usize) void {
    if (comptime !debug.tools) return;
    if (!loaded) {
        loaded = true;
        script = debug.type_script(&script_buf);
        interval_s = debug.type_interval_s();
        wait_s = debug.type_wait_s();
        const ms: u32 = @intFromFloat(interval_s * 1000);
        if (script.len > 0) log.info("type: {d} bytes, a key every {d} ms", .{ script.len, ms });
    }
    if (resumes(held, held_step, type_step)) {
        held = false;
        next_s = -1;
    }
    if (at >= script.len or held) return;
    next_s = due_s(next_s, pc.now_s, press_pending, wait_s);
    if (next_s < 0) return;
    if (pc.now_s < next_s) return pc.request_redraw_after(next_s - pc.now_s);
    const s = next(script, at) orelse {
        log.info("type: stopped at byte {d} (not UTF-8)", .{at});
        at = script.len;
        return;
    };
    std.debug.assert(s.end > at and s.end <= script.len);
    if (s.token == .pause) {
        at = s.end;
        held = at < script.len;
        held_step = type_step;
        if (!held) {
            log.info("type: done", .{});
        } else if (type_step == null) {
            // Typed with no {type} step standing: only a later one can let the rest go on.
            const why = "the rest waits for a {type} step in the press script";
            log.info("type: part done, {s}", .{why});
        } else log.info("type: part done", .{});
        return pc.request_redraw();
    }
    custom_shell.dev_inject_key(event_of(s.token));
    if (at == 0) log.info("type: first key", .{});
    at = s.end;
    std.debug.assert(interval_s > 0);
    next_s = pc.now_s + interval_s;
    if (at >= script.len) log.info("type: done", .{});
    pc.request_redraw_after(interval_s);
}

// When the next key is due, or -1 while a press script runs. The wait before the first key
// starts when the presses end: a frame drawn before the press script loaded has already set it,
// and counted from launch it would run out mid-script, so the first key would beat the press
// focusing its field.
pub fn due_s(next_s_now: f64, now_s: f64, press_pending: bool, wait: f64) f64 {
    std.debug.assert(wait >= 0);
    std.debug.assert(now_s >= 0);
    if (press_pending) return -1;
    return if (next_s_now < 0) now_s + wait else next_s_now;
}

const testing = std.testing;

test "the first key waits from the end of the press script, not from launch" {
    var due = due_s(-1, 0.1, false, 1); // the first frame, before the press script loaded
    try testing.expectEqual(@as(f64, 1.1), due);
    due = due_s(due, 0.2, true, 1); // the presses run for seconds
    try testing.expectEqual(@as(f64, -1), due);
    due = due_s(due, 6.0, false, 1); // the last press focused the field
    try testing.expectEqual(@as(f64, 7.0), due);
    try testing.expectEqual(@as(f64, 7.0), due_s(due, 6.5, false, 1)); // a set time holds
}

test "a held part goes on at another type step, never at its own or with none" {
    try testing.expect(!resumes(true, 12, 12)); // its own step, still waiting on it
    try testing.expect(!resumes(true, 12, null)); // the press script is pressing
    try testing.expect(resumes(true, 12, 30)); // the next step, a press or none between
    try testing.expect(resumes(true, null, 30)); // typed before any step: the first one resumes it
    try testing.expect(!resumes(true, null, null)); // no press script at all
    try testing.expect(!resumes(false, 12, 30)); // nothing held
}

test "the type script reads text, named keys and a doubled brace" {
    const t = "a{enter}é{{x}{nope}{tab}";
    var p: usize = 0;
    var got: [16]Token = undefined;
    var n: usize = 0;
    while (next(t, p)) |s| : (n += 1) {
        got[n] = s.token;
        p = s.end;
    }
    const want = [_]Token{
        .{ .char = 'a' }, .{ .key = .enter }, .{ .char = 0xe9 }, .{ .char = '{' },
        .{ .char = 'x' }, .{ .char = '}' },   .{ .char = '{' },  .{ .char = 'n' },
        .{ .char = 'o' }, .{ .char = 'p' },   .{ .char = 'e' },  .{ .char = '}' },
        .{ .key = .tab },
    };
    try testing.expectEqual(want.len, n);
    for (want, got[0..n]) |w, g| try testing.expectEqualDeep(w, g);
    try testing.expectEqual(@as(?Step, null), next("\xff", 0)); // not UTF-8: stop
    try testing.expectEqual(Token.pause, next("ab{next}cd", 2).?.token);
    try testing.expectEqual(@as(usize, 8), next("ab{next}cd", 2).?.end);
}

test "a typed newline is the Enter key, everything else a character" {
    try testing.expectEqual(KeyCode.enter, event_of(.{ .char = '\n' }).code);
    const e = event_of(.{ .char = 'q' });
    try testing.expectEqual(KeyCode.char, e.code);
    try testing.expectEqual(@as(u21, 'q'), e.ch);
    try testing.expectEqual(KeyCode.backspace, event_of(.{ .key = .backspace }).code);
}
