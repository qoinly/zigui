// The Android arm of the custom-shell facade. NativeActivity hands the app one
// fullscreen surface with no client-side decorations, no pointer grab, and no
// clipboard or IME, so this is mostly an honest no-op set: it exposes the exact
// pub surface the Linux shell does - so the facade's os.tag == .linux branches
// resolve here unchanged - while the window methods PaintContext reads (size,
// scale, theme, titlebar) report the live ANativeWindow state.
//
// The handle carries a pointer to the AndroidWindow storage that app.zig owns
// (the renderer reads the same storage), set on onNativeWindowCreated. The
// no-op registrations and empty editing/clipboard reads let the shared kit and
// paint loop degrade rather than break where the surface offers no such input.

const std = @import("std");
const field_hint = @import("../../field_hint.zig");
const native = @import("native.zig");
const shell_types = @import("../linux/shell_types.zig");
const types = @import("../../window/types.zig");
const geometry = @import("../../geometry.zig");
const jni = @import("jni.zig");
const bar_insets = @import("insets.zig");
const ime = @import("ime.zig");
const display_link = @import("display_link.zig");
const clipboard = @import("napi/clipboard.zig");
const a11y = @import("semantics_bridge.zig");

pub const KeyMods = shell_types.KeyMods;
pub const KeyCode = shell_types.KeyCode;
pub const KeyEvent = shell_types.KeyEvent;
pub const MouseDispatch = shell_types.MouseDispatch;
pub const RawDispatch = shell_types.RawDispatch;
pub const CursorKind = shell_types.CursorKind;
pub const CaptionButton = shell_types.CaptionButton;
pub const CaptionSlots = shell_types.CaptionSlots;
pub const HitTestFn = shell_types.HitTestFn;
pub const RedrawFn = shell_types.RedrawFn;
pub const WindowCloseFn = shell_types.WindowCloseFn;
pub const CAPTION_BTN_W = shell_types.CAPTION_BTN_W;
pub const CAPTION_CLUSTER_W = shell_types.CAPTION_CLUSTER_W;
pub const Error = shell_types.Error;
pub const ContentSize = shell_types.ContentSize;

// The AndroidWindow storage lives in app.zig (the renderer holds the same
// pointer); the shell only needs to reach it to report size/scale. Set when the
// surface is created, cleared when it is destroyed.
var g_window: ?*native.AndroidWindow = null;

// The paint loop registers a MouseDispatch (ctx = the PaintContext); the input
// layer reads it back to route touch as pointer events. Cleared on surface loss
// so a stale PaintContext is never dispatched into.
var g_dispatch: ?MouseDispatch = null;

// System-bar insets in pixels, refreshed from JNI on layout changes; the paint
// loop reads them back in points via safe_area_insets().
var g_insets_px: jni.Insets = .{};

// The touch-move handler the paint loop registers (cb + the PaintContext ctx);
// the input layer routes a finger drag through it. Cleared on surface loss.
const TouchMoveFn = *const fn (ctx: *anyopaque, x: f32, y: f32) void;
const TouchMove = struct { cb: TouchMoveFn, ctx: *anyopaque };
var g_touch: ?TouchMove = null;

// Every finger sample, with its event time, for the fling's velocity: the moves Android batched
// into one event come through one by one here, oldest first. Cleared on surface loss.
pub const TouchPhase = enum { down, move, up, cancel, pointer };
const TouchSampleFn = *const fn (ctx: *anyopaque, phase: TouchPhase, t: f64, x: f32, y: f32) void;
const TouchSample = struct { cb: TouchSampleFn, ctx: *anyopaque };
var g_touch_sample: ?TouchSample = null;

pub fn register_touch_sample(cb: TouchSampleFn, ctx: *anyopaque) void {
    g_touch_sample = .{ .cb = cb, .ctx = ctx };
}

pub fn touch_sample() ?TouchSample {
    return g_touch_sample;
}

// The back handler the paint loop registers; the input layer calls it on a Back
// key. Returns whether the press was consumed (a route popped). Cleared on loss.
const BackFn = *const fn (ctx: *anyopaque) bool;
const Back = struct { cb: BackFn, ctx: *anyopaque };
var g_back: ?Back = null;

// The frame rate this surface asks for while a touch scroll moves (a drag, a coast, an end
// springing back): 120, which a high refresh panel shows at its 120 Hz and Android may otherwise
// hold at 60 for an app that never asks. 0 withdraws the vote.
// ANativeWindow_setFrameRate is API 30: looked up once, so an older system runs without it.
const SCROLL_FRAME_RATE: f32 = 120;
const FRAME_RATE_COMPATIBILITY_DEFAULT: i8 = 0;
const SetFrameRateFn = *const fn (*native.ANativeWindow, f32, i8) callconv(.c) i32;
var g_set_frame_rate: ?SetFrameRateFn = null;
var g_set_frame_rate_looked = false;
var g_rate_window: ?*native.ANativeWindow = null; // the surface the vote stands on
var g_rate_high = false;

fn set_frame_rate_fn() ?SetFrameRateFn {
    if (g_set_frame_rate_looked) return g_set_frame_rate;
    g_set_frame_rate_looked = true;
    const lib = std.c.dlopen("libandroid.so", .{ .NOW = true }) orelse return null;
    const sym = std.c.dlsym(lib, "ANativeWindow_setFrameRate") orelse return null;
    g_set_frame_rate = @ptrCast(@alignCast(sym));
    return g_set_frame_rate;
}

pub fn vote_frame_rate(high: bool) void {
    const w = g_window orelse return;
    const surface = w.native orelse return;
    if (surface == g_rate_window and high == g_rate_high) return;
    const set = set_frame_rate_fn() orelse return;
    _ = set(surface, if (high) SCROLL_FRAME_RATE else 0, FRAME_RATE_COMPATIBILITY_DEFAULT);
    g_rate_window = surface;
    g_rate_high = high;
}

// The system's API level (Build.VERSION.SDK_INT), read once from the property it comes from.
extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;
var g_sdk: ?i32 = null;

fn sdk_level() i32 {
    if (g_sdk) |v| return v;
    var buf: [92]u8 = undefined; // PROP_VALUE_MAX
    const n = __system_property_get("ro.build.version.sdk", &buf);
    const len: usize = if (n > 0) @intCast(@min(n, buf.len)) else 0;
    const v = std.fmt.parseInt(i32, buf[0..len], 10) catch 0;
    g_sdk = v;
    return v;
}

// Remove animations (Accessibility) or an animator duration scale of 0 (Developer options).
pub fn reduce_motion() bool {
    return @import("napi/device.zig").reduce_motion();
}

// Android 12 (API 31) stretches a scroll's end; before it the end is a plain stop.
pub fn edge_stretch() bool {
    return sdk_level() >= 31;
}

pub fn set_window(window: *native.AndroidWindow) void {
    g_window = window;
}

pub fn clear_window() void {
    g_window = null;
    g_ime_moving = false; // an animation cut off with the window never reports its end
    g_dispatch = null;
    g_touch = null;
    g_touch_sample = null;
    g_back = null;
    g_back_gesture = null;
    g_back_enabled = null; // told again with the next window (the activity may be new)
    g_rate_window = null; // a new surface starts without the vote
    g_rate_high = false;
}

pub fn register_back(cb: BackFn, ctx: *anyopaque) void {
    g_back = .{ .cb = cb, .ctx = ctx };
}

// The predictive back gesture (API 34): its phase, the touch in points, its progress and edge,
// for the paint loop. Cleared on surface loss.
pub const BackPhase = enum(u8) { started = 0, progressed = 1, cancelled = 2 };
const BackGestureFn = *const fn (
    ctx: *anyopaque,
    phase: BackPhase,
    x: f32,
    y: f32,
    p: f32,
    edge: u8,
) void;
var g_back_gesture: ?struct { cb: BackGestureFn, ctx: *anyopaque } = null;

pub fn register_back_gesture(cb: BackGestureFn, ctx: *anyopaque) void {
    g_back_gesture = .{ .cb = cb, .ctx = ctx };
}

pub fn dispatch_back_gesture(phase: BackPhase, x_px: f32, y_px: f32, progress: f32, edge: u8) void {
    const g = g_back_gesture orelse return;
    const scale = surface_scale();
    std.debug.assert(scale >= 1);
    g.cb(g.ctx, phase, x_px / scale, y_px / scale, std.math.clamp(progress, 0, 1), edge);
}

// Whether back has something to do in the app, as last told to the activity: the callback is
// registered only then, so at the root the system plays its own back-to-home. Told only on a
// change, on the frame it changes.
var g_back_enabled: ?bool = null;

pub fn set_back_enabled(on: bool) void {
    if (g_back_enabled == on) return;
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const t = env.*;
    const class = t.GetObjectClass(env, activity) orelse return;
    defer t.DeleteLocalRef(env, class);
    const method = t.GetMethodID(env, class, "setBackEnabled", "(Z)V") orelse {
        t.ExceptionClear(env); // an activity without it: Back stays as it was
        return;
    };
    const args = [_]jni.jvalue{.{ .z = @intFromBool(on) }};
    t.CallVoidMethodA(env, activity, method, &args);
    g_back_enabled = on;
}

// Routes a Back press to the handler; returns whether it was consumed (else the
// caller lets the OS background the app).
pub fn dispatch_back() bool {
    const b = g_back orelse return false;
    return b.cb(b.ctx);
}

pub fn mouse_dispatch() ?MouseDispatch {
    return g_dispatch;
}

pub fn register_touch_move(cb: TouchMoveFn, ctx: *anyopaque) void {
    g_touch = .{ .cb = cb, .ctx = ctx };
}

pub fn touch_move() ?TouchMove {
    return g_touch;
}

pub fn surface_scale() f32 {
    const w = g_window orelse return 1;
    std.debug.assert(w.scale >= 1);
    return w.scale;
}

// A read of the window's insets (a new surface, a content rect change); see insets.after_read.
pub fn set_insets(insets: jni.Insets) void {
    g_insets_px = bar_insets.after_read(g_insets_px, insets);
}

// The insets listener's report: the bars as they are now, none included. A change lays the
// frame out again.
pub fn report_bar_insets(insets: jni.Insets) void {
    // The export drops a negative one.
    std.debug.assert(insets.left >= 0);
    std.debug.assert(insets.top >= 0);
    std.debug.assert(insets.right >= 0);
    std.debug.assert(insets.bottom >= 0);
    g_insets_px = bar_insets.after_report(g_insets_px, insets) orelse return;
    request_redraw();
}

// The soft-keyboard (IME) bottom inset in pixels, pushed from Java's window-insets listener.
var g_ime_px: i32 = 0;
pub fn set_ime_inset(px: i32) void {
    std.debug.assert(px >= 0);
    std.debug.assert(px < IME_PX_MAX);
    if (px == g_ime_px) return;
    g_ime_px = px;
    request_redraw(); // layout follows the keyboard as it opens and closes
}
// Set while the keyboard's open or close animation runs, by the activity's animation callback.
// The JNI callbacks and the AChoreographer frames share the main thread, as with g_ime_px.
var g_ime_moving = false;
// An inset beyond this many pixels is no keyboard's: a garbled value from the bridge.
const IME_PX_MAX = 1 << 15;
pub fn set_ime_moving(on: bool) void {
    std.debug.assert(g_ime_px >= 0);
    std.debug.assert(g_ime_px < IME_PX_MAX); // set_ime_inset holds it there
    g_ime_moving = on;
    // A start builds a frame that sees the keyboard moving and keeps drawing (a loop paused
    // while idle would otherwise wait for the first inset step); an end lands everything
    // at the final position.
    request_redraw();
}
// Whether the keyboard is animating: the loop draws each frame it reports.
pub fn keyboard_moving() bool {
    std.debug.assert(g_ime_px >= 0);
    std.debug.assert(surface_scale() >= 1); // the inset it moves is scaled by this
    return g_ime_moving;
}
// The keyboard inset in points (0 when hidden), for keyboard-aware scrolling.
pub fn keyboard_inset() f32 {
    return @as(f32, @floatFromInt(g_ime_px)) / surface_scale();
}

pub fn safe_area_insets() geometry.Insets {
    const scale = surface_scale();
    std.debug.assert(scale >= 1);
    return .{
        .left = @as(f32, @floatFromInt(g_insets_px.left)) / scale,
        .top = @as(f32, @floatFromInt(g_insets_px.top)) / scale,
        .right = @as(f32, @floatFromInt(g_insets_px.right)) / scale,
        .bottom = @as(f32, @floatFromInt(g_insets_px.bottom)) / scale,
    };
}

pub const CustomShellHandle = struct {
    window: *anyopaque,
    metal_layer: *anyopaque,
    height: f32,
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    fn win(self: CustomShellHandle) *native.AndroidWindow {
        return @ptrCast(@alignCast(self.window));
    }

    // No window manager on a single-surface activity, so the focus/state queries
    // are constants: the one surface is always the key, never min/max/fullscreen
    // in the desktop sense (it fills the screen).
    pub fn focus(self: CustomShellHandle) void {
        _ = self;
    }

    pub fn is_fullscreen(self: CustomShellHandle) bool {
        _ = self;
        return false;
    }

    pub fn set_fullscreen(self: CustomShellHandle, on: bool) void {
        _ = self;
        _ = on;
    }

    pub fn backing_scale_factor(self: CustomShellHandle) f32 {
        const s = self.win().scale;
        std.debug.assert(s >= 1);
        return s;
    }

    pub fn is_maximized(self: CustomShellHandle) bool {
        _ = self;
        return false;
    }

    pub fn is_minimized(self: CustomShellHandle) bool {
        _ = self;
        return false;
    }

    pub fn minimize(_: CustomShellHandle) void {}
    pub fn hide(_: CustomShellHandle) void {}

    pub fn is_key(self: CustomShellHandle) bool {
        _ = self;
        return true;
    }

    pub fn sync_drawable_size(self: CustomShellHandle) ContentSize {
        const w = self.win();
        w.sync_extent();
        return .{ .width = w.width_pt, .height = w.height_pt };
    }

    pub fn deinit(self: CustomShellHandle) void {
        _ = self;
        // The framework owns the ANativeWindow; tearing the renderer down on
        // onNativeWindowDestroyed releases our side, nothing to free here.
    }
};

// The Android window arrives via the framework, not an open() call, so this
// wraps the already-created surface app.zig registered. The chrome is disabled
// (no CSD): the body fills the whole surface.
pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    const window = g_window orelse return error.WindowCreateFailed;
    if (!window.in_use) return error.WindowCreateFailed;
    return .{
        .window = @ptrCast(window),
        .metal_layer = @ptrCast(window),
        .height = @floatCast(opts.height),
        .theme = opts.theme orelse types.Theme.default_dark(),
        .titlebar = .{ .enabled = false },
    };
}

// Touch is routed through this dispatch (the input layer reads it back via
// mouse_dispatch); the other registrations have no Android source, so the paint
// loop registers them unconditionally and they are accepted and dropped.
pub fn register_mouse_dispatch(d: MouseDispatch) void {
    g_dispatch = d;
}

pub fn register_raw_dispatch(d: RawDispatch) void {
    _ = d;
}

pub fn bind_surface_ctx(handle: CustomShellHandle, ctx: *anyopaque) void {
    _ = handle;
    _ = ctx;
}

pub fn register_window_close(cb: WindowCloseFn, ctx: *anyopaque) void {
    _ = cb;
    _ = ctx;
}

var g_redraw: ?struct { cb: RedrawFn, ctx: *anyopaque } = null;

pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    _ = hit_test_cb;
    g_redraw = .{ .cb = redraw_cb, .ctx = ctx };
}

// Draw a frame soon: something changed outside the frame loop (the keyboard edited a field).
pub fn request_redraw() void {
    if (g_redraw) |r| r.cb(r.ctx);
    display_link.wake();
}

pub fn register_paint_now(cb: RedrawFn) void {
    _ = cb;
}

// No relative-pointer capture on touch; grab is inert.
pub fn set_grab(on: bool) void {
    _ = on;
}

pub fn is_grabbed() bool {
    return false;
}

pub fn release_grab_if_blurred() void {}

pub fn hovered_caption_button() CaptionButton {
    return .none;
}

pub fn apply_cursor(kind: CursorKind) void {
    _ = kind;
}

pub fn current_shift_down() bool {
    return false;
}

// The id of the field currently driving the IME, so a newly focused field
// reseeds the editor and raises the keyboard exactly once (show_text_field is
// called every frame while a field is focused).
var g_field_id: u32 = 0;
// The focused field holds a secret (g_field_password), and the kit must mask it (a password
// not revealed, g_field_secure).
var g_field_password: bool = false;
var g_field_secure: bool = false;

// The Java EditText owns the editing; the kit draws the value/caret it pushes back
// (text_field_native_paint is false here). On a newly focused field, seed the
// editor with the widget's value and raise the keyboard.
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
    // Read once: a field that does not set it (a select's search, an editable label) is text.
    const kind = field_hint.next;
    field_hint.next = .text;
    // Nothing to do with it here: the one editor every field shares is never offered to
    // autofill (IMPORTANT_FOR_AUTOFILL_NO, set where it is made), whatever the field asks.
    field_hint.password_manager = true;
    _ = handle;
    _ = x;
    _ = y;
    _ = w;
    _ = h;
    _ = font_size;
    _ = color;
    _ = numeric;
    std.debug.assert(id != 0);
    std.debug.assert(id != DELTA_FIELD_ID); // that id is the multi-line editor's
    if (id != g_field_id) {
        // Moving on from a password field without a hide (Tab, a tap on the next field).
        if (g_field_password) ime.wipe();
        g_field_id = id;
        g_field_special = null; // a Return nobody read belonged to the field before
        g_field_password = password;
        g_field_secure = secure;
        ime.show_keyboard(initial, password, secure, kind);
        a11y.sync_field();
    } else if (secure != g_field_secure or password != g_field_password) {
        // A reveal toggled while the field keeps the keyboard.
        g_field_password = password;
        g_field_secure = secure;
        ime.set_secure(password, secure);
    }
    return true;
}

// A new activity in the same process has its own EditText, which holds nothing yet: forget the
// field the old one edited, so the focused field (or the next) seeds it and raises the keyboard.
// The old keyboard's height and animation go with it: the new window reports its own insets.
pub fn forget_text_field() void {
    if (g_field_password) ime.wipe();
    g_field_id = 0;
    g_field_special = null;
    g_field_password = false;
    g_field_secure = false;
    g_ime_px = 0;
    g_ime_moving = false;
    std.debug.assert(g_field_id == 0);
    std.debug.assert(!g_field_password and !g_field_secure);
    std.debug.assert(g_ime_px == 0 and !g_ime_moving);
}

// The id the keyboard is raised under while a multi-line editor has focus (see ime delta mode).
const DELTA_FIELD_ID: u32 = 0xFFFF_FFFF;

// Match the status and navigation bar icons to the theme: dark icons over a light background,
// light ones over a dark background.
pub fn theme_applied(theme: types.Theme) void {
    const bg = theme.background;
    const light = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b > 0.5;
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const table = env.*;
    const class = table.GetObjectClass(env, activity) orelse return;
    defer table.DeleteLocalRef(env, class);
    const method = table.GetMethodID(env, class, "setLightSystemBars", "(Z)V") orelse return;
    var args = [_]jni.jvalue{.{ .z = @intFromBool(light) }};
    table.CallVoidMethodA(env, activity, method, &args);
}

// Whether a single-line field edits through the activity's editor, which then holds its text.
pub fn text_line_active() bool {
    std.debug.assert(DELTA_FIELD_ID != 0); // 0 means no field holds the keyboard
    std.debug.assert(g_field_special == null or g_field_id != 0); // a Return needs a field
    return g_field_id != 0 and g_field_id != DELTA_FIELD_ID;
}

// Whether a multi-line editor holds the keyboard (its editing keys are handled natively).
pub fn text_delta_active() bool {
    return g_field_id == DELTA_FIELD_ID;
}

pub fn show_text_delta() bool {
    std.debug.assert(DELTA_FIELD_ID != 0); // 0 means no field holds the keyboard
    if (g_field_id != DELTA_FIELD_ID) {
        if (g_field_password) ime.wipe(); // straight from a password field into the editor
        g_field_id = DELTA_FIELD_ID;
        g_field_special = null; // a multi-line editor takes Return as text
        g_field_password = false;
        g_field_secure = false;
        ime.show_keyboard_delta();
        a11y.sync_field();
    }
    std.debug.assert(g_field_id == DELTA_FIELD_ID and !g_field_password);
    return true;
}

// Back closes the soft keyboard without the kit knowing; a tap on the editor shows it again.
pub fn retake_text_delta() void {
    if (g_field_id != DELTA_FIELD_ID) return;
    std.debug.assert(g_field_special == null); // a multi-line editor takes Return as text
    std.debug.assert(DELTA_FIELD_ID != 0);
    ime.show_keyboard_delta();
}

// The keyboard goes down; the field keeps its place and comes back with a tap.
pub fn hide_soft_keyboard() void {
    ime.hide_keyboard();
}

pub fn hide_text_field(handle: CustomShellHandle) void {
    _ = handle;
    std.debug.assert(g_field_special == null or g_field_id != 0); // a Return needs a field
    if (g_field_id != 0) {
        const was_password = g_field_password;
        g_field_id = 0;
        g_field_special = null;
        g_field_password = false;
        g_field_secure = false;
        ime.hide_keyboard();
        if (was_password) ime.wipe();
        a11y.sync_field();
    }
    std.debug.assert(g_field_id == 0);
}

pub fn text_field_value(buf: []u8) []const u8 {
    return ime.value(buf);
}

pub fn text_field_caret() usize {
    return ime.caret();
}

pub fn text_field_selection() [2]usize {
    const c = ime.caret();
    return .{ c, c };
}

// Whether the focused field is a secret: the kit then paints bullets, never the plaintext.
pub fn text_field_secure() bool {
    std.debug.assert(g_field_id != 0 or !g_field_secure); // only a focused field is secret
    std.debug.assert(g_field_password or !g_field_secure); // only a password is masked
    return g_field_secure;
}

// The keyboard's Return in a single-line field, held until the kit asks: the app decides
// what Return does (a dialog runs its preferred action), as on iOS. The keyboard stays up.
var g_field_special: ?shell_types.FieldKey = null;

// The user put the keyboard away while a single-line field held it (hide_text_field clears
// the field before it hides the keyboard itself, so the app's own hide never lands here).
// A multi-line editor keeps its focus; a tap raises the keyboard again.
pub fn report_dismiss() void {
    std.debug.assert(DELTA_FIELD_ID != 0);
    if (g_field_id == 0 or g_field_id == DELTA_FIELD_ID) return;
    if (g_field_special == null) g_field_special = .dismiss;
    std.debug.assert(g_field_special != null);
    request_redraw();
}

// A hardware Tab (Shift+Tab with `shift`) in a single-line field, for the app to move focus,
// as the desktops report it. The hidden editor keeps it from moving the window's own focus.
pub fn report_tab(shift: bool) void {
    std.debug.assert(DELTA_FIELD_ID != 0);
    if (g_field_id == 0 or g_field_id == DELTA_FIELD_ID) return;
    g_field_special = if (shift) .shift_tab else .tab;
    request_redraw();
}

pub fn report_return() void {
    const pending = g_field_special;
    std.debug.assert(pending == null or pending.? == .enter or pending.? == .dismiss or
        pending.? == .tab or pending.? == .shift_tab);
    std.debug.assert(g_field_id != DELTA_FIELD_ID); // a multi-line editor takes Return as text
    if (g_field_id == 0) return; // the field closed before the keyboard's Return arrived
    g_field_special = .enter;
    request_redraw();
}

pub fn text_field_special() ?shell_types.FieldKey {
    defer g_field_special = null;
    // Return, Back, or a hardware Tab.
    if (g_field_special) |k|
        std.debug.assert(k == .enter or k == .dismiss or k == .tab or k == .shift_tab);
    std.debug.assert(g_field_special == null or g_field_id != DELTA_FIELD_ID);
    return g_field_special;
}

// Dev tools (dev_type.zig): a typed key. A single-line field edits through the hidden EditText,
// as the keyboard's own commits do (its change comes back through nativeOnText); Return goes
// the way the keyboard's does. A multi-line editor and the rest of the UI get the key event,
// as nativeOnDelta delivers the keyboard's edits.
pub fn dev_inject_key(ev: KeyEvent) void {
    std.debug.assert(DELTA_FIELD_ID != 0);
    if (g_field_id != 0 and g_field_id != DELTA_FIELD_ID) return field_key(ev);
    const d = mouse_dispatch() orelse return;
    d.on_key(d.ctx, ev);
    request_redraw();
    std.debug.assert(ev.code != .char or ev.ch != 0);
}

fn field_key(ev: KeyEvent) void {
    std.debug.assert(g_field_id != 0);
    const caret = ime.caret();
    switch (ev.code) {
        .char => {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ev.ch, &b) catch return;
            ime.replace(caret, caret, b[0..n]);
        },
        .backspace => {
            var vb: [ime.FIELD_BUF_MAX]u8 = undefined;
            defer std.crypto.secureZero(u8, &vb); // the value may be a password
            const v = ime.value(&vb);
            if (caret == 0 or caret > v.len) return;
            var a = caret - 1;
            while (a > 0 and (v[a] & 0xC0) == 0x80) a -= 1;
            ime.replace(a, caret, "");
        },
        .enter => report_return(),
        .tab => report_tab(ev.mods.shift),
        else => {}, // the hidden editor moves its own caret; arrows are not typed here
    }
    std.debug.assert(g_field_id != DELTA_FIELD_ID);
}

// No completion-popup interception yet. Stubs so the shared shell facade's
// os.tag == .linux branches resolve on Android (see custom_shell.zig).
pub fn set_field_intercept(on: bool) void {
    _ = on;
}
pub fn text_field_replace(a: usize, b: usize, text: []const u8) void {
    std.debug.assert(DELTA_FIELD_ID != 0);
    if (g_field_id == 0 or g_field_id == DELTA_FIELD_ID) return; // a single-line field's own
    std.debug.assert(g_field_id != 0);
    ime.replace(a, b, text);
}

pub fn pasteboard_read_into(buf: []u8) []const u8 {
    return clipboard.read(buf);
}

pub fn pasteboard_write_string(text: []const u8) void {
    clipboard.write(text);
}

// The same poll napi.clipboard.changed() runs, so both agree.
pub fn clipboard_changed_external() bool {
    return clipboard.changed();
}

pub fn desktop_accent_color() ?types.Rgba {
    return null;
}

pub fn caption_slots() CaptionSlots {
    return .{ .kinds = .{ .close, .maximize, .minimize }, .count = 3 };
}

pub fn display_count() u32 {
    return 1;
}

pub fn display_bounds(index: u32) geometry.BoundsF {
    std.debug.assert(index == 0);
    const window = g_window orelse return .{};
    return .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{
            .width = window.width_pt,
            .height = window.height_pt,
        },
    };
}

// Server-side autorepeat does not apply; there is no client repeat timer to tick.
pub fn tick_key_repeat() void {}
