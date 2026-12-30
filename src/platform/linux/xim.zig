// The X11 input method protocol, spoken by libX11 on a connection of its own: the shell itself is
// xcb, which has no client for it. Loaded at the first text focus, and only where XMODIFIERS
// names an input method. The input method draws the composition itself, next to a 1x1 child
// window kept at the caret.
const std = @import("std");

const Display = opaque {};
const Xim = opaque {};
const Xic = opaque {};
const XWindow = c_ulong;
const ErrorFn = fn (*Display, *anyopaque) callconv(.c) c_int;

const RTLD_LAZY: c_int = 1;
const XIMPreeditNothing: c_long = 0x0008;
const XIMStatusNothing: c_long = 0x0400;
const InputOnly: c_uint = 2;
const KeyPressMask: c_long = 1 << 0;
const KeyReleaseMask: c_long = 1 << 1;
const XKeyPress: c_int = 2;
const XKeyRelease: c_int = 3;
const XLookupChars: c_int = 2;
const XLookupBoth: c_int = 4;

const XKeyEvent = extern struct {
    type: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: ?*Display,
    window: XWindow,
    root: XWindow,
    subwindow: XWindow,
    time: c_ulong,
    x: c_int,
    y: c_int,
    x_root: c_int,
    y_root: c_int,
    state: c_uint,
    keycode: c_uint,
    same_screen: c_int,
};

const XEvent = extern union {
    type: c_int,
    xkey: XKeyEvent,
    pad: [24]c_long,
};

extern "c" fn dlopen(file: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]const u8;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
const LC_CTYPE: c_int = 0;

const Fns = struct {
    XOpenDisplay: *const fn (?[*:0]const u8) callconv(.c) ?*Display,
    XCloseDisplay: *const fn (*Display) callconv(.c) c_int,
    XSetErrorHandler: *const fn (?*const ErrorFn) callconv(.c) ?*const ErrorFn,
    XConnectionNumber: *const fn (*Display) callconv(.c) c_int,
    XPending: *const fn (*Display) callconv(.c) c_int,
    XNextEvent: *const fn (*Display, *XEvent) callconv(.c) c_int,
    XFilterEvent: *const fn (*XEvent, XWindow) callconv(.c) c_int,
    XSetLocaleModifiers: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8,
    XOpenIM: *const fn (*Display, ?*anyopaque, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) ?*Xim,
    XCreateIC: *const fn (*Xim, ...) callconv(.c) ?*Xic,
    XDestroyIC: *const fn (*Xic) callconv(.c) void,
    XSetICFocus: *const fn (*Xic) callconv(.c) void,
    XUnsetICFocus: *const fn (*Xic) callconv(.c) void,
    Xutf8LookupString: *const fn (
        *Xic,
        *XKeyEvent,
        [*]u8,
        c_int,
        ?*c_ulong,
        *c_int,
    ) callconv(.c) c_int,
    XCreateWindow: *const fn (
        *Display,
        XWindow,
        c_int,
        c_int,
        c_uint,
        c_uint,
        c_uint,
        c_int,
        c_uint,
        ?*anyopaque,
        c_ulong,
        ?*anyopaque,
    ) callconv(.c) XWindow,
    XDestroyWindow: *const fn (*Display, XWindow) callconv(.c) c_int,
    XMapWindow: *const fn (*Display, XWindow) callconv(.c) c_int,
    XMoveWindow: *const fn (*Display, XWindow, c_int, c_int) callconv(.c) c_int,
    XSelectInput: *const fn (*Display, XWindow, c_long) callconv(.c) c_int,
    XFlush: *const fn (*Display) callconv(.c) c_int,
    XSync: *const fn (*Display, c_int) callconv(.c) c_int,
};

var fns: Fns = undefined;
var g_tried = false;
var g_dpy: ?*Display = null; // open until exit once an input method answered
var g_im: ?*Xim = null;
var g_ic: ?*Xic = null;
var g_parent: u32 = 0; // the app window g_ic is for
var g_win: XWindow = 0;
var g_focused = false;
var g_error_before: ?*const ErrorFn = null;
var g_text: [4096]u8 = undefined;

fn load_syms() bool {
    const handle = dlopen("libX11.so.6", RTLD_LAZY) orelse return false;
    inline for (@typeInfo(Fns).@"struct".field_names) |name| {
        const sym = dlsym(handle, name) orelse return false;
        @field(fns, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

// Xlib ends the process on an error by default, and an input method that quits causes one.
fn on_error(dpy: *Display, event: *anyopaque) callconv(.c) c_int {
    if (dpy == g_dpy) return 0;
    const before = g_error_before orelse return 0;
    return before(dpy, event);
}

fn open() bool {
    if (g_tried) return g_im != null;
    g_tried = true;
    const modifiers = std.mem.span(getenv("XMODIFIERS") orelse return false);
    if (std.mem.indexOf(u8, modifiers, "@im=") == null) return false;
    if (!load_syms()) return false;
    _ = setlocale(LC_CTYPE, ""); // XOpenIM works in the locale's encoding
    _ = fns.XSetLocaleModifiers("");
    const dpy = fns.XOpenDisplay(null) orelse return false;
    g_dpy = dpy;
    g_error_before = fns.XSetErrorHandler(on_error);
    g_im = fns.XOpenIM(dpy, null, null, null);
    if (g_im == null) { // no such input method runs: nobody would read this connection
        g_dpy = null;
        _ = fns.XCloseDisplay(dpy);
    }
    std.debug.assert((g_im == null) == (g_dpy == null));
    return g_im != null;
}

fn create_ic(parent: u32) void {
    std.debug.assert(parent != 0);
    std.debug.assert(g_ic == null);
    const dpy = g_dpy orelse return;
    const im = g_im orelse return;
    const copy: c_int = 0; // CopyFromParent
    const win = fns.XCreateWindow(dpy, parent, 0, 0, 1, 1, 0, copy, InputOnly, null, 0, null);
    if (win == 0) return;
    _ = fns.XSelectInput(dpy, win, KeyPressMask | KeyReleaseMask);
    _ = fns.XMapWindow(dpy, win);
    const style: c_long = XIMPreeditNothing | XIMStatusNothing;
    g_ic = fns.XCreateIC(
        im,
        @as([*:0]const u8, "inputStyle"),
        style,
        @as([*:0]const u8, "clientWindow"),
        win,
        @as([*:0]const u8, "focusWindow"),
        win,
        @as(?*anyopaque, null),
    );
    if (g_ic == null) {
        _ = fns.XDestroyWindow(dpy, win);
        return;
    }
    g_win = win;
    g_parent = parent;
}

fn destroy_ic() void {
    const dpy = g_dpy orelse return;
    const ic = g_ic orelse return;
    std.debug.assert(g_win != 0);
    fns.XDestroyIC(ic);
    _ = fns.XDestroyWindow(dpy, g_win);
    g_ic = null;
    g_win = 0;
    g_parent = 0;
    g_focused = false;
}

// Before the app window goes: its child must not outlive it on this connection.
pub fn forget_window(parent: u32) void {
    if (parent == 0 or g_parent != parent) return;
    destroy_ic();
    if (g_dpy) |dpy| _ = fns.XSync(dpy, 0);
    std.debug.assert(g_parent == 0);
}

pub fn unfocus() void {
    if (!g_focused) return;
    g_focused = false;
    fns.XUnsetICFocus(g_ic.?);
    _ = fns.XFlush(g_dpy.?);
}

// Turns the input method on for a control at `x`, `y` in `parent`. A `fresh` control gets a
// context of its own, which drops what the last one was composing.
pub fn focus(parent: u32, x: i32, y: i32, fresh: bool) void {
    std.debug.assert(parent != 0);
    if (!open()) return;
    if (fresh or parent != g_parent) {
        destroy_ic();
        create_ic(parent);
    }
    const ic = g_ic orelse return;
    const dpy = g_dpy.?;
    _ = fns.XMoveWindow(dpy, g_win, x, y);
    if (!g_focused) fns.XSetICFocus(ic);
    g_focused = true;
    _ = fns.XFlush(dpy);
}

pub fn fd() i32 {
    const dpy = g_dpy orelse return -1;
    return fns.XConnectionNumber(dpy);
}

pub const Key = struct { code: u32, state: u32, time: u32, press: bool };

// Whether the input method took the key. What it makes of it, or the key itself when it has no
// use for it, comes from next().
pub fn takes(root: u32, key: Key) bool {
    if (!g_focused) return false;
    std.debug.assert(g_win != 0);
    var event: XEvent = .{ .xkey = .{
        .type = if (key.press) XKeyPress else XKeyRelease,
        .serial = 0,
        .send_event = 0,
        .display = g_dpy,
        .window = g_win,
        .root = root,
        .subwindow = 0,
        .time = key.time,
        .x = 0,
        .y = 0,
        .x_root = 0,
        .y_root = 0,
        .state = key.state,
        .keycode = key.code,
        .same_screen = 1,
    } };
    return fns.XFilterEvent(&event, g_win) != 0;
}

pub const Answer = union(enum) {
    text: []const u8, // good until the next call
    key: struct { code: u32, state: u32 }, // a press handed back unused
};

// Reads the connection dry even with no context: unread events would keep the loop awake.
pub fn next() ?Answer {
    const dpy = g_dpy orelse return null;
    while (fns.XPending(dpy) > 0) {
        var event: XEvent = undefined;
        _ = fns.XNextEvent(dpy, &event);
        if (fns.XFilterEvent(&event, 0) != 0) continue;
        if (event.type != XKeyPress or !g_focused) continue;
        const key = &event.xkey;
        if (key.keycode >= 8) return .{ .key = .{ .code = key.keycode, .state = key.state } };
        if (key.keycode != 0) continue; // not a key: X11's start at 8
        // Keycode 0 is libX11's own event for committed text.
        var status: c_int = 0;
        const len = fns.Xutf8LookupString(g_ic.?, key, &g_text, g_text.len, null, &status);
        if (status != XLookupChars and status != XLookupBoth) continue;
        if (len > 0) return .{ .text = g_text[0..@min(@as(usize, @intCast(len)), g_text.len)] };
    }
    return null;
}
