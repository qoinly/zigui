// Which keys the native EDIT child hands to the app instead of acting on them. A single-line
// EDIT does nothing useful with Enter, Escape or Tab (it beeps), so those always go to the
// app; Up and Down go only while a completion popup asks for them.
const std = @import("std");
// The word rule the kit's own field uses too, so a double-click and a word move agree.
const words = @import("../../text_words.zig");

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
// stays out of the form's way, as on Linux. Ctrl+Enter is not Enter either: it is the app's
// chord (send), forwarded by app_chord; Ctrl+Alt+Enter, which AltGr also makes, stays Enter.
pub fn special(vk: usize, held: Held, intercept: bool) ?FieldKey {
    const shift = held.shift;
    if (vk == VK_TAB and held.ctrl) return null;
    if (vk == VK_RETURN and held.ctrl and !held.alt) return null;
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

// Whether a WM_CHAR unit is a control character: what Enter, Backspace, Tab and Escape make,
// with or without Ctrl, rather than text.
pub fn control_char(unit: usize) bool {
    return unit < 0x20 or unit == DEL;
}

test "a key's control character is told from text" {
    try std.testing.expect(control_char('\n') and control_char('\r') and control_char(0x1B));
    try std.testing.expect(control_char(0x08) and control_char('\t') and control_char(DEL));
    try std.testing.expect(!control_char(' ') and !control_char('j') and !control_char(0xE9));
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
        VK_KEY_Y => if (held.shift) null else .redo, // with Shift it is the app's
        VK_LEFT => if (held.shift) .extend_word_left else .word_left,
        VK_RIGHT => if (held.shift) .extend_word_right else .word_right,
        else => null,
    };
}

// Where a word stops in a field that mostly holds URLs: at spaces and at the URL's own
// punctuation, so Ctrl+arrows, Ctrl+Backspace and a double-click take a path segment or a query
// value rather than the whole URL.
pub fn word_delimiter(unit: u16) bool {
    return words.delimiter(unit);
}

// The start of the word left of `at`: back over delimiters, then over the word.
pub fn word_left(text: []const u16, at: usize) usize {
    return words.left(u16, text, at);
}

// The start of the run of word characters that ends at `at` (`at` itself right after a
// delimiter): what an EDIT word-break procedure answers to WB_LEFT. The EDIT steps across the
// delimiters itself, asking again from one unit further on.
pub fn word_start(text: []const u16, at: usize) usize {
    return words.start(u16, text, at);
}

// The start of the word right of `at`: over the word, then over the delimiters after it.
pub fn word_right(text: []const u16, at: usize) usize {
    return words.right(u16, text, at);
}

// The caret after a key, from the selection before and after it (start first, as EM_GETSEL
// gives them) and the caret known before. The end that moved is the caret; when both or
// neither moved, the end that is not the old anchor is.
pub fn moved_caret(before: [2]usize, after: [2]usize, caret_before: ?usize) usize {
    std.debug.assert(before[0] <= before[1]);
    std.debug.assert(after[0] <= after[1]);
    if (after[0] == after[1]) return after[0];
    const start_moved = after[0] != before[0];
    const end_moved = after[1] != before[1];
    if (start_moved and !end_moved) return after[0];
    if (end_moved and !start_moved) return after[1];
    // The anchor before: the end that was not the caret (a collapsed selection is both).
    const c = caret_before orelse before[1];
    const collapsed = before[0] == before[1];
    const anchor = if (collapsed or c != before[0]) before[0] else before[1];
    if (anchor == after[1]) return after[0];
    return after[1];
}

test "the end a key moved is the caret, backward selections included" {
    // Shift+Left from a caret at 40, then four more: the start moves, the caret is the start.
    try std.testing.expectEqual(@as(usize, 39), moved_caret(.{ 40, 40 }, .{ 39, 40 }, 40));
    try std.testing.expectEqual(@as(usize, 35), moved_caret(.{ 36, 40 }, .{ 35, 40 }, 36));
    // Shift+Right from a caret at 20: the end moves.
    try std.testing.expectEqual(@as(usize, 21), moved_caret(.{ 20, 20 }, .{ 20, 21 }, 20));
    // A key that moves nothing (Shift alone, an app chord) keeps the caret it had.
    try std.testing.expectEqual(@as(usize, 35), moved_caret(.{ 35, 40 }, .{ 35, 40 }, 35));
    try std.testing.expectEqual(@as(usize, 40), moved_caret(.{ 35, 40 }, .{ 35, 40 }, 40));
    // Ctrl+Shift+Left over a whole word from a forward selection that crosses back past its anchor.
    try std.testing.expectEqual(@as(usize, 15), moved_caret(.{ 20, 25 }, .{ 15, 20 }, 25));
    // Collapsing: the caret is where it collapsed.
    try std.testing.expectEqual(@as(usize, 35), moved_caret(.{ 35, 40 }, .{ 35, 35 }, 35));
}

// The caret a selection the kit set hands on when a key ends its memory: its caret (`set`
// is anchor then caret), but only while the field still has that selection (`sel`, start
// first). A selection the keys or the user changed since hands nothing.
pub fn caret_handed(set: ?[2]u32, sel: [2]usize) ?usize {
    const s = set orelse return null;
    std.debug.assert(sel[0] <= sel[1]);
    if (@min(s[0], s[1]) != sel[0] or @max(s[0], s[1]) != sel[1]) return null;
    return s[1];
}

test "a kit selection hands its caret on only while it is still the field's" {
    // A drag right to left: anchor 40, caret 30; the field still shows 30-40.
    try std.testing.expectEqual(@as(?usize, 30), caret_handed(.{ 40, 30 }, .{ 30, 40 }));
    // Ctrl+A recorded as anchor 0, caret at the end.
    try std.testing.expectEqual(@as(?usize, 62), caret_handed(.{ 0, 62 }, .{ 0, 62 }));
    // The selection changed since, or there is none from the kit.
    try std.testing.expectEqual(@as(?usize, null), caret_handed(.{ 40, 30 }, .{ 30, 41 }));
    try std.testing.expectEqual(@as(?usize, null), caret_handed(null, .{ 30, 40 }));
    // With it, a key that moves nothing keeps the backward direction.
    const handed = caret_handed(.{ 40, 30 }, .{ 30, 40 });
    try std.testing.expectEqual(@as(usize, 30), moved_caret(.{ 30, 40 }, .{ 30, 40 }, handed));
}

// Whether a key-down is a modifier on its own (Shift, Ctrl, Alt, either side, or a Windows
// key): it changes no text and no selection.
pub fn modifier(vk: usize) bool {
    return switch (vk) {
        0x10, 0x11, 0x12, 0xA0...0xA5, 0x5B, 0x5C => true,
        else => false,
    };
}

test "a modifier alone is told from a key that moves the caret" {
    for ([_]usize{ 0x10, 0xA1, 0x12, 0x5B }) |vk| try std.testing.expect(modifier(vk));
    for ([_]usize{ 0x25, 0x41, 0x08, 0x24 }) |vk| try std.testing.expect(!modifier(vk));
}

// Whether a key-down made with Ctrl held is the app's shortcut rather than the field's: the
// EDIT has no use for it and it types no text. The field keeps the clipboard (Ctrl+C/V/X and
// Ctrl+Insert), the chords done here (A, Z, Y, Backspace, Left and Right) and the caret and
// delete keys; Escape, Tab and a plain or Shift+Enter are specials already. `makes_text` says
// the layout turns the key into a character (AltGr, which arrives as Ctrl+Alt): that is typing,
// never a chord.
// The app is handed the key as it would be with no field focused, and decides; an unbound
// chord does nothing.
pub fn app_chord(vk: usize, held: Held, makes_text: bool) bool {
    if (!held.ctrl or makes_text) return false;
    return switch (vk) {
        // Clipboard, select-all and redo are the field's plain Ctrl chords; with Shift (an app
        // may bind Ctrl+Shift+C) or Alt they are the app's. Ctrl+Shift+Z is redo, taken before.
        VK_KEY_A, VK_KEY_C, VK_KEY_V, VK_KEY_X, VK_KEY_Y => held.alt or held.shift,
        VK_KEY_Z => held.alt,
        VK_LEFT, VK_RIGHT => held.alt, // Ctrl+arrows move by word; Ctrl+Alt+arrows are the app's
        VK_BACK, VK_DELETE, VK_INSERT, VK_HOME, VK_END, VK_PRIOR, VK_NEXT, VK_UP, VK_DOWN => false,
        // Ctrl+Enter (with Shift too, for a rebound chord) is the app's, sent as Enter with its
        // modifiers; with Alt it may be AltGr, and stays the field's Enter.
        VK_RETURN => !held.alt,
        VK_TAB, VK_ESCAPE => false,
        else => chord_char(vk) != null,
    };
}

pub const VK_KEY_C = 0x43;
pub const VK_KEY_V = 0x56;
pub const VK_KEY_X = 0x58;
pub const VK_INSERT = 0x2D;
pub const VK_DELETE = 0x2E;
pub const VK_HOME = 0x24;
pub const VK_END = 0x23;
pub const VK_PRIOR = 0x21;
pub const VK_NEXT = 0x22;

// The character a shortcut key names, as the app's key events carry it with no field focused
// (a letter lowercase), or null for a key that names none. US-position punctuation for the OEM
// keys, as Ctrl gives them no character of their own to go by.
pub fn chord_char(vk: usize) ?u8 {
    return switch (vk) {
        0x41...0x5A => @intCast(vk - 0x41 + 'a'),
        0x30...0x39 => @intCast(vk),
        0xBA => ';',
        0xBB => '=',
        0xBC => ',',
        0xBD => '-',
        0xBE => '.',
        0xBF => '/',
        0xC0 => '`',
        0xDB => '[',
        0xDC => '\\',
        0xDD => ']',
        0xDE => '\'',
        else => null,
    };
}

const testing = std.testing;

test "app chords: what the field has no use for and types no text goes to the app" {
    const ctrl: Held = .{ .ctrl = true };
    const ctrl_shift: Held = .{ .ctrl = true, .shift = true };
    const ctrl_alt: Held = .{ .ctrl = true, .alt = true };
    // An app's own: a palette, save, new and close tab, find, go to tab, comma.
    for ([_]usize{ 'K', 'S', 'T', 'W', 'N', 'F', 'G', '2', 0xBC }) |vk| {
        try testing.expect(app_chord(vk, ctrl, false));
    }
    try testing.expect(app_chord('C', ctrl_shift, false)); // an app's chord, not copy
    try testing.expect(app_chord('I', ctrl_shift, false));
    try testing.expect(!app_chord('Z', ctrl_shift, false)); // redo stays the field's
    try testing.expect(app_chord('Y', ctrl_shift, false));
    try testing.expectEqual(@as(?Chord, null), chord('Y', ctrl_shift));
    try testing.expect(app_chord('N', ctrl_alt, false));
    try testing.expect(app_chord(VK_RIGHT, ctrl_alt, false)); // an app's tab switch
    // The field's own.
    const letters = [_]usize{ 'A', 'C', 'V', 'X', 'Y', 'Z' };
    const moves = [_]usize{ VK_BACK, VK_LEFT, VK_RIGHT, VK_DELETE, VK_INSERT, VK_HOME, VK_END };
    for (letters ++ moves) |vk| try testing.expect(!app_chord(vk, ctrl, false));
    try testing.expect(!app_chord('C', ctrl, false));
    try testing.expect(!app_chord(VK_TAB, ctrl, false));
    // No Ctrl, or AltGr typing a character: never a chord.
    try testing.expect(!app_chord('K', .{}, false));
    try testing.expect(!app_chord('A', ctrl_alt, true));
    try testing.expect(!app_chord('N', ctrl_alt, true));
    // A key that names nothing is not forwarded.
    try testing.expect(!app_chord(0x91, ctrl, false)); // Scroll Lock
}

test "Ctrl+Enter is the app's chord, Enter and Shift+Enter the field's specials" {
    const ctrl: Held = .{ .ctrl = true };
    const ctrl_shift: Held = .{ .ctrl = true, .shift = true };
    const ctrl_alt: Held = .{ .ctrl = true, .alt = true };
    // Forwarded, Shift kept so a rebound send chord with it works; never a special.
    for ([_]Held{ ctrl, ctrl_shift }) |h| {
        try testing.expect(app_chord(VK_RETURN, h, false));
        try testing.expectEqual(@as(?FieldKey, null), special(VK_RETURN, h, false));
        try testing.expectEqual(@as(?FieldKey, null), special(VK_RETURN, h, true));
    }
    // Plain and Shift+Enter stay the field's.
    try testing.expectEqual(@as(?FieldKey, .enter), special(VK_RETURN, .{}, false));
    const shift: Held = .{ .shift = true };
    try testing.expectEqual(@as(?FieldKey, .shift_enter), special(VK_RETURN, shift, false));
    try testing.expect(!app_chord(VK_RETURN, .{}, false));
    try testing.expect(!app_chord(VK_RETURN, .{ .shift = true }, false));
    // Ctrl+Alt (AltGr) is not forwarded: it stays Enter.
    try testing.expect(!app_chord(VK_RETURN, ctrl_alt, false));
    try testing.expectEqual(@as(?FieldKey, .enter), special(VK_RETURN, ctrl_alt, false));
    // Its character (LF) never reaches the EDIT.
    try testing.expect(swallowed_char('\n'));
}

test "chord characters" {
    try testing.expectEqual(@as(?u8, 'k'), chord_char('K'));
    try testing.expectEqual(@as(?u8, '2'), chord_char('2'));
    try testing.expectEqual(@as(?u8, ','), chord_char(0xBC));
    try testing.expectEqual(@as(?u8, null), chord_char(VK_LEFT));
}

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
    try testing.expectEqual(@as(usize, 25), word_right(s, 19)); // "alpha=" to "one"
    try testing.expectEqual(s.len, word_right(s, 29));
    try testing.expectEqual(@as(usize, 0), word_left(s, 0));
}
