const std = @import("std");
const shell_types = @import("../linux/shell_types.zig");
const types = @import("../../window/types.zig");
const geometry = @import("../../geometry.zig");
const host = @import("host.zig");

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
var g_mouse: ?MouseDispatch = null;
var g_left_down = false;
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

export fn zigui_pointer_down(button: Button, x: f32, y: f32) void {
    const mouse = g_mouse orelse return;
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

export fn zigui_pointer_leave() void {
    const mouse = g_mouse orelse return;
    release_left(mouse);
    mouse.on_exit(mouse.ctx);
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
        return true;
    }

    pub fn sync_drawable_size(_: CustomShellHandle) ContentSize {
        return .{ .width = g_canvas.width, .height = g_canvas.height };
    }

    pub fn deinit(_: CustomShellHandle) void {
        std.debug.assert(g_canvas_in_use);
        g_canvas_in_use = false;
        if (g_mouse != null) host.stop_input();
        g_mouse = null;
        g_left_down = false;
        g_cursor = .default;
    }
};

pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    if (g_canvas_in_use) return error.CanvasInUse;
    std.debug.assert(g_canvas.scale > 0);
    std.debug.assert(opts.titlebar.height >= 0);
    g_canvas_in_use = true;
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
    host.start_input();
}

pub fn register_raw_dispatch(_: RawDispatch) void {}
pub fn bind_surface_ctx(_: CustomShellHandle, _: *anyopaque) void {}
pub fn register_window_close(_: WindowCloseFn, _: *anyopaque) void {}
pub fn register_hit_test(_: HitTestFn, _: RedrawFn, _: *anyopaque) void {}
pub fn register_paint_now(_: RedrawFn) void {}
pub fn set_grab(_: bool) void {}
pub fn release_grab_if_blurred() void {}
pub fn apply_cursor(kind: CursorKind) void {
    if (kind == g_cursor) return;
    g_cursor = kind;
    host.set_cursor(@backingInt(kind));
}

pub fn dev_inject_key(_: KeyEvent) void {}
pub fn hide_text_field(_: CustomShellHandle) void {}
pub fn pasteboard_write_string(_: []const u8) void {}

pub fn is_grabbed() bool {
    return false;
}

pub fn hovered_caption_button() CaptionButton {
    return .none;
}

pub fn current_shift_down() bool {
    return false;
}

pub fn show_text_field(
    _: CustomShellHandle,
    _: f32,
    _: f32,
    _: f32,
    _: f32,
    _: []const u8,
    _: f32,
    _: types.Rgba,
    _: bool,
    _: bool,
    _: bool,
    _: u32,
) bool {
    return false;
}

pub fn text_field_value(buf: []u8) []const u8 {
    return buf[0..0];
}

pub fn pasteboard_read_into(buf: []u8) []const u8 {
    return buf[0..0];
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
