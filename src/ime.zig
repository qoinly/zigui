// The text control the platform's input method serves, and the text it is composing there. One
// control has the keyboard at a time, so one state serves every window.
const std = @import("std");
const custom_shell = @import("custom_shell.zig");

pub const Spot = struct {
    id: usize, // the control; a new one ends the old one's composition
    rect: [4]f32, // where composed text starts, in window points
    // Puts text into the control at once. False when it has to come as keys instead.
    insert: ?*const fn (id: usize, text: []const u8) bool = null,
};

// What a built frame did to the spot: `switched` covers it going away too.
pub const Change = enum { none, moved, switched };

const PREEDIT_MAX = 4096;

var g_next: ?Spot = null; // from the frame being built
var g_spot: ?Spot = null;
var g_window: usize = 0; // the window g_spot is in, 0 without one
var g_preedit: [PREEDIT_MAX]u8 = undefined;
var g_preedit_len: usize = 0;

pub fn publish(next: Spot) void {
    std.debug.assert(next.id != 0);
    std.debug.assert(next.rect[2] >= 0 and next.rect[3] >= 0);
    g_next = next;
}

// Takes the spot of the frame just built for `window`. A tick that draws nothing must not come
// here: it has no spot to give, and the composition would end. A window without the keyboard
// only gives up a spot of its own.
pub fn end_frame(window: usize, has_keyboard: bool) Change {
    std.debug.assert(window != 0);
    const next = if (has_keyboard) g_next else null;
    g_next = null;
    if (!has_keyboard and window != g_window) return .none;
    const prev = g_spot;
    const stays = window == g_window;
    g_spot = next;
    g_window = if (next == null) 0 else window;
    const a = prev orelse return if (next == null) .none else .switched;
    if (next) |b| if (stays and a.id == b.id) {
        return if (std.meta.eql(a.rect, b.rect)) .none else .moved;
    };
    g_preedit_len = 0;
    return .switched;
}

// Whether a built frame can change anything: with no control focused there is nothing to do.
pub fn idle() bool {
    std.debug.assert((g_spot == null) == (g_window == 0));
    return g_next == null and g_spot == null;
}

// The window closed or lost the keyboard: its next frame with a spot starts afresh.
pub fn release(window: usize) void {
    std.debug.assert(window != 0);
    if (window != g_window) return;
    g_spot = null;
    g_window = 0;
    g_preedit_len = 0;
}

pub fn spot_in(window: usize) ?Spot {
    std.debug.assert(window != 0);
    std.debug.assert((g_spot == null) == (g_window == 0));
    return if (window == g_window) g_spot else null;
}

// Longer text is cut at a whole character.
pub fn set_preedit(text: []const u8) void {
    const keep = custom_shell.whole_chars(text[0..@min(text.len, PREEDIT_MAX)]);
    std.debug.assert(keep <= PREEDIT_MAX);
    @memcpy(g_preedit[0..keep], text[0..keep]);
    g_preedit_len = keep;
}

pub fn preedit() []const u8 {
    std.debug.assert(g_preedit_len <= PREEDIT_MAX);
    return g_preedit[0..g_preedit_len];
}

// The composed text for control `id`: empty for every other one.
pub fn preedit_for(id: usize) []const u8 {
    std.debug.assert(id != 0);
    const spot = g_spot orelse return "";
    return if (spot.id == id) preedit() else "";
}

// Text from the input method goes straight into the control, whole and before anything that comes
// after it: a press moves the caret or the focus at once, and an app acts on a Cmd key before its
// text area has drawn. False when it has to come as keys, see next_key: a single character with
// nothing composed is typing, for shortcuts and for pairing brackets.
pub fn insert(text: []const u8) bool {
    if (text.len == 0) return true;
    const spot = g_spot orelse return false;
    const into = spot.insert orelse return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| if ((c < ' ' and c != '\n' and c != '\t') or c == 127) return false;
    const one = text.len == std.unicode.utf8ByteSequenceLength(text[0]) catch 0;
    if (one and g_preedit_len == 0) return false;
    return into(spot.id, text);
}

// Takes the next key off committed text: newline and tab as those keys, any other control
// character and broken UTF-8 skipped.
pub fn next_key(comptime KeyEvent: type, text: *[]const u8) ?KeyEvent {
    while (text.len > 0) {
        const bytes = text.*;
        text.* = bytes[1..]; // every turn takes a byte, so the text bounds the loop
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch continue;
        if (len > bytes.len) continue;
        const ch = std.unicode.utf8Decode(bytes[0..len]) catch continue;
        text.* = bytes[len..];
        switch (ch) {
            '\n', '\r' => return .{ .code = .enter },
            '\t' => return .{ .code = .tab },
            0...8, 11, 12, 14...31, 127 => {},
            else => return .{ .code = .char, .ch = ch },
        }
    }
    return null;
}

const here: Spot = .{ .id = 7, .rect = .{ 1, 2, 1, 16 } };

fn reset_for_test() void {
    g_next = null;
    g_spot = null;
    g_window = 0;
    g_preedit_len = 0;
}

test "a spot lasts between frames, and a frame without one ends the composition" {
    defer reset_for_test();
    try std.testing.expect(idle());
    publish(here);
    try std.testing.expectEqual(Change.switched, end_frame(1, true));
    set_preedit("ni");
    try std.testing.expectEqualStrings("ni", preedit_for(here.id));
    try std.testing.expectEqualStrings("", preedit_for(8));
    publish(here);
    try std.testing.expectEqual(Change.none, end_frame(1, true));
    publish(.{ .id = here.id, .rect = .{ 9, 2, 1, 16 } });
    try std.testing.expectEqual(Change.moved, end_frame(1, true));
    try std.testing.expectEqualStrings("ni", preedit_for(here.id));
    try std.testing.expectEqual(Change.switched, end_frame(1, true));
    try std.testing.expectEqualStrings("", preedit());
    try std.testing.expect(idle());
}

test "focus moving to another control ends the composition" {
    defer reset_for_test();
    publish(here);
    _ = end_frame(1, true);
    set_preedit("ni");
    publish(.{ .id = 8, .rect = here.rect });
    try std.testing.expectEqual(Change.switched, end_frame(1, true));
    try std.testing.expectEqualStrings("", preedit());
}

test "a window without the keyboard neither takes nor ends another window's spot" {
    defer reset_for_test();
    publish(here);
    _ = end_frame(1, true);
    set_preedit("ni");
    publish(.{ .id = 8, .rect = here.rect });
    try std.testing.expectEqual(Change.none, end_frame(2, false));
    try std.testing.expectEqualStrings("ni", preedit_for(here.id));
    try std.testing.expect(spot_in(1) != null);
    try std.testing.expect(spot_in(2) == null);
    // Its own spot goes once it has lost the keyboard, and so does a closed window's.
    publish(here);
    try std.testing.expectEqual(Change.switched, end_frame(1, false));
    try std.testing.expect(spot_in(1) == null);
    publish(here);
    _ = end_frame(1, true);
    release(2);
    try std.testing.expect(spot_in(1) != null);
    release(1);
    try std.testing.expect(idle());
}

test "a long composition is cut at a whole character" {
    defer reset_for_test();
    var text: [PREEDIT_MAX + 2]u8 = undefined;
    for (0..text.len / 3) |i| text[i * 3 ..][0..3].* = "\u{65e5}".*;
    set_preedit(&text);
    try std.testing.expectEqual(@as(usize, PREEDIT_MAX / 3 * 3), preedit().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preedit()));
}

test "a single character is a key unless it was composed, longer text goes straight in" {
    defer reset_for_test();
    const Control = struct {
        fn insert_all(_: usize, _: []const u8) bool {
            return true;
        }
    };
    publish(.{ .id = here.id, .rect = here.rect, .insert = Control.insert_all });
    _ = end_frame(1, true);
    try std.testing.expect(!insert("("));
    try std.testing.expect(!insert("\u{ff08}"));
    try std.testing.expect(insert("()"));
    set_preedit("\u{c694}");
    try std.testing.expect(insert("\u{c694}"));
}

test "committed text comes out as keys, without control characters or broken bytes" {
    const KeyEvent = custom_shell.KeyEvent;
    var text: []const u8 = "a\x08\x1b\x7f\u{1F468}\u{200D}\xff\t\r\n\u{65e5}\xe6\x97";
    const want = [_]KeyEvent{
        .{ .code = .char, .ch = 'a' },
        .{ .code = .char, .ch = 0x1F468 },
        .{ .code = .char, .ch = 0x200D },
        .{ .code = .tab },
        .{ .code = .enter },
        .{ .code = .enter },
        .{ .code = .char, .ch = 0x65e5 },
    };
    for (want) |ev| try std.testing.expectEqual(ev, next_key(KeyEvent, &text).?);
    try std.testing.expectEqual(@as(?KeyEvent, null), next_key(KeyEvent, &text));
}
