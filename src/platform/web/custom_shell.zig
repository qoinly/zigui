const std = @import("std");
const shell_types = @import("../linux/shell_types.zig");
const types = @import("../../window/types.zig");
const geometry = @import("../../geometry.zig");
const host = @import("host.zig");
const keyboard = @import("keyboard.zig");
const rooms = @import("rooms.zig");
const field = @import("../linux/field.zig");
const shell = @import("../../custom_shell.zig");

pub const KeyMods = shell_types.KeyMods;
pub const KeyCode = shell_types.KeyCode;
pub const KeyEvent = shell_types.KeyEvent;
pub const MouseDispatch = shell_types.MouseDispatch;
pub const RawDispatch = shell_types.RawDispatch;
pub const CursorKind = shell_types.CursorKind;
pub const CaptionButton = shell_types.CaptionButton;
pub const HitTestFn = shell_types.HitTestFn;
pub const RedrawFn = shell_types.RedrawFn;
pub const WindowCloseFn = shell_types.WindowCloseFn;
pub const ContentSize = shell_types.ContentSize;
pub const CAPTION_BTN_W: f32 = 0;
pub const CAPTION_CLUSTER_W: f32 = 0;

pub const Error = error{CanvasInUse};

pub const Surface = struct {
    width: f32 = 0,
    height: f32 = 0,
    scale: f32 = 1,
};

// The page's one canvas; the host sizes it before the app opens its window.
var g_canvas: Surface = .{};
var g_canvas_in_use = false;
var g_fits_content = false;
// The height last asked of the page, which may have given another.
var g_fit_height: f32 = -1;
var g_mouse: ?MouseDispatch = null;
var g_left_down = false;
var g_shift_down = false;
var g_touching = false;
var g_touch_move: ?struct { cb: shell.TouchMoveFn, ctx: *anyopaque } = null;
var g_touch_sample: ?struct { cb: shell.TouchSampleFn, ctx: *anyopaque } = null;
const AskFn = *const fn (ctx: *anyopaque) bool;
var g_touch_held: ?struct { cb: AskFn, ctx: *anyopaque } = null;
const LiftFn = *const fn (ctx: *anyopaque, t: f64) bool;
var g_touch_lift: ?struct { cb: LiftFn, ctx: *anyopaque } = null;
var g_cursor: CursorKind = .default;

export fn zigui_resize(width: f32, height: f32, scale: f32) void {
    if (!std.math.isFinite(width) or width < 0) return;
    if (!std.math.isFinite(height) or height < 0) return;
    if (!std.math.isFinite(scale) or scale <= 0) return;
    g_canvas = .{ .width = width, .height = height, .scale = scale };
}

// `left_held` ends a press too: a page does not always hear of the release.
export fn zigui_pointer_move(x: f32, y: f32, left_held: bool) void {
    const mouse = g_mouse orelse return;
    if (!left_held) release_left(mouse);
    if (g_left_down) mouse.on_drag(mouse.ctx, x, y) else mouse.on_move(mouse.ctx, x, y);
}

// The numbers are the browser's own.
const Button = enum(u32) { left = 0, middle = 1, right = 2, _ };

export fn zigui_pointer_down(button: Button, x: f32, y: f32, shift: bool) void {
    const mouse = g_mouse orelse return;
    g_shift_down = shift;
    switch (button) {
        .left => {
            g_left_down = true;
            mouse.on_down(mouse.ctx, x, y);
        },
        .middle => mouse.on_middle_down(mouse.ctx, x, y),
        .right => mouse.on_right_down(mouse.ctx, x, y),
        _ => {},
    }
}

// In the order of TOUCH_PHASES in host.js.
const Phase = enum(u32) { down, move, up, cancel, _ };

// One finger, with the event's time in seconds. Every touch that starts ends in an up or a cancel.
export fn zigui_touch(phase: Phase, t: f64, x: f32, y: f32) void {
    const mouse = g_mouse orelse return;
    const move = g_touch_move orelse return;
    if (phase != .down and !g_touching) return;
    switch (phase) {
        .down => {
            if (g_touching) end_touch(mouse, .cancel, t, x, y);
            release_left(mouse);
            g_touching = true;
            g_shift_down = false;
            mouse.on_down(mouse.ctx, x, y);
            sample(.down, t, x, y);
        },
        .move => {
            sample(.move, t, x, y);
            move.cb(move.ctx, x, y);
        },
        .up => end_touch(mouse, .up, t, x, y),
        .cancel => end_touch(mouse, .cancel, t, x, y),
        _ => {},
    }
}

// The order tells the window a release from a touch the browser took away.
fn end_touch(mouse: MouseDispatch, phase: shell.TouchPhase, t: f64, x: f32, y: f32) void {
    std.debug.assert(g_touching);
    std.debug.assert(phase == .up or phase == .cancel);
    sample(phase, t, x, y);
    if (phase == .up) mouse.on_up(mouse.ctx);
    mouse.on_exit(mouse.ctx);
    if (phase == .cancel) mouse.on_up(mouse.ctx);
    g_touching = false;
}

fn sample(phase: shell.TouchPhase, t: f64, x: f32, y: f32) void {
    const s = g_touch_sample orelse return;
    s.cb(s.ctx, phase, t, x, y);
}

// Whether a control under the finger took it, such as a slider or a selection.
export fn zigui_holds_touch() bool {
    const held = g_touch_held orelse return false;
    return g_touching and held.cb(held.ctx);
}

// Right before a release at time `t`: returns whether a scroll coasts from it. If not, a frame has
// to come first, so that the finger's last move is scrolled while it is down.
export fn zigui_lift(t: f64) bool {
    const lift = g_touch_lift orelse return false;
    return g_touching and lift.cb(lift.ctx, t);
}

pub fn register_touch_lift(cb: LiftFn, ctx: *anyopaque) void {
    g_touch_lift = .{ .cb = cb, .ctx = ctx };
}

pub fn register_touch_held(cb: AskFn, ctx: *anyopaque) void {
    g_touch_held = .{ .cb = cb, .ctx = ctx };
}

pub fn fits_content() bool {
    return g_fits_content;
}

pub fn fit_height(natural: f32) f32 {
    std.debug.assert(g_fits_content);
    std.debug.assert(natural >= 0);
    // Asked again only for another height: the page rounds, and may have a limit of its own.
    if (natural != g_fit_height) {
        g_fit_height = natural;
        host.set_height(natural);
    }
    return g_canvas.height;
}

pub fn scrolls_as_ios() bool {
    return host.scrolls_as_ios();
}

pub fn touching() bool {
    return g_touching;
}

pub fn register_touch_move(cb: shell.TouchMoveFn, ctx: *anyopaque) void {
    g_touch_move = .{ .cb = cb, .ctx = ctx };
}

pub fn register_touch_sample(cb: shell.TouchSampleFn, ctx: *anyopaque) void {
    g_touch_sample = .{ .cb = cb, .ctx = ctx };
}

export fn zigui_pointer_leave() void {
    const mouse = g_mouse orelse return;
    release_left(mouse);
    mouse.on_exit(mouse.ctx);
}

export fn zigui_can_scroll(is_down: bool, x: f32, y: f32, delta: f32) bool {
    return rooms.has(.wheel, @intFromBool(is_down), x, y, delta);
}

export fn zigui_finger_scrolls(x: f32, y: f32, delta: f32) bool {
    return rooms.has(.finger, 1, x, y, delta);
}

export fn zigui_wheel(dx: f32, dy: f32) void {
    const mouse = g_mouse orelse return;
    mouse.on_scroll(mouse.ctx, dx, dy);
}

fn release_left(mouse: MouseDispatch) void {
    if (!g_left_down) return;
    g_left_down = false;
    mouse.on_up(mouse.ctx);
}

pub const CustomShellHandle = struct {
    window: *anyopaque,
    metal_layer: *anyopaque,
    height: f32,
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    pub fn focus(_: CustomShellHandle) void {}

    // The browser draws the window's chrome, which is what fullscreen means to the title band.
    pub fn is_fullscreen(_: CustomShellHandle) bool {
        return true;
    }

    pub fn set_fullscreen(_: CustomShellHandle, _: bool) void {}

    pub fn backing_scale_factor(_: CustomShellHandle) f32 {
        std.debug.assert(g_canvas.scale > 0);
        return g_canvas.scale;
    }

    pub fn is_maximized(_: CustomShellHandle) bool {
        return false;
    }

    pub fn is_minimized(_: CustomShellHandle) bool {
        return false;
    }

    pub fn minimize(_: CustomShellHandle) void {}
    pub fn hide(_: CustomShellHandle) void {}

    pub fn is_key(_: CustomShellHandle) bool {
        return keyboard.focused();
    }

    pub fn sync_drawable_size(_: CustomShellHandle) ContentSize {
        return .{ .width = g_canvas.width, .height = g_canvas.height };
    }

    pub fn deinit(_: CustomShellHandle) void {
        std.debug.assert(g_canvas_in_use);
        g_canvas_in_use = false;
        if (g_mouse != null) host.stop_input();
        keyboard.disconnect();
        g_mouse = null;
        g_left_down = false;
        g_shift_down = false;
        g_touching = false;
        g_touch_move = null;
        g_touch_sample = null;
        g_touch_held = null;
        g_touch_lift = null;
        g_cursor = .default;
    }
};

pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    if (g_canvas_in_use) return error.CanvasInUse;
    std.debug.assert(g_canvas.scale > 0);
    std.debug.assert(opts.titlebar.height >= 0);
    g_canvas_in_use = true;
    g_fits_content = host.fits_content();
    g_fit_height = -1;
    return .{
        .window = &g_canvas,
        .metal_layer = &g_canvas,
        .height = g_canvas.height,
        .theme = opts.theme orelse types.Theme.default_dark(),
        .titlebar = opts.titlebar,
    };
}

pub fn register_mouse_dispatch(mouse: MouseDispatch) void {
    std.debug.assert(g_canvas_in_use);
    std.debug.assert(!g_left_down);
    g_mouse = mouse;
    keyboard.connect(mouse);
    host.start_input();
}

pub fn register_raw_dispatch(_: RawDispatch) void {}
pub fn bind_surface_ctx(_: CustomShellHandle, _: *anyopaque) void {}
pub fn register_window_close(_: WindowCloseFn, _: *anyopaque) void {}
pub fn register_hit_test(_: HitTestFn, redraw: RedrawFn, ctx: *anyopaque) void {
    keyboard.set_redraw(redraw, ctx);
}
pub fn register_paint_now(_: RedrawFn) void {}
pub fn set_grab(_: bool) void {}
pub fn release_grab_if_blurred() void {}
pub fn apply_cursor(kind: CursorKind) void {
    // The one call that comes with every frame the app builds, once its fields are placed.
    keyboard.sync_editor();
    if (kind == g_cursor) return;
    g_cursor = kind;
    host.set_cursor(@backingInt(kind));
}

pub const dev_inject_key = keyboard.send;
pub const place_text_caret = keyboard.place_caret;
pub const pasteboard_write_string = keyboard.write_clipboard;
pub const keyboard_inset = keyboard.inset;
pub const pasteboard_read_into = keyboard.read_clipboard;
pub const text_field_value = field.value;
pub const text_field_caret = field.caret;
pub const text_field_selection = field.selection;
pub const text_field_set_selection = field.set_selection;
pub const text_field_secure = field.secure;
pub const text_field_special = field.take_special;
pub const text_field_replace = field.replace_range;
pub const set_field_intercept = field.set_intercept;

pub fn hide_text_field(_: CustomShellHandle) void {
    keyboard.hide_field();
}

pub fn is_grabbed() bool {
    return false;
}

pub fn hovered_caption_button() CaptionButton {
    return .none;
}

pub fn current_shift_down() bool {
    return g_shift_down;
}

pub fn show_text_field(
    _: CustomShellHandle,
    _: f32,
    _: f32,
    _: f32,
    _: f32,
    initial: []const u8,
    _: f32,
    _: types.Rgba,
    password: bool,
    secure: bool,
    numeric: bool,
    id: u32,
) bool {
    keyboard.show_field(initial, password, secure, numeric, id);
    return true;
}

pub fn clipboard_changed_external() bool {
    return false;
}

pub fn display_count() u32 {
    return 1;
}

pub fn display_bounds(index: u32) geometry.BoundsF {
    std.debug.assert(index == 0);
    return .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = g_canvas.width, .height = g_canvas.height },
    };
}
