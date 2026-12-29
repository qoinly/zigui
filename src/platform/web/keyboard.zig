const std = @import("std");
const shell_types = @import("../linux/shell_types.zig");
const field = @import("../linux/field.zig");
const field_hint = @import("../../field_hint.zig");
const host = @import("host.zig");
const shell = @import("../../custom_shell.zig");

const KeyCode = shell_types.KeyCode;
const KeyEvent = shell_types.KeyEvent;
const KeyMods = shell_types.KeyMods;
const RedrawFn = shell_types.RedrawFn;

// A multi-line editor has no id of its own.
const EDITOR_ID: u32 = std.math.maxInt(u32);
const CHORDS_MAX: usize = 64;

// There is one window, so its field needs no more than some address to be known by.
var g_window: u8 = 0;
var g_dispatch: ?shell_types.MouseDispatch = null;
var g_redraw: ?RedrawFn = null;
var g_redraw_ctx: ?*anyopaque = null;
var g_focused = false;
var g_offered_id: u32 = 0;
var g_is_first = true;
var g_mode: host.EditorMode = .text;
var g_secure = false;
var g_caret: ?[4]f32 = null;
var g_was_editing = false;
var g_inset: f32 = 0;
var g_chords: [CHORDS_MAX]KeyEvent = undefined;
var g_chords_len: usize = 0;

pub fn connect(dispatch: shell_types.MouseDispatch) void {
    std.debug.assert(g_dispatch == null);
    g_dispatch = dispatch;
}

pub fn disconnect() void {
    field.forget_window(&g_window);
    g_dispatch = null;
    g_redraw = null;
    g_redraw_ctx = null;
    g_focused = false;
    g_offered_id = 0;
    g_is_first = true;
    g_caret = null;
    g_was_editing = false;
    g_inset = 0;
}

pub fn set_redraw(redraw: RedrawFn, ctx: *anyopaque) void {
    g_redraw = redraw;
    g_redraw_ctx = ctx;
}

export fn zigui_redraw() void {
    request_redraw();
}

fn request_redraw() void {
    const redraw = g_redraw orelse return;
    redraw(g_redraw_ctx.?);
}

pub fn focused() bool {
    return g_focused;
}

pub fn inset() f32 {
    return g_inset;
}

// How much of the canvas the soft keyboard covers from below, in points.
export fn zigui_keyboard(covered: f32) void {
    if (!std.math.isFinite(covered) or covered < 0 or covered == g_inset) return;
    g_inset = covered;
    request_redraw();
}

export fn zigui_focus(on: bool) void {
    if (g_dispatch == null or on == g_focused) return;
    g_focused = on;
    request_redraw();
}

// `code` is a KeyCode, and `mods` has a bit for each of KeyMods.
export fn zigui_key(code: u32, char: u32, mods: u32) void {
    send(event_of(code, char, mods) orelse return);
}

fn event_of(code: u32, char: u32, mods: u32) ?KeyEvent {
    if (code > @backingInt(KeyCode.page_down) or mods > 0xF) return null;
    if (code == @backingInt(KeyCode.char) and !is_text(char)) return null;
    return .{
        .code = @fromBackingInt(@intCast(code)),
        .ch = if (code == @backingInt(KeyCode.char)) @intCast(char) else 0,
        .mods = @bitCast(@as(u4, @intCast(mods))),
    };
}

pub fn forget_chords() void {
    g_chords_len = 0;
}

// Past the last one there is room for, the browser acts on a chord as well as the app.
pub fn keep_chord(chord: KeyEvent) void {
    std.debug.assert(g_chords_len <= CHORDS_MAX);
    if (g_chords_len == CHORDS_MAX or is_kept(chord)) return;
    g_chords[g_chords_len] = chord;
    g_chords_len += 1;
}

export fn zigui_keeps_chord(char: u32, mods: u32) bool {
    return is_kept(event_of(@backingInt(KeyCode.char), char, mods) orelse return false);
}

fn is_kept(pressed: KeyEvent) bool {
    for (g_chords[0..g_chords_len]) |chord| if (shell.is_chord(pressed, chord)) return true;
    return false;
}

fn is_text(char: u32) bool {
    if (char < 0x20 or char == 0x7F or char > 0x10FFFF) return false;
    return !std.unicode.isSurrogateCodepoint(@intCast(char));
}

pub fn send(event: KeyEvent) void {
    const dispatch = g_dispatch orelse return;
    // The field's engine takes every character for text unless `cmd` is held.
    const is_control = event.code == .char and event.mods.ctrl;
    const is_editing = g_focused and field.consumes_key(&g_window);
    if (is_editing and !is_control and field.apply_key(event, clipboard)) {
        return request_redraw();
    }
    dispatch.on_key(dispatch.ctx, event);
}

const clipboard: field.Clipboard = .{
    .read_into = read_clipboard,
    .write_string = write_clipboard,
    // A page has no way to keep a text out of a clipboard history.
    .write_secret = write_clipboard,
};

pub fn read_clipboard(buf: []u8) []const u8 {
    const len = host.read_clipboard(buf.ptr, buf.len);
    std.debug.assert(len <= buf.len);
    return buf[0..len];
}

pub fn write_clipboard(text: []const u8) void {
    host.write_clipboard(text.ptr, text.len);
}

pub fn show_field(
    initial: []const u8,
    password: bool,
    secure: bool,
    numeric: bool,
    id: u32,
) void {
    std.debug.assert(id != 0);
    const hint = field_hint.next;
    field_hint.next = .text;
    field_hint.password_manager = true;
    // Shown without the keyboard too, so that its text stays in sight and its caret in place
    // while the page has the keyboard. `send` keeps the keys away from it.
    // Of two fields in a frame only the first asks for it, or they would take turns to ask.
    if (g_is_first) {
        if (g_focused) g_offered_id = id else offer_focus(id);
    }
    g_is_first = false;
    g_secure = secure;
    g_mode = if (numeric) .decimal else if (hint == .url) .url else .text;
    field.show(&g_window, initial, secure, password, numeric, id);
}

pub fn hide_field() void {
    field.hide(&g_window);
    g_secure = false;
    g_mode = .text;
}

// The page's user may have gone elsewhere since, so a field asks once.
fn offer_focus(id: u32) void {
    if (id == g_offered_id) return;
    g_offered_id = id;
    host.offer_focus();
}

pub fn place_caret(rect: [4]f32) void {
    std.debug.assert(rect[3] >= 0);
    if (!g_focused) {
        if (g_offered_id == 0) offer_focus(EDITOR_ID);
        return;
    }
    if (!field.consumes_key(&g_window)) g_offered_id = EDITOR_ID;
    g_caret = rect;
}

// Called once a frame is built, also one that looks like the last and is not drawn.
pub fn sync_editor() void {
    defer g_caret = null;
    g_is_first = true;
    if (g_caret) |rect| {
        host.place_editor(rect[0], rect[1], rect[3], g_mode, g_secure);
    } else if (g_was_editing) {
        host.place_editor(0, 0, 0, .none, false);
    }
    g_was_editing = g_caret != null;
}
