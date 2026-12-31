// The Wayland arm of the linux custom shell (custom_shell.zig dispatches
// here): a wl_surface + xdg_toplevel with client-side
// decorations, mirroring the macOS/Windows custom_shell contract. The paint
// layer draws one unified title bar with the window controls (the Windows
// model); this file routes wl_seat input to the registered dispatch, hands
// empty-band drags and edge resizes to the compositor (xdg_toplevel move/
// resize), and answers caption clicks. Before a renderer takes over, the
// surface shows a wl_shm buffer filled with the theme background - a window
// must attach some buffer or the compositor never maps it. The system glue
// lives here too: clipboard over wl_data_device, pointer grab over
// pointer-constraints + relative-pointer, display enumeration over wl_output,
// client-side key repeat, and the text-field editor (state-only: the kit
// paints it, gated on the facade's text_field_native_paint).

const std = @import("std");
const wl = @import("wayland.zig");
const xkb = @import("xkbcommon.zig");
const wl_cursor = @import("wayland_cursor.zig");
const desktop_theme = @import("desktop_theme.zig");
const napi_time = @import("../../napi/time.zig");
const types = @import("../../window/types.zig");
const input = @import("../../input.zig");
const geometry = @import("../../geometry.zig");
const shell_types = @import("shell_types.zig");
const csd = @import("csd.zig");
const key_translate = @import("key_translate.zig");
const field = @import("field.zig");
const clip_transfer = @import("clip_transfer.zig");
const text_input = @import("text_input.zig");
const ime = @import("../../ime.zig");

pub const KeyMods = shell_types.KeyMods;
pub const KeyCode = shell_types.KeyCode;
pub const KeyEvent = shell_types.KeyEvent;
pub const MouseDispatch = shell_types.MouseDispatch;
pub const CursorKind = shell_types.CursorKind;
pub const CaptionButton = shell_types.CaptionButton;
pub const HitTestFn = shell_types.HitTestFn;
pub const RedrawFn = shell_types.RedrawFn;
pub const CAPTION_BTN_W = shell_types.CAPTION_BTN_W;
pub const CAPTION_CLUSTER_W = shell_types.CAPTION_CLUSTER_W;
pub const Error = shell_types.Error;
pub const ContentSize = shell_types.ContentSize;

const MAX_WINDOWS: u32 = 16;
// The shm pool maps 2 slots x 64MiB of virtual space once; resident memory
// stays at the touched pages (~width*height*4 per slot).
const POOL_DIM_MAX: i32 = 4096;
const POOL_DIM_MAX_USIZE: usize = @intCast(POOL_DIM_MAX);
const SLOT_BYTES: usize = POOL_DIM_MAX_USIZE * POOL_DIM_MAX_USIZE * 4;
const POOL_SLOTS: u32 = 2;
const POOL_BYTES: usize = SLOT_BYTES * POOL_SLOTS;
const CONFIGURE_ROUNDTRIPS_MAX: u32 = 8;
const TOPLEVEL_STATES_MAX: u32 = 64;

const XDG_TOPLEVEL_STATE_MAXIMIZED: u32 = 1;
const XDG_TOPLEVEL_STATE_FULLSCREEN: u32 = 2;
const XDG_TOPLEVEL_STATE_ACTIVATED: u32 = 4;
const TILED_FIRST: u32 = 5; // xdg_toplevel tiled_left, then right, top, bottom
const TILED_LAST: u32 = 8;

extern "c" fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;
extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
extern "c" fn mmap(
    addr: ?*anyopaque,
    length: usize,
    prot: c_int,
    flags: c_int,
    fd: c_int,
    offset: i64,
) ?*anyopaque;
extern "c" fn munmap(addr: *anyopaque, length: usize) c_int;
extern "c" fn close(fd: c_int) c_int;
const MFD_CLOEXEC: c_uint = 1;
const MAP_PRIVATE: c_int = 2;
const BTN_LEFT: u32 = 0x110;
const BTN_RIGHT: u32 = 0x111;
const BTN_MIDDLE: u32 = 0x112;
const KEY_ESC = key_translate.KEY_ESC;
const WHEEL_NOTCH_PT = shell_types.WHEEL_NOTCH_PT;
const SEAT_CAP_POINTER: u32 = 1;
const SEAT_CAP_KEYBOARD: u32 = 2;
const CURSOR_SIZE: i32 = 24;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_SHARED: c_int = 1;

pub const ShellWindow = struct {
    in_use: bool = false,
    surface: ?*wl.wl_proxy = null,
    xdg_surface: ?*wl.wl_proxy = null,
    toplevel: ?*wl.wl_proxy = null,
    pool: ?*wl.wl_proxy = null,
    pool_data: ?[*]u8 = null,
    shm_fd: i32 = -1,
    buffer: ?*wl.wl_proxy = null,
    retiring: ?*wl.wl_proxy = null,
    slot: u32 = 0,
    width_pt: i32 = 0,
    height_pt: i32 = 0,
    buffer_w: i32 = 0,
    buffer_h: i32 = 0,
    pending_w: i32 = 0,
    pending_h: i32 = 0,
    // Floating size remembered across maximize/fullscreen, the windows
    // g_saved_rect restore (position is the compositor's on Wayland).
    saved_w: i32 = 0,
    saved_h: i32 = 0,
    configured: bool = false,
    activated: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    tiled: bool = false, // snapped to an edge: the compositor's size is binding, as when maximized
    // The app's minimum size, sent as xdg_toplevel.set_min_size. A floating window never takes a
    // configured size under it: an interactive resize may still offer one.
    min_w: i32 = 0,
    min_h: i32 = 0,
    // Integer scale of the output the surface last entered; the renderer
    // sizes its buffers point * scale and declares it via set_buffer_scale.
    scale: i32 = 1,
    bg_pixel: u32 = 0,
    surface_ctx: ?*anyopaque = null,
    renderer_owned: bool = false,
    // The newest configure a renderer-owned window has not acked yet and the size it
    // carries (0 = keep); take_configure applies both at the ack, so a present
    // before it still uses the last acked size.
    ack_serial: ?u32 = null,
    ack_w: i32 = 0,
    ack_h: i32 = 0,
};

// Process-wide shell state, the windows custom_shell pattern: C event callbacks
// have no instance, so windows live in a static slab and dispatch stays global.
var g_windows: [MAX_WINDOWS]ShellWindow = @splat(.{});
var g_dispatch: ?MouseDispatch = null;
var g_raw: ?RawDispatch = null;
var g_hit_test: ?HitTestFn = null;
var g_redraw: ?RedrawFn = null;
var g_paint_now: ?RedrawFn = null;
var g_ctx: ?*anyopaque = null;
var g_window_close: ?WindowCloseFn = null;
var g_window_close_ctx: ?*anyopaque = null;
var g_titlebar_height: f32 = 37;
var g_cursor: CursorKind = .default;
// wl_seat input state. One seat per session in practice; the slab look-up by
// surface keeps multi-window routing correct.
var g_seat_bound: bool = false;
var g_pointer: ?*wl.wl_proxy = null;
var g_keyboard: ?*wl.wl_proxy = null;
var g_pointer_focus: ?*ShellWindow = null;
var g_keyboard_focus: ?*ShellWindow = null;
var g_pointer_x: f32 = 0;
var g_pointer_y: f32 = 0;
var g_left_down: bool = false;
var g_enter_serial: u32 = 0;
var g_input_serial: u32 = 0; // of the last press or key: a compositor may refuse any other
var g_disc_v: i32 = 0;
var g_disc_h: i32 = 0;
var g_hover_caption: CaptionButton = .none;
var g_pressed_caption: CaptionButton = .none;
var g_xkb_context: ?*xkb.Context = null;
var g_xkb_keymap: ?*xkb.Keymap = null;
var g_xkb_state: ?*xkb.State = null;
var g_text_input: ?*wl.wl_proxy = null;
var g_text_window: ?*ShellWindow = null; // where the compositor last gave it focus
var g_text_pending: text_input.Pending = .{};
var g_mod_shift: u32 = xkb.MOD_INVALID;
var g_mod_ctrl: u32 = xkb.MOD_INVALID;
var g_mod_alt: u32 = xkb.MOD_INVALID;
var g_shift_down: bool = false;
var g_cursor_theme: ?*wl_cursor.CursorTheme = null;
var g_cursor_surface: ?*wl.wl_proxy = null;
var g_applied_cursor: CursorKind = .default;
// Pointer grab (remote-control capture): the lock + relative-motion proxies
// plus the live modifier state raw events carry (the windows raw-input set).
var g_grabbed: bool = false;
var g_locked_pointer: ?*wl.wl_proxy = null;
var g_relative_pointer: ?*wl.wl_proxy = null;
var g_grab_win: ?*ShellWindow = null;
var g_raw_mods: input.Mods = .{};
var g_mod_caps: u32 = xkb.MOD_INVALID;
// Client-side key repeat (the wl_keyboard contract): the held key, the
// compositor-advertised cadence, and the next synthesis deadline.
var g_repeat_key: u32 = 0;
var g_repeat_rate: i32 = 0;
var g_repeat_delay: i32 = 0;
var g_repeat_next_ms: i64 = 0;

pub const CustomShellHandle = struct {
    window: *ShellWindow,
    // cross-platform "render surface" handle (CAMetalLayer on macOS); here the
    // ShellWindow that owns the wl_surface.
    metal_layer: *anyopaque,
    height: f32,
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    // Wayland has no client-side focus stealing; activation is the compositor's.
    pub fn focus(self: CustomShellHandle) void {
        std.debug.assert(self.window.in_use);
    }

    pub fn is_fullscreen(self: CustomShellHandle) bool {
        std.debug.assert(self.window.in_use);
        return self.window.fullscreen;
    }

    pub fn set_fullscreen(self: CustomShellHandle, on: bool) void {
        std.debug.assert(self.window.in_use);
        const toplevel = self.window.toplevel orelse return;
        wl.toplevel_set_fullscreen(toplevel, on);
        wl.flush();
    }

    // Only the integer output scale is consumed; fractional scaling is unread.
    pub fn backing_scale_factor(self: CustomShellHandle) f32 {
        std.debug.assert(self.window.in_use);
        std.debug.assert(self.window.scale >= 1);
        return @floatFromInt(self.window.scale);
    }

    pub fn is_maximized(self: CustomShellHandle) bool {
        std.debug.assert(self.window.in_use);
        return self.window.maximized;
    }

    // xdg-shell never tells a client it is minimized; report not-minimized.
    pub fn is_minimized(self: CustomShellHandle) bool {
        std.debug.assert(self.window.in_use);
        return false;
    }

    pub fn minimize(self: CustomShellHandle) void {
        std.debug.assert(self.window.in_use);
        perform_caption_action(self.window, .minimize);
    }

    pub fn is_key(self: CustomShellHandle) bool {
        std.debug.assert(self.window.in_use);
        return self.window.activated;
    }

    pub fn sync_drawable_size(self: CustomShellHandle) ContentSize {
        const win = self.window;
        std.debug.assert(win.in_use);
        std.debug.assert(win.width_pt > 0);
        std.debug.assert(win.height_pt > 0);
        return .{
            .width = @floatFromInt(win.width_pt),
            .height = @floatFromInt(win.height_pt),
        };
    }

    pub fn deinit(self: CustomShellHandle) void {
        destroy_window(self.window);
    }
};

pub fn register_mouse_dispatch(d: MouseDispatch) void {
    g_dispatch = d;
}

pub const RawDispatch = shell_types.RawDispatch;

pub fn register_raw_dispatch(d: RawDispatch) void {
    g_raw = d;
}

pub fn bind_surface_ctx(handle: CustomShellHandle, ctx: *anyopaque) void {
    std.debug.assert(handle.window.in_use);
    std.debug.assert(@intFromPtr(ctx) != 0);
    handle.window.surface_ctx = ctx;
}

pub const WindowCloseFn = shell_types.WindowCloseFn;

pub fn register_window_close(cb: WindowCloseFn, ctx: *anyopaque) void {
    g_window_close = cb;
    g_window_close_ctx = ctx;
}

pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    wl.connect() catch return error.ConnectFailed;
    ensure_input();
    // Warm the one-shot accent resolve here so its process spawn never lands
    // inside a paint tick.
    _ = desktop_theme.accent_color();
    std.debug.assert(opts.width > 0);
    std.debug.assert(opts.height > 0);
    g_titlebar_height = @floatCast(opts.titlebar.height);

    const win = alloc_window() orelse return error.WindowCreateFailed;
    errdefer destroy_window(win);
    const theme = opts.theme orelse types.Theme.default_dark();
    win.bg_pixel = pack_xrgb(theme.background);
    win.width_pt = @intFromFloat(opts.width);
    win.height_pt = @intFromFloat(opts.height);

    try init_shm(win);
    try create_protocol_objects(win, opts);
    wl.surface_commit(win.surface.?);
    wait_configured(win);
    if (!win.configured) return error.WindowCreateFailed;

    return .{
        .window = win,
        .metal_layer = @ptrCast(win),
        .height = @floatCast(opts.height),
        .theme = theme,
        .titlebar = opts.titlebar,
    };
}

fn alloc_window() ?*ShellWindow {
    var index: u32 = 0;
    while (index < MAX_WINDOWS) : (index += 1) {
        const win = &g_windows[index];
        if (win.in_use) continue;
        win.* = .{ .in_use = true };
        return win;
    }
    std.debug.assert(index == MAX_WINDOWS);
    return null;
}

fn window_index(win: *const ShellWindow) u32 {
    const base = @intFromPtr(&g_windows[0]);
    const offset = @intFromPtr(win) - base;
    const index: u32 = @intCast(offset / @sizeOf(ShellWindow));
    std.debug.assert(index < MAX_WINDOWS);
    std.debug.assert(offset % @sizeOf(ShellWindow) == 0);
    return index;
}

fn create_protocol_objects(win: *ShellWindow, opts: types.NativeShellOptions) Error!void {
    std.debug.assert(win.in_use);
    std.debug.assert(win.surface == null);
    win.surface = wl.compositor_create_surface() orelse return error.WindowCreateFailed;
    wl.add_listener(win.surface.?, &surface_listener, win);
    win.xdg_surface = wl.wm_base_get_xdg_surface(win.surface.?) orelse
        return error.WindowCreateFailed;
    win.toplevel = wl.xdg_surface_get_toplevel(win.xdg_surface.?) orelse
        return error.WindowCreateFailed;
    wl.add_listener(win.xdg_surface.?, &xdg_surface_listener, win);
    wl.add_listener(win.toplevel.?, &toplevel_listener, win);

    var title_buf: [256]u8 = undefined;
    std.debug.assert(opts.title.len < title_buf.len); // release builds truncate
    const title_len = @min(opts.title.len, title_buf.len - 1);
    @memcpy(title_buf[0..title_len], opts.title[0..title_len]);
    title_buf[title_len] = 0;
    wl.toplevel_set_title(win.toplevel.?, @ptrCast(&title_buf));
    var id_buf: [types.MAX_APP_ID + 1]u8 = undefined;
    wl.toplevel_set_app_id(win.toplevel.?, app_id_z(opts.app_id, &id_buf));
    @import("dbus.zig").set_app_id(opts.app_id);
    win.min_w = @intFromFloat(opts.min_width);
    win.min_h = @intFromFloat(opts.min_height);
    wl.toplevel_set_min_size(win.toplevel.?, win.min_w, win.min_h);
}

fn init_shm(win: *ShellWindow) Error!void {
    std.debug.assert(win.in_use);
    std.debug.assert(win.shm_fd == -1);
    const fd = memfd_create("zigui-shm", MFD_CLOEXEC);
    if (fd < 0) return error.ShmFailed;
    win.shm_fd = fd;
    if (ftruncate(fd, @intCast(POOL_BYTES)) != 0) return error.ShmFailed;
    const data = mmap(null, POOL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) orelse
        return error.ShmFailed;
    if (@intFromPtr(data) == std.math.maxInt(usize)) return error.ShmFailed;
    win.pool_data = @ptrCast(data);
    win.pool = wl.shm_create_pool(fd, @intCast(POOL_BYTES)) orelse return error.ShmFailed;
}

// The compositor maps a surface only after configure is acked and a buffer is
// committed; the ack + attach happen in on_xdg_surface_configure.
fn wait_configured(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    var tries: u32 = 0;
    while (!win.configured and tries < CONFIGURE_ROUNDTRIPS_MAX) : (tries += 1) {
        wl.roundtrip();
    }
    std.debug.assert(tries <= CONFIGURE_ROUNDTRIPS_MAX);
}

fn ensure_buffer(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    std.debug.assert(win.pool != null);
    const w = @min(@max(win.width_pt, 1), POOL_DIM_MAX);
    const h = @min(@max(win.height_pt, 1), POOL_DIM_MAX);
    if (win.buffer != null and w == win.buffer_w and h == win.buffer_h) return;

    win.slot = (win.slot + 1) % POOL_SLOTS;
    const offset: usize = @as(usize, win.slot) * SLOT_BYTES;
    fill_slot(win, offset, w, h);

    const created = wl.shm_pool_create_buffer(
        win.pool.?,
        @intCast(offset),
        w,
        h,
        w * 4,
        wl.WL_SHM_FORMAT_XRGB8888,
    ) orelse return;
    wl.add_listener(created, &buffer_listener, win);
    if (win.buffer) |old| {
        // The compositor may still scan the old buffer; destroy it on release.
        // A second resize before that release drops it immediately - the worst
        // case is one glitched frame mid-resize, never a protocol error.
        if (win.retiring) |stale| wl.buffer_destroy(stale);
        win.retiring = old;
    }
    win.buffer = created;
    win.buffer_w = w;
    win.buffer_h = h;
    wl.surface_attach(win.surface.?, created, 0, 0);
    wl.surface_damage(win.surface.?, 0, 0, w, h);
}

fn fill_slot(win: *ShellWindow, offset: usize, w: i32, h: i32) void {
    std.debug.assert(w >= 1);
    std.debug.assert(w <= POOL_DIM_MAX);
    std.debug.assert(h >= 1);
    std.debug.assert(h <= POOL_DIM_MAX);
    const base = win.pool_data orelse return;
    const pixel_count: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    std.debug.assert(offset + pixel_count * 4 <= POOL_BYTES);
    const pixels: [*]u32 = @ptrCast(@alignCast(base + offset));
    var index: usize = 0;
    while (index < pixel_count) : (index += 1) pixels[index] = win.bg_pixel;
}

fn pack_xrgb(c: types.Rgba) u32 {
    std.debug.assert(c.r >= 0 and c.r <= 1);
    std.debug.assert(c.g >= 0 and c.g <= 1);
    std.debug.assert(c.b >= 0 and c.b <= 1);
    const r: u32 = @intFromFloat(c.r * 255.0);
    const g: u32 = @intFromFloat(c.g * 255.0);
    const b: u32 = @intFromFloat(c.b * 255.0);
    return (r << 16) | (g << 8) | b;
}

// Called by the renderer once a swapchain owns the surface: the shm
// scaffolding is freed and configure stops attaching buffers.
pub fn renderer_takeover(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    std.debug.assert(!win.renderer_owned);
    if (win.retiring) |buffer| wl.buffer_destroy(buffer);
    if (win.buffer) |buffer| wl.buffer_destroy(buffer);
    if (win.pool) |pool| wl.shm_pool_destroy(pool);
    if (win.pool_data) |data| _ = munmap(data, POOL_BYTES);
    if (win.shm_fd >= 0) _ = close(win.shm_fd);
    win.retiring = null;
    win.buffer = null;
    win.pool = null;
    win.pool_data = null;
    win.shm_fd = -1;
    win.renderer_owned = true;
}

// The dying window's paint context may be the registered global fallback;
// repoint it at the root window so a late event (a queued leave) never
// dispatches into freed memory - the windows retire_surface_ctx.
fn retire_surface_ctx(win: *ShellWindow) void {
    const closing = win.surface_ctx orelse return;
    const root = &g_windows[0];
    const fallback = if (root != win and root.in_use) root.surface_ctx else null;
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
    win.surface_ctx = null;
}

fn destroy_window(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    retire_surface_ctx(win);
    // The slab slot is reused by the next open(); a stale focus pointer would
    // route input into it. No leave event is guaranteed on programmatic close.
    if (g_pointer_focus == win) {
        g_pointer_focus = null;
        g_left_down = false;
        g_pressed_caption = .none;
        set_hover_caption(.none);
    }
    if (g_keyboard_focus == win) g_keyboard_focus = null;
    if (g_text_window == win) g_text_window = null;
    ime.release(@intFromPtr(win));
    if (g_grab_win == win) set_grab(false);
    field.forget_window(win);
    if (win.retiring) |buffer| wl.buffer_destroy(buffer);
    if (win.buffer) |buffer| wl.buffer_destroy(buffer);
    if (win.toplevel) |toplevel| wl.toplevel_destroy(toplevel);
    if (win.xdg_surface) |xdg_surface| wl.xdg_surface_destroy(xdg_surface);
    if (win.surface) |surface| wl.surface_destroy(surface);
    if (win.pool) |pool| wl.shm_pool_destroy(pool);
    if (win.pool_data) |data| _ = munmap(data, POOL_BYTES);
    if (win.shm_fd >= 0) _ = close(win.shm_fd);
    wl.flush();
    win.* = .{};
    std.debug.assert(!win.in_use);
}

const XdgSurfaceListener = extern struct {
    configure: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
};

const xdg_surface_listener = XdgSurfaceListener{ .configure = on_xdg_surface_configure };

fn on_xdg_surface_configure(
    data: ?*anyopaque,
    xdg_surface: ?*wl.wl_proxy,
    serial: u32,
) callconv(.c) void {
    std.debug.assert(data != null);
    std.debug.assert(xdg_surface != null);
    const win: *ShellWindow = @ptrCast(@alignCast(data.?));
    std.debug.assert(win.in_use);
    if (win.renderer_owned) {
        // A paint per configure falls behind a resize storm: a burst read in one
        // go would be painted oldest first. Keep the newest serial; the ack and
        // one paint at the final size follow when the dispatch drains.
        hold_configure(win, serial);
        win.configured = true;
        return;
    }
    if (win.pending_w > 0) win.width_pt = win.pending_w;
    if (win.pending_h > 0) win.height_pt = win.pending_h;
    wl.xdg_surface_ack_configure(xdg_surface.?, serial);
    ensure_buffer(win);
    wl.surface_commit(win.surface.?);
    win.configured = true;
}

const SurfaceListener = extern struct {
    enter: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
    leave: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
    preferred_buffer_scale: *const fn (?*anyopaque, ?*wl.wl_proxy, i32) callconv(.c) void,
    preferred_buffer_transform: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
};

const surface_listener = SurfaceListener{
    .enter = on_surface_enter,
    .leave = on_surface_leave,
    .preferred_buffer_scale = on_surface_preferred_scale,
    .preferred_buffer_transform = on_surface_preferred_transform,
};

// Newest-entered output wins, the per-monitor-DPI convention: while a window
// straddles two outputs it renders at the scale of the one it is moving onto.
fn on_surface_enter(
    data: ?*anyopaque,
    surface: ?*wl.wl_proxy,
    output: ?*wl.wl_proxy,
) callconv(.c) void {
    std.debug.assert(data != null);
    std.debug.assert(surface != null);
    const win: *ShellWindow = @ptrCast(@alignCast(data.?));
    const scale = wl.output_scale_of(output);
    if (scale == win.scale) return;
    win.scale = scale;
    // flush_configures paints right after at the new scale and size.
    if (win.ack_serial != null) return;
    if (g_paint_now) |paint| {
        if (win.surface_ctx orelse g_ctx) |ctx| paint(ctx);
    }
}

fn on_surface_leave(
    data: ?*anyopaque,
    surface: ?*wl.wl_proxy,
    output: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    _ = output;
    std.debug.assert(surface != null);
}

// Arrives only from a v6 surface bind; this binds wl_compositor at v4, so
// the enter path above carries the scale.
fn on_surface_preferred_scale(
    data: ?*anyopaque,
    surface: ?*wl.wl_proxy,
    factor: i32,
) callconv(.c) void {
    _ = data;
    _ = factor;
    std.debug.assert(surface != null);
}

fn on_surface_preferred_transform(
    data: ?*anyopaque,
    surface: ?*wl.wl_proxy,
    transform: u32,
) callconv(.c) void {
    _ = data;
    _ = transform;
    std.debug.assert(surface != null);
}

const XdgToplevelListener = extern struct {
    configure: *const fn (?*anyopaque, ?*wl.wl_proxy, i32, i32, ?*wl.wl_array) callconv(.c) void,
    close: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    configure_bounds: *const fn (?*anyopaque, ?*wl.wl_proxy, i32, i32) callconv(.c) void,
    wm_capabilities: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_array) callconv(.c) void,
};

const toplevel_listener = XdgToplevelListener{
    .configure = on_toplevel_configure,
    .close = on_toplevel_close,
    .configure_bounds = on_toplevel_configure_bounds,
    .wm_capabilities = on_toplevel_wm_capabilities,
};

fn on_toplevel_configure(
    data: ?*anyopaque,
    toplevel: ?*wl.wl_proxy,
    width: i32,
    height: i32,
    states: ?*wl.wl_array,
) callconv(.c) void {
    std.debug.assert(data != null);
    std.debug.assert(toplevel != null);
    const win: *ShellWindow = @ptrCast(@alignCast(data.?));
    std.debug.assert(win.in_use);
    const was_zoomed = win.maximized or win.fullscreen;
    win.pending_w = width; // 0 = the client picks; resolved at the ack
    win.pending_h = height;
    win.activated = false;
    win.maximized = false;
    win.fullscreen = false;
    win.tiled = false;
    if (states) |array| {
        const entries: u32 = @intCast(@min(array.size / 4, TOPLEVEL_STATES_MAX));
        if (array.data) |raw| {
            const items: [*]const u32 = @ptrCast(@alignCast(raw));
            var index: u32 = 0;
            while (index < entries) : (index += 1) {
                switch (items[index]) {
                    XDG_TOPLEVEL_STATE_MAXIMIZED => win.maximized = true,
                    XDG_TOPLEVEL_STATE_FULLSCREEN => win.fullscreen = true,
                    XDG_TOPLEVEL_STATE_ACTIVATED => win.activated = true,
                    TILED_FIRST...TILED_LAST => win.tiled = true,
                    else => {},
                }
            }
        }
    }
    const zoomed = win.maximized or win.fullscreen;
    if (zoomed and !was_zoomed) {
        // A resize held earlier in this batch is the floating size to restore,
        // not the older acked one.
        const held = win.ack_serial != null;
        win.saved_w = if (held and win.ack_w > 0) win.ack_w else win.width_pt;
        win.saved_h = if (held and win.ack_h > 0) win.ack_h else win.height_pt;
    }
    // Leaving a zoomed state with a size-free configure: the compositor lets
    // the client pick, so restore the remembered floating size - otherwise
    // the window keeps its zoomed dimensions.
    if (!zoomed and was_zoomed and win.pending_w == 0 and win.saved_w > 0) {
        win.pending_w = win.saved_w;
        win.pending_h = win.saved_h;
    }
    const floating = !zoomed and !win.tiled;
    win.pending_w = floating_size(win.pending_w, win.min_w, floating);
    win.pending_h = floating_size(win.pending_h, win.min_h, floating);
}

// A configured size for a floating window, never under the app's minimum (the protocol lets a
// client pick a larger floating size). Maximized, fullscreen and tiled sizes are binding, so
// those pass through; so does 0, the compositor leaving the size to the client.
fn floating_size(size: i32, min: i32, floating: bool) i32 {
    std.debug.assert(min >= 0);
    if (!floating or size <= 0) return size;
    const out = @max(size, min);
    std.debug.assert(out >= min);
    return out;
}

test "a floating window keeps its minimum; maximized, fullscreen and tiled sizes are binding" {
    try std.testing.expectEqual(@as(i32, 900), floating_size(470, 900, true));
    try std.testing.expectEqual(@as(i32, 1200), floating_size(1200, 900, true));
    try std.testing.expectEqual(@as(i32, 0), floating_size(0, 900, true)); // the client picks
    try std.testing.expectEqual(@as(i32, 470), floating_size(470, 900, false));
}

fn on_toplevel_close(data: ?*anyopaque, toplevel: ?*wl.wl_proxy) callconv(.c) void {
    std.debug.assert(data != null);
    std.debug.assert(toplevel != null);
    const win: *ShellWindow = @ptrCast(@alignCast(data.?));
    std.debug.assert(win.in_use);
    request_close(win);
}

// Closing the first window quits the app; an extra window notifies the
// registered callback (which tears down its renderer) and then drops its
// surfaces - the DestroyWindow half of the windows handle_close.
fn request_close(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    if (g_window_close) |cb| cb(g_window_close_ctx.?, @ptrCast(win));
    if (window_index(win) == 0) {
        wl.quit_requested = true;
        return;
    }
    destroy_window(win);
}

fn on_toplevel_configure_bounds(
    data: ?*anyopaque,
    toplevel: ?*wl.wl_proxy,
    width: i32,
    height: i32,
) callconv(.c) void {
    _ = data;
    _ = width;
    _ = height;
    std.debug.assert(toplevel != null);
}

fn on_toplevel_wm_capabilities(
    data: ?*anyopaque,
    toplevel: ?*wl.wl_proxy,
    capabilities: ?*wl.wl_array,
) callconv(.c) void {
    _ = data;
    _ = capabilities;
    std.debug.assert(toplevel != null);
}

const BufferListener = extern struct {
    release: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
};

const buffer_listener = BufferListener{ .release = on_buffer_release };

fn on_buffer_release(data: ?*anyopaque, buffer: ?*wl.wl_proxy) callconv(.c) void {
    std.debug.assert(data != null);
    std.debug.assert(buffer != null);
    const win: *ShellWindow = @ptrCast(@alignCast(data.?));
    if (!win.in_use) return;
    if (win.retiring == buffer) {
        wl.buffer_destroy(buffer.?);
        win.retiring = null;
    }
}

fn ensure_input() void {
    if (g_seat_bound) return;
    const seat = wl.conn.seat orelse return;
    xkb.load() catch {};
    wl.add_listener(seat, &seat_listener, null);
    g_seat_bound = true;
    ensure_data_device();
    wl.roundtrip(); // deliver capabilities so pointer/keyboard exist before input
}

// The GWLP_USERDATA analogue: a window's bound paint context wins over the
// globally registered fallback, so input routes to the right window.
fn ctx_for(win: ?*ShellWindow, fallback: *anyopaque) *anyopaque {
    if (win) |w| {
        if (w.surface_ctx) |ctx| return ctx;
    }
    return fallback;
}

// The window with the keyboard: g_ctx alone is the first window's.
fn redraw_focused() void {
    const cb = g_redraw orelse return;
    if (g_ctx) |ctx| cb(ctx_for(g_keyboard_focus, ctx));
}

fn window_by_surface(surface: ?*wl.wl_proxy) ?*ShellWindow {
    const wanted = surface orelse return null;
    var index: u32 = 0;
    while (index < MAX_WINDOWS) : (index += 1) {
        const win = &g_windows[index];
        if (win.in_use and win.surface == wanted) return win;
    }
    return null;
}

fn fixed_to_f32(value: i32) f32 {
    return @as(f32, @floatFromInt(value)) / 256.0;
}

const SeatListener = extern struct {
    capabilities: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
    name: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8) callconv(.c) void,
};

const seat_listener = SeatListener{ .capabilities = on_seat_capabilities, .name = on_seat_name };

fn on_seat_capabilities(data: ?*anyopaque, seat: ?*wl.wl_proxy, caps: u32) callconv(.c) void {
    _ = data;
    std.debug.assert(seat != null);
    std.debug.assert(wl.conn.seat == seat);
    if (caps & SEAT_CAP_POINTER != 0 and g_pointer == null) {
        g_pointer = wl.seat_get_pointer(seat.?);
        if (g_pointer) |pointer| wl.add_listener(pointer, &pointer_listener, null);
    }
    if (caps & SEAT_CAP_KEYBOARD != 0 and g_keyboard == null) {
        g_keyboard = wl.seat_get_keyboard(seat.?);
        if (g_keyboard) |keyboard| wl.add_listener(keyboard, &keyboard_listener, null);
    }
}

fn on_seat_name(data: ?*anyopaque, seat: ?*wl.wl_proxy, name: ?[*:0]const u8) callconv(.c) void {
    _ = data;
    _ = name;
    std.debug.assert(seat != null);
}

const PointerListener = extern struct {
    enter: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, ?*wl.wl_proxy, i32, i32) callconv(.c) void,
    leave: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, ?*wl.wl_proxy) callconv(.c) void,
    motion: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, i32, i32) callconv(.c) void,
    button: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32, u32, u32) callconv(.c) void,
    axis: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32, i32) callconv(.c) void,
    frame: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    axis_source: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
    axis_stop: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32) callconv(.c) void,
    axis_discrete: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, i32) callconv(.c) void,
};

const pointer_listener = PointerListener{
    .enter = on_pointer_enter,
    .leave = on_pointer_leave,
    .motion = on_pointer_motion,
    .button = on_pointer_button,
    .axis = on_pointer_axis,
    .frame = on_pointer_frame,
    .axis_source = on_pointer_axis_source,
    .axis_stop = on_pointer_axis_stop,
    .axis_discrete = on_pointer_axis_discrete,
};

fn on_pointer_enter(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    serial: u32,
    surface: ?*wl.wl_proxy,
    sx: i32,
    sy: i32,
) callconv(.c) void {
    _ = data;
    std.debug.assert(pointer != null);
    g_pointer_focus = window_by_surface(surface);
    g_enter_serial = serial;
    g_pointer_x = fixed_to_f32(sx);
    g_pointer_y = fixed_to_f32(sy);
    g_applied_cursor = .default;
    set_cursor_image(g_cursor);
    if (g_dispatch) |d| d.on_move(ctx_for(g_pointer_focus, d.ctx), g_pointer_x, g_pointer_y);
}

fn on_pointer_leave(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    serial: u32,
    surface: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    _ = serial;
    _ = surface;
    std.debug.assert(pointer != null);
    const win = g_pointer_focus;
    g_pointer_focus = null;
    g_left_down = false;
    set_hover_caption(.none);
    if (g_dispatch) |d| d.on_exit(ctx_for(win, d.ctx));
}

fn on_pointer_motion(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    time: u32,
    sx: i32,
    sy: i32,
) callconv(.c) void {
    _ = data;
    _ = time;
    std.debug.assert(pointer != null);
    if (g_grabbed) return; // a locked pointer reports motion only via relative_motion
    g_pointer_x = fixed_to_f32(sx);
    g_pointer_y = fixed_to_f32(sy);
    const win = g_pointer_focus orelse return;
    update_hover_and_cursor(win);
    if (g_dispatch) |d| {
        const ctx = ctx_for(win, d.ctx);
        if (g_left_down) {
            d.on_drag(ctx, g_pointer_x, g_pointer_y);
        } else {
            d.on_move(ctx, g_pointer_x, g_pointer_y);
        }
    }
}

fn update_hover_and_cursor(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    const edge = resize_edge_at(win, g_pointer_x, g_pointer_y);
    if (edge == 4 or edge == 8) {
        set_cursor_image(.col_resize);
    } else if (edge == 1 or edge == 2) {
        set_cursor_image(.row_resize);
    } else {
        set_cursor_image(g_cursor);
    }
    if (g_pointer_y < g_titlebar_height and !win.fullscreen) {
        set_hover_caption(caption_button_at(win, g_pointer_x, g_pointer_y));
    } else {
        set_hover_caption(.none);
    }
}

fn set_hover_caption(button: CaptionButton) void {
    if (g_hover_caption == button) return;
    g_hover_caption = button;
    if (g_redraw) |cb| {
        if (g_ctx) |ctx| cb(ctx);
    }
}

fn caption_button_at(win: *const ShellWindow, x: f32, y: f32) CaptionButton {
    std.debug.assert(win.in_use);
    const w: f32 = @floatFromInt(win.width_pt);
    return csd.caption_button_at(w, g_titlebar_height, x, y);
}

fn resize_edge_at(win: *const ShellWindow, x: f32, y: f32) u32 {
    std.debug.assert(win.in_use);
    const w: f32 = @floatFromInt(win.width_pt);
    const h: f32 = @floatFromInt(win.height_pt);
    return csd.resize_edge_at(w, h, win.maximized or win.fullscreen, x, y);
}

fn on_pointer_button(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    serial: u32,
    time: u32,
    button: u32,
    state: u32,
) callconv(.c) void {
    _ = data;
    _ = time;
    std.debug.assert(pointer != null);
    const pressed = state == 1;
    if (pressed) g_input_serial = serial;
    if (g_grabbed) {
        raw_button_event(button, pressed);
        return;
    }
    const win = g_pointer_focus orelse return;
    if (button == BTN_LEFT) {
        if (pressed) {
            handle_left_press(win);
        } else {
            handle_left_release(win);
        }
    } else if (button == BTN_RIGHT and pressed) {
        if (g_dispatch) |d| d.on_right_down(ctx_for(win, d.ctx), g_pointer_x, g_pointer_y);
    } else if (button == BTN_MIDDLE and pressed) {
        if (g_dispatch) |d| d.on_middle_down(ctx_for(win, d.ctx), g_pointer_x, g_pointer_y);
    }
}

fn handle_left_press(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    const seat = wl.conn.seat orelse return;
    const x = g_pointer_x;
    const y = g_pointer_y;
    const edge = resize_edge_at(win, x, y);
    if (edge != 0) {
        wl.toplevel_resize(win.toplevel.?, seat, g_input_serial, edge);
        return;
    }
    if (y < g_titlebar_height and !win.fullscreen) {
        const button = caption_button_at(win, x, y);
        if (button != .none) {
            g_pressed_caption = button;
            return;
        }
        const over_control = if (g_hit_test) |ht|
            if (g_ctx) |ctx| ht(ctx, x, y, g_titlebar_height) else false
        else
            false;
        if (!over_control) {
            // Empty band area drags the window; the compositor takes the
            // pointer over (a leave event follows).
            wl.toplevel_move(win.toplevel.?, seat, g_input_serial);
            return;
        }
    }
    g_left_down = true;
    if (g_dispatch) |d| d.on_down(ctx_for(win, d.ctx), x, y);
}

fn handle_left_release(win: *ShellWindow) void {
    std.debug.assert(win.in_use);
    const pressed = g_pressed_caption;
    g_pressed_caption = .none;
    if (pressed != .none) {
        if (caption_button_at(win, g_pointer_x, g_pointer_y) == pressed) {
            perform_caption_action(win, pressed);
        }
        return;
    }
    if (!g_left_down) return;
    g_left_down = false;
    if (g_dispatch) |d| d.on_up(ctx_for(win, d.ctx));
}

fn perform_caption_action(win: *ShellWindow, button: CaptionButton) void {
    std.debug.assert(win.in_use);
    std.debug.assert(button != .none);
    switch (button) {
        .minimize => wl.toplevel_set_minimized(win.toplevel.?),
        .maximize => wl.toplevel_set_maximized(win.toplevel.?, !win.maximized),
        .close => request_close(win),
        .none => {},
    }
}

fn on_pointer_axis(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    time: u32,
    axis: u32,
    value: i32,
) callconv(.c) void {
    _ = data;
    _ = time;
    std.debug.assert(pointer != null);
    if (!g_grabbed and g_pointer_focus == null) return;
    const vertical = axis == 0;
    // A wheel detent reports axis_discrete first: one notch scrolls the
    // windows-parity 40pt. Continuous sources (touchpads) scroll 1:1.
    const disc = if (vertical) &g_disc_v else &g_disc_h;
    const delta = if (disc.* != 0)
        @as(f32, @floatFromInt(disc.*)) * WHEEL_NOTCH_PT
    else
        fixed_to_f32(value);
    disc.* = 0;
    if (g_grabbed) {
        const d = g_raw orelse return;
        const ev: input.InputEvent = if (vertical)
            .{ .wheel = .{ .dx = 0, .dy = -delta } }
        else
            .{ .wheel = .{ .dx = -delta, .dy = 0 } };
        d.on_event(ctx_for(g_grab_win, d.ctx), ev);
        return;
    }
    if (g_dispatch) |d| {
        const ctx = ctx_for(g_pointer_focus, d.ctx);
        // With Shift held the vertical wheel scrolls across, as the desktops' own lists do.
        if (vertical and g_shift_down) {
            d.on_scroll(ctx, -delta, 0);
        } else if (vertical) {
            d.on_scroll(ctx, 0, -delta);
        } else {
            d.on_scroll(ctx, -delta, 0);
        }
    }
}

fn on_pointer_frame(data: ?*anyopaque, pointer: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(pointer != null);
}

fn on_pointer_axis_source(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    source: u32,
) callconv(.c) void {
    _ = data;
    _ = source;
    std.debug.assert(pointer != null);
}

fn on_pointer_axis_stop(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    time: u32,
    axis: u32,
) callconv(.c) void {
    _ = data;
    _ = time;
    _ = axis;
    std.debug.assert(pointer != null);
}

fn on_pointer_axis_discrete(
    data: ?*anyopaque,
    pointer: ?*wl.wl_proxy,
    axis: u32,
    discrete: i32,
) callconv(.c) void {
    _ = data;
    std.debug.assert(pointer != null);
    if (axis == 0) {
        g_disc_v = discrete;
    } else {
        g_disc_h = discrete;
    }
}

fn set_cursor_image(kind: CursorKind) void {
    const pointer = g_pointer orelse return;
    if (g_grabbed) return; // the cursor stays hidden for the whole grab
    if (g_pointer_focus == null) return;
    if (kind == g_applied_cursor and g_cursor_surface != null) return;
    ensure_cursor_theme();
    const theme = g_cursor_theme orelse return;
    const surface = g_cursor_surface orelse return;
    const names: []const [*:0]const u8 = switch (kind) {
        .default => &.{ "left_ptr", "default" },
        .col_resize => &.{ "ew-resize", "sb_h_double_arrow" },
        .row_resize => &.{ "ns-resize", "sb_v_double_arrow" },
        .text => &.{ "text", "xterm" },
    };
    const cursor = wl_cursor.get_cursor(theme, names) orelse return;
    std.debug.assert(cursor.image_count >= 1);
    const image = cursor.images[0];
    const buffer = wl_cursor.image_buffer(image) orelse return;
    wl.pointer_set_cursor(
        pointer,
        g_enter_serial,
        surface,
        @intCast(image.hotspot_x),
        @intCast(image.hotspot_y),
    );
    wl.surface_attach(surface, buffer, 0, 0);
    wl.surface_damage(surface, 0, 0, @intCast(image.width), @intCast(image.height));
    wl.surface_commit(surface);
    g_applied_cursor = kind;
}

fn ensure_cursor_theme() void {
    if (g_cursor_theme != null) return;
    wl_cursor.load() catch return;
    const shm = wl.conn.shm orelse return;
    g_cursor_theme = wl_cursor.theme_load(CURSOR_SIZE, shm);
    g_cursor_surface = wl.compositor_create_surface();
}

const KeyboardListener = extern struct {
    keymap: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, i32, u32) callconv(.c) void,
    enter: *const fn (
        ?*anyopaque,
        ?*wl.wl_proxy,
        u32,
        ?*wl.wl_proxy,
        ?*wl.wl_array,
    ) callconv(.c) void,
    leave: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, ?*wl.wl_proxy) callconv(.c) void,
    key: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32, u32, u32) callconv(.c) void,
    modifiers: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32, u32, u32, u32) callconv(.c) void,
    repeat_info: *const fn (?*anyopaque, ?*wl.wl_proxy, i32, i32) callconv(.c) void,
};

const keyboard_listener = KeyboardListener{
    .keymap = on_keyboard_keymap,
    .enter = on_keyboard_enter,
    .leave = on_keyboard_leave,
    .key = on_keyboard_key,
    .modifiers = on_keyboard_modifiers,
    .repeat_info = on_keyboard_repeat_info,
};

fn on_keyboard_keymap(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    format: u32,
    fd: i32,
    size: u32,
) callconv(.c) void {
    _ = data;
    std.debug.assert(keyboard != null);
    std.debug.assert(size > 0);
    defer _ = close(fd);
    if (format != 1) return; // only xkb_v1 keymaps exist in practice
    const mapped = mmap(null, size, PROT_READ, MAP_PRIVATE, fd, 0) orelse return;
    if (@intFromPtr(mapped) == std.math.maxInt(usize)) return;
    defer _ = munmap(mapped, size);
    rebuild_keymap(@ptrCast(mapped));
}

fn rebuild_keymap(keymap_text: [*:0]const u8) void {
    if (g_xkb_context == null) g_xkb_context = xkb.context_new();
    const context = g_xkb_context orelse return;
    const keymap = xkb.keymap_from_string(context, keymap_text) orelse return;
    const state = xkb.state_new(keymap) orelse {
        xkb.keymap_unref(keymap);
        return;
    };
    if (g_xkb_state) |old| xkb.state_unref(old);
    if (g_xkb_keymap) |old| xkb.keymap_unref(old);
    g_xkb_keymap = keymap;
    g_xkb_state = state;
    g_mod_shift = xkb.mod_index(keymap, "Shift");
    g_mod_ctrl = xkb.mod_index(keymap, "Control");
    g_mod_alt = xkb.mod_index(keymap, "Mod1");
    g_mod_caps = xkb.mod_index(keymap, "Lock");
    if (g_text_input == null) open_text_input();
}

const TextInputListener = extern struct {
    enter: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
    leave: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
    preedit: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8, i32, i32) callconv(.c) void,
    commit: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8) callconv(.c) void,
    delete_surrounding: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, u32) callconv(.c) void,
    done: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
};

const text_input_listener: TextInputListener = .{
    .enter = on_text_enter,
    .leave = on_text_leave,
    .preedit = on_text_preedit,
    .commit = on_text_commit,
    .delete_surrounding = on_text_delete_surrounding,
    .done = on_text_done,
};

// Made with the keyboard, not at the first text focus: a compositor may announce only the
// focus changes that come after it. Null without an input method on this compositor.
fn open_text_input() void {
    const seat = wl.conn.seat orelse return;
    const object = wl.get_text_input(seat) orelse return;
    wl.add_listener(object, &text_input_listener, null);
    g_text_input = object;
}

fn on_text_enter(_: ?*anyopaque, _: ?*wl.wl_proxy, surface: ?*wl.wl_proxy) callconv(.c) void {
    g_text_window = window_by_surface(surface);
    const win = g_text_window orelse return;
    if (ime.spot_in(@intFromPtr(win)) != null) send_spot(true);
}

fn on_text_leave(_: ?*anyopaque, _: ?*wl.wl_proxy, _: ?*wl.wl_proxy) callconv(.c) void {
    g_text_window = null;
    g_text_pending.clear();
    ime.set_preedit("");
    redraw_focused();
}

fn on_text_preedit(
    _: ?*anyopaque,
    _: ?*wl.wl_proxy,
    text: ?[*:0]const u8,
    _: i32,
    _: i32,
) callconv(.c) void {
    g_text_pending.preedit.set(text);
}

fn on_text_commit(_: ?*anyopaque, _: ?*wl.wl_proxy, text: ?[*:0]const u8) callconv(.c) void {
    g_text_pending.commit.set(text);
}

// Only for a client that sends the text around the caret, which this one does not.
fn on_text_delete_surrounding(_: ?*anyopaque, _: ?*wl.wl_proxy, _: u32, _: u32) callconv(.c) void {}

// `done` counts the commits the compositor had seen, so an older serial means it answers an
// earlier state. Its text counts all the same. The protocol asks to hold the next cursor
// rectangle until the serials match; it goes out at once here, as plain typing moves the caret
// with no `done` to wait for.
fn on_text_done(_: ?*anyopaque, _: ?*wl.wl_proxy, _: u32) callconv(.c) void {
    // With no text control focused there is nothing to type into, only shortcuts to set off.
    const win = g_text_window orelse return g_text_pending.clear();
    if (ime.spot_in(@intFromPtr(win)) == null) return g_text_pending.clear();
    g_text_pending.apply(struct {
        pub const type_text = type_committed;

        pub fn set_preedit(text: []const u8) void {
            if (text.len == 0 and ime.preedit().len == 0) return;
            ime.set_preedit(text);
            redraw_focused();
        }
    });
}

fn type_committed(text: []const u8) void {
    if (ime.insert(text)) return redraw_focused();
    if (g_keyboard_focus == null) return;
    var rest = text;
    while (ime.next_key(KeyEvent, &rest)) |event| inject_key(event);
}

pub fn end_ime_frame(handle: CustomShellHandle) void {
    const win = handle.window;
    std.debug.assert(win.in_use);
    // Keyboard focus, not is_key: the activated state can come a configure later.
    const takes_text = g_keyboard_focus == win and !field.takes_number(win);
    const change = ime.end_frame(@intFromPtr(win), takes_text);
    if (change == .none) return;
    if (change == .switched) key_translate.reset_compose();
    send_spot(change == .switched);
}

// `fresh` starts over for a new control, which drops what the last one was composing.
fn send_spot(fresh: bool) void {
    const object = g_text_input orelse return;
    const win = g_text_window orelse return;
    if (ime.spot_in(@intFromPtr(win))) |spot| {
        if (fresh) wl.text_input_enable(object);
        var rect: [4]i32 = undefined;
        for (&rect, spot.rect) |*to, from| to.* = @intFromFloat(std.math.clamp(from, -1e6, 1e6));
        const w = @max(rect[2], 1);
        const h = @max(rect[3], 1);
        wl.text_input_set_cursor_rectangle(object, rect[0], rect[1], w, h);
    } else {
        wl.text_input_disable(object);
    }
    wl.text_input_commit(object);
}

fn on_keyboard_enter(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    serial: u32,
    surface: ?*wl.wl_proxy,
    keys: ?*wl.wl_array,
) callconv(.c) void {
    _ = data;
    _ = serial;
    _ = keys;
    std.debug.assert(keyboard != null);
    g_keyboard_focus = window_by_surface(surface);
    refresh_desktop_prefs();
    redraw_focused(); // its frame turns the input method on
}

// Focus gain is the moment a user returns from the settings panel, so the
// accent and button-layout caches re-resolve here; the throttle keeps an
// alt-tab storm from spawning a gsettings process per switch.
const PREFS_REFRESH_MIN_MS: i64 = 1000;
var g_prefs_refresh_ms: i64 = 0;

fn refresh_desktop_prefs() void {
    const now = now_ms();
    if (now - g_prefs_refresh_ms < PREFS_REFRESH_MIN_MS) return;
    g_prefs_refresh_ms = now;
    desktop_theme.refresh();
    napi_time.reread_zone();
    if (g_redraw) |cb| {
        if (g_ctx) |ctx| cb(ctx);
    }
}

fn on_keyboard_leave(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    serial: u32,
    surface: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    _ = serial;
    _ = surface;
    std.debug.assert(keyboard != null);
    // The text control goes with this frame, not here: the input method's last text can still
    // come before its own leave.
    redraw_focused();
    key_translate.reset_compose();
    g_keyboard_focus = null;
    g_repeat_key = 0; // the release will go to the new focus, never to us
}

fn on_keyboard_key(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    serial: u32,
    time: u32,
    key: u32,
    state: u32,
) callconv(.c) void {
    _ = data;
    g_input_serial = serial;
    _ = time;
    std.debug.assert(keyboard != null);
    if (g_grabbed) {
        // Raw capture needs releases too; the dispatch filter below drops them.
        raw_key_event(key, state == 1);
        return;
    }
    if (state != 1) {
        if (key == g_repeat_key) g_repeat_key = 0;
        return; // releases carry no input beyond ending a repeat
    }
    if (g_keyboard_focus == null) return;
    if (dispatch_key(key)) arm_key_repeat(key);
}

// The end of every key's way: a real press, committed text and the dev tools' typed keys
// (dev_type.zig).
pub fn inject_key(event: KeyEvent) void {
    std.debug.assert(event.code != .char or event.ch != 0);
    // The visible editor is the windows EDIT child with focus: it consumes
    // every key; widget dispatch resumes when the field hides.
    // A chord the field has no use for (Ctrl+Enter, Ctrl+T, ...) goes on to the app as it does
    // with no field focused.
    if (field.consumes_key(g_keyboard_focus) and field.apply_key(event, field_clipboard)) {
        // The field edits its own buffer and the kit does not redraw every refresh while a
        // field holds focus, so ask for the frame here.
        redraw_focused();
        return;
    }
    const d = g_dispatch orelse return;
    d.on_key(ctx_for(g_keyboard_focus, d.ctx), event);
    std.debug.assert(event.code != .char or event.ch != 0);
}

// The sym/mods translation shared by real presses and synthesized repeats.
// Returns whether the key produced an event - the gate for arming repeat,
// so a bare modifier press never repeats.
fn dispatch_key(key: u32) bool {
    std.debug.assert(key != 0);
    std.debug.assert(g_keyboard_focus != null);
    const xkb_state = g_xkb_state orelse return false;
    const keycode = key + 8; // evdev to xkb keycode offset
    const sym = xkb.key_sym(xkb_state, keycode);
    const mods = KeyMods{
        // Ctrl is the command modifier here (the windows mapping): cmd alone,
        // ctrl left false - the kit's cmd-keyed shortcuts gate on !ctrl, so
        // setting both would suppress copy/cut/paste everywhere.
        .cmd = xkb.mod_active(xkb_state, g_mod_ctrl),
        .shift = xkb.mod_active(xkb_state, g_mod_shift),
        .alt = xkb.mod_active(xkb_state, g_mod_alt),
        .ctrl = false,
    };
    const win = g_keyboard_focus.?;
    // A password field takes dead keys too, though never an input method.
    if (ime.spot_in(@intFromPtr(win)) != null or field.consumes_key(win)) {
        var buf: [64]u8 = undefined;
        if (key_translate.compose(g_xkb_context.?, sym, mods, &buf)) |text| {
            type_committed(text);
            return false;
        }
    }
    inject_key(key_translate.key_event_for(sym, keycode, xkb_state, mods) orelse return false);
    return true;
}

fn on_keyboard_modifiers(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    serial: u32,
    depressed: u32,
    latched: u32,
    locked: u32,
    group: u32,
) callconv(.c) void {
    _ = data;
    _ = serial;
    std.debug.assert(keyboard != null);
    const state = g_xkb_state orelse return;
    xkb.update_mask(state, depressed, latched, locked, group);
    g_shift_down = xkb.mod_active(state, g_mod_shift);
}

fn on_keyboard_repeat_info(
    data: ?*anyopaque,
    keyboard: ?*wl.wl_proxy,
    rate: i32,
    delay: i32,
) callconv(.c) void {
    _ = data;
    std.debug.assert(keyboard != null);
    g_repeat_rate = rate; // chars per second; 0 disables repeat
    g_repeat_delay = delay;
}

// wl_keyboard sends each key once; holding a key repeats only if the client
// runs its own timer off the advertised rate/delay. Ticked from the poll
// loop, so repeats flow even when no other event wakes the connection.

const REPEAT_BURST_MAX: u32 = 4;

extern "c" fn clock_gettime(clockid: c_int, tp: *repeat_timespec) c_int;
const repeat_timespec = extern struct { tv_sec: i64, tv_nsec: i64 };
const CLOCK_MONOTONIC_RAW: c_int = 4;

fn now_ms() i64 {
    var ts: repeat_timespec = undefined;
    const rc = clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    std.debug.assert(rc == 0); // fails only for an invalid clock id
    return ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

fn arm_key_repeat(key: u32) void {
    std.debug.assert(key != 0);
    if (g_repeat_rate <= 0) return;
    g_repeat_key = key;
    g_repeat_next_ms = now_ms() + g_repeat_delay;
}

// How long until the held key's next repeat is due, or null when no key repeats: the loop
// sleeps no longer than this, since Wayland leaves key repeat to the client.
pub fn key_repeat_wait_ms() ?i64 {
    if (g_repeat_key == 0) return null;
    std.debug.assert(g_repeat_next_ms > 0); // armed with a deadline
    const wait = @max(g_repeat_next_ms - now_ms(), 0);
    std.debug.assert(wait >= 0);
    return wait;
}

// Acks each renderer-owned window's newest configure, then paints it once: the
// ack must precede the commit that present makes at that size. Run after every
// dispatch of the run loop, before the frame tick.
pub fn flush_configures() void {
    for (&g_windows) |*win| {
        if (!win.in_use) continue;
        if (win.ack_serial == null) continue;
        std.debug.assert(win.renderer_owned);
        std.debug.assert(win.xdg_surface != null);
        wl.xdg_surface_ack_configure(win.xdg_surface.?, take_configure(win));
        if (g_paint_now) |paint| {
            if (win.surface_ctx orelse g_ctx) |ctx| paint(ctx);
        }
    }
}

// Keeps the newest serial; a size-free configure (0) keeps the size an earlier
// one in the same batch asked for, as applying them in order would.
fn hold_configure(win: *ShellWindow, serial: u32) void {
    std.debug.assert(win.in_use);
    std.debug.assert(win.renderer_owned);
    win.ack_serial = serial;
    if (win.pending_w > 0) win.ack_w = win.pending_w;
    if (win.pending_h > 0) win.ack_h = win.pending_h;
}

// The held size takes effect only here, together with the ack the caller sends.
fn take_configure(win: *ShellWindow) u32 {
    std.debug.assert(win.in_use);
    const serial = win.ack_serial.?;
    if (win.ack_w > 0) win.width_pt = win.ack_w;
    if (win.ack_h > 0) win.height_pt = win.ack_h;
    win.ack_serial = null;
    win.ack_w = 0;
    win.ack_h = 0;
    std.debug.assert(win.ack_serial == null);
    return serial;
}

test "a held configure moves the size only when it is taken, newest serial and size" {
    var win: ShellWindow = .{ .in_use = true, .renderer_owned = true };
    win.width_pt = 800;
    win.height_pt = 600;
    win.pending_w = 1200;
    win.pending_h = 900;
    hold_configure(&win, 7);
    try std.testing.expectEqual(@as(i32, 800), win.width_pt);
    win.pending_w = 0; // a state-only configure keeps the size asked before it
    win.pending_h = 0;
    hold_configure(&win, 8);
    try std.testing.expectEqual(@as(i32, 600), win.height_pt);
    try std.testing.expectEqual(@as(u32, 8), take_configure(&win));
    try std.testing.expectEqual(@as(i32, 1200), win.width_pt);
    try std.testing.expectEqual(@as(i32, 900), win.height_pt);
    try std.testing.expectEqual(@as(?u32, null), win.ack_serial);
    win.pending_w = 640;
    hold_configure(&win, 9);
    try std.testing.expectEqual(@as(u32, 9), take_configure(&win));
    try std.testing.expectEqual(@as(i32, 640), win.width_pt);
    try std.testing.expectEqual(@as(i32, 900), win.height_pt);
}

test "a maximize after a held resize in one batch restores the held size" {
    var win: ShellWindow = .{ .in_use = true, .renderer_owned = true };
    win.width_pt = 800;
    win.height_pt = 600;
    const toplevel: *wl.wl_proxy = @ptrFromInt(@alignOf(usize)); // never dereferenced
    on_toplevel_configure(&win, toplevel, 1200, 900, null);
    hold_configure(&win, 7);
    var states = [_]u32{XDG_TOPLEVEL_STATE_MAXIMIZED};
    var array: wl.wl_array = .{ .size = 4, .alloc = 4, .data = &states };
    on_toplevel_configure(&win, toplevel, 1920, 1080, &array);
    hold_configure(&win, 8);
    try std.testing.expect(win.maximized);
    try std.testing.expectEqual(@as(i32, 1200), win.saved_w);
    try std.testing.expectEqual(@as(i32, 900), win.saved_h);
    _ = take_configure(&win);
    on_toplevel_configure(&win, toplevel, 0, 0, null); // un-maximize, size-free
    try std.testing.expectEqual(@as(i32, 1200), win.pending_w);
    try std.testing.expectEqual(@as(i32, 900), win.pending_h);
}

pub fn tick_key_repeat() void {
    if (g_repeat_key == 0) return;
    if (g_repeat_rate <= 0 or g_grabbed or g_keyboard_focus == null) {
        g_repeat_key = 0;
        return;
    }
    const now = now_ms();
    if (now < g_repeat_next_ms) return;
    const interval = @divTrunc(@as(i64, 1000), g_repeat_rate);
    std.debug.assert(interval >= 0);
    var fired: u32 = 0;
    while (now >= g_repeat_next_ms and fired < REPEAT_BURST_MAX) : (fired += 1) {
        _ = dispatch_key(g_repeat_key);
        g_repeat_next_ms += @max(interval, 1);
    }
    // A long stall (window drag, swapchain rebuild) banks ticks; drop the
    // backlog instead of bursting stale repeats.
    if (now >= g_repeat_next_ms) g_repeat_next_ms = now + @max(interval, 1);
}

// Lock the pointer to the focused surface and stream raw input through the
// registered RawDispatch (the windows RegisterRawInputDevices model). Both
// protocols or nothing: without pointer-constraints + relative-pointer the
// grab silently stays off and is_grabbed() reports it.
pub fn set_grab(on: bool) void {
    if (on == g_grabbed) return;
    if (on) {
        const pointer = g_pointer orelse return;
        const win = g_keyboard_focus orelse g_pointer_focus orelse return;
        const surface = win.surface orelse return;
        const locked = wl.lock_pointer(surface, pointer) orelse return;
        const relative = wl.get_relative_pointer(pointer) orelse {
            wl.locked_pointer_destroy(locked);
            return;
        };
        wl.add_listener(locked, &locked_pointer_listener, null);
        wl.add_listener(relative, &relative_pointer_listener, null);
        g_locked_pointer = locked;
        g_relative_pointer = relative;
        g_grab_win = win;
        g_grabbed = true;
        hide_cursor();
    } else {
        g_grabbed = false;
        if (g_relative_pointer) |relative| wl.relative_pointer_destroy(relative);
        if (g_locked_pointer) |locked| wl.locked_pointer_destroy(locked);
        g_relative_pointer = null;
        g_locked_pointer = null;
        g_grab_win = null;
        g_raw_mods = .{};
        show_cursor();
    }
    wl.flush();
}

pub fn is_grabbed() bool {
    return g_grabbed;
}

// The windows foreground-window check, in Wayland terms: keyboard focus gone
// means another surface took over, so the capture must not linger.
pub fn release_grab_if_blurred() void {
    if (!g_grabbed) return;
    if (g_keyboard_focus == null) set_grab(false);
}

const LockedPointerListener = extern struct {
    locked: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    unlocked: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
};

const locked_pointer_listener = LockedPointerListener{
    .locked = on_pointer_locked,
    .unlocked = on_pointer_unlocked,
};

fn on_pointer_locked(data: ?*anyopaque, locked: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(locked != null);
}

// A persistent-lifetime lock re-engages when focus returns, so an unlock is
// not a release; dropping the grab on blur is release_grab_if_blurred's call.
fn on_pointer_unlocked(data: ?*anyopaque, locked: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(locked != null);
}

const RelativePointerListener = extern struct {
    relative_motion: *const fn (
        ?*anyopaque,
        ?*wl.wl_proxy,
        u32,
        u32,
        i32,
        i32,
        i32,
        i32,
    ) callconv(.c) void,
};

const relative_pointer_listener = RelativePointerListener{
    .relative_motion = on_relative_motion,
};

fn on_relative_motion(
    data: ?*anyopaque,
    relative: ?*wl.wl_proxy,
    utime_hi: u32,
    utime_lo: u32,
    dx: i32,
    dy: i32,
    dx_unaccel: i32,
    dy_unaccel: i32,
) callconv(.c) void {
    _ = data;
    _ = utime_hi;
    _ = utime_lo;
    _ = dx;
    _ = dy;
    std.debug.assert(relative != null);
    if (!g_grabbed) return;
    const d = g_raw orelse return;
    // Unaccelerated deltas: the remote end applies its own pointer ballistics,
    // the same channel windows raw input reports.
    d.on_event(ctx_for(g_grab_win, d.ctx), .{ .motion = .{
        .dx = fixed_to_f32(dx_unaccel),
        .dy = fixed_to_f32(dy_unaccel),
    } });
}

fn raw_button_event(button: u32, down: bool) void {
    std.debug.assert(g_grabbed);
    const d = g_raw orelse return;
    const mapped: input.Button = switch (button) {
        BTN_LEFT => .left,
        BTN_RIGHT => .right,
        BTN_MIDDLE => .middle,
        else => .other,
    };
    d.on_event(ctx_for(g_grab_win, d.ctx), .{ .button = .{
        .button = mapped,
        .down = down,
        .mods = g_raw_mods,
    } });
}

fn raw_key_event(key: u32, down: bool) void {
    std.debug.assert(g_grabbed);
    update_raw_mods(key, down);
    if (down and key == KEY_ESC) {
        set_grab(false);
        return;
    }
    const d = g_raw orelse return;
    std.debug.assert(key <= std.math.maxInt(u16));
    d.on_event(ctx_for(g_grab_win, d.ctx), .{ .key = .{
        .scancode = @intCast(key),
        .down = down,
        .mods = g_raw_mods,
    } });
}

fn update_raw_mods(key: u32, down: bool) void {
    key_translate.update_raw_mods(&g_raw_mods, key, down, g_xkb_state, g_mod_caps);
}

fn hide_cursor() void {
    const pointer = g_pointer orelse return;
    if (g_enter_serial == 0) return; // never entered: nothing is showing
    wl.pointer_set_cursor(pointer, g_enter_serial, null, 0, 0);
}

fn show_cursor() void {
    // Force a re-attach: set_cursor_image dedupes on the last applied kind,
    // which the hide bypassed.
    g_applied_cursor = if (g_cursor == .default) .col_resize else .default;
    set_cursor_image(g_cursor);
}

const O_CLOEXEC: c_int = 0x80000;

const MIME_UTF8_PLAIN = "text/plain;charset=utf-8";
const MIME_UTF8_STRING = "UTF8_STRING";
const MIME_PLAIN = "text/plain";
const MIME_IMAGE_PNG = "image/png";

// Ranked: a reader picks the best text flavor an offer advertised.
const TextMime = enum(u8) { none, plain, utf8_string, utf8_plain };

extern "c" fn pipe2(fds: *[2]i32, flags: c_int) c_int;

var g_data_device: ?*wl.wl_proxy = null;
// The offer being announced (mimes still arriving) vs the one holding the
// current selection; a selection event promotes pending to selection.
var g_pending_offer: ?*wl.wl_proxy = null;
var g_pending_mime: TextMime = .none;
var g_pending_has_png: bool = false;
var g_pending_own: bool = false;
var g_selection_offer: ?*wl.wl_proxy = null;
var g_selection_mime: TextMime = .none;
var g_selection_has_png: bool = false;
var g_selection_own: bool = false;
// Offered beside every clip, under a name no other process has: tells our own selection from
// another app's when it comes back, also after a claim the compositor refused without a word.
var g_own_mime_buf: [48]u8 = undefined;
var g_own_mime: ?[:0]const u8 = null;
// Our outstanding claim: the source plus a local copy of what it serves.
var g_own_source: ?*wl.wl_proxy = null;
pub var g_clip: clip_transfer.Clip = .{ .on_end = clip_transfer.close_pipe };
// Selection generation counter, the windows GetClipboardSequenceNumber shape.
var g_clipboard_seq: u32 = 0;
var g_clipboard_seen: u32 = 0;
var g_clipboard_own_seq: u32 = 0;
var g_clipboard_primed: bool = false;
var g_own_echo_pending: bool = false;

fn ensure_data_device() void {
    if (g_data_device != null) return;
    const seat = wl.conn.seat orelse return;
    const device = wl.get_data_device(seat) orelse return;
    wl.add_listener(device, &data_device_listener, null);
    g_data_device = device;
}

fn mime_string(mime: TextMime) ?[*:0]const u8 {
    return switch (mime) {
        .none => null,
        .plain => MIME_PLAIN,
        .utf8_string => MIME_UTF8_STRING,
        .utf8_plain => MIME_UTF8_PLAIN,
    };
}

const DataDeviceListener = extern struct {
    data_offer: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
    enter: *const fn (
        ?*anyopaque,
        ?*wl.wl_proxy,
        u32,
        ?*wl.wl_proxy,
        i32,
        i32,
        ?*wl.wl_proxy,
    ) callconv(.c) void,
    leave: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    motion: *const fn (?*anyopaque, ?*wl.wl_proxy, u32, i32, i32) callconv(.c) void,
    drop: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    selection: *const fn (?*anyopaque, ?*wl.wl_proxy, ?*wl.wl_proxy) callconv(.c) void,
};

const data_device_listener = DataDeviceListener{
    .data_offer = on_data_offer,
    .enter = on_data_enter,
    .leave = on_data_leave,
    .motion = on_data_motion,
    .drop = on_data_drop,
    .selection = on_data_selection,
};

fn on_data_offer(
    data: ?*anyopaque,
    device: ?*wl.wl_proxy,
    offer: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    std.debug.assert(device != null);
    // An announced offer that never became the selection (a DND offer this
    // shell does not accept) is dead once the next announcement arrives; one
    // such proxy may linger until then, deliberately not reaped earlier.
    if (g_pending_offer) |old| {
        if (old != g_selection_offer) wl.data_offer_destroy(old);
    }
    g_pending_offer = offer;
    g_pending_mime = .none;
    g_pending_has_png = false;
    g_pending_own = false;
    if (offer) |o| wl.add_listener(o, &data_offer_listener, null);
}

fn on_data_enter(
    data: ?*anyopaque,
    device: ?*wl.wl_proxy,
    serial: u32,
    surface: ?*wl.wl_proxy,
    x: i32,
    y: i32,
    offer: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    _ = serial;
    _ = surface;
    _ = x;
    _ = y;
    _ = offer;
    std.debug.assert(device != null);
}

fn on_data_leave(data: ?*anyopaque, device: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(device != null);
}

fn on_data_motion(
    data: ?*anyopaque,
    device: ?*wl.wl_proxy,
    time: u32,
    x: i32,
    y: i32,
) callconv(.c) void {
    _ = data;
    _ = time;
    _ = x;
    _ = y;
    std.debug.assert(device != null);
}

fn on_data_drop(data: ?*anyopaque, device: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(device != null);
}

fn on_data_selection(
    data: ?*anyopaque,
    device: ?*wl.wl_proxy,
    offer: ?*wl.wl_proxy,
) callconv(.c) void {
    _ = data;
    std.debug.assert(device != null);
    if (g_selection_offer) |old| {
        if (old != offer) wl.data_offer_destroy(old);
    }
    g_selection_offer = offer;
    if (offer != null and offer == g_pending_offer) {
        g_selection_mime = g_pending_mime;
        g_selection_has_png = g_pending_has_png;
        g_selection_own = g_pending_own;
        g_pending_offer = null;
        g_pending_mime = .none;
        g_pending_has_png = false;
        g_pending_own = false;
    } else {
        g_selection_mime = .none;
        g_selection_has_png = false;
        g_selection_own = false;
    }
    g_clipboard_seq +%= 1;
    // Our own clip comes back after a write and each time a window takes the keyboard.
    if (g_selection_own) g_clipboard_own_seq = g_clipboard_seq;
    g_own_echo_pending = false;
}

const DataOfferListener = extern struct {
    offer: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8) callconv(.c) void,
    source_actions: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
    action: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
};

const data_offer_listener = DataOfferListener{
    .offer = on_offer_mime,
    .source_actions = on_offer_source_actions,
    .action = on_offer_action,
};

fn on_offer_mime(
    data: ?*anyopaque,
    offer: ?*wl.wl_proxy,
    mime_z: ?[*:0]const u8,
) callconv(.c) void {
    _ = data;
    if (offer == null or offer != g_pending_offer) return;
    const mime = std.mem.span(mime_z orelse return);
    if (std.mem.eql(u8, mime, MIME_IMAGE_PNG)) {
        g_pending_has_png = true;
        return;
    }
    if (is_own_mime(mime)) {
        g_pending_own = true;
        return;
    }
    const rank: TextMime = if (std.mem.eql(u8, mime, MIME_UTF8_PLAIN))
        .utf8_plain
    else if (std.mem.eql(u8, mime, MIME_UTF8_STRING))
        .utf8_string
    else if (std.mem.eql(u8, mime, MIME_PLAIN))
        .plain
    else
        return;
    if (@backingInt(rank) > @backingInt(g_pending_mime)) g_pending_mime = rank;
}

fn on_offer_source_actions(
    data: ?*anyopaque,
    offer: ?*wl.wl_proxy,
    actions: u32,
) callconv(.c) void {
    _ = data;
    _ = actions;
    std.debug.assert(offer != null);
}

fn on_offer_action(data: ?*anyopaque, offer: ?*wl.wl_proxy, action: u32) callconv(.c) void {
    _ = data;
    _ = action;
    std.debug.assert(offer != null);
}

const DataSourceListener = extern struct {
    target: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8) callconv(.c) void,
    send: *const fn (?*anyopaque, ?*wl.wl_proxy, ?[*:0]const u8, i32) callconv(.c) void,
    cancelled: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    dnd_drop_performed: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    dnd_finished: *const fn (?*anyopaque, ?*wl.wl_proxy) callconv(.c) void,
    action: *const fn (?*anyopaque, ?*wl.wl_proxy, u32) callconv(.c) void,
};

const data_source_listener = DataSourceListener{
    .target = on_source_target,
    .send = on_source_send,
    .cancelled = on_source_cancelled,
    .dnd_drop_performed = on_source_dnd_drop,
    .dnd_finished = on_source_dnd_finished,
    .action = on_source_action,
};

fn on_source_target(
    data: ?*anyopaque,
    source: ?*wl.wl_proxy,
    mime_z: ?[*:0]const u8,
) callconv(.c) void {
    _ = data;
    _ = mime_z;
    std.debug.assert(source != null);
}

fn on_source_send(
    data: ?*anyopaque,
    source: ?*wl.wl_proxy,
    mime_z: ?[*:0]const u8,
    fd: i32,
) callconv(.c) void {
    _ = data;
    std.debug.assert(fd >= 0);
    const mime = if (mime_z) |z| std.mem.span(z) else "";
    if (source == g_own_source and offers(mime)) return g_clip.start_pipe(fd);
    defer _ = close(fd);
    // Only offered for a secret; a reader asking anyway gets nothing to keep.
    if (source != g_own_source or !g_clip.secret) return;
    if (!std.mem.eql(u8, mime, shell_types.PASSWORD_HINT_MIME)) return;
    var offset: usize = 0;
    if (!clip_transfer.prepare_write(fd)) return;
    _ = clip_transfer.write_some(fd, shell_types.PASSWORD_HINT_VALUE, &offset);
}

// Whether a reader asking for `mime` gets the clip itself.
fn offers(mime: []const u8) bool {
    return switch (g_clip.kind) {
        .none => false,
        .text => !std.mem.eql(u8, mime, shell_types.PASSWORD_HINT_MIME) and !is_own_mime(mime),
        .png => std.mem.eql(u8, mime, MIME_IMAGE_PNG),
    };
}

fn own_mime() [:0]const u8 {
    if (g_own_mime) |name| return name;
    // The process id alone repeats between sandboxes; the time in it makes it one of a kind.
    const id = [2]u64{ @intCast(std.c.getpid()), @bitCast(now_ms()) };
    const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&id));
    const name = std.fmt.bufPrintSentinel(
        &g_own_mime_buf,
        "application/x-zigui-clip-{x}",
        .{hash},
        0,
    ) catch unreachable; // 25 characters and at most 16 digits
    g_own_mime = name;
    return name;
}

fn is_own_mime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, g_own_mime orelse return false);
}

// Whether the clipboard holds our clip, which is then read from the local copy: receive() would
// route to our send handler, which cannot run while this thread blocks on the pipe. Until the
// first selection after a write says otherwise, the write is taken to have worked.
fn holds_own_clip() bool {
    return g_own_source != null and (g_own_echo_pending or g_selection_own);
}

fn on_source_cancelled(data: ?*anyopaque, source: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(source != null);
    if (source != g_own_source) return;
    wl.data_source_destroy(source.?);
    g_own_source = null;
    g_clip.release();
}

fn on_source_dnd_drop(data: ?*anyopaque, source: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(source != null);
}

fn on_source_dnd_finished(data: ?*anyopaque, source: ?*wl.wl_proxy) callconv(.c) void {
    _ = data;
    std.debug.assert(source != null);
}

fn on_source_action(data: ?*anyopaque, source: ?*wl.wl_proxy, action: u32) callconv(.c) void {
    _ = data;
    _ = action;
    std.debug.assert(source != null);
}

pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    std.debug.assert(@intFromPtr(ctx) != 0);
    g_hit_test = hit_test_cb;
    g_redraw = redraw_cb;
    g_ctx = ctx;
}

pub fn register_paint_now(cb: RedrawFn) void {
    g_paint_now = cb;
}

pub fn hovered_caption_button() CaptionButton {
    return g_hover_caption;
}

pub fn apply_cursor(kind: CursorKind) void {
    g_cursor = kind;
    set_cursor_image(kind);
}

pub fn current_shift_down() bool {
    return g_shift_down;
}

// The editing engine lives in field.zig (shared with the X11 arm); this arm
// contributes the key-window gate and its clipboard entry points.

const field_clipboard = field.Clipboard{
    .read_into = pasteboard_read_into,
    .write_string = pasteboard_write_string,
    .write_secret = pasteboard_write_secret,
};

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
    std.debug.assert(handle.window.in_use);
    std.debug.assert(id != 0);
    // Geometry and style are the kit's to draw; only the macOS key-window
    // gate matters here: a background window must not steal the editor.
    _ = x;
    _ = y;
    _ = w;
    _ = h;
    _ = font_size;
    _ = color;
    if (g_keyboard_focus != handle.window) return false;
    field.show(handle.window, initial, secure, password, numeric, id);
    return true;
}

pub fn hide_text_field(handle: CustomShellHandle) void {
    std.debug.assert(handle.window.in_use);
    field.hide(handle.window);
}

pub fn text_field_value(buf: []u8) []const u8 {
    return field.value(buf);
}

pub fn text_field_caret() usize {
    return field.caret();
}

pub fn text_field_selection() [2]usize {
    return field.selection();
}

pub fn text_field_set_selection(anchor: usize, caret: usize) void {
    field.set_selection(anchor, caret);
}

pub fn text_field_secure() bool {
    return field.secure();
}

pub fn pasteboard_read_into(buf: []u8) []const u8 {
    if (buf.len == 0) return "";
    if (holds_own_clip()) return g_clip.read(.text, buf);
    const offer = g_selection_offer orelse return "";
    const mime = mime_string(g_selection_mime) orelse return "";
    var fds: [2]i32 = .{ -1, -1 };
    if (pipe2(&fds, O_CLOEXEC) != 0) return "";
    wl.data_offer_receive(offer, mime, fds[1]);
    _ = close(fds[1]);
    wl.flush();
    const text = clip_transfer.read_pipe(fds[0], buf, clip_transfer.TEXT_TIMEOUT_MS);
    _ = close(fds[0]);
    return text;
}

pub fn pasteboard_write_string(text: []const u8) void {
    _ = own_selection(.text, text, false);
}

// A secret clip: the same text, plus the hint that keeps it out of clipboard history.
pub fn pasteboard_write_secret(text: []const u8) void {
    _ = own_selection(.text, text, true);
}

pub fn pasteboard_has_image() bool {
    if (holds_own_clip()) return g_clip.kind == .png;
    return g_selection_offer != null and g_selection_has_png;
}

pub fn pasteboard_read_image(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    if (holds_own_clip()) return g_clip.read(.png, buf);
    if (!pasteboard_has_image()) return "";
    var fds: [2]i32 = .{ -1, -1 };
    if (pipe2(&fds, O_CLOEXEC) != 0) return "";
    wl.data_offer_receive(g_selection_offer.?, MIME_IMAGE_PNG, fds[1]);
    _ = close(fds[1]);
    wl.flush();
    const bytes = clip_transfer.read_pipe(fds[0], buf, clip_transfer.IMAGE_TIMEOUT_MS);
    _ = close(fds[0]);
    return bytes;
}

pub fn pasteboard_write_image(png: []const u8) bool {
    std.debug.assert(png.len > 0);
    return own_selection(.png, png, false);
}

fn own_selection(kind: clip_transfer.Kind, bytes: []const u8, secret: bool) bool {
    const device = g_data_device orelse return false;
    // A selection claim needs the serial of a real input event; without any
    // interaction yet there is nothing to anchor it to and compositors drop it.
    if (g_input_serial == 0) return false;
    const source = wl.create_data_source() orelse return false;
    if (!g_clip.hold(kind, bytes, secret)) {
        wl.data_source_destroy(source);
        return false;
    }
    wl.add_listener(source, &data_source_listener, null);
    if (kind == .png) {
        wl.data_source_offer(source, MIME_IMAGE_PNG);
    } else {
        wl.data_source_offer(source, MIME_UTF8_PLAIN);
        wl.data_source_offer(source, MIME_UTF8_STRING);
        wl.data_source_offer(source, MIME_PLAIN);
    }
    if (secret) wl.data_source_offer(source, shell_types.PASSWORD_HINT_MIME);
    wl.data_source_offer(source, own_mime());
    wl.data_device_set_selection(device, source, g_input_serial);
    if (g_own_source) |old| wl.data_source_destroy(old);
    g_own_source = source;
    g_own_echo_pending = true;
    std.debug.assert(g_clip.kind == kind);
    wl.flush();
    return true;
}

// Edge-triggered external-change poll, the windows clipboard-sequence shape:
// prime on first call, then report each new selection once unless it was the
// echo of our own write.
pub fn clipboard_changed_external() bool {
    if (!g_clipboard_primed) {
        g_clipboard_primed = true;
        g_clipboard_seen = g_clipboard_seq;
        return false;
    }
    if (g_clipboard_seq == g_clipboard_seen) return false;
    g_clipboard_seen = g_clipboard_seq;
    return g_clipboard_seq != g_clipboard_own_seq;
}

pub fn desktop_accent_color() ?types.Rgba {
    return desktop_theme.accent_color();
}

// Caption slots from the desktop's button-layout, slot 0 = rightmost (the
// paint layer's centre formula indexes from the right edge while the layout
// string lists buttons left to right).
pub const CaptionSlots = shell_types.CaptionSlots;

pub fn display_count() u32 {
    var count: u32 = 0;
    for (&wl.outputs) |*info| {
        if (output_usable(info)) count += 1;
    }
    return count;
}

// Bounds in the compositor's global logical space (the cross-platform
// "points"): origin straight from wl_output geometry, size = current mode
// divided by the integer scale, axes swapped for 90/270 transforms.
pub fn display_bounds(index: u32) geometry.BoundsF {
    var at: u32 = 0;
    for (&wl.outputs) |*info| {
        if (!output_usable(info)) continue;
        if (at != index) {
            at += 1;
            continue;
        }
        std.debug.assert(info.scale >= 1);
        std.debug.assert(info.mode_h > 0);
        const rotated = @rem(info.transform, 2) == 1;
        const logical_w = if (rotated) info.mode_h else info.mode_w;
        const logical_h = if (rotated) info.mode_w else info.mode_h;
        return .{
            .origin = .{ .x = @floatFromInt(info.x), .y = @floatFromInt(info.y) },
            .size = .{
                .width = @floatFromInt(@divTrunc(logical_w, info.scale)),
                .height = @floatFromInt(@divTrunc(logical_h, info.scale)),
            },
        };
    }
    return .{};
}

fn output_usable(info: *const wl.OutputInfo) bool {
    return info.proxy != null and info.mode_w > 0;
}

// The app id as the protocol's NUL-terminated string: cut to MAX_APP_ID, and "zigui" when empty
// (a toplevel with no app id gets no icon at all).
fn app_id_z(id: []const u8, buf: *[types.MAX_APP_ID + 1]u8) [*:0]const u8 {
    const src = if (id.len == 0) "zigui" else id;
    const n = @min(src.len, types.MAX_APP_ID);
    @memcpy(buf[0..n], src[0..n]);
    buf[n] = 0;
    std.debug.assert(n > 0 and n <= types.MAX_APP_ID);
    std.debug.assert(buf[n] == 0);
    return buf[0..n :0];
}

test "the app id reaches the protocol NUL-terminated, cut to the cap, never empty" {
    var buf: [types.MAX_APP_ID + 1]u8 = undefined;
    const named = std.mem.span(app_id_z("com.example.app", &buf));
    try std.testing.expectEqualStrings("com.example.app", named);
    try std.testing.expectEqualStrings("zigui", std.mem.span(app_id_z("", &buf)));
    const long: [types.MAX_APP_ID + 10]u8 = @splat('x');
    try std.testing.expectEqual(types.MAX_APP_ID, std.mem.span(app_id_z(&long, &buf)).len);
}

test "a press of any button gives the serial a copy needs, a release or a hover does not" {
    var proxy: u8 = 0;
    const pointer: *wl.wl_proxy = @ptrCast(@alignCast(&proxy));
    const before = .{ g_input_serial, g_pointer_focus, g_enter_serial };
    defer g_enter_serial = before[2];
    defer g_input_serial = before[0];
    defer g_pointer_focus = before[1];
    g_pointer_focus = null;
    for ([_]u32{ BTN_LEFT, BTN_RIGHT, BTN_MIDDLE }, 7..) |button, serial| {
        on_pointer_button(null, pointer, @intCast(serial), 0, button, 1);
        try std.testing.expectEqual(@as(u32, @intCast(serial)), g_input_serial);
        on_pointer_button(null, pointer, 99, 0, button, 0);
        on_pointer_enter(null, pointer, 99, null, 0, 0);
        try std.testing.expectEqual(@as(u32, @intCast(serial)), g_input_serial);
    }
    g_grabbed = true;
    defer g_grabbed = false;
    on_pointer_button(null, pointer, 20, 0, BTN_LEFT, 1);
    try std.testing.expectEqual(@as(u32, 20), g_input_serial);
}

test "the clip is read from the local copy only while the selection is ours" {
    var proxies: [3]u64 = @splat(0);
    const device: *wl.wl_proxy = @ptrCast(&proxies[0]);
    const offer: *wl.wl_proxy = @ptrCast(&proxies[1]);
    defer {
        g_own_source = null;
        g_selection_offer = null;
        g_pending_offer = null;
        g_selection_own = false;
        g_selection_has_png = false;
        g_own_echo_pending = false;
    }
    const Select = struct {
        fn from(dev: *wl.wl_proxy, off: *wl.wl_proxy, mimes: []const [:0]const u8) void {
            g_selection_offer = null; // no proxy to destroy in a test
            g_pending_offer = off;
            g_pending_mime = .none;
            g_pending_has_png = false;
            g_pending_own = false;
            for (mimes) |mime| on_offer_mime(null, off, mime);
            on_data_selection(null, dev, off);
        }
    };
    _ = clipboard_changed_external();
    g_own_source = @ptrCast(&proxies[2]);
    g_own_echo_pending = true;
    try std.testing.expect(holds_own_clip()); // written, nothing heard yet
    g_clip.kind = .text;
    defer g_clip.kind = .none;
    try std.testing.expect(offers(MIME_UTF8_PLAIN));
    try std.testing.expect(!offers(own_mime())); // a name, with no content behind it
    // Another app's selection from before the write, then the write itself.
    Select.from(device, offer, &.{MIME_IMAGE_PNG});
    try std.testing.expect(!holds_own_clip());
    try std.testing.expect(pasteboard_has_image());
    try std.testing.expect(clipboard_changed_external());
    Select.from(device, offer, &.{ MIME_UTF8_PLAIN, own_mime() });
    try std.testing.expect(holds_own_clip());
    try std.testing.expect(!clipboard_changed_external());
    // It comes again when the window takes the keyboard, and is still no change.
    Select.from(device, offer, &.{ MIME_UTF8_PLAIN, own_mime() });
    try std.testing.expect(holds_own_clip());
    try std.testing.expect(!clipboard_changed_external());
    // Another app copies and no cancel ever came, as after a refused write.
    Select.from(device, offer, &.{MIME_IMAGE_PNG});
    try std.testing.expect(!holds_own_clip());
    try std.testing.expect(clipboard_changed_external());
}
