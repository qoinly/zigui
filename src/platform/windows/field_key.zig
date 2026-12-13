// Which keys the native EDIT child hands to the app instead of acting on them. A single-line
// EDIT does nothing useful with Enter, Escape or Tab (it beeps), so those always go to the
// app; Up and Down go only while a completion popup asks for them.
const std = @import("std");

pub const FieldKey = enum { enter, shift_enter, escape, up, down, tab, shift_tab };

pub const VK_TAB = 0x09;
pub const VK_RETURN = 0x0D;
pub const VK_ESCAPE = 0x1B;
pub const VK_UP = 0x26;
pub const VK_DOWN = 0x28;

// `alt` with `ctrl` is AltGr on the layouts that have it: Windows reports it as both, and it
// types a character (Polish AltGr+A is a-ogonek), so it is never a chord.
pub const Held = struct { shift: bool = false, ctrl: bool = false, alt: bool = false };

// The special a key-down means, or null when the EDIT keeps the key. Ctrl+Tab is not Tab: it
// stays out of the form's way, as on Linux.
pub fn special(vk: usize, held: Held, intercept: bool) ?FieldKey {
    const shift = held.shift;
    if (vk == VK_TAB and held.ctrl) return null;
    return switch (vk) {
        VK_RETURN => if (shift) .shift_enter else .enter,
        VK_ESCAPE => .escape,
        VK_UP => if (intercept) .up else null,
        VK_DOWN => if (intercept) .down else null,
        VK_TAB => if (shift) .shift_tab else .tab,
        else => null,
    };
}

// Whether a WM_CHAR is the character half of a key the EDIT must not see: Enter (CR, or LF with
// Ctrl held), Escape and Tab, which a single-line EDIT answers with a beep; and the control
// characters of the chords handled here (Ctrl+A, Ctrl+Y, Ctrl+Z, Ctrl+Backspace), which a plain
// EDIT would otherwise beep at or, for Ctrl+Backspace, insert as an invisible DEL.
pub fn swallowed_char(unit: usize) bool {
    return switch (unit) {
        '\r', '\n', 0x1B, '\t' => true,
        CTRL_A, CTRL_Y, CTRL_Z, DEL => true,
        else => false,
    };
}

const CTRL_A = 0x01;
const CTRL_Y = 0x19;
const CTRL_Z = 0x1A;
const DEL = 0x7F;

pub const VK_BACK = 0x08;
pub const VK_LEFT = 0x25;
pub const VK_RIGHT = 0x27;
pub const VK_KEY_A = 0x41;
pub const VK_KEY_Y = 0x59;
pub const VK_KEY_Z = 0x5A;

// An editing chord the plain EDIT lacks or gets wrong, handled before the EDIT sees the key.
// The EDIT's own Ctrl+arrows ask its word-break procedure one question for both directions, so
// no answer steps both ways past a word that starts after URL punctuation: they are done here.
pub const Chord = enum {
    select_all,
    delete_word_back,
    undo,
    redo,
    word_left,
    word_right,
    extend_word_left,
    extend_word_right,
};

pub fn chord(vk: usize, held: Held) ?Chord {
    if (!held.ctrl or held.alt) return null;
    return switch (vk) {
        VK_KEY_A => if (held.shift) null else .select_all,
        VK_BACK => .delete_word_back,
        VK_KEY_Z => if (held.shift) .redo else .undo,
        VK_KEY_Y => .redo,
        VK_LEFT => if (held.shift) .extend_word_left else .word_left,
        VK_RIGHT => if (held.shift) .extend_word_right else .word_right,
        else => null,
    };
}

// Where a word stops in a field that mostly holds URLs: at spaces and at the URL's own
// punctuation, so Ctrl+arrows, Ctrl+Backspace and a double-click take a path segment or a query
// value rather than the whole URL.
pub fn word_delimiter(unit: u16) bool {
    return switch (unit) {
        ' ', '\t', '/', '?', '&', '=', '.', ':', '#' => true,
        else => false,
    };
}

// The start of the word left of `at`: back over delimiters, then over the word.
pub fn word_left(text: []const u16, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and word_delimiter(text[i - 1])) i -= 1;
    while (i > 0 and !word_delimiter(text[i - 1])) i -= 1;
    std.debug.assert(i <= at);
    return i;
}

// The start of the run of word characters that ends at `at` (`at` itself right after a
// delimiter): what an EDIT word-break procedure answers to WB_LEFT. The EDIT steps across the
// delimiters itself, asking again from one unit further on.
pub fn word_start(text: []const u16, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and !word_delimiter(text[i - 1])) i -= 1;
    std.debug.assert(i <= at);
    return i;
}

// The start of the word right of `at`: over the word, then over the delimiters after it.
pub fn word_right(text: []const u16, at: usize) usize {
    var i = @min(at, text.len);
    while (i < text.len and !word_delimiter(text[i])) i += 1;
    while (i < text.len and word_delimiter(text[i])) i += 1;
    std.debug.assert(i >= @min(at, text.len));
    return i;
}

const testing = std.testing;

test "Enter, Escape and Tab always go to the app; Up and Down only while a popup asks" {
    try testing.expectEqual(@as(?FieldKey, .enter), special(VK_RETURN, .{}, false));
    const shifted: Held = .{ .shift = true };
    try testing.expectEqual(@as(?FieldKey, .shift_enter), special(VK_RETURN, shifted, false));
    try testing.expectEqual(@as(?FieldKey, .escape), special(VK_ESCAPE, .{}, false));
    for ([_]usize{ VK_UP, VK_DOWN }) |vk| {
        try testing.expectEqual(@as(?FieldKey, null), special(vk, .{}, false));
        try testing.expect(special(vk, .{}, true) != null);
    }
    try testing.expectEqual(@as(?FieldKey, null), special(VK_TAB, .{ .ctrl = true }, false));
    const both: Held = .{ .ctrl = true, .shift = true };
    try testing.expectEqual(@as(?FieldKey, null), special(VK_TAB, both, true));
    for ([_]bool{ false, true }) |intercept| {
        try testing.expectEqual(@as(?FieldKey, .tab), special(VK_TAB, .{}, intercept));
        try testing.expectEqual(@as(?FieldKey, .shift_tab), special(VK_TAB, shifted, intercept));
    }
    try testing.expectEqual(@as(?FieldKey, null), special('A', .{}, true));
    // Left stays the EDIT's.
    try testing.expectEqual(@as(?FieldKey, null), special(0x25, .{}, true));
}

test "the EDIT never sees the character of Enter, Escape, Tab or a handled chord" {
    const kept_from_it = [_]usize{ '\r', '\n', 0x1B, '\t', 0x01, 0x19, 0x1A, 0x7F };
    for (kept_from_it) |c| try testing.expect(swallowed_char(c));
    for ([_]usize{ 'a', ' ', 0x08, 0x16, 0x65E5 }) |c| try testing.expect(!swallowed_char(c));
}

test "the chords: Ctrl+A, Ctrl+Backspace, Ctrl+Z, Ctrl+Y and Ctrl+Shift+Z; nothing without Ctrl" {
    const ctrl: Held = .{ .ctrl = true };
    const ctrl_shift: Held = .{ .ctrl = true, .shift = true };
    try testing.expectEqual(@as(?Chord, .select_all), chord(VK_KEY_A, ctrl));
    try testing.expectEqual(@as(?Chord, .delete_word_back), chord(VK_BACK, ctrl));
    try testing.expectEqual(@as(?Chord, .undo), chord(VK_KEY_Z, ctrl));
    try testing.expectEqual(@as(?Chord, .redo), chord(VK_KEY_Z, ctrl_shift));
    try testing.expectEqual(@as(?Chord, .redo), chord(VK_KEY_Y, ctrl));
    for ([_]usize{ VK_KEY_A, VK_BACK, VK_KEY_Z, VK_KEY_Y }) |vk| {
        try testing.expectEqual(@as(?Chord, null), chord(vk, .{}));
    }
    try testing.expectEqual(@as(?Chord, null), chord('C', ctrl)); // the clipboard stays the EDIT's
    try testing.expectEqual(@as(?Chord, .word_left), chord(VK_LEFT, ctrl));
    try testing.expectEqual(@as(?Chord, .extend_word_right), chord(VK_RIGHT, ctrl_shift));
    try testing.expectEqual(@as(?Chord, null), chord(VK_LEFT, .{}));
    // AltGr arrives as Ctrl and Alt together and types a character: never a chord.
    const alt_gr: Held = .{ .ctrl = true, .alt = true };
    for ([_]usize{ VK_KEY_A, VK_KEY_Z, VK_KEY_Y, VK_BACK, VK_LEFT, VK_RIGHT }) |vk| {
        try testing.expectEqual(@as(?Chord, null), chord(vk, alt_gr));
    }
}

test "words stop at URL punctuation and spaces" {
    const s = std.unicode.utf8ToUtf16LeStringLiteral("https://x.test/get?alpha=one&b");
    try testing.expectEqual(@as(usize, 29), word_left(s, s.len)); // "b"
    try testing.expectEqual(@as(usize, 25), word_left(s, 29)); // "one"
    try testing.expectEqual(@as(usize, 19), word_left(s, 25)); // "alpha"
    try testing.expectEqual(@as(usize, 0), word_left(s, 3));
    try testing.expectEqual(@as(usize, 8), word_right(s, 0)); // past "https://"
    try testing.expectEqual(@as(usize, 25), word_right(s, 19)); // "alpha=" -> "one"
    try testing.expectEqual(s.len, word_right(s, 29));
    try testing.expectEqual(@as(usize, 0), word_left(s, 0));
}
