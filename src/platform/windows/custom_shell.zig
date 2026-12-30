// The custom-chrome Win32 window: a borderless HWND (the native frame is removed
// in WM_NCCALCSIZE) backing a D3D11 swapchain, with one unified title bar (the
// painted band) that hosts both the consumer's titlebar components and the
// window controls (minimize / maximize / close) drawn on the right. The window buttons are
// routed to native behavior via WM_NCHITTEST (HTMINBUTTON/HTMAXBUTTON/HTCLOSE); empty band areas drag the
// window (HTCAPTION); the consumer's interactive components stay clickable
// (HTCLIENT) via a hitbox query. Mirrors the macOS custom_shell contract the
// cross-platform paint loop drives.

const std = @import("std");
const debug = @import("../../debug.zig");
const wide_char = @import("wide_char.zig");
const field_key = @import("field_key.zig");
const field_reach = @import("../../field_reach.zig");
const win32 = @import("win32.zig");
const napi_notifications = @import("napi/notifications.zig");
const napi_time = @import("../../napi/time.zig");
const loop = @import("loop.zig");
const dcomp = @import("dcomp.zig");
const types = @import("../../window/types.zig");
const input = @import("../../input.zig");
const geometry = @import("../../geometry.zig");

pub const KeyMods = packed struct {
    cmd: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

pub const KeyCode = enum(u8) {
    char,
    left,
    right,
    up,
    down,
    backspace,
    delete_fwd,
    enter,
    tab,
    escape,
    home,
    end,
    page_up,
    page_down,
};

pub const KeyEvent = struct {
    code: KeyCode = .char,
    ch: u21 = 0,
    mods: KeyMods = .{},
};

pub const MouseDispatch = struct {
    on_move: *const fn (ctx: *anyopaque, x: f32, y: f32) void,
    on_exit: *const fn (ctx: *anyopaque) void,
    on_down: *const fn (ctx: *anyopaque, x: f32, y: f32) void,
    on_right_down: *const fn (ctx: *anyopaque, x: f32, y: f32) void,
    on_middle_down: *const fn (ctx: *anyopaque, x: f32, y: f32) void,
    on_file_drop: *const fn (ctx: *anyopaque, data: [*]const u8, len: usize, x: f32, y: f32) void,
    on_drag: *const fn (ctx: *anyopaque, x: f32, y: f32) void,
    on_up: *const fn (ctx: *anyopaque) void,
    on_scroll: *const fn (ctx: *anyopaque, dx: f32, dy: f32) void,
    on_key: *const fn (ctx: *anyopaque, ev: KeyEvent) void,
    ctx: *anyopaque,
};

pub const CursorKind = enum { default, col_resize, row_resize, text };

pub const CaptionButton = enum { none, minimize, maximize, close };

// Returns true if the point (in points) is over an interactive titlebar
// component contained within the band (height band_h, in points), so
// WM_NCHITTEST yields HTCLIENT there instead of a drag. Band-containment
// excludes any full-window backstop hitbox the consumer may register, so empty
// band area still drags.
pub const HitTestFn = *const fn (ctx: *anyopaque, x: f32, y: f32, band_h: f32) bool;
pub const RedrawFn = *const fn (ctx: *anyopaque) void;

// Width of one window-control button, in points (matches the Win11 caption).
pub const CAPTION_BTN_W: f32 = 46;
pub const CAPTION_CLUSTER_W: f32 = CAPTION_BTN_W * 3;

pub const Error = error{
    ClassRegisterFailed,
    WindowCreateFailed,
    RawInputRegisterFailed,
};

pub const ContentSize = extern struct { width: f64, height: f64 };

pub const CustomShellHandle = struct {
    window: win32.HWND,
    // cross-platform "render surface" handle (CAMetalLayer on macOS); the HWND
    // here, which the D3D11 renderer turns into a swapchain.
    metal_layer: *anyopaque,
    height: f32,
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    pub fn focus(self: CustomShellHandle) void {
        _ = win32.SetForegroundWindow(self.window);
        _ = win32.SetFocus(self.window);
    }

    pub fn is_fullscreen(self: CustomShellHandle) bool {
        _ = self;
        return g_fullscreen;
    }

    // Borderless monitor-cover, not exclusive fullscreen - it composites with the
    // rest of the desktop and switches instantly, which a remote view wants.
    pub fn set_fullscreen(self: CustomShellHandle, on: bool) void {
        std.debug.assert(@intFromPtr(self.window) != 0);
        if (on == g_fullscreen) return;
        const hwnd = self.window;
        if (on) {
            g_saved_style = win32.GetWindowLongPtrW(hwnd, win32.GWL_STYLE);
            _ = win32.GetWindowRect(hwnd, &g_saved_rect);
            const mon = win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST) orelse return;
            var mi: win32.MONITORINFO = .{
                .cbSize = @sizeOf(win32.MONITORINFO),
                .rcMonitor = undefined,
                .rcWork = undefined,
                .dwFlags = 0,
            };
            if (win32.GetMonitorInfoW(mon, &mi) == 0) return;
            const bare = g_saved_style & ~@as(isize, win32.WS_OVERLAPPEDWINDOW);
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWL_STYLE, bare);
            const r = mi.rcMonitor;
            place(hwnd, r.left, r.top, r.right - r.left, r.bottom - r.top);
            g_fullscreen = true;
        } else {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWL_STYLE, g_saved_style);
            const r = g_saved_rect;
            place(hwnd, r.left, r.top, r.right - r.left, r.bottom - r.top);
            g_fullscreen = false;
        }
    }

    pub fn backing_scale_factor(self: CustomShellHandle) f32 {
        return scale_for(self.window);
    }

    pub fn is_maximized(self: CustomShellHandle) bool {
        return win32.IsZoomed(self.window) != 0;
    }

    pub fn is_minimized(self: CustomShellHandle) bool {
        return win32.IsIconic(self.window) != 0;
    }

    pub fn minimize(self: CustomShellHandle) void {
        _ = win32.ShowWindow(self.window, win32.SW_MINIMIZE);
    }
    // No app-hide concept; minimize instead of SW_HIDE (which drops the taskbar entry).
    pub fn hide(self: CustomShellHandle) void {
        _ = win32.ShowWindow(self.window, win32.SW_MINIMIZE);
    }

    pub fn is_key(self: CustomShellHandle) bool {
        return win32.GetForegroundWindow() == self.window;
    }

    pub fn sync_drawable_size(self: CustomShellHandle) ContentSize {
        var rect: win32.RECT = undefined;
        _ = win32.GetClientRect(self.window, &rect);
        const scale = scale_for(self.window);
        std.debug.assert(scale > 0); // divisor below
        return .{
            .width = @as(f64, @floatFromInt(rect.right - rect.left)) / scale,
            .height = @as(f64, @floatFromInt(rect.bottom - rect.top)) / scale,
        };
    }

    pub fn deinit(self: CustomShellHandle) void {
        _ = win32.DestroyWindow(self.window);
    }
};

// Process-wide shell state. Callback tables stay global; HWND-local context
// lives in GWLP_USERDATA and is selected in WndProc.
var g_dispatch: ?MouseDispatch = null;
var g_class_registered: bool = false;
var g_titlebar_height: f32 = 37;
var g_min_w_pt: f32 = 0;
var g_min_h_pt: f32 = 0;
var g_cursor: CursorKind = .default;
var g_tracking_mouse: bool = false;
var g_tracking_nc: bool = false;
var g_hover_caption: CaptionButton = .none;
var g_pressed_caption: CaptionButton = .none;
var g_fullscreen: bool = false;
var g_saved_style: isize = 0;
var g_saved_rect: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };

fn place(hwnd: win32.HWND, x: i32, y: i32, w: i32, h: i32) void {
    const flags = win32.SWP_NOZORDER | win32.SWP_FRAMECHANGED | win32.SWP_SHOWWINDOW;
    _ = win32.SetWindowPos(hwnd, null, x, y, w, h, flags);
}
// Text-field overlay: one persistent EDIT child reused across fields.
var g_edit: ?win32.HWND = null;
var g_main_hwnd: ?win32.HWND = null;
var g_root_hwnd: ?win32.HWND = null;
var g_grab_hwnd: ?win32.HWND = null;
var g_field_visible: bool = false;
var g_active_id: u32 = 0;
var g_active_secure: bool = false;
// The field holds a secret, masked or shown (g_active_secure is only the masking).
var g_active_secret: bool = false;
var g_field_text: win32.COLORREF = 0xFFFFFF;
var g_field_bg: win32.COLORREF = 0;
var g_field_brush: ?win32.HBRUSH = null;
var g_edit_font: ?win32.HFONT = null;
var g_edit_font_px: i32 = 0;
var g_hit_test: ?HitTestFn = null;
var g_redraw: ?RedrawFn = null;
var g_paint_now: ?RedrawFn = null;
var g_ctx: ?*anyopaque = null;
// Windows exposes clipboard changes as one process-wide sequence.
var g_clipboard_last_seen: win32.DWORD = 0;
var g_clipboard_own: win32.DWORD = 0;
var g_clipboard_primed: bool = false;
// The single HWND owns one grab stream; WndProc needs this outside the paint stack.
var g_raw: ?RawDispatch = null;
var g_grabbed: bool = false;
var g_cursor_hide_steps: u32 = 0;
var g_window_close: ?WindowCloseFn = null;
var g_window_close_ctx: ?*anyopaque = null;

const RAW_DEVICE_COUNT: u32 = 2;
const CURSOR_SHOW_COUNT_LIMIT: u32 = 16;

fn surface_ctx(hwnd: win32.HWND) ?*anyopaque {
    const value = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (value == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(value)));
}

fn dispatch_ctx(hwnd: win32.HWND, fallback: *anyopaque) *anyopaque {
    return surface_ctx(hwnd) orelse fallback;
}

fn paint_now(hwnd: win32.HWND) void {
    if (g_paint_now) |pn| {
        const c = surface_ctx(hwnd) orelse (g_ctx orelse return);
        pn(c);
    }
}

const RESIZE_BORDER_PX: i32 = 6;
const CLASS_NAME = win32.L("ZiguiCustomShell");

// Settings > Accessibility > Visual effects > Animation effects, off: SPI_GETCLIENTAREAANIMATION
// reads false. A failed read keeps motion on.
pub fn reduce_motion() bool {
    const SPI_GETCLIENTAREAANIMATION: u32 = 0x1042;
    var on: win32.BOOL = win32.TRUE;
    if (win32.SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &on, 0) == 0) return false;
    return on == 0;
}

fn scale_for(hwnd: win32.HWND) f32 {
    const dpi = win32.GetDpiForWindow(hwnd);
    if (dpi == 0) return 1.0;
    return @as(f32, @floatFromInt(dpi)) / win32.USER_DEFAULT_SCREEN_DPI;
}

pub fn register_mouse_dispatch(d: MouseDispatch) void {
    g_dispatch = d;
}

pub const RawDispatch = struct {
    on_event: *const fn (ctx: *anyopaque, ev: input.InputEvent) void,
    ctx: *anyopaque,
};

pub fn register_raw_dispatch(d: RawDispatch) void {
    g_raw = d;
}

pub fn bind_surface_ctx(handle: CustomShellHandle, ctx: *anyopaque) void {
    std.debug.assert(@intFromPtr(handle.window) != 0);
    std.debug.assert(@intFromPtr(ctx) != 0);
    const value: isize = @bitCast(@intFromPtr(ctx));
    _ = win32.SetWindowLongPtrW(handle.window, win32.GWLP_USERDATA, value);
}

pub fn set_grab(on: bool) void {
    if (on == g_grabbed) return;
    g_grabbed = on;
    if (on) {
        if (grab_target_hwnd()) |hwnd| {
            g_grab_hwnd = hwnd;
            register_raw_devices(hwnd) catch {
                g_grabbed = false;
                g_grab_hwnd = null;
                return;
            };
            _ = win32.SetForegroundWindow(hwnd);
            _ = win32.SetFocus(hwnd);
            confine_cursor(hwnd);
        }
        hide_cursor();
    } else {
        g_grab_hwnd = null;
        _ = win32.ClipCursor(null);
        show_cursor();
    }
}

pub fn is_grabbed() bool {
    return g_grabbed;
}

pub fn release_grab_if_blurred() void {
    if (!g_grabbed) return;
    const hwnd = g_grab_hwnd orelse return;
    const active = win32.GetForegroundWindow() orelse {
        set_grab(false);
        return;
    };
    if (active != hwnd) set_grab(false);
}

fn grab_target_hwnd() ?win32.HWND {
    const active = win32.GetForegroundWindow();
    if (active) |hwnd| {
        if (surface_ctx(hwnd) != null) return hwnd;
    }
    return g_main_hwnd orelse g_root_hwnd;
}

// The app's first window, there from start to end.
pub fn root_hwnd() ?win32.HWND {
    return g_root_hwnd;
}

// The icon the app was built with, or the system's plain one.
pub fn app_icon() ?win32.HICON {
    const own = win32.LoadIconW(
        win32.GetModuleHandleW(null),
        win32.make_int_resource(APP_ICON_ID),
    );
    return own orelse win32.LoadIconW(null, win32.make_int_resource(IDI_APPLICATION));
}

// Owner for native modal dialogs (the file pickers): parented to the shell
// window they center over it and block its input, like NSOpenPanel runModal.
pub fn dialog_owner_hwnd() ?win32.HWND {
    return g_main_hwnd orelse g_root_hwnd;
}

// Windows-only: lets WM_NCHITTEST ask the paint layer whether a band point hits
// an interactive component (HTCLIENT) and lets caption hover request a redraw.
pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    g_hit_test = hit_test_cb;
    g_redraw = redraw_cb;
    g_ctx = ctx;
}

// A synchronous repaint, used inside the modal resize loop where the vsync thread
// message is dropped: without it the swapchain stretches until the drag ends.
pub fn register_paint_now(cb: RedrawFn) void {
    g_paint_now = cb;
}

pub fn hovered_caption_button() CaptionButton {
    return g_hover_caption;
}

pub fn apply_cursor(kind: CursorKind) void {
    g_cursor = kind;
    set_cursor(kind);
}

pub fn current_shift_down() bool {
    const state = @as(u16, @bitCast(win32.GetKeyState(@intCast(win32.VK_SHIFT))));
    return (state & win32.KEY_DOWN_MASK) != 0;
}

// Keep the display + machine awake (a stream wants this). The app re-asserts it
// every frame, so a cached value keeps the call to one per change.
var g_awake: bool = false;
pub fn set_keep_awake(on: bool) void {
    if (g_awake == on) return;
    g_awake = on;
    const flags: u32 = if (on)
        win32.ES_CONTINUOUS | win32.ES_SYSTEM_REQUIRED | win32.ES_DISPLAY_REQUIRED
    else
        win32.ES_CONTINUOUS;
    _ = win32.SetThreadExecutionState(flags);
}

fn request_redraw() void {
    if (g_redraw) |r| {
        if (g_ctx) |c| r(c);
    }
}

fn request_redraw_for(hwnd: win32.HWND) void {
    if (g_redraw) |r| {
        const c = surface_ctx(hwnd) orelse (g_ctx orelse return);
        r(c);
    }
}

fn set_cursor(kind: CursorKind) void {
    const id: u16 = switch (kind) {
        .default => win32.IDC_ARROW,
        .col_resize => win32.IDC_SIZEWE,
        .row_resize => win32.IDC_SIZENS,
        .text => win32.IDC_IBEAM,
    };
    _ = win32.SetCursor(win32.LoadCursorW(null, win32.make_int_resource(id)));
}

fn hide_cursor() void {
    std.debug.assert(g_cursor_hide_steps == 0);
    var step: u32 = 0;
    while (step < CURSOR_SHOW_COUNT_LIMIT) : (step += 1) {
        g_cursor_hide_steps += 1;
        if (win32.ShowCursor(win32.FALSE) < 0) return;
    }
    std.debug.assert(false);
}

fn show_cursor() void {
    std.debug.assert(g_cursor_hide_steps <= CURSOR_SHOW_COUNT_LIMIT);
    while (g_cursor_hide_steps > 0) {
        _ = win32.ShowCursor(win32.TRUE);
        g_cursor_hide_steps -= 1;
    }
}

fn confine_cursor(hwnd: win32.HWND) void {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    var rect: win32.RECT = undefined;
    if (win32.GetWindowRect(hwnd, &rect) == 0) return;
    std.debug.assert(rect.right > rect.left);
    std.debug.assert(rect.bottom > rect.top);
    _ = win32.ClipCursor(&rect);
}

pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    const instance = win32.GetModuleHandleW(null) orelse return error.WindowCreateFailed;
    try ensure_window_class(instance);

    g_titlebar_height = @floatCast(opts.titlebar.height);
    g_min_w_pt = @floatCast(opts.min_width);
    g_min_h_pt = @floatCast(opts.min_height);

    var title_buf: [256]u16 = undefined;
    const title_fits = opts.title[0..wide_char.cut_to(opts.title, title_buf.len - 1)];
    const tlen = std.unicode.utf8ToUtf16Le(&title_buf, title_fits) catch 0;
    std.debug.assert(tlen < title_buf.len);
    title_buf[tlen] = 0;
    const title: [*:0]const u16 = @ptrCast(&title_buf);

    const hwnd = try create_shell_window(instance, title, opts.width, opts.height);
    errdefer _ = win32.DestroyWindow(hwnd);
    const was_first = g_root_hwnd == null;
    if (was_first) g_root_hwnd = hwnd;
    errdefer {
        if (was_first) g_root_hwnd = null;
    }
    g_main_hwnd = hwnd;
    try register_raw_devices(hwnd);
    // Native Explorer drops: WM_DROPFILES lands in wnd_proc and feeds the shared
    // file-drop dispatch (the XDND / Finder counterpart). For an elevated
    // process: UIPI filters drops from a non-elevated Explorer; allowing them
    // needs ChangeWindowMessageFilterEx(WM_DROPFILES + WM_COPYDATA + 0x0049).
    win32.DragAcceptFiles(hwnd, win32.TRUE);

    style_shell_window(hwnd);
    resize_shell_window(hwnd, opts.width, opts.height);
    _ = win32.ShowWindow(hwnd, win32.SW_SHOW);
    _ = win32.UpdateWindow(hwnd);

    const theme = opts.theme orelse types.Theme.default_dark();
    return .{
        .window = hwnd,
        .metal_layer = @ptrCast(hwnd),
        .height = @floatCast(opts.height),
        .theme = theme,
        .titlebar = opts.titlebar,
    };
}

const APP_ICON_ID = 1;
const IDI_APPLICATION = 32512;

fn ensure_window_class(instance: win32.HINSTANCE) Error!void {
    if (g_class_registered) return;
    const wc = win32.WNDCLASSEXW{
        .cbSize = @sizeOf(win32.WNDCLASSEXW),
        .style = win32.CS_HREDRAW | win32.CS_VREDRAW,
        .lpfnWndProc = wnd_proc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        // The app's own icon, when its exe carries one as resource 1; Windows picks the small
        // one for the title bar and taskbar from the same resource.
        .hIcon = win32.LoadIconW(instance, win32.make_int_resource(APP_ICON_ID)),
        .hCursor = win32.LoadCursorW(null, win32.make_int_resource(win32.IDC_ARROW)),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = CLASS_NAME,
        .hIconSm = null,
    };
    if (win32.RegisterClassExW(&wc) == 0) return error.ClassRegisterFailed;
    g_class_registered = true;
}

fn create_shell_window(
    instance: win32.HINSTANCE,
    title: [*:0]const u16,
    width: f64,
    height: f64,
) Error!win32.HWND {
    // WS_OVERLAPPEDWINDOW keeps native snap; WM_NCCALCSIZE removes the frame.
    // WS_EX_NOREDIRECTIONBITMAP drops the GDI redirection surface: the renderer
    // presents through a DirectComposition visual instead (d3d11_renderer),
    // which DWM moves atomically with the frame during a live resize. Only set
    // when dcomp is available, since without it that surface is the window's
    // only image source (the renderer keys its fallback off the same probe).
    const ex_style: win32.DWORD = win32.WS_EX_APPWINDOW |
        (if (dcomp.available()) win32.WS_EX_NOREDIRECTIONBITMAP else 0);
    return win32.CreateWindowExW(
        ex_style,
        CLASS_NAME,
        title,
        win32.WS_OVERLAPPEDWINDOW | win32.WS_CLIPCHILDREN,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        @intFromFloat(width),
        @intFromFloat(height),
        null,
        null,
        instance,
        null,
    ) orelse error.WindowCreateFailed;
}

fn register_raw_devices(hwnd: win32.HWND) Error!void {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    var devices = [_]win32.RAWINPUTDEVICE{
        .{
            .usUsagePage = win32.HID_USAGE_PAGE_GENERIC,
            .usUsage = win32.HID_USAGE_GENERIC_MOUSE,
            .dwFlags = 0,
            .hwndTarget = hwnd,
        },
        .{
            .usUsagePage = win32.HID_USAGE_PAGE_GENERIC,
            .usUsage = win32.HID_USAGE_GENERIC_KEYBOARD,
            .dwFlags = 0,
            .hwndTarget = hwnd,
        },
    };
    comptime std.debug.assert(devices.len == RAW_DEVICE_COUNT);
    const ok = win32.RegisterRawInputDevices(
        &devices,
        RAW_DEVICE_COUNT,
        @sizeOf(win32.RAWINPUTDEVICE),
    );
    if (ok == 0) return error.RawInputRegisterFailed;
}

fn style_shell_window(hwnd: win32.HWND) void {
    // WM_NCCALCSIZE drops Win11 auto-rounding, so request it back from DWM.
    var corner: u32 = win32.DWMWCP_ROUND;
    const corner_attr = win32.DWMWA_WINDOW_CORNER_PREFERENCE;
    _ = win32.DwmSetWindowAttribute(hwnd, corner_attr, &corner, @sizeOf(u32));
    var border: win32.COLORREF = 0x00555555;
    const border_sz: win32.DWORD = @sizeOf(win32.COLORREF);
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_BORDER_COLOR, &border, border_sz);
}

fn resize_shell_window(hwnd: win32.HWND, width: f64, height: f64) void {
    const scale = scale_for(hwnd);
    const w_px: i32 = @intFromFloat(width * @as(f64, scale));
    const h_px: i32 = @intFromFloat(height * @as(f64, scale));
    std.debug.assert(w_px > 0);
    std.debug.assert(h_px > 0);
    const flags = win32.SWP_NOMOVE | win32.SWP_NOZORDER | win32.SWP_FRAMECHANGED;
    _ = win32.SetWindowPos(hwnd, null, 0, 0, w_px, h_px, flags);
}

fn dispatch_point(hwnd: win32.HWND, l: win32.LPARAM) [2]f32 {
    const scale = scale_for(hwnd);
    std.debug.assert(scale > 0); // divisor below
    const x: f32 = @as(f32, @floatFromInt(win32.get_x_lparam(l))) / scale;
    const y: f32 = @as(f32, @floatFromInt(win32.get_y_lparam(l))) / scale;
    return .{ x, y };
}

fn track_mouse_leave(hwnd: win32.HWND) void {
    if (g_tracking_mouse) return;
    var tme = win32.TRACKMOUSEEVENT{
        .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
        .dwFlags = win32.TME_LEAVE,
        .hwndTrack = hwnd,
        .dwHoverTime = 0,
    };
    _ = win32.TrackMouseEvent(&tme);
    g_tracking_mouse = true;
}

fn track_nc_leave(hwnd: win32.HWND) void {
    if (g_tracking_nc) return;
    var tme = win32.TRACKMOUSEEVENT{
        .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
        .dwFlags = win32.TME_LEAVE | win32.TME_NONCLIENT,
        .hwndTrack = hwnd,
        .dwHoverTime = 0,
    };
    _ = win32.TrackMouseEvent(&tme);
    g_tracking_nc = true;
}

fn clear_caption_hover(hwnd: win32.HWND) void {
    if (g_hover_caption != .none) {
        g_hover_caption = .none;
        request_redraw_for(hwnd);
    }
}

fn key_mods() KeyMods {
    const down = struct {
        fn f(vk: win32.WPARAM) bool {
            return (@as(u16, @bitCast(win32.GetKeyState(@intCast(vk)))) & win32.KEY_DOWN_MASK) != 0;
        }
    }.f;
    // Windows has no separate command key: Ctrl is the command modifier, so it
    // maps to cmd alone. The kit's shortcuts are keyed on cmd (macOS heritage)
    // and gate on !ctrl, so leaving ctrl set here would suppress copy/cut/paste.
    const ctrl = down(win32.VK_CONTROL);
    return .{
        .cmd = ctrl,
        .ctrl = false,
        .shift = down(win32.VK_SHIFT),
        .alt = down(win32.VK_MENU),
    };
}

// Dev tools (dev_type.zig): a typed key, put in the window's queue as the keyboard's own
// messages are: for the EDIT child while a native field is up, for the window otherwise. A
// character goes as its WM_CHAR units; any other key as its key-down and key-up, and the loop's
// TranslateMessage makes the WM_CHAR a real Enter, Tab, Backspace or Escape brings.
pub fn dev_inject_key(ev: KeyEvent) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(ev.code != .char or ev.ch != 0);
    const field = if (g_field_visible) g_edit else null;
    const target = field orelse g_main_hwnd orelse return;
    if (ev.code == .char) {
        var buf: [2]u16 = undefined;
        for (wide_char.units(ev.ch, &buf)) |u| dev_post(target, win32.WM_CHAR, u, 1);
        return;
    }
    const vk = vk_for_key_code(ev.code) orelse return;
    // lParam: a repeat count of 1; a key-up also says the key was down and is now released.
    dev_post(target, win32.WM_KEYDOWN, vk, 1);
    dev_post(target, win32.WM_KEYUP, vk, @bitCast(@as(usize, 0xC0000001)));
}

// A full queue refuses a message: said in the log, or a script would lose a key unseen.
fn dev_post(target: win32.HWND, msg: win32.UINT, w: win32.WPARAM, l: win32.LPARAM) void {
    if (win32.PostMessageW(target, msg, w, l) != 0) return;
    std.log.scoped(.zigui_type).warn("type: a key was not taken (message {x})", .{msg});
}

fn vk_for_key_code(code: KeyCode) ?win32.WPARAM {
    return switch (code) {
        .left => win32.VK_LEFT,
        .right => win32.VK_RIGHT,
        .up => win32.VK_UP,
        .down => win32.VK_DOWN,
        .backspace => win32.VK_BACK,
        .enter => win32.VK_RETURN,
        .tab => win32.VK_TAB,
        .escape => win32.VK_ESCAPE,
        else => null,
    };
}

fn key_code_for_vk(vk: win32.WPARAM) ?KeyCode {
    return switch (vk) {
        win32.VK_LEFT => .left,
        win32.VK_RIGHT => .right,
        win32.VK_UP => .up,
        win32.VK_DOWN => .down,
        win32.VK_BACK => .backspace,
        win32.VK_DELETE => .delete_fwd,
        win32.VK_RETURN => .enter,
        win32.VK_TAB => .tab,
        win32.VK_ESCAPE => .escape,
        win32.VK_HOME => .home,
        win32.VK_END => .end,
        win32.VK_PRIOR => .page_up,
        win32.VK_NEXT => .page_down,
        else => null,
    };
}

// Which window-control button a client-pixel point falls on (right-aligned),
// or .none. Buttons span the full band height.
fn caption_button_at(px: i32, cw: i32, scale: f32) CaptionButton {
    const btn_w: i32 = @intFromFloat(CAPTION_BTN_W * scale);
    const from_right = cw - px;
    if (from_right < 0) return .none;
    if (from_right < btn_w) return .close;
    if (from_right < 2 * btn_w) return .maximize;
    if (from_right < 3 * btn_w) return .minimize;
    return .none;
}

fn caption_from_ht(code: win32.WPARAM) CaptionButton {
    if (code == @as(win32.WPARAM, @intCast(win32.HTCLOSE))) return .close;
    if (code == @as(win32.WPARAM, @intCast(win32.HTMAXBUTTON))) return .maximize;
    if (code == @as(win32.WPARAM, @intCast(win32.HTMINBUTTON))) return .minimize;
    return .none;
}

// Custom-chrome window controls are handled here rather than left to
// DefWindowProc, which is unreliable for caption buttons on a frameless window.
fn perform_caption_action(hwnd: win32.HWND, cb: CaptionButton) void {
    switch (cb) {
        .minimize => _ = win32.ShowWindow(hwnd, win32.SW_MINIMIZE),
        .maximize => {
            const cmd = if (win32.IsZoomed(hwnd) != 0) win32.SW_RESTORE else win32.SW_MAXIMIZE;
            _ = win32.ShowWindow(hwnd, cmd);
        },
        .close => _ = win32.SendMessageW(hwnd, win32.WM_CLOSE, 0, 0),
        .none => {},
    }
}

fn hit_test(hwnd: win32.HWND, l: win32.LPARAM) win32.LRESULT {
    var wr: win32.RECT = undefined;
    _ = win32.GetWindowRect(hwnd, &wr);
    // NCHITTEST lParam is in screen coordinates; the borderless client starts at
    // the window's top-left.
    const px = win32.get_x_lparam(l) - wr.left;
    const py = win32.get_y_lparam(l) - wr.top;
    const cw = wr.right - wr.left;
    const ch = wr.bottom - wr.top;
    const scale = scale_for(hwnd);
    std.debug.assert(scale > 0); // feeds band_px + point divisions below

    // Resize borders (no border while maximized).
    if (win32.IsZoomed(hwnd) == 0) {
        const b = RESIZE_BORDER_PX;
        const on_left = px < b;
        const on_right = px >= cw - b;
        const on_top = py < b;
        const on_bottom = py >= ch - b;
        if (on_top and on_left) return win32.HTTOPLEFT;
        if (on_top and on_right) return win32.HTTOPRIGHT;
        if (on_bottom and on_left) return win32.HTBOTTOMLEFT;
        if (on_bottom and on_right) return win32.HTBOTTOMRIGHT;
        if (on_left) return win32.HTLEFT;
        if (on_right) return win32.HTRIGHT;
        if (on_top) return win32.HTTOP;
        if (on_bottom) return win32.HTBOTTOM;
    }

    const band_px: i32 = @intFromFloat(g_titlebar_height * scale);
    // Fullscreen draws no caption buttons and has no window to drag, as on Linux.
    if (py < band_px and !g_fullscreen) {
        switch (caption_button_at(px, cw, scale)) {
            .close => return win32.HTCLOSE,
            .maximize => return win32.HTMAXBUTTON,
            .minimize => return win32.HTMINBUTTON,
            .none => {},
        }
        if (g_hit_test) |ht| {
            const c = surface_ctx(hwnd) orelse (g_ctx orelse return win32.HTCAPTION);
            const x_pt = @as(f32, @floatFromInt(px)) / scale;
            const y_pt = @as(f32, @floatFromInt(py)) / scale;
            if (ht(c, x_pt, y_pt, g_titlebar_height)) return win32.HTCLIENT;
        }
        return win32.HTCAPTION;
    }
    return win32.HTCLIENT;
}

fn wnd_proc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    w: win32.WPARAM,
    l: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    switch (msg) {
        win32.WM_NCCALCSIZE => if (handle_nc_calc_size(hwnd, w, l)) |r| return r,
        win32.WM_GETMINMAXINFO => return handle_minmax(hwnd, l),
        win32.WM_NCHITTEST => return hit_test(hwnd, l),
        win32.WM_INPUT => return handle_raw_input(hwnd, w, l),
        win32.WM_NCMOUSEMOVE,
        win32.WM_NCMOUSELEAVE,
        win32.WM_NCLBUTTONDOWN,
        win32.WM_NCLBUTTONUP,
        => if (handle_caption_message(hwnd, msg, w)) |r| return r,
        win32.WM_ACTIVATE => handle_activate(w),
        win32.WM_SETFOCUS => if (refocus_field(hwnd)) return 0,
        win32.WM_CAPTURECHANGED => handle_capture_changed(hwnd, l),
        win32.WM_KILLFOCUS => set_grab(false),
        win32.WM_ERASEBKGND => return 1,
        win32.WM_ENTERSIZEMOVE,
        win32.WM_SIZE,
        win32.WM_EXITSIZEMOVE,
        => handle_size_message(hwnd, msg),
        win32.WM_TIMER => if (handle_resize_timer(hwnd, w)) |r| return r,
        win32.WM_DISPLAYCHANGE,
        win32.WM_DPICHANGED,
        win32.WM_SETTINGCHANGE,
        => display_cache_reset(),
        win32.WM_TIMECHANGE => napi_time.reread_zone(),
        win32.WM_CTLCOLOREDIT => if (handle_edit_color(w)) |r| return r,
        win32.WM_SETCURSOR => if (handle_set_cursor(l)) |r| return r,
        win32.WM_CLOSE => return handle_close(hwnd),
        win32.WM_DESTROY => return handle_destroy(hwnd),
        win32.WM_MOUSEMOVE,
        win32.WM_MOUSELEAVE,
        win32.WM_LBUTTONDOWN,
        win32.WM_LBUTTONUP,
        win32.WM_RBUTTONDOWN,
        win32.WM_RBUTTONUP,
        win32.WM_MBUTTONDOWN,
        win32.WM_MBUTTONUP,
        win32.WM_MOUSEWHEEL,
        win32.WM_MOUSEHWHEEL,
        => return handle_mouse_message(hwnd, msg, w, l),
        win32.WM_KEYDOWN,
        win32.WM_KEYUP,
        win32.WM_SYSKEYDOWN,
        win32.WM_SYSKEYUP,
        win32.WM_CHAR,
        => if (handle_key_message(hwnd, msg, w)) |r| return r,
        win32.WM_DROPFILES => return handle_drop_files(hwnd, w),
        else => napi_notifications.on_message(hwnd, msg),
    }
    return win32.DefWindowProcW(hwnd, msg, w, l);
}

fn handle_nc_calc_size(
    hwnd: win32.HWND,
    w: win32.WPARAM,
    l: win32.LPARAM,
) ?win32.LRESULT {
    if (w == 0) return null;
    if (win32.IsZoomed(hwnd) != 0) {
        const params: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(l)));
        const padded = win32.GetSystemMetrics(win32.SM_CXPADDEDBORDER);
        const fx = win32.GetSystemMetrics(win32.SM_CXFRAME) + padded;
        const fy = win32.GetSystemMetrics(win32.SM_CYFRAME) + padded;
        params.rgrc[0].left += fx;
        params.rgrc[0].right -= fx;
        params.rgrc[0].top += fy;
        params.rgrc[0].bottom -= fy;
    }
    return 0;
}

fn handle_minmax(hwnd: win32.HWND, l: win32.LPARAM) win32.LRESULT {
    const mmi: *win32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(l)));
    const scale = scale_for(hwnd);
    mmi.ptMinTrackSize.x = @intFromFloat(g_min_w_pt * scale);
    mmi.ptMinTrackSize.y = @intFromFloat(g_min_h_pt * scale);
    return 0;
}

// The window got the keyboard back (reactivated by a click, Alt+Tab or a restore: the default
// activation focuses the top-level window). A field of this window that is still the focused
// one takes it on, or the keys typed next would reach no field while its caret blinks on.
// A window whose field is not up keeps the focus itself.
fn refocus_field(hwnd: win32.HWND) bool {
    if (!g_field_visible) return false;
    const edit = g_edit orelse return false;
    if (win32.GetParent(edit) != hwnd) return false;
    _ = win32.SetFocus(edit);
    return true;
}

fn handle_activate(w: win32.WPARAM) void {
    const state = w & 0xFFFF;
    if (state == win32.WA_INACTIVE) return set_grab(false);
    napi_time.reread_zone(); // the zone may have changed while away
}

fn handle_caption_message(
    hwnd: win32.HWND,
    msg: win32.UINT,
    w: win32.WPARAM,
) ?win32.LRESULT {
    switch (msg) {
        win32.WM_NCMOUSEMOVE => {
            track_nc_leave(hwnd);
            const hovered = caption_from_ht(w);
            if (hovered != g_hover_caption) {
                g_hover_caption = hovered;
                request_redraw_for(hwnd);
            }
        },
        win32.WM_NCMOUSELEAVE => {
            g_tracking_nc = false;
            clear_caption_hover(hwnd);
        },
        win32.WM_NCLBUTTONDOWN => {
            const cb = caption_from_ht(w);
            if (cb != .none) {
                g_pressed_caption = cb;
                return 0; // act on release for a reliable custom-chrome button
            }
        },
        win32.WM_NCLBUTTONUP => {
            const cb = caption_from_ht(w);
            const pressed = g_pressed_caption;
            g_pressed_caption = .none;
            if (cb != .none and cb == pressed) {
                perform_caption_action(hwnd, cb);
                return 0;
            }
        },
        else => std.debug.assert(false),
    }
    return null;
}

fn handle_size_message(hwnd: win32.HWND, msg: win32.UINT) void {
    switch (msg) {
        win32.WM_ENTERSIZEMOVE => {
            // The modal resize loop drives WM_SIZE synchronously and starves vsync.
            loop.resizing.store(true, .seq_cst);
            g_resize_paint_due = false;
            g_resize_last_qpc = 0; // the drag's first WM_SIZE paints immediately
            // USER_TIMER_MINIMUM. WM_TIMER is delivered inside the modal loop once
            // the input burst pauses, so a throttled trailing size still paints.
            _ = win32.SetTimer(hwnd, RESIZE_TIMER_ID, 10, null);
        },
        win32.WM_SIZE => {
            if (loop.resizing.load(.seq_cst)) {
                resize_paint_step(hwnd);
            } else {
                request_redraw_for(hwnd);
            }
        },
        win32.WM_EXITSIZEMOVE => {
            _ = win32.KillTimer(hwnd, RESIZE_TIMER_ID);
            loop.resizing.store(false, .seq_cst);
            g_resize_paint_due = false;
            paint_now(hwnd); // the final size always renders, unthrottled
        },
        else => std.debug.assert(false),
    }
}

// Modal-resize paint pacing. WM_SIZE arrives at mouse input rate, and each
// synchronous paint blocks the modal loop: DefWindowProc cannot process the next
// mouse move (so the window border cannot follow the hand) until the paint
// returns. Painting every WM_SIZE therefore makes the drag track paint latency
// instead of the cursor, and re-runs ResizeBuffers (a full GPU drain) per mouse
// move. Capping paints at one per ~8ms keeps content near-refresh-rate while the
// loop drains input between frames, which is what makes the border feel glued to
// the cursor (macOS gets the same pacing for free from the window server).
const RESIZE_TIMER_ID: usize = 0x7A67; // arbitrary nonzero id, private to this class
const RESIZE_PAINT_MIN_MS: i64 = 8;
var g_resize_paint_due: bool = false; // a WM_SIZE was throttled; the timer owes a paint
var g_resize_last_qpc: i64 = 0;
var g_qpc_freq: i64 = 0;

fn resize_paint_step(hwnd: win32.HWND) void {
    if (g_qpc_freq == 0) _ = win32.QueryPerformanceFrequency(&g_qpc_freq);
    var now: i64 = 0;
    _ = win32.QueryPerformanceCounter(&now);
    // One paint per compositor frame, gated on the vblank the vsync thread
    // publishes during the drag: a free-running paint grid (any fixed interval)
    // beats against the refresh rate, which the eye reads as micro-stutter.
    // Falls back to a fixed throttle until the first vblank lands.
    const vblank = loop.vblank_qpc.load(.seq_cst);
    const gate_open = if (vblank != 0)
        vblank > g_resize_last_qpc
    else
        now - g_resize_last_qpc >= @divTrunc(g_qpc_freq * RESIZE_PAINT_MIN_MS, 1000);
    if (!gate_open) {
        g_resize_paint_due = true; // coalesce: the next WM_SIZE or WM_TIMER paints
        return;
    }
    g_resize_last_qpc = now;
    g_resize_paint_due = false;
    paint_now(hwnd); // paints the current client rect, so coalescing stays correct
}

fn handle_resize_timer(hwnd: win32.HWND, w: win32.WPARAM) ?win32.LRESULT {
    if (w != RESIZE_TIMER_ID) return null;
    if (loop.resizing.load(.seq_cst) and g_resize_paint_due) resize_paint_step(hwnd);
    return 0;
}

fn handle_edit_color(w: win32.WPARAM) ?win32.LRESULT {
    const hdc: win32.HDC = @ptrFromInt(w);
    _ = win32.SetTextColor(hdc, g_field_text);
    _ = win32.SetBkColor(hdc, g_field_bg);
    if (g_field_brush) |br| return @bitCast(@intFromPtr(br));
    return null;
}

fn handle_set_cursor(l: win32.LPARAM) ?win32.LRESULT {
    if (win32.get_x_lparam(l) != win32.HTCLIENT) return null;
    set_cursor(g_cursor);
    return 1;
}

fn handle_close(hwnd: win32.HWND) win32.LRESULT {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    notify_window_close(hwnd);
    retire_surface_ctx(hwnd);
    _ = win32.DestroyWindow(hwnd);
    return 0;
}

fn handle_destroy(hwnd: win32.HWND) win32.LRESULT {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    if (g_grab_hwnd == hwnd) set_grab(false);
    // A window closed in the middle of a drag takes the drag with it: the capture change its
    // teardown sends must not release into a window that is going away.
    if (win32.GetCapture() == hwnd) g_left_held = false;
    napi_notifications.cleanup(hwnd);
    if (g_main_hwnd == hwnd) g_main_hwnd = g_root_hwnd;
    if (g_root_hwnd == hwnd) {
        // Stop vsync first so WM_QUIT is not starved by paints against a dying HWND.
        loop.quitting = true;
        loop.stop_all_vsync();
        win32.PostQuitMessage(0);
    }
    return 0;
}

fn notify_window_close(hwnd: win32.HWND) void {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    const cb = g_window_close orelse return;
    const ctx = g_window_close_ctx orelse return;
    cb(ctx, @ptrFromInt(@intFromPtr(hwnd)));
}

fn retire_surface_ctx(hwnd: win32.HWND) void {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    const closing = surface_ctx(hwnd) orelse return;
    const fallback = if (g_root_hwnd != null and g_root_hwnd != hwnd)
        surface_ctx(g_root_hwnd.?)
    else
        null;
    if (g_ctx == closing) g_ctx = fallback;
    if (g_dispatch) |*d| {
        if (d.ctx == closing) {
            if (fallback) |f| d.ctx = f;
        }
    }
    if (g_raw) |*d| {
        if (d.ctx == closing) {
            if (fallback) |f| d.ctx = f;
        }
    }
    _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
}

fn handle_mouse_message(
    hwnd: win32.HWND,
    msg: win32.UINT,
    w: win32.WPARAM,
    l: win32.LPARAM,
) win32.LRESULT {
    if (g_grabbed) return 0;
    switch (msg) {
        win32.WM_MOUSEMOVE => handle_mouse_move(hwnd, w, l),
        win32.WM_MOUSELEAVE => handle_mouse_leave(hwnd),
        win32.WM_LBUTTONDOWN => {
            handle_mouse_down(hwnd, l);
            // Held, the button keeps the pointer: a drag that leaves the window still reaches
            // whatever it started on (a divider, a slider, a field's selection) until release.
            g_left_held = true;
            _ = win32.SetCapture(hwnd);
        },
        win32.WM_LBUTTONUP => {
            const held = g_left_held;
            g_left_held = false; // before the release: losing the capture is not a second up
            _ = win32.ReleaseCapture();
            if (held) if (g_dispatch) |d| d.on_up(dispatch_ctx(hwnd, d.ctx));
        },
        win32.WM_RBUTTONDOWN => handle_mouse_right_down(hwnd, l),
        win32.WM_MBUTTONDOWN => handle_mouse_middle_down(hwnd, l),
        win32.WM_MOUSEWHEEL => handle_mouse_wheel(hwnd, w),
        win32.WM_MOUSEHWHEEL => handle_mouse_hwheel(hwnd, w),
        win32.WM_RBUTTONUP,
        win32.WM_MBUTTONUP,
        => {},
        else => std.debug.assert(false),
    }
    return 0;
}

fn handle_mouse_move(hwnd: win32.HWND, w: win32.WPARAM, l: win32.LPARAM) void {
    clear_caption_hover(hwnd);
    if (g_dispatch) |d| {
        track_mouse_leave(hwnd);
        const p = dispatch_point(hwnd, l);
        // A move with the left button held since a press here is a drag: it feeds the
        // control the press captured.
        if (g_left_held and w & win32.MK_LBUTTON != 0) {
            d.on_drag(dispatch_ctx(hwnd, d.ctx), p[0], p[1]);
        } else {
            d.on_move(dispatch_ctx(hwnd, d.ctx), p[0], p[1]);
        }
    }
}

// The left button went down in a window and has not come up there. A capture taken away
// (another window activated, a system dialog) ends the drag as a release would.
var g_left_held = false;

fn handle_capture_changed(hwnd: win32.HWND, l: win32.LPARAM) void {
    const to: ?win32.HWND = @ptrFromInt(@as(usize, @bitCast(l)));
    if (!g_left_held or to == hwnd) return;
    g_left_held = false;
    if (g_dispatch) |d| d.on_up(dispatch_ctx(hwnd, d.ctx));
}

fn handle_mouse_leave(hwnd: win32.HWND) void {
    g_tracking_mouse = false;
    if (g_dispatch) |d| d.on_exit(dispatch_ctx(hwnd, d.ctx));
}

fn handle_mouse_down(hwnd: win32.HWND, l: win32.LPARAM) void {
    if (g_dispatch) |d| {
        const p = dispatch_point(hwnd, l);
        d.on_down(dispatch_ctx(hwnd, d.ctx), p[0], p[1]);
    }
}

fn handle_mouse_right_down(hwnd: win32.HWND, l: win32.LPARAM) void {
    if (g_dispatch) |d| {
        const p = dispatch_point(hwnd, l);
        d.on_right_down(dispatch_ctx(hwnd, d.ctx), p[0], p[1]);
    }
}

fn handle_mouse_middle_down(hwnd: win32.HWND, l: win32.LPARAM) void {
    if (g_dispatch) |d| {
        const p = dispatch_point(hwnd, l);
        d.on_middle_down(dispatch_ctx(hwnd, d.ctx), p[0], p[1]);
    }
}

// Newline-joined plain absolute paths, the form the shared decoder accepts
// directly. Sized to the decoder's own capacity; GUI-thread only, and consumed
// (copied) inside the dispatch below, so one static scratch is enough.
var g_drop_scratch: [8192]u8 = undefined;

fn handle_drop_files(hwnd: win32.HWND, w: win32.WPARAM) win32.LRESULT {
    if (w == 0) return 0;
    const hdrop: win32.HDROP = @ptrFromInt(w);
    defer win32.DragFinish(hdrop);
    const d = g_dispatch orelse return 0;

    // The drop point arrives in client px; points = px / scale (dispatch_point's math).
    var pt = win32.POINT{ .x = 0, .y = 0 };
    _ = win32.DragQueryPoint(hdrop, &pt);
    const scale = scale_for(hwnd);
    std.debug.assert(scale > 0); // divisor below
    const x = @as(f32, @floatFromInt(pt.x)) / scale;
    const y = @as(f32, @floatFromInt(pt.y)) / scale;

    const count = win32.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
    var out: usize = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var wbuf: [1024]u16 = undefined;
        const n = win32.DragQueryFileW(hdrop, i, &wbuf, wbuf.len);
        if (n == 0) continue;
        // Worst case 3 UTF-8 bytes per UTF-16 unit, +1 for the separator; a
        // drop past the scratch keeps what already fit (decoder caps at 32 anyway).
        if (out + 1 + @as(usize, n) * 3 > g_drop_scratch.len) break;
        if (out > 0) {
            g_drop_scratch[out] = '\n';
            out += 1;
        }
        const written = std.unicode.utf16LeToUtf8(g_drop_scratch[out..], wbuf[0..n]) catch continue;
        out += written;
    }
    if (out > 0) d.on_file_drop(dispatch_ctx(hwnd, d.ctx), &g_drop_scratch, out, x, y);
    return 0;
}

fn handle_mouse_wheel(hwnd: win32.HWND, w: win32.WPARAM) void {
    if (g_dispatch) |d| {
        const raw_delta = win32.get_wheel_delta_wparam(w);
        const notches = @as(f32, @floatFromInt(raw_delta)) / win32.WHEEL_DELTA;
        // With Shift held the wheel scrolls across, as Windows' own lists do.
        const shift_state: u16 = @bitCast(win32.GetKeyState(@intCast(win32.VK_SHIFT)));
        const shift = (shift_state & win32.KEY_DOWN_MASK) != 0;
        if (shift) return d.on_scroll(dispatch_ctx(hwnd, d.ctx), notches * 40.0, 0);
        d.on_scroll(dispatch_ctx(hwnd, d.ctx), 0, notches * 40.0);
    }
}

// A tilt wheel or a touchpad's sideways swipe: positive is to the right, which reveals what lies
// to the right, so the content moves left (a negative dx, as X11's button 7).
fn handle_mouse_hwheel(hwnd: win32.HWND, w: win32.WPARAM) void {
    if (g_dispatch) |d| {
        const raw_delta = win32.get_wheel_delta_wparam(w);
        const notches = @as(f32, @floatFromInt(raw_delta)) / win32.WHEEL_DELTA;
        d.on_scroll(dispatch_ctx(hwnd, d.ctx), -notches * 40.0, 0);
    }
}

fn handle_key_message(hwnd: win32.HWND, msg: win32.UINT, w: win32.WPARAM) ?win32.LRESULT {
    if (g_grabbed) return 0;
    switch (msg) {
        win32.WM_KEYDOWN, win32.WM_SYSKEYDOWN => return handle_key_down(hwnd, w),
        win32.WM_KEYUP, win32.WM_SYSKEYUP => return 0,
        win32.WM_CHAR => return handle_char(hwnd, w),
        else => std.debug.assert(false),
    }
    return null;
}

fn handle_key_down(hwnd: win32.HWND, w: win32.WPARAM) ?win32.LRESULT {
    if (g_dispatch) |d| {
        if (key_code_for_vk(w)) |code| {
            d.on_key(dispatch_ctx(hwnd, d.ctx), .{ .code = code, .ch = 0, .mods = key_mods() });
            // The control character the layout makes of this key (Ctrl+Enter's LF, which
            // WM_CHAR would read as Ctrl+J) is the key just handed over, not a second one.
            drop_key_char(hwnd);
            return 0;
        }
        // A Ctrl chord the layout makes no character for (Ctrl+digit, Ctrl+Alt+letter,
        // Ctrl+comma) brings no WM_CHAR, so it is the app's key from here. One that does
        // (Ctrl+letter's control character, AltGr text) arrives as that WM_CHAR instead.
        // A control character outside Ctrl+A..Ctrl+Z (Ctrl+[ makes 0x1B) names no letter the
        // WM_CHAR path could dispatch, so that chord is this path's too.
        const mods = key_mods();
        const pending = pending_char(hwnd);
        const no_letter = if (pending) |c| c < 0x20 and (c == 0 or c > 0x1A) else true;
        if (mods.cmd and no_letter) {
            if (field_key.chord_char(w)) |ch| {
                d.on_key(dispatch_ctx(hwnd, d.ctx), .{ .code = .char, .ch = ch, .mods = mods });
                return 0;
            }
        }
    }
    return null;
}

// The character the key-down being handled turns into, already queued by TranslateMessage,
// or null when it makes none. A dead key (an accent waiting for its letter) counts: it is
// typing, and arrives as WM_DEADCHAR, the message right after WM_CHAR.
fn pending_char(hwnd: win32.HWND) ?u16 {
    comptime std.debug.assert(win32.WM_DEADCHAR == win32.WM_CHAR + 1);
    var m: win32.MSG = undefined;
    const first = win32.WM_CHAR;
    const last = win32.WM_DEADCHAR;
    if (win32.PeekMessageW(&m, hwnd, first, last, win32.PM_NOREMOVE) == 0) return null;
    return @truncate(m.wParam);
}

// Takes the queued WM_CHAR of the key-down just handled off the queue when it is a control
// character; a printable one (a key that types) stays. A window filter also matches its
// children's messages, so one queued for the field's EDIT child is left for it.
fn drop_key_char(hwnd: win32.HWND) void {
    var m: win32.MSG = undefined;
    const first = win32.WM_CHAR;
    if (win32.PeekMessageW(&m, hwnd, first, first, win32.PM_NOREMOVE) == 0) return;
    if (m.hwnd != hwnd) return;
    if (!field_key.control_char(@as(u16, @truncate(m.wParam)))) return;
    _ = win32.PeekMessageW(&m, hwnd, first, first, win32.PM_REMOVE);
    std.debug.assert(m.hwnd == hwnd);
}

// An app shortcut typed in a field, handed to the window's app as the same key event it gets
// with no field focused: a letter, digit or punctuation as its character, an arrow as itself.
fn forward_chord(top: win32.HWND, vk: win32.WPARAM, mods: KeyMods) void {
    const d = g_dispatch orelse return;
    if (field_key.chord_char(vk)) |ch| {
        d.on_key(dispatch_ctx(top, d.ctx), .{ .code = .char, .ch = ch, .mods = mods });
    } else if (key_code_for_vk(vk)) |code| {
        d.on_key(dispatch_ctx(top, d.ctx), .{ .code = code, .ch = 0, .mods = mods });
    }
}

// Set when an app chord left the field: its control character (Ctrl+K's 0x0B) is not the
// EDIT's to act on.
var g_drop_control_char = false;

// The first half of a character that arrives as two WM_CHARs (an emoji, a rare ideograph).
var g_char_pending: u16 = 0;

fn handle_char(hwnd: win32.HWND, w: win32.WPARAM) win32.LRESULT {
    if (g_dispatch) |d| {
        const mods = key_mods();
        const raw: u21 = wide_char.joined(&g_char_pending, @truncate(w)) orelse return 0;
        const ch: u21 = if (mods.cmd and raw >= 0x01 and raw <= 0x1A) raw + 0x60 else raw;
        const printable = ch >= 0x20 and ch != 0x7F;
        const cmd_letter = mods.cmd and ch >= 'a' and ch <= 'z';
        if (printable or cmd_letter) {
            d.on_key(dispatch_ctx(hwnd, d.ctx), .{ .code = .char, .ch = ch, .mods = mods });
        }
    }
    return 0;
}

fn handle_raw_input(hwnd: win32.HWND, w: win32.WPARAM, l: win32.LPARAM) win32.LRESULT {
    if (!g_grabbed) {
        return win32.DefWindowProcW(hwnd, win32.WM_INPUT, w, l);
    }
    if (g_raw == null) {
        return win32.DefWindowProcW(hwnd, win32.WM_INPUT, w, l);
    }
    const raw_handle: win32.HRAWINPUT = @ptrFromInt(@as(usize, @bitCast(l)));
    std.debug.assert(@intFromPtr(raw_handle) != 0);
    var raw: win32.RAWINPUT = undefined;
    var size: win32.UINT = @sizeOf(win32.RAWINPUT);
    const got = win32.GetRawInputData(
        raw_handle,
        win32.RID_INPUT,
        &raw,
        &size,
        @sizeOf(win32.RAWINPUTHEADER),
    );
    if (got == win32.RAW_INPUT_ERROR) {
        return win32.DefWindowProcW(hwnd, win32.WM_INPUT, w, l);
    }
    if (got < @sizeOf(win32.RAWINPUTHEADER)) {
        return win32.DefWindowProcW(hwnd, win32.WM_INPUT, w, l);
    }
    switch (raw.header.dwType) {
        win32.RIM_TYPEMOUSE => raw_mouse(hwnd, &raw.data.mouse),
        win32.RIM_TYPEKEYBOARD => raw_keyboard(hwnd, &raw.data.keyboard),
        else => {},
    }
    return win32.DefWindowProcW(hwnd, win32.WM_INPUT, w, l);
}

fn raw_mouse(hwnd: win32.HWND, m: *const win32.RAWMOUSE) void {
    const d = g_raw orelse return;
    const ctx = dispatch_ctx(hwnd, d.ctx);
    const relative = (m.usFlags & win32.MOUSE_MOVE_ABSOLUTE) == 0;
    if (relative and (m.lLastX != 0 or m.lLastY != 0)) {
        d.on_event(ctx, .{ .motion = .{
            .dx = @floatFromInt(m.lLastX),
            .dy = @floatFromInt(m.lLastY),
        } });
    }
    const mods = mods_from_keys();
    const flags = m.buttons.data.usButtonFlags;
    if ((flags & win32.RI_MOUSE_LEFT_BUTTON_DOWN) != 0) raw_button(ctx, .left, true, mods);
    if ((flags & win32.RI_MOUSE_LEFT_BUTTON_UP) != 0) raw_button(ctx, .left, false, mods);
    if ((flags & win32.RI_MOUSE_RIGHT_BUTTON_DOWN) != 0) raw_button(ctx, .right, true, mods);
    if ((flags & win32.RI_MOUSE_RIGHT_BUTTON_UP) != 0) raw_button(ctx, .right, false, mods);
    if ((flags & win32.RI_MOUSE_MIDDLE_BUTTON_DOWN) != 0) raw_button(ctx, .middle, true, mods);
    if ((flags & win32.RI_MOUSE_MIDDLE_BUTTON_UP) != 0) raw_button(ctx, .middle, false, mods);
    if ((flags & win32.RI_MOUSE_BUTTON_4_DOWN) != 0) raw_button(ctx, .other, true, mods);
    if ((flags & win32.RI_MOUSE_BUTTON_4_UP) != 0) raw_button(ctx, .other, false, mods);
    if ((flags & win32.RI_MOUSE_BUTTON_5_DOWN) != 0) raw_button(ctx, .other, true, mods);
    if ((flags & win32.RI_MOUSE_BUTTON_5_UP) != 0) raw_button(ctx, .other, false, mods);
    if ((flags & win32.RI_MOUSE_WHEEL) != 0) {
        raw_wheel(ctx, 0, wheel_units(m.buttons.data.usButtonData));
    }
    if ((flags & win32.RI_MOUSE_HWHEEL) != 0) {
        raw_wheel(ctx, wheel_units(m.buttons.data.usButtonData), 0);
    }
}

fn raw_keyboard(hwnd: win32.HWND, k: *const win32.RAWKEYBOARD) void {
    const d = g_raw orelse return;
    const ctx = dispatch_ctx(hwnd, d.ctx);
    const down = (k.Flags & win32.RI_KEY_BREAK) == 0;
    const scancode = raw_scancode(k.MakeCode, k.Flags);
    if (down and k.VKey == @as(win32.WORD, @intCast(win32.VK_ESCAPE))) {
        set_grab(false);
        return;
    }
    if (scancode == 0) return;
    d.on_event(ctx, .{ .key = .{
        .scancode = scancode,
        .down = down,
        .repeat = false,
        .mods = mods_from_keys(),
    } });
}

fn raw_scancode(make_code: win32.WORD, flags: win32.WORD) u16 {
    if (make_code == 0) return 0;
    if ((flags & win32.RI_KEY_E0) != 0) return 0xE000 | make_code;
    if ((flags & win32.RI_KEY_E1) != 0) return 0xE100 | make_code;
    return make_code;
}

fn raw_button(ctx: *anyopaque, button: input.Button, down: bool, mods: input.Mods) void {
    const d = g_raw orelse return;
    d.on_event(ctx, .{ .button = .{ .button = button, .down = down, .mods = mods } });
}

fn raw_wheel(ctx: *anyopaque, dx: f32, dy: f32) void {
    const d = g_raw orelse return;
    if (dx == 0 and dy == 0) return;
    d.on_event(ctx, .{ .wheel = .{ .dx = dx, .dy = dy } });
}

fn wheel_units(data: win32.WORD) f32 {
    const signed: i16 = @bitCast(data);
    return @as(f32, @floatFromInt(signed)) / win32.WHEEL_DELTA * 40.0;
}

fn mods_from_keys() input.Mods {
    return .{
        .left_shift = key_state_down(win32.VK_LSHIFT),
        .right_shift = key_state_down(win32.VK_RSHIFT),
        .left_control = key_state_down(win32.VK_LCONTROL),
        .right_control = key_state_down(win32.VK_RCONTROL),
        .left_option = key_state_down(win32.VK_LMENU),
        .right_option = key_state_down(win32.VK_RMENU),
        .left_command = key_state_down(win32.VK_LWIN),
        .right_command = key_state_down(win32.VK_RWIN),
        .caps_lock = key_state_toggled(win32.VK_CAPITAL),
    };
}

fn key_state_down(vk: win32.WPARAM) bool {
    const state = @as(u16, @bitCast(win32.GetKeyState(@intCast(vk))));
    return (state & win32.KEY_DOWN_MASK) != 0;
}

fn key_state_toggled(vk: win32.WPARAM) bool {
    const state = @as(u16, @bitCast(win32.GetKeyState(@intCast(vk))));
    return (state & 1) != 0;
}

// Focused text fields use one native EDIT child so IME/caret behavior stays
// native. The control is never shown (seed_text_field only focuses it); the kit
// draws the text, selection, and caret itself, so the child needs no surface -
// which is what keeps this working under WS_EX_NOREDIRECTIONBITMAP too.
fn ensure_edit(parent: win32.HWND) ?win32.HWND {
    if (g_edit) |e| return e;
    const instance = win32.GetModuleHandleW(null);
    g_edit = win32.CreateWindowExW(
        0,
        win32.L("EDIT"),
        win32.L(""),
        win32.WS_CHILD | win32.ES_LEFT | win32.ES_AUTOHSCROLL,
        0,
        0,
        10,
        10,
        parent,
        null,
        instance,
        null,
    );
    if (g_edit) |e| {
        subclass_edit(e);
        // The kit draws the focused field. Under the composed surface the control is never
        // seen; without DirectComposition it would paint over the kit's text, so there it gets
        // an empty region: it still takes keys and the IME, and shows nothing.
        if (!dcomp.available()) {
            _ = win32.SetWindowRgn(e, win32.CreateRectRgn(0, 0, 0, 0), win32.FALSE);
        }
        // The kit's fields hold a fixed size. Without a limit of its own the control takes any
        // length, and what the app reads back is then cut short of what the person sees.
        _ = win32.SendMessageW(e, win32.EM_LIMITTEXT, FIELD_UNITS_LIMIT, 0);
        _ = win32.SendMessageW(e, win32.EM_SETWORDBREAKPROC, 0, @bitCast(@intFromPtr(&word_break)));
    }
    return g_edit;
}

// A key the focused field saw but leaves to the app (Enter, Escape, Tab and Shift+Tab always;
// Up and Down while a completion popup asks for them). The app polls it once.
pub const FieldKey = field_key.FieldKey;
var g_field_special: ?FieldKey = null;
var g_field_intercept: bool = false;

pub fn text_field_special() ?FieldKey {
    defer g_field_special = null;
    return g_field_special;
}

pub fn set_field_intercept(on: bool) void {
    g_field_intercept = on;
}

// The EDIT child's own procedure, kept to forward every message to.
var g_edit_proc: ?win32.WNDPROC = null;

// The plain EDIT keeps one undo step and Ctrl+Z toggles it; Ctrl+Y may toggle it back only
// right after an undo, before any new edit.
var g_redo_ready = false;

// A chord the plain EDIT lacks or gets wrong, done on the control itself (through its own
// procedure, so it is not mistaken for a new edit here).
fn apply_chord(edit: win32.HWND, prev: win32.WNDPROC, c: field_key.Chord) void {
    switch (c) {
        .select_all => {
            _ = win32.CallWindowProcW(prev, edit, win32.EM_SETSEL, 0, -1);
            // All selected, the caret is the end and the anchor the start, as the EDIT has
            // them: a Shift+press then extends from the start.
            const all = edit_selection(edit, prev);
            g_set_sel = .{ @intCast(all[0]), @intCast(all[1]) };
        },
        .undo => {
            _ = win32.CallWindowProcW(prev, edit, win32.EM_UNDO, 0, 0);
            g_redo_ready = true;
        },
        .redo => {
            if (!g_redo_ready) return;
            _ = win32.CallWindowProcW(prev, edit, win32.EM_UNDO, 0, 0);
            g_redo_ready = false;
        },
        .delete_word_back => {
            const sel = edit_selection(edit, prev);
            if (sel[0] == sel[1]) {
                var wbuf: [FIELD_UNITS_BUF]u16 = undefined;
                const text = edit_text(edit, prev, &wbuf);
                // A password is one word: its punctuation must not show through as stops.
                const at = @min(sel[1], text.len);
                const from = if (g_active_secure) 0 else field_key.word_left(text, at);
                if (from == sel[1]) return;
                _ = win32.CallWindowProcW(prev, edit, win32.EM_SETSEL, from, @intCast(sel[1]));
            }
            const nothing = [1:0]u16{0};
            const with: win32.LPARAM = @bitCast(@intFromPtr(&nothing));
            _ = win32.CallWindowProcW(prev, edit, win32.EM_REPLACESEL, 1, with);
            g_redo_ready = false;
        },
        .word_left,
        .word_right,
        .extend_word_left,
        .extend_word_right,
        => move_by_word(edit, prev, c),
    }
}

// The EDIT's selection in UTF-16 units, start first, asked of its own procedure.
fn edit_selection(edit: win32.HWND, prev: win32.WNDPROC) [2]usize {
    var start: win32.DWORD = 0;
    var end: win32.DWORD = 0;
    const end_at: win32.LPARAM = @bitCast(@intFromPtr(&end));
    _ = win32.CallWindowProcW(prev, edit, win32.EM_GETSEL, @intFromPtr(&start), end_at);
    std.debug.assert(start <= end);
    return .{ start, end };
}

// The EDIT's text in UTF-16 units, read into `wbuf` through its own procedure.
fn edit_text(edit: win32.HWND, prev: win32.WNDPROC, wbuf: *[FIELD_UNITS_BUF]u16) []const u16 {
    const into: win32.LPARAM = @bitCast(@intFromPtr(wbuf));
    const got = win32.CallWindowProcW(prev, edit, win32.WM_GETTEXT, wbuf.len, into);
    const n: usize = @intCast(@max(got, 0));
    std.debug.assert(n < wbuf.len);
    return wbuf[0..n];
}

// The fixed end of a selection Ctrl+Shift+arrows grew, so the next one moves the other end. A
// selection made some other way is taken as anchored at its start.
var g_word_anchor: ?usize = null;

fn move_by_word(edit: win32.HWND, prev: win32.WNDPROC, c: field_key.Chord) void {
    const sel = edit_selection(edit, prev);
    const start = sel[0];
    const end = sel[1];
    var wbuf: [FIELD_UNITS_BUF]u16 = undefined;
    const text = edit_text(edit, prev, &wbuf);
    const extend = c == .extend_word_left or c == .extend_word_right;
    const left = c == .word_left or c == .extend_word_left;
    const kept = g_word_anchor orelse start;
    const anchor: usize = if (kept == start or kept == end) kept else start;
    const caret: usize = if (start == end) end else if (anchor == end) start else end;
    // A plain move from a selection starts at the end it moves toward.
    const edge: usize = if (left) start else end;
    const from: usize = @min(if (extend or start == end) caret else edge, text.len);
    // A password is one word: its punctuation must not show through as stops.
    const to = if (g_active_secure)
        (if (left) 0 else text.len)
    else if (left)
        field_key.word_left(text, from)
    else
        field_key.word_right(text, from);
    if (extend) {
        const fixed = if (start == end) caret else anchor;
        g_word_anchor = fixed;
        // EM_SETSEL puts the caret at its second end, whichever way round the two are.
        _ = win32.CallWindowProcW(prev, edit, win32.EM_SETSEL, fixed, @intCast(to));
    } else {
        g_word_anchor = null;
        _ = win32.CallWindowProcW(prev, edit, win32.EM_SETSEL, to, @intCast(to));
    }
}

// The EDIT's word breaks for what it still does itself (a double-click): at spaces and URL
// punctuation, as the Ctrl+arrows and Ctrl+Backspace have them.
const WB_LEFT = 0;
const WB_RIGHT = 1;
const WB_ISDELIMITER = 2;
fn word_break(text: [*]u16, at: c_int, len: c_int, code: c_int) callconv(.winapi) c_int {
    if (len <= 0) return 0;
    const s = text[0..@intCast(len)];
    const i: usize = @intCast(std.math.clamp(at, 0, len));
    // A password is one word, for a double-click as for the chords.
    if (g_active_secure) return switch (code) {
        WB_LEFT => 0,
        WB_RIGHT => len,
        else => 0,
    };
    return switch (code) {
        WB_LEFT => @intCast(field_key.word_start(s, i)),
        WB_RIGHT => @intCast(field_key.word_right(s, i)),
        WB_ISDELIMITER => @intFromBool(i < s.len and field_key.word_delimiter(s[i])),
        else => 0,
    };
}

// The kit draws the field, and redraws only when asked while it holds focus (at the caret's
// blink edges), so every edit and caret move the EDIT child makes asks for a frame here.
fn subclass_edit(edit: win32.HWND) void {
    std.debug.assert(g_edit_proc == null);
    const proc: isize = @bitCast(@intFromPtr(&edit_proc));
    const prev = win32.SetWindowLongPtrW(edit, win32.GWLP_WNDPROC, proc);
    if (prev == 0) return; // keep the plain EDIT: the field then updates on the next frame
    g_edit_proc = @ptrFromInt(@as(usize, @bitCast(prev)));
    std.debug.assert(g_edit_proc != null);
}

fn edit_proc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    w: win32.WPARAM,
    l: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    std.debug.assert(@intFromPtr(hwnd) != 0);
    const prev = g_edit_proc orelse return win32.DefWindowProcW(hwnd, msg, w, l);
    std.debug.assert(g_edit == null or g_edit.? == hwnd); // one EDIT child, reused
    // EM_GETSEL gives a selection start first, so which end a key moved is the caret: noted
    // after every key, whichever path below handles it.
    const sel_before: ?[2]usize = if (msg == win32.WM_KEYDOWN) edit_selection(hwnd, prev) else null;
    const id_before = g_active_id;
    defer if (sel_before) |b| {
        // A key that handed the control to another field compares nothing: the two
        // selections are not of the same text.
        if (g_active_id == id_before) {
            g_key_caret = field_key.moved_caret(b, edit_selection(hwnd, prev), g_key_caret);
        }
    };
    if (msg == win32.WM_KEYDOWN) {
        // A key may make or move a selection the kit did not set; EM_GETSEL loses which end is
        // the caret, so what the kit set last no longer tells it. A modifier alone moves
        // nothing: Shift before a Shift+press keeps it.
        if (!field_key.modifier(w)) {
            // The kit's selection hands its caret on, so a key that moves nothing keeps the
            // direction it had.
            if (field_key.caret_handed(g_set_sel, sel_before.?)) |c| g_key_caret = c;
            g_set_sel = null;
        }
        const mods = key_mods();
        // key_mods names the primary modifier `cmd`: Ctrl on Windows.
        const held: field_key.Held = .{ .shift = mods.shift, .ctrl = mods.cmd, .alt = mods.alt };
        if (field_key.special(w, held, g_field_intercept)) |k| {
            g_field_special = k;
            // The app reads the key on its next frame: ask for one.
            request_redraw();
            return 0;
        }
        if (field_key.chord(w, held)) |c| {
            apply_chord(hwnd, prev, c);
            request_redraw();
            return 0;
        }
        // An app shortcut goes to the app as it would with no field focused; the control
        // character it would leave for the EDIT is dropped, so only one of them acts on it.
        const next = pending_char(hwnd);
        if (field_key.app_chord(w, held, next != null and next.? >= 0x20)) {
            g_drop_control_char = next != null;
            if (win32.GetParent(hwnd)) |top| forward_chord(top, w, mods);
            request_redraw();
            return 0;
        }
        g_drop_control_char = false;
    }
    if (msg == win32.WM_CHAR and g_drop_control_char and w < 0x20) {
        g_drop_control_char = false;
        return 0;
    }
    if (msg == win32.WM_CHAR and field_key.swallowed_char(w)) return 0;
    // The EDIT's own context menu (undo, clipboard, reading order, Unicode control characters,
    // IME) is system UI over a field the kit draws: a right-click or the menu key shows nothing.
    if (msg == win32.WM_CONTEXTMENU) return 0;
    // The kit places the caret and selection from its own glyphs, so the pointer passes
    // through the EDIT to the window: the EDIT's GDI layout differs from the drawn text.
    if (msg == win32.WM_NCHITTEST) return win32.HTTRANSPARENT;
    // A shown secret is plain text in the EDIT, so its own copy would reach the clipboard
    // history; a masked one the EDIT refuses to copy at all.
    if (g_active_secret and !g_active_secure and (msg == win32.WM_COPY or msg == win32.WM_CUT)) {
        copy_secret_selection();
        if (msg == win32.WM_CUT) {
            _ = win32.CallWindowProcW(prev, hwnd, win32.WM_CLEAR, 0, 0);
            g_redo_ready = false;
            request_redraw();
        }
        return 0;
    }
    const r = win32.CallWindowProcW(prev, hwnd, msg, w, l);
    switch (msg) {
        win32.WM_CHAR, win32.WM_PASTE, win32.EM_REPLACESEL, win32.WM_IME_ENDCOMPOSITION => {
            keep_field_room(hwnd, prev);
            g_redo_ready = false; // a new edit ends what Ctrl+Y could bring back
        },
        win32.WM_CUT, win32.WM_CLEAR => g_redo_ready = false,
        else => {},
    }
    // After these the EDIT child's text, selection or caret may differ. A plain hover changes
    // nothing, so a pointer move counts only while it drags a selection.
    switch (msg) {
        win32.WM_KEYDOWN,
        win32.WM_CHAR,
        win32.WM_CUT,
        win32.WM_PASTE,
        win32.WM_CLEAR,
        win32.WM_UNDO,
        win32.WM_SETTEXT,
        win32.EM_SETSEL,
        win32.EM_REPLACESEL,
        win32.WM_IME_COMPOSITION,
        win32.WM_IME_ENDCOMPOSITION,
        win32.WM_LBUTTONDOWN,
        win32.WM_LBUTTONDBLCLK,
        win32.WM_LBUTTONUP,
        => request_redraw(),
        win32.WM_MOUSEMOVE => if (w & win32.MK_LBUTTON != 0) request_redraw(),
        else => {},
    }
    return r;
}

pub fn show_text_field(
    handle: CustomShellHandle,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    initial: []const u8,
    font_size: f32,
    color: types.Rgba,
    password: bool, // the field holds a secret, shown or not
    secure: bool,
    numeric: bool,
    id: u32,
) bool {
    std.debug.assert(id != 0);
    _ = numeric;
    const edit = ensure_edit(handle.window) orelse return false;
    // One EDIT serves every window: it moves into the window whose field takes focus, or
    // focusing it would hand the keyboard (and the activation) back to the window it was
    // made in. Moved, it is a new field there, seeded and focused afresh.
    if (win32.GetParent(edit) != handle.window) {
        _ = win32.SetParent(edit, handle.window);
        g_field_visible = false;
    }
    const scale = scale_for(handle.window);

    place_text_field(edit, x, y, w, h, scale);
    g_field_window = handle.window;
    g_field_scale = scale;
    g_field_line_h = font_size * 1.3;
    update_text_field_font(edit, @intFromFloat(font_size * scale));
    update_text_field_colors(handle.theme, color);
    seed_text_field(edit, initial, secure, id);
    g_active_secret = password;
    return true;
}

fn place_text_field(edit: win32.HWND, x: f32, y: f32, w: f32, h: f32, scale: f32) void {
    std.debug.assert(@intFromPtr(edit) != 0);
    std.debug.assert(scale > 0);
    std.debug.assert(w >= 0);
    std.debug.assert(h >= 0);
    _ = win32.SetWindowPos(
        edit,
        null,
        @intFromFloat(x * scale),
        @intFromFloat(y * scale),
        @intFromFloat(w * scale),
        @intFromFloat(h * scale),
        win32.SWP_NOZORDER | win32.SWP_SHOWWINDOW,
    );
}

// The face the hidden EDIT lays its text out in: the field's own (a mono URL), else the
// system UI face the kit draws a plain field in. Nothing the EDIT paints is seen; its layout
// still places the caret a click or an arrow key lands on, and the IME window beside it.
const EDIT_FACE_MAX = 32; // LOGFONT's face name holds 32 units, the terminator included
var g_edit_face: [EDIT_FACE_MAX:0]u16 = init: {
    var face: [EDIT_FACE_MAX:0]u16 = @splat(0);
    for ("Segoe UI", 0..) |c, i| face[i] = c;
    break :init face;
};
var g_edit_face_changed = false;

pub fn text_field_face(family: ?[]const u8) void {
    var face: [EDIT_FACE_MAX:0]u16 = @splat(0);
    const name = family orelse "Segoe UI";
    // A family that doesn't fit a face name stays on the UI face rather than a cut-off name.
    const fits = name.len < EDIT_FACE_MAX and wide_char.fits(name, EDIT_FACE_MAX - 1);
    const use = if (fits) name else "Segoe UI";
    const n = std.unicode.utf8ToUtf16Le(face[0 .. EDIT_FACE_MAX - 1], use) catch 0;
    std.debug.assert(n < EDIT_FACE_MAX);
    if (std.mem.eql(u16, face[0..], g_edit_face[0..])) return;
    g_edit_face = face;
    g_edit_face_changed = true;
    const edit = g_edit orelse return;
    if (g_edit_font_px > 0) update_text_field_font(edit, g_edit_font_px);
}

fn update_text_field_font(edit: win32.HWND, font_px: i32) void {
    std.debug.assert(@intFromPtr(edit) != 0);
    std.debug.assert(font_px > 0);
    if (font_px == g_edit_font_px and !g_edit_face_changed and g_edit_font != null) return;
    if (g_edit_font) |f| _ = win32.DeleteObject(@ptrCast(f));
    // DEFAULT_CHARSET: GDI then links the face to the system's fonts for a character it lacks,
    // instead of holding the text to one code page.
    g_edit_font = win32.CreateFontW(
        -font_px,
        0,
        0,
        0,
        400,
        0,
        0,
        0,
        win32.DEFAULT_CHARSET,
        0,
        0,
        0,
        0,
        &g_edit_face,
    );
    g_edit_font_px = font_px;
    g_edit_face_changed = false;
    if (g_edit_font) |f| _ = win32.SendMessageW(edit, win32.WM_SETFONT, @intFromPtr(f), 1);
}

fn update_text_field_colors(theme: types.Theme, color: types.Rgba) void {
    std.debug.assert(color.a >= 0);
    std.debug.assert(color.a <= 1);
    g_field_text = win32.rgb_to_colorref(color.r, color.g, color.b);
    const bg = theme.background;
    const bg_cr = win32.rgb_to_colorref(bg.r, bg.g, bg.b);
    if (bg_cr == g_field_bg and g_field_brush != null) return;
    if (g_field_brush) |br| _ = win32.DeleteObject(@ptrCast(br));
    g_field_brush = win32.CreateSolidBrush(bg_cr);
    g_field_bg = bg_cr;
}

fn seed_text_field(edit: win32.HWND, initial: []const u8, secure: bool, id: u32) void {
    std.debug.assert(@intFromPtr(edit) != 0);
    std.debug.assert(id != 0);
    if (g_field_visible and g_active_secure == secure and g_active_id == id) return;
    // The same field with only its masking flipped (the show-password button): the person is
    // in the middle of typing it.
    const reached = !g_field_visible or g_active_id != id;
    if (reached) {
        // Another field: what the last one's chords remembered does not carry over.
        g_word_anchor = null;
        g_redo_ready = false;
        g_set_sel = null;
        g_key_caret = null;
    }
    _ = win32.SendMessageW(edit, win32.EM_SETPASSWORDCHAR, if (secure) 0x2022 else 0, 0);
    if (!reached) {
        // Its text and caret are the control's own and stay: the app's copy may be a key behind.
        g_active_secure = secure;
        request_redraw();
        return;
    }
    var wbuf: [FIELD_UNITS_BUF]u16 = undefined;
    // The conversion writes without checking its room: text past what the buffer holds is cut
    // at a whole character first.
    const fits = initial[0..wide_char.cut_to(initial, wbuf.len - 1)];
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, fits) catch 0;
    std.debug.assert(wlen < wbuf.len);
    wbuf[wlen] = 0;
    _ = win32.SetWindowTextW(edit, @ptrCast(&wbuf));
    if (field_reach.take(id)) |at| {
        // The app gave this field back and asked for its caret where it was.
        const u = wide_char.units_of(fits[0..field_reach.char_start(fits, at)]);
        _ = win32.SendMessageW(edit, win32.EM_SETSEL, u, @intCast(u));
    } else {
        // The whole text selected, as on macOS and Linux: typing into a field just reached
        // (by Tab, or by a click on its idle text) replaces what it held.
        _ = win32.SendMessageW(edit, win32.EM_SETSEL, 0, -1);
    }
    _ = win32.SetFocus(edit);
    g_field_visible = true;
    g_active_secure = secure;
    g_active_id = id;
}

pub fn hide_text_field(handle: CustomShellHandle) void {
    if (!g_field_visible) return;
    const edit = g_edit orelse return;
    // Another window's field is up: this window has none to hide.
    if (win32.GetParent(edit) != handle.window) return;
    // Cleared first: hiding the control and focusing the window both tell the window it has
    // the keyboard, and refocus_field would hand it straight back to a field still marked up.
    g_field_visible = false;
    // The keyboard comes back to the window only from its own field: a window that is no
    // longer active must not take the focus (and with it the activation) back. It moves before
    // the control is hidden: hiding the control that holds the focus leaves the window with
    // none, and Windows then activates another window.
    if (win32.GetFocus() == edit) _ = win32.SetFocus(handle.window);
    _ = win32.ShowWindow(edit, win32.SW_HIDE);
    std.debug.assert(!g_field_visible);
}

pub const WindowCloseFn = *const fn (ctx: *anyopaque, ns_window: ?*anyopaque) void;
pub fn register_window_close(cb: WindowCloseFn, ctx: *anyopaque) void {
    g_window_close = cb;
    g_window_close_ctx = ctx;
}

// The window the field sits in, its scale and its line height in points, as last shown: what
// the caret's place in the EDIT child is turned into the app's own coordinates with.
var g_field_window: ?win32.HWND = null;
var g_field_scale: f32 = 1;
var g_field_line_h: f32 = 0;

// The focused field's selection as byte offsets into its text, start first; equal when
// nothing is selected. The kit draws the band from it.
pub fn text_field_selection() [2]usize {
    const edit = g_edit orelse return .{ 0, 0 };
    if (!g_field_visible) return .{ 0, 0 };
    var start: win32.DWORD = 0;
    var end: win32.DWORD = 0;
    _ = win32.SendMessageW(edit, win32.EM_GETSEL, @intFromPtr(&start), @bitCast(@intFromPtr(&end)));
    var buf: [FIELD_UTF8_MAX]u8 = undefined;
    const value = text_field_value(&buf);
    const a = wide_char.byte_at(value, @min(start, end));
    const b = wide_char.byte_at(value, @max(start, end));
    std.debug.assert(a <= b and b <= value.len);
    return .{ a, b };
}

fn copy_secret_selection() void {
    std.debug.assert(g_active_secret);
    std.debug.assert(!g_active_secure);
    const sel = text_field_selection();
    if (sel[0] == sel[1]) return;
    var buf: [FIELD_UTF8_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // holds the secret
    const value = text_field_value(&buf);
    if (sel[1] > value.len) return;
    pasteboard_write_sensitive(value[sel[0]..sel[1]]);
}

// Whether the focused field masks what it holds: the kit then draws bullets, not the text.
pub fn text_field_secure() bool {
    return g_field_visible and g_active_secure;
}

// The caret of the focused field as a byte offset into its text: the moving end of a
// selection. EM_GETSEL gives the two ends start first, so a backward selection is known as
// one from the anchor and caret the kit set, or from the end the last key moved; any other
// selection has its caret last.
pub fn text_field_caret() usize {
    const edit = g_edit orelse return 0;
    if (!g_field_visible) return 0;
    var start: win32.DWORD = 0;
    var end: win32.DWORD = 0;
    _ = win32.SendMessageW(edit, win32.EM_GETSEL, @intFromPtr(&start), @bitCast(@intFromPtr(&end)));
    var at = end;
    if (g_set_sel) |s| {
        if (@min(s[0], s[1]) == start and @max(s[0], s[1]) == end) at = s[1];
    } else if (g_key_caret) |k| {
        if (k == start) at = start; // a backward selection the keys made
    }
    var buf: [FIELD_UTF8_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // may hold a password
    const value = text_field_value(&buf);
    const off = wide_char.byte_at(value, at);
    std.debug.assert(off <= value.len);
    return off;
}

// The selection the kit set last, in UTF-16 units, anchor first and caret second.
var g_set_sel: ?[2]win32.DWORD = null;

// The caret a key left, in UTF-16 units: the end of the selection it moved.
var g_key_caret: ?usize = null;

// Select from `anchor` to `caret` (byte offsets into the field's text; the caret is the end
// that moves, so anchor > caret is a backward selection, and equal ends place the caret).
pub fn text_field_set_selection(anchor: usize, caret: usize) void {
    const edit = g_edit orelse return;
    if (!g_field_visible) return;
    var buf: [FIELD_UTF8_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // may hold a password
    const value = text_field_value(&buf);
    const a: win32.DWORD = @intCast(wide_char.units_of(value[0..@min(anchor, value.len)]));
    const c: win32.DWORD = @intCast(wide_char.units_of(value[0..@min(caret, value.len)]));
    // EM_SETSEL keeps its first end as the anchor and puts the caret at its second.
    _ = win32.SendMessageW(edit, win32.EM_SETSEL, a, @intCast(c));
    g_set_sel = .{ a, c };
    g_key_caret = null;
}

// The caret's rect in the window (points, top-left origin), for anchoring a popup under it.
pub fn text_field_caret_rect() ?[4]f32 {
    const edit = g_edit orelse return null;
    const window = g_field_window orelse return null;
    if (!g_field_visible or g_field_scale <= 0) return null;
    // The caret belongs to the focused EDIT child and is given in its client area.
    var pt: win32.POINT = .{ .x = 0, .y = 0 };
    if (win32.GetCaretPos(&pt) == 0) return null;
    if (win32.ClientToScreen(edit, &pt) == 0) return null;
    if (win32.ScreenToClient(window, &pt) == 0) return null;
    const x = @as(f32, @floatFromInt(pt.x)) / g_field_scale;
    const y = @as(f32, @floatFromInt(pt.y)) / g_field_scale;
    return .{ x, y, 1.5, g_field_line_h };
}

// Replace bytes [a, b) of the focused field with `text` (accept a completion); the caret lands
// after it.
pub fn text_field_replace(a: usize, b: usize, text: []const u8) void {
    const edit = g_edit orelse return;
    if (!g_field_visible) return;
    var buf: [FIELD_UTF8_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // may hold a password
    const value = text_field_value(&buf);
    const lo = @min(a, value.len);
    const hi = @min(@max(b, lo), value.len);
    std.debug.assert(lo <= hi);
    // A replacement that would run past what a field holds is not made at all: cut by the
    // limits below, a completion would leave half a name behind.
    if (!replacement_fits(value, lo, hi, text)) return;
    var wide: [FIELD_UNITS_BUF]u16 = undefined;
    defer std.crypto.secureZero(u16, &wide); // may hold a password
    // The conversion writes without checking its room: a replacement that doesn't fit is not
    // made at all, rather than made in part.
    if (wide_char.units_of(text) > wide.len - 1) return;
    const n = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], text) catch return;
    std.debug.assert(n < wide.len);
    wide[n] = 0;
    const from: win32.WPARAM = wide_char.units_of(value[0..lo]);
    const to: isize = @intCast(wide_char.units_of(value[0..hi]));
    _ = win32.SendMessageW(edit, win32.EM_SETSEL, from, to);
    // wParam TRUE: the edit can be undone, as a typed one can.
    _ = win32.SendMessageW(edit, win32.EM_REPLACESEL, 1, @bitCast(@intFromPtr(&wide)));
}

// Whether `value` with bytes [lo, hi) replaced by `text` still fits a field: in the bytes the
// kit stores (TextField.buf) and in the characters the control takes.
fn replacement_fits(value: []const u8, lo: usize, hi: usize, text: []const u8) bool {
    std.debug.assert(lo <= hi and hi <= value.len);
    const bytes = value.len - (hi - lo) + text.len;
    const units = wide_char.units_of(value) - wide_char.units_of(value[lo..hi]) +
        wide_char.units_of(text);
    return bytes <= FIELD_BYTES_MAX and units <= FIELD_UNITS_LIMIT;
}

// How many characters the EDIT child takes: a kit field's bytes, less one, in ASCII.
const FIELD_UNITS_LIMIT = FIELD_BYTES_MAX - 1;
// A buffer for a field's text in UTF-16: every character it can hold, and the terminator.
const FIELD_UNITS_BUF = FIELD_BYTES_MAX + 1;
// What a kit field holds, in bytes of UTF-8 (the kit's TextField.buf). The control counts
// characters, so text of more than a byte a character is held to this after each edit.
const FIELD_BYTES_MAX = @import("../../field_size.zig").BYTES;

// After an edit: when the text no longer fits a field as UTF-8, what was just typed or pasted
// (the characters before the caret) is taken out again, so the field never shows text the app
// cannot hold. Straight to the control's own procedure: this is no edit of the person's.
fn keep_field_room(edit: win32.HWND, own: win32.WNDPROC) void {
    var wide: [FIELD_UNITS_BUF]u16 = undefined;
    defer std.crypto.secureZero(u16, &wide); // may hold a password
    const got = win32.GetWindowTextW(edit, @ptrCast(&wide), @intCast(wide.len));
    if (got <= 0) return;
    const text = wide[0..@intCast(got)];
    if (wide_char.utf8_len(text) <= FIELD_BYTES_MAX) return;
    var start: win32.DWORD = 0;
    var end: win32.DWORD = 0;
    const get = win32.EM_GETSEL;
    _ = win32.CallWindowProcW(own, edit, get, @intFromPtr(&start), @bitCast(@intFromPtr(&end)));
    const caret = @min(@as(usize, end), text.len);
    const cut = wide_char.excess_before(text, caret, FIELD_BYTES_MAX);
    if (cut == 0) return;
    const from: win32.WPARAM = caret - cut;
    const to: isize = @intCast(caret);
    const nothing = [_:0]u16{};
    _ = win32.CallWindowProcW(own, edit, win32.EM_SETSEL, from, to);
    _ = win32.CallWindowProcW(own, edit, win32.EM_REPLACESEL, 0, @bitCast(@intFromPtr(&nothing)));
}

// Room for a field's text as UTF-8: the control is held to this after every edit, and a read
// in between is cut to it.
const FIELD_UTF8_MAX = FIELD_BYTES_MAX;

pub fn text_field_value(buf: []u8) []const u8 {
    const edit = g_edit orelse return "";
    var wbuf: [FIELD_UNITS_BUF]u16 = undefined;
    defer std.crypto.secureZero(u16, &wbuf); // may hold a password
    const wlen = win32.GetWindowTextW(edit, @ptrCast(&wbuf), @intCast(wbuf.len));
    if (wlen <= 0) return "";
    // The EDIT can hold more than the caller has room for: what fits, cut at a character.
    return wide_char.to_utf8(buf, wbuf[0..@intCast(wlen)]);
}

pub fn pasteboard_read_into(buf: []u8) []const u8 {
    if (win32.OpenClipboard(null) == 0) return "";
    defer _ = win32.CloseClipboard();
    const h = win32.GetClipboardData(win32.CF_UNICODETEXT) orelse return "";
    const ptr = win32.GlobalLock(h) orelse return "";
    defer _ = win32.GlobalUnlock(h);
    const wptr: [*:0]const u16 = @ptrCast(@alignCast(ptr));
    const wlen = std.mem.len(wptr);
    // A clipboard can hold far more than the caller has room for: what fits, cut at a character.
    return wide_char.to_utf8(buf, wptr[0..wlen]);
}

pub fn pasteboard_write_string(text: []const u8) void {
    write_text(text, false);
}

// A secret (a password, a token): the text plus the formats Windows and clipboard
// managers read as "keep this out": no clipboard history (Win+V), no cloud clipboard, and
// excluded from monitoring apps.
pub fn pasteboard_write_sensitive(text: []const u8) void {
    write_text(text, true);
}

const dib = @import("dib.zig");
const png_file = @import("../../image/png.zig");
const heap = @import("../../heap.zig");

// A whole PNG file goes by either name; "PNG" is the common one.
fn png_formats() [2]win32.UINT {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    return .{
        win32.RegisterClipboardFormatW(literal("PNG").ptr),
        win32.RegisterClipboardFormatW(literal("image/png").ptr),
    };
}

pub fn pasteboard_has_image() bool {
    for (png_formats()) |format| {
        if (win32.IsClipboardFormatAvailable(format) != 0) return true;
    }
    // Windows offers any bitmap on the clipboard as CF_DIB too.
    return win32.IsClipboardFormatAvailable(win32.CF_DIB) != 0;
}

pub fn pasteboard_read_image(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    if (win32.OpenClipboard(g_main_hwnd) == 0) return "";
    defer _ = win32.CloseClipboard();
    for (png_formats()) |format| {
        if (read_format(format, buf)) |png| return png;
    }
    // The owner's own format is listed before what Windows converts from it, which can lose
    // the alpha. The first one read is the answer, also when it does not fit: the other would
    // take as long to find out the same.
    var format = win32.EnumClipboardFormats(0);
    while (format != 0) : (format = win32.EnumClipboardFormats(format)) {
        if (format != win32.CF_DIB and format != win32.CF_DIBV5) continue;
        if (read_format(format, buf)) |png| return png;
    }
    return "";
}

fn read_format(format: win32.UINT, buf: []u8) ?[]const u8 {
    std.debug.assert(buf.len > 0);
    if (format == 0) return null;
    const mem = win32.GetClipboardData(format) orelse return null;
    const ptr = win32.GlobalLock(mem) orelse return null;
    defer _ = win32.GlobalUnlock(mem);
    const bytes = @as([*]const u8, @ptrCast(ptr))[0..win32.GlobalSize(mem)];
    if (format == win32.CF_DIB or format == win32.CF_DIBV5) {
        return dib.dib_to_png(heap.gpa, bytes, buf);
    }
    const info = png_file.inspect(bytes) orelse return null;
    if (info.len > buf.len) return null;
    @memcpy(buf[0..info.len], bytes[0..info.len]);
    return buf[0..info.len];
}

fn png_memory(png: []const u8) ?win32.HGLOBAL {
    std.debug.assert(png.len > 0);
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, png.len) orelse return null;
    const ptr = win32.GlobalLock(mem) orelse {
        _ = win32.GlobalFree(mem);
        return null;
    };
    @memcpy(@as([*]u8, @ptrCast(ptr))[0..png.len], png);
    _ = win32.GlobalUnlock(mem);
    return mem;
}

// The same image as a bitmap, for the many apps that do not read PNG. The caller has checked
// how large it unpacks.
fn dib_memory(png: []const u8) ?win32.HGLOBAL {
    std.debug.assert(png.len > 0);
    const img = png_file.decode(heap.gpa, png) catch return null;
    defer img.deinit(heap.gpa);
    const len = dib.dib_len(img);
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, len) orelse return null;
    const ptr = win32.GlobalLock(mem) orelse {
        _ = win32.GlobalFree(mem);
        return null;
    };
    dib.write_dib(img, @as([*]u8, @ptrCast(ptr))[0..len]);
    _ = win32.GlobalUnlock(mem);
    return mem;
}

pub fn pasteboard_write_image(png: []const u8) bool {
    std.debug.assert(png.len > 0);
    const png_mem = png_memory(png) orelse return false;
    const dib_mem = dib_memory(png);
    // Memory stays this app's to free until SetClipboardData takes it.
    var png_taken = false;
    var dib_taken = false;
    if (win32.OpenClipboard(g_main_hwnd) != 0) {
        const emptied = win32.EmptyClipboard() != 0;
        if (emptied) {
            png_taken = win32.SetClipboardData(png_formats()[0], png_mem) != null;
            if (dib_mem) |mem| dib_taken = win32.SetClipboardData(win32.CF_DIB, mem) != null;
        }
        _ = win32.CloseClipboard();
        if (emptied) g_clipboard_own = win32.GetClipboardSequenceNumber();
    }
    if (!png_taken) _ = win32.GlobalFree(png_mem);
    if (dib_mem) |mem| {
        if (!dib_taken) _ = win32.GlobalFree(mem);
    }
    return png_taken or dib_taken;
}

fn write_text(text: []const u8, sensitive: bool) void {
    const wlen = std.unicode.calcUtf16LeLen(text) catch return;
    const bytes = (wlen + 1) * 2;
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, bytes) orelse return;
    // mem leaks unless the clipboard takes ownership via SetClipboardData; free it
    // on every early return until ownership transfers.
    var owned_by_clipboard = false;
    defer if (!owned_by_clipboard) {
        _ = win32.GlobalFree(mem);
    };
    const ptr = win32.GlobalLock(mem) orelse return;
    const dst: [*]u16 = @ptrCast(@alignCast(ptr));
    const wrote = std.unicode.utf8ToUtf16Le(dst[0..wlen], text) catch {
        _ = win32.GlobalUnlock(mem);
        return;
    };
    std.debug.assert(wrote == wlen);
    dst[wlen] = 0;
    _ = win32.GlobalUnlock(mem);
    if (win32.OpenClipboard(g_main_hwnd) == 0) return;
    const emptied = win32.EmptyClipboard() != 0;
    if (emptied and win32.SetClipboardData(win32.CF_UNICODETEXT, mem) != null) {
        owned_by_clipboard = true;
        if (sensitive) mark_sensitive();
    }
    _ = win32.CloseClipboard();
    if (emptied) g_clipboard_own = win32.GetClipboardSequenceNumber();
}

// With the clipboard open and the text set: each marker format holds a DWORD (0 means "no" for
// the two Can* formats; the Exclude one only has to be present).
fn mark_sensitive() void {
    const names = [_][:0]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("ExcludeClipboardContentFromMonitorProcessing"),
        std.unicode.utf8ToUtf16LeStringLiteral("CanIncludeInClipboardHistory"),
        std.unicode.utf8ToUtf16LeStringLiteral("CanUploadToCloudClipboard"),
    };
    for (names) |name| {
        const format = win32.RegisterClipboardFormatW(name.ptr);
        if (format == 0) continue;
        const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, 4) orelse continue;
        const ptr = win32.GlobalLock(mem) orelse {
            _ = win32.GlobalFree(mem);
            continue;
        };
        const dword: *align(1) u32 = @ptrCast(ptr);
        dword.* = 0;
        _ = win32.GlobalUnlock(mem);
        // On success the clipboard owns the memory; otherwise it is still ours to free.
        if (win32.SetClipboardData(format, mem) == null) _ = win32.GlobalFree(mem);
    }
}

pub fn clipboard_changed_external() bool {
    const sequence = win32.GetClipboardSequenceNumber();
    if (!g_clipboard_primed) {
        g_clipboard_primed = true;
        g_clipboard_last_seen = sequence;
        return false;
    }
    if (sequence == g_clipboard_last_seen) return false;
    g_clipboard_last_seen = sequence;
    return sequence != g_clipboard_own;
}

const DISPLAYS_MAX: u32 = 32;
const DISPLAY_POINT_EPSILON: f32 = 0.25;

const DisplayScale = struct {
    x: f32,
    y: f32,
};

const DisplayInfo = struct {
    monitor: win32.HMONITOR,
    rect: win32.RECT,
    scale: DisplayScale,
    bounds: geometry.BoundsF = .{},
    primary: bool = false,
    placed: bool = false,
    invalid: bool = false,
};

const DisplayList = struct {
    items: [DISPLAYS_MAX]DisplayInfo = undefined,
    count: u32 = 0,
};

// Count-then-bounds callers reuse this until Windows reports display or DPI changes.
var g_display_cache: DisplayList = .{};
var g_display_cache_valid: bool = false;

fn lparam_from_pointer(ptr: anytype) win32.LPARAM {
    const address = @intFromPtr(ptr);
    std.debug.assert(address != 0);
    return @bitCast(address);
}

fn pointer_from_lparam(comptime T: type, value: win32.LPARAM) *T {
    std.debug.assert(value != 0);
    return @ptrFromInt(@as(usize, @bitCast(value)));
}

fn monitor_scale(monitor: win32.HMONITOR) ?DisplayScale {
    std.debug.assert(@intFromPtr(monitor) != 0);
    var dpi_x: win32.UINT = 0;
    var dpi_y: win32.UINT = 0;
    const hr = win32.GetDpiForMonitor(monitor, .effective, &dpi_x, &dpi_y);
    if (hr < 0) return null;
    if (dpi_x == 0) return null;
    if (dpi_y == 0) return null;
    return .{
        .x = @as(f32, @floatFromInt(dpi_x)) / win32.USER_DEFAULT_SCREEN_DPI,
        .y = @as(f32, @floatFromInt(dpi_y)) / win32.USER_DEFAULT_SCREEN_DPI,
    };
}

fn display_info(monitor: win32.HMONITOR) ?DisplayInfo {
    var info: win32.MONITORINFO = .{
        .cbSize = @sizeOf(win32.MONITORINFO),
        .rcMonitor = undefined,
        .rcWork = undefined,
        .dwFlags = 0,
    };
    if (win32.GetMonitorInfoW(monitor, &info) == 0) return null;
    const rect = info.rcMonitor;
    const width = rect.right - rect.left;
    const height = rect.bottom - rect.top;
    if (width <= 0) return null;
    if (height <= 0) return null;
    const scale = monitor_scale(monitor) orelse return null;
    std.debug.assert(scale.x > 0);
    std.debug.assert(scale.y > 0);
    return .{
        .monitor = monitor,
        .rect = rect,
        .scale = scale,
        .bounds = display_size(rect, scale),
        .primary = (info.dwFlags & win32.MONITORINFOF_PRIMARY) != 0,
    };
}

fn display_size(rect: win32.RECT, scale: DisplayScale) geometry.BoundsF {
    const width = rect.right - rect.left;
    const height = rect.bottom - rect.top;
    std.debug.assert(width > 0);
    std.debug.assert(height > 0);
    std.debug.assert(scale.x > 0);
    std.debug.assert(scale.y > 0);
    return geometry.BoundsF.init(
        0,
        0,
        @as(f32, @floatFromInt(width)) / scale.x,
        @as(f32, @floatFromInt(height)) / scale.y,
    );
}

fn ranges_overlap(a0: i32, a1: i32, b0: i32, b1: i32) bool {
    std.debug.assert(a0 < a1);
    std.debug.assert(b0 < b1);
    return a0 < b1 and b0 < a1;
}

fn display_candidate_origin(
    anchor: *const DisplayInfo,
    target: *const DisplayInfo,
) ?geometry.Point(f32) {
    std.debug.assert(anchor.placed);
    std.debug.assert(!anchor.invalid);
    std.debug.assert(!target.invalid);
    const a = anchor.rect;
    const b = target.rect;
    if (a.right == b.left and ranges_overlap(a.top, a.bottom, b.top, b.bottom)) {
        return .{
            .x = anchor.bounds.right(),
            .y = anchor.bounds.origin.y +
                @as(f32, @floatFromInt(b.top - a.top)) / anchor.scale.y,
        };
    } else if (b.right == a.left and ranges_overlap(a.top, a.bottom, b.top, b.bottom)) {
        return .{
            .x = anchor.bounds.origin.x - target.bounds.size.width,
            .y = anchor.bounds.origin.y +
                @as(f32, @floatFromInt(b.top - a.top)) / anchor.scale.y,
        };
    } else if (a.bottom == b.top and ranges_overlap(a.left, a.right, b.left, b.right)) {
        return .{
            .x = anchor.bounds.origin.x +
                @as(f32, @floatFromInt(b.left - a.left)) / anchor.scale.x,
            .y = anchor.bounds.bottom(),
        };
    } else if (b.bottom == a.top and ranges_overlap(a.left, a.right, b.left, b.right)) {
        return .{
            .x = anchor.bounds.origin.x +
                @as(f32, @floatFromInt(b.left - a.left)) / anchor.scale.x,
            .y = anchor.bounds.origin.y - target.bounds.size.height,
        };
    }
    return null;
}

fn display_origin_matches(a: geometry.Point(f32), b: geometry.Point(f32)) bool {
    return @abs(a.x - b.x) <= DISPLAY_POINT_EPSILON and
        @abs(a.y - b.y) <= DISPLAY_POINT_EPSILON;
}

fn display_try_place(anchor: *const DisplayInfo, target: *DisplayInfo) bool {
    std.debug.assert(anchor.placed);
    std.debug.assert(!target.placed);
    std.debug.assert(!target.invalid);
    const origin = display_candidate_origin(anchor, target) orelse return false;
    target.bounds.origin = origin;
    target.placed = true;
    return true;
}

fn display_anchor_index(list: *const DisplayList) ?u32 {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var i: u32 = 0;
    while (i < list.count) : (i += 1) {
        if (!list.items[i].invalid and list.items[i].primary) return i;
    }
    i = 0;
    while (i < list.count) : (i += 1) {
        if (!list.items[i].invalid) return i;
    }
    return null;
}

fn display_place_all(list: *DisplayList) void {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    if (list.count == 0) return;
    // Mixed-DPI edge conflicts retry under the fixed display cap.
    var invalidations: u32 = 0;
    while (invalidations < DISPLAYS_MAX) : (invalidations += 1) {
        display_reset_placements(list);
        if (!display_seed_anchor(list)) return;
        display_grow_placements(list);
        if (display_conflict_index(list)) |index| {
            list.items[index].invalid = true;
        } else {
            return;
        }
    }
    std.debug.assert(false);
}

fn display_reset_placements(list: *DisplayList) void {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var i: u32 = 0;
    while (i < list.count) : (i += 1) {
        list.items[i].placed = false;
    }
}

fn display_seed_anchor(list: *DisplayList) bool {
    const anchor = display_anchor_index(list) orelse return false;
    std.debug.assert(!list.items[anchor].invalid);
    list.items[anchor].bounds.origin = .{
        .x = @as(f32, @floatFromInt(list.items[anchor].rect.left)) / list.items[anchor].scale.x,
        .y = @as(f32, @floatFromInt(list.items[anchor].rect.top)) / list.items[anchor].scale.y,
    };
    list.items[anchor].placed = true;
    return true;
}

fn display_grow_placements(list: *DisplayList) void {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var pass: u32 = 0;
    while (pass < DISPLAYS_MAX) : (pass += 1) {
        if (!display_place_pass(list)) return;
    }
    std.debug.assert(false);
}

fn display_place_pass(list: *DisplayList) bool {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var changed = false;
    var i: u32 = 0;
    while (i < list.count) : (i += 1) {
        if (!list.items[i].placed or list.items[i].invalid) continue;
        var j: u32 = 0;
        while (j < list.count) : (j += 1) {
            if (list.items[j].placed) continue;
            if (list.items[j].invalid) continue;
            if (display_try_place(&list.items[i], &list.items[j])) changed = true;
        }
    }
    return changed;
}

fn display_conflict_index(list: *const DisplayList) ?u32 {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var i: u32 = 0;
    while (i < list.count) : (i += 1) {
        if (!list.items[i].placed or list.items[i].invalid) continue;
        var j: u32 = 0;
        while (j < list.count) : (j += 1) {
            if (i == j) continue;
            if (!list.items[j].placed or list.items[j].invalid) continue;
            const origin = display_candidate_origin(&list.items[i], &list.items[j]) orelse continue;
            if (display_origin_matches(list.items[j].bounds.origin, origin)) continue;
            if (!list.items[j].primary) return j;
            if (!list.items[i].primary) return i;
            std.debug.assert(false);
        }
    }
    return null;
}

fn display_compact(list: *DisplayList) void {
    std.debug.assert(list.count <= DISPLAYS_MAX);
    var write: u32 = 0;
    var read: u32 = 0;
    while (read < list.count) : (read += 1) {
        if (!list.items[read].placed) continue;
        if (list.items[read].invalid) continue;
        if (write != read) list.items[write] = list.items[read];
        write += 1;
    }
    list.count = write;
}

fn display_list_callback(
    monitor: win32.HMONITOR,
    hdc: ?win32.HDC,
    rect: *win32.RECT,
    data: win32.LPARAM,
) callconv(.winapi) win32.BOOL {
    _ = hdc;
    _ = rect;
    const list = pointer_from_lparam(DisplayList, data);
    if (list.count >= DISPLAYS_MAX) {
        std.debug.assert(false);
        return win32.FALSE;
    }
    const info = display_info(monitor) orelse return win32.TRUE;
    list.items[list.count] = info;
    list.count += 1;
    return win32.TRUE;
}

fn display_list() DisplayList {
    var list: DisplayList = .{};
    _ = win32.EnumDisplayMonitors(
        null,
        null,
        display_list_callback,
        lparam_from_pointer(&list),
    );
    std.debug.assert(list.count <= DISPLAYS_MAX);
    display_place_all(&list);
    display_compact(&list);
    std.debug.assert(list.count <= DISPLAYS_MAX);
    return list;
}

fn display_snapshot() *const DisplayList {
    if (!g_display_cache_valid) {
        g_display_cache = display_list();
        g_display_cache_valid = true;
    }
    std.debug.assert(g_display_cache.count <= DISPLAYS_MAX);
    return &g_display_cache;
}

fn display_cache_reset() void {
    g_display_cache_valid = false;
}

pub fn display_count() u32 {
    return display_snapshot().count;
}

pub fn display_bounds(index: u32) geometry.BoundsF {
    if (index >= DISPLAYS_MAX) return .{};
    const list = display_snapshot();
    if (index >= list.count) return .{};
    return list.items[index].bounds;
}
