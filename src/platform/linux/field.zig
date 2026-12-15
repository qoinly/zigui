// The singleton text-field editing engine shared by the Wayland and X11
// arms: neither has a native text widget to overlay, so the platform owns
// the editing state (buffer, caret, selection, key handling - the windows
// EDIT child's job) and the kit draws it (gated on text_field_native_paint).
// The owning window is erased to *anyopaque so the engine stays arm-neutral.

const std = @import("std");
const shell_types = @import("shell_types.zig");
const field_reach = @import("../../field_reach.zig");

const KeyEvent = shell_types.KeyEvent;
const KeyMods = shell_types.KeyMods;

pub const FIELD_BUF_MAX: usize = @import("../../field_size.zig").BYTES; // the kit's TextField

// The arms' clipboard entry points, kept as a vtable so the engine never
// imports either arm.
pub const Clipboard = struct {
    read_into: *const fn (buf: []u8) []const u8,
    write_string: *const fn (text: []const u8) void,
};

var g_visible: bool = false;
var g_win: ?*anyopaque = null;
var g_id: u32 = 0;
var g_secure: bool = false;
var g_numeric: bool = false;
var g_buf: [FIELD_BUF_MAX]u8 = undefined;
var g_len: usize = 0;
var g_caret: usize = 0; // byte offset, always a codepoint boundary
var g_anchor: usize = 0; // selection anchor; == caret means no selection
// What the app may hold without having changed the text itself: the text it held at the last
// show(), and every value it read since (hashed). The kit's own read stores the value into the
// app's field, but the app may also peek at the live text while building its view, and keys
// typed between the reads land too; so the app's text at the next show() can be any of them.
// Only text that is none of these is the app's own edit (a Clear button, a reset on Escape).
var g_shown: [FIELD_BUF_MAX]u8 = undefined;
var g_shown_len: usize = 0;
const READS_MAX = 16;
var g_reads: [READS_MAX]u64 = undefined;
var g_reads_len: usize = 0;

fn note_read(text: []const u8) void {
    const h = std.hash.Wyhash.hash(0, text);
    // A value read again (an app peeking once per row) is already known: kept once, so repeats
    // can't push an earlier, different read out of the set.
    for (g_reads[0..g_reads_len]) |r| if (r == h) return;
    if (g_reads_len == READS_MAX) {
        std.mem.copyForwards(u64, g_reads[0 .. READS_MAX - 1], g_reads[1..READS_MAX]);
        g_reads_len -= 1;
    }
    g_reads[g_reads_len] = h;
    g_reads_len += 1;
    std.debug.assert(g_reads_len <= READS_MAX);
}

fn was_read(text: []const u8) bool {
    std.debug.assert(g_reads_len <= READS_MAX);
    const h = std.hash.Wyhash.hash(0, text);
    for (g_reads[0..g_reads_len]) |r| if (r == h) return true;
    return false;
}
// Enter, Shift+Enter, Escape, Tab and Shift+Tab; under intercept, Up and Down too.
var g_special: ?shell_types.FieldKey = null;
var g_intercept: bool = false; // an open completion popup: forward up/down instead of ignoring them

// Enter/Shift+Enter/Escape the focused field saw but does not act on; the app polls it once.
pub fn take_special() ?shell_types.FieldKey {
    defer g_special = null;
    return g_special;
}

// While on, the field forwards Up/Down/Tab as specials (an open completion popup drives its
// selection with them) instead of ignoring them. Enter/Escape are always specials.
pub fn set_intercept(on: bool) void {
    g_intercept = on;
}

// Replace bytes [a, b) with `text` at the caret, for programmatic edits (accepting a
// completion). Clamped to the buffer; the caret lands after the inserted text.
pub fn replace_range(a: usize, b: usize, text: []const u8) void {
    if (!g_visible) return;
    const lo = @min(a, g_len);
    const hi = @min(@max(b, lo), g_len);
    delete_range(lo, hi); // caret + anchor collapse to lo, so insert has no selection to drop
    insert(text);
}

pub fn show(win: *anyopaque, initial: []const u8, is_secure: bool, numeric: bool, id: u32) void {
    std.debug.assert(id != 0);
    // A field just reached is seeded. The same field with only its masking flipped (the
    // show-password button) is being typed in: its text and caret are its own and stay, since
    // the app's copy may be a key behind and a reselect would let the next key wipe it.
    const reached = !g_visible or g_id != id or g_win != win;
    if (reached) {
        g_len = @min(initial.len, FIELD_BUF_MAX);
        @memcpy(g_buf[0..g_len], initial[0..g_len]);
        if (field_reach.take(id)) |at| {
            // The app gave this field back and asked for its caret where it was.
            g_caret = field_reach.char_start(g_buf[0..g_len], at);
            g_anchor = g_caret;
        } else {
            // Select-all on seed, the windows EM_SETSEL behavior: typing replaces.
            g_anchor = 0;
            g_caret = g_len;
        }
    } else if (!std.mem.eql(u8, initial, g_shown[0..g_shown_len]) and !was_read(initial)) {
        // The app changed the text itself since the last value it read (a Clear button,
        // a reset on Escape). Take the new text, caret at the end, or the next poll
        // would hand the old text straight back.
        g_len = @min(initial.len, FIELD_BUF_MAX);
        @memcpy(g_buf[0..g_len], initial[0..g_len]);
        g_anchor = g_len;
        g_caret = g_len;
    }
    g_shown_len = @min(initial.len, FIELD_BUF_MAX);
    @memcpy(g_shown[0..g_shown_len], initial[0..g_shown_len]);
    g_reads_len = 0;
    g_visible = true;
    g_win = win;
    g_id = id;
    g_secure = is_secure;
    g_numeric = numeric;
    std.debug.assert(g_len <= FIELD_BUF_MAX);
    std.debug.assert(g_caret <= g_len);
}

pub fn hide(win: *anyopaque) void {
    if (g_win != win) return;
    g_visible = false;
    g_win = null;
    g_id = 0;
}

// Called when a window slab slot is recycled; a stale owner pointer would
// route the next window's keys into a dead editor.
pub fn forget_window(win: *anyopaque) void {
    hide(win);
}

pub fn consumes_key(keyboard_focus: ?*anyopaque) bool {
    return g_visible and g_win != null and g_win == keyboard_focus;
}

pub fn value(buf: []u8) []const u8 {
    std.debug.assert(g_len <= FIELD_BUF_MAX);
    const n = @min(g_len, buf.len);
    @memcpy(buf[0..n], g_buf[0..n]);
    note_read(g_buf[0..n]);
    return buf[0..n];
}

// Caret and selection in byte offsets into the polled value, for the kit's
// overlay drawing. Selection is half-open [a, b); a == b means none.
pub fn caret() usize {
    std.debug.assert(g_caret <= g_len);
    return g_caret;
}

pub fn selection() [2]usize {
    const a = @min(g_anchor, g_caret);
    const b = @max(g_anchor, g_caret);
    std.debug.assert(b <= g_len);
    return .{ a, b };
}

pub fn secure() bool {
    return g_secure;
}

// Select from `anchor` to `caret` (byte offsets; the caret is the moving end), each moved back
// to the start of the character it falls in and kept inside the value.
pub fn set_selection(anchor: usize, caret_at: usize) void {
    if (!g_visible) return;
    g_anchor = char_start(@min(anchor, g_len));
    g_caret = char_start(@min(caret_at, g_len));
    std.debug.assert(g_anchor <= g_len and g_caret <= g_len);
}

fn char_start(at: usize) usize {
    std.debug.assert(at <= g_len);
    var i = at;
    while (i > 0 and i < g_len and g_buf[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn sel_range() ?[2]usize {
    if (g_anchor == g_caret) return null;
    return selection();
}

fn prev_boundary(at: usize) usize {
    std.debug.assert(at <= g_len);
    if (at == 0) return 0;
    var i = at - 1;
    // UTF-8 continuation bytes are 0b10xxxxxx; step back to the lead byte.
    while (i > 0 and g_buf[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn next_boundary(at: usize) usize {
    std.debug.assert(at <= g_len);
    if (at >= g_len) return g_len;
    var i = at + 1;
    while (i < g_len and g_buf[i] & 0xC0 == 0x80) i += 1;
    return i;
}

fn delete_range(a: usize, b: usize) void {
    std.debug.assert(a <= b);
    std.debug.assert(b <= g_len);
    std.mem.copyForwards(u8, g_buf[a .. g_len - (b - a)], g_buf[b..g_len]);
    g_len -= b - a;
    g_caret = a;
    g_anchor = a;
}

fn insert(bytes: []const u8) void {
    std.debug.assert(g_caret <= g_len);
    std.debug.assert(g_len <= FIELD_BUF_MAX);
    if (sel_range()) |sel| delete_range(sel[0], sel[1]);
    if (g_len + bytes.len > FIELD_BUF_MAX) return; // full: drop, the EDIT limit model
    const at = g_caret;
    std.mem.copyBackwards(
        u8,
        g_buf[at + bytes.len .. g_len + bytes.len],
        g_buf[at..g_len],
    );
    @memcpy(g_buf[at .. at + bytes.len], bytes);
    g_len += bytes.len;
    g_caret = at + bytes.len;
    g_anchor = g_caret;
}

// False when the key is not the field's: a chord with the primary modifier that the field has
// no use for (Ctrl+Enter, Ctrl+T, ...), which the backend hands to the app as it would with no
// field focused, so the app's shortcuts work from a field too.
pub fn apply_key(event: KeyEvent, clipboard: Clipboard) bool {
    std.debug.assert(g_visible);
    if (event.mods.cmd) {
        if (!field_chord(event)) return false;
        switch (event.code) {
            .escape => {
                g_anchor = g_caret;
                g_special = .escape;
            },
            .char => apply_shortcut(event.ch, clipboard),
            else => {}, // the caret and delete keys with Ctrl: the field's, and nothing yet
        }
        return true;
    }
    switch (event.code) {
        .char => apply_char(event.ch),
        .backspace => if (sel_range()) |sel|
            delete_range(sel[0], sel[1])
        else
            delete_range(prev_boundary(g_caret), g_caret),
        .delete_fwd => if (sel_range()) |sel|
            delete_range(sel[0], sel[1])
        else
            delete_range(g_caret, next_boundary(g_caret)),
        .left => {
            g_caret = prev_boundary(g_caret);
            if (!event.mods.shift) g_anchor = g_caret;
        },
        .right => {
            g_caret = next_boundary(g_caret);
            if (!event.mods.shift) g_anchor = g_caret;
        },
        .home => {
            g_caret = 0;
            if (!event.mods.shift) g_anchor = 0;
        },
        .end => {
            g_caret = g_len;
            if (!event.mods.shift) g_anchor = g_caret;
        },
        .escape => {
            g_anchor = g_caret;
            g_special = .escape;
        },
        .enter => g_special = if (event.mods.shift) .shift_enter else .enter,
        // Up and Down are inert in a single-line field (the EDIT child model), unless a
        // completion popup is open: then they drive its selection, forwarded as specials.
        .up => g_special = if (g_intercept) .up else null,
        .down => g_special = if (g_intercept) .down else null,
        // Tab is the app's: to move on to the next field, or to pick from an open popup.
        .tab => g_special = if (event.mods.shift) .shift_tab else .tab,
        .page_up, .page_down => {},
    }
    return true;
}

fn apply_char(ch: u21) void {
    if (ch == 0) return;
    if (g_numeric and !(ch >= '0' and ch <= '9') and ch != '.' and ch != '-') return;
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(ch, &utf8) catch return;
    std.debug.assert(n >= 1);
    std.debug.assert(n <= utf8.len);
    insert(utf8[0..n]);
}

// Whether a key held with the primary modifier is the field's: its edit chords (select all, copy,
// cut, paste, undo, redo), Escape, and the caret and delete keys. Enter and every other chord are
// the app's. Undo and redo do nothing yet, but they stay the field's, as on Windows, so an
// app's own undo never fires while the user is typing.
fn field_chord(event: KeyEvent) bool {
    std.debug.assert(event.mods.cmd);
    return switch (event.code) {
        .enter => false,
        .char => switch (event.ch) {
            'a', 'A', 'c', 'C', 'x', 'X', 'v', 'V', 'z', 'Z', 'y', 'Y' => true,
            else => false,
        },
        else => true,
    };
}

test "with the primary modifier, enter and app chords are the app's; edit chords the field's" {
    const t = std.testing;
    const cmd: KeyMods = .{ .cmd = true };
    try t.expect(!field_chord(.{ .code = .enter, .mods = cmd }));
    try t.expect(!field_chord(.{ .code = .enter, .mods = .{ .cmd = true, .shift = true } }));
    try t.expect(!field_chord(.{ .code = .char, .ch = 't', .mods = cmd }));
    try t.expect(!field_chord(.{ .code = .char, .ch = 'L', .mods = cmd }));
    try t.expect(field_chord(.{ .code = .char, .ch = 'c', .mods = cmd }));
    try t.expect(field_chord(.{ .code = .char, .ch = 'V', .mods = cmd }));
    try t.expect(field_chord(.{ .code = .char, .ch = 'z', .mods = cmd }));
    const cmd_shift: KeyMods = .{ .cmd = true, .shift = true };
    try t.expect(field_chord(.{ .code = .char, .ch = 'Z', .mods = cmd_shift }));
    try t.expect(field_chord(.{ .code = .char, .ch = 'y', .mods = cmd }));
    try t.expect(field_chord(.{ .code = .escape, .mods = cmd }));
    try t.expect(field_chord(.{ .code = .left, .mods = cmd }));
}

test "Ctrl+Enter and an app chord leave the field untouched and report no special" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    const none: Clipboard = .{ .read_into = struct {
        fn f(b: []u8) []const u8 {
            return b[0..0];
        }
    }.f, .write_string = struct {
        fn f(_: []const u8) void {}
    }.f };
    defer hide(win);
    show(win, "abc", false, false, 41);
    g_special = null;
    const cmd: KeyMods = .{ .cmd = true };
    const caret_before = g_caret;
    const anchor_before = g_anchor;
    try std.testing.expect(!apply_key(.{ .code = .enter, .mods = cmd }, none));
    try std.testing.expect(!apply_key(.{ .code = .char, .ch = 't', .mods = cmd }, none));
    try std.testing.expectEqual(@as(?shell_types.FieldKey, null), g_special);
    try std.testing.expectEqualStrings("abc", g_buf[0..g_len]);
    try std.testing.expectEqual(caret_before, g_caret);
    try std.testing.expectEqual(anchor_before, g_anchor);
    try std.testing.expect(apply_key(.{ .code = .char, .ch = 'z', .mods = cmd }, none));
    try std.testing.expectEqualStrings("abc", g_buf[0..g_len]);
}

fn apply_shortcut(ch: u21, clipboard: Clipboard) void {
    switch (ch) {
        'a', 'A' => {
            g_anchor = 0;
            g_caret = g_len;
        },
        'c', 'C' => copy_selection(clipboard),
        'x', 'X' => {
            copy_selection(clipboard);
            if (sel_range()) |sel| delete_range(sel[0], sel[1]);
        },
        'v', 'V' => {
            var tmp: [FIELD_BUF_MAX]u8 = undefined;
            const pasted = clipboard.read_into(&tmp);
            if (paste_ok(pasted)) insert(pasted);
        },
        else => {},
    }
}

// A clipboard blob is foreign input: a truncated transfer could park the
// caret mid-codepoint, and a numeric field must filter paste like typing
// (the windows ES_NUMBER behavior).
fn paste_ok(pasted: []const u8) bool {
    if (pasted.len == 0) return false;
    if (!std.unicode.utf8ValidateSlice(pasted)) return false;
    if (!g_numeric) return true;
    for (pasted) |byte| {
        if (!(byte >= '0' and byte <= '9') and byte != '.' and byte != '-') return false;
    }
    return true;
}

fn copy_selection(clipboard: Clipboard) void {
    if (g_secure) return; // never leak a password through the clipboard
    const sel = sel_range() orelse return;
    clipboard.write_string(g_buf[sel[0]..sel[1]]);
}

test "a field just reached has its text selected; flipping its masking mid-typing keeps the caret" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    defer hide(win);
    const none: Clipboard = .{ .read_into = struct {
        fn f(b: []u8) []const u8 {
            return b[0..0];
        }
    }.f, .write_string = struct {
        fn f(_: []const u8) void {}
    }.f };
    var buf: [FIELD_BUF_MAX]u8 = undefined;
    show(win, "hunter2", true, false, 52);
    try std.testing.expectEqual([2]usize{ 0, 7 }, selection()); // reached: typing replaces
    _ = apply_key(.{ .code = .char, .ch = 'a', .mods = .{} }, none);
    try std.testing.expectEqualStrings("a", value(&buf)); // the app's pull, a frame ago
    _ = apply_key(.{ .code = .char, .ch = 'b', .mods = .{} }, none);
    // The show-password button, with the app's copy still a key behind.
    show(win, "a", false, false, 52);
    try std.testing.expectEqualStrings("ab", value(&buf));
    try std.testing.expectEqual([2]usize{ 2, 2 }, selection()); // still typing: caret at the end
    _ = apply_key(.{ .code = .char, .ch = 'c', .mods = .{} }, none);
    try std.testing.expectEqualStrings("abc", value(&buf));
    show(win, "other", false, false, 51); // on to another field
    try std.testing.expectEqual([2]usize{ 0, 5 }, selection());
}

test "Tab and Shift+Tab are handed to the app from the field, with or without a popup" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    const none: Clipboard = .{ .read_into = struct {
        fn f(b: []u8) []const u8 {
            return b[0..0];
        }
    }.f, .write_string = struct {
        fn f(_: []const u8) void {}
    }.f };
    defer hide(win);
    show(win, "abc", false, false, 40);
    _ = apply_key(.{ .code = .tab, .mods = .{} }, none);
    try std.testing.expectEqual(@as(?shell_types.FieldKey, .tab), g_special);
    _ = apply_key(.{ .code = .tab, .mods = .{ .shift = true } }, none);
    try std.testing.expectEqual(@as(?shell_types.FieldKey, .shift_tab), g_special);
    g_special = null;
    _ = apply_key(.{ .code = .up, .mods = .{} }, none); // no popup: Up stays inert
    try std.testing.expectEqual(@as(?shell_types.FieldKey, null), g_special);
}

test "typing survives an app peeking at the live text before its field catches up" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    const none: Clipboard = .{ .read_into = struct {
        fn f(b: []u8) []const u8 {
            return b[0..0];
        }
    }.f, .write_string = struct {
        fn f(_: []const u8) void {}
    }.f };
    defer hide(win);
    var buf: [FIELD_BUF_MAX]u8 = undefined;
    show(win, "https://api/posts", false, false, 40);
    try std.testing.expectEqualStrings("https://api/posts", value(&buf)); // the kit's pull
    _ = apply_key(.{ .code = .end, .mods = .{} }, none);
    _ = apply_key(.{ .code = .char, .ch = 'x', .mods = .{} }, none);
    // The app reads the live text while building its view (a completion popup)...
    try std.testing.expectEqualStrings("https://api/postsx", value(&buf));
    // ...and its field still holds the old text at the next show: the typing stays.
    show(win, "https://api/posts", false, false, 40);
    try std.testing.expectEqualStrings("https://api/postsx", value(&buf));
    show(win, "https://api/postsx", false, false, 40); // the app caught up
    try std.testing.expectEqualStrings("https://api/postsx", value(&buf));
    // Keys typed between the kit's read and the next show: the app holds the read value, one
    // key behind, and the newer key stays.
    _ = apply_key(.{ .code = .char, .ch = 'y', .mods = .{} }, none);
    show(win, "https://api/postsx", false, false, 40);
    try std.testing.expectEqualStrings("https://api/postsxy", value(&buf));
    _ = apply_key(.{ .code = .char, .ch = 'z', .mods = .{} }, none);
    try std.testing.expectEqualStrings("https://api/postsxyz", value(&buf)); // a peek
    show(win, "https://api/postsxy", false, false, 40); // the app holds the last pull
    try std.testing.expectEqualStrings("https://api/postsxyz", value(&buf));
    // The app setting new text itself (a Clear button) still wins.
    show(win, "", false, false, 40);
    try std.testing.expectEqualStrings("", value(&buf));
}

test "reading the same text many times keeps an earlier read the app may still hold" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    const none: Clipboard = .{ .read_into = struct {
        fn f(b: []u8) []const u8 {
            return b[0..0];
        }
    }.f, .write_string = struct {
        fn f(_: []const u8) void {}
    }.f };
    defer hide(win);
    var buf: [FIELD_BUF_MAX]u8 = undefined;
    show(win, "a", false, false, 7);
    _ = apply_key(.{ .code = .end, .mods = .{} }, none);
    _ = apply_key(.{ .code = .char, .ch = 'b', .mods = .{} }, none);
    try std.testing.expectEqualStrings("ab", value(&buf)); // the kit's pull: the app holds "ab"
    _ = apply_key(.{ .code = .char, .ch = 'c', .mods = .{} }, none);
    var i: usize = 0;
    while (i < 20) : (i += 1) _ = value(&buf); // the app peeks "abc" once per row
    show(win, "ab", false, false, 7);
    try std.testing.expectEqualStrings("abc", value(&buf));
}

test "the kit sets a selection, a backward one too, with both ends on whole characters" {
    var owner: u8 = 0;
    const win: *anyopaque = &owner;
    defer hide(win);
    show(win, "ab\u{4E2D}cd", false, false, 53); // U+4E2D is bytes 2..5
    set_selection(1, 4);
    try std.testing.expectEqual(@as(usize, 2), caret()); // inside U+4E2D: moved back to its start
    try std.testing.expectEqual([2]usize{ 1, 2 }, selection());
    set_selection(7, 0); // backward: the caret is the moving end
    try std.testing.expectEqual(@as(usize, 0), caret());
    try std.testing.expectEqual([2]usize{ 0, 7 }, selection());
    set_selection(99, 99); // past the end: kept inside
    try std.testing.expectEqual(@as(usize, 7), caret());
}
