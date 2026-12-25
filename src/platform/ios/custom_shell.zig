// The iOS arm of the custom-shell facade. UIKit gives the app one fullscreen
// surface with no client-side decorations or pointer grab, so this is mostly an
// honest no-op set (the clipboard is real, through napi's UIPasteboard): it exposes
// the exact pub surface the desktop shells do - so the facade's non-macOS branches
// resolve here - while the window methods
// PaintContext reads (size, scale, theme) report the live view state.
//
// The handle carries the CAMetalLayer the renderer draws into. app.zig builds the
// view at launch and registers the IOSWindow storage here (the renderer holds the
// same pointer), set on surface ready.

const std = @import("std");
const objc = @import("../macos/objc.zig");
const native = @import("native.zig");
const key_input = @import("key_input.zig");
const key_filter = @import("key_filter.zig");
const clipboard = @import("napi/clipboard.zig");
const shell_types = @import("../linux/shell_types.zig");
const types = @import("../../window/types.zig");
const geometry = @import("../../geometry.zig");
const ios_app = @import("app.zig");
const debug = @import("../../debug.zig");
const field_hint = @import("../../field_hint.zig");

pub const KeyMods = shell_types.KeyMods;
pub const FieldKey = shell_types.FieldKey;
pub const KeyCode = shell_types.KeyCode;
pub const KeyEvent = shell_types.KeyEvent;
pub const MouseDispatch = shell_types.MouseDispatch;
pub const RawDispatch = shell_types.RawDispatch;
pub const CursorKind = shell_types.CursorKind;
pub const CaptionButton = shell_types.CaptionButton;
pub const HitTestFn = shell_types.HitTestFn;
pub const RedrawFn = shell_types.RedrawFn;
pub const WindowCloseFn = shell_types.WindowCloseFn;
pub const CAPTION_BTN_W = shell_types.CAPTION_BTN_W;
pub const CAPTION_CLUSTER_W = shell_types.CAPTION_CLUSTER_W;
pub const Error = shell_types.Error;
pub const ContentSize = shell_types.ContentSize;

// The IOSWindow storage lives in app.zig; the shell reaches it to report
// size/scale and the layer.
var g_window: ?*native.IOSWindow = null;

// The paint loop registers a MouseDispatch (ctx = the PaintContext) once at surface
// start; the view's touch methods read it back to route a tap. Never cleared - one
// surface per app, so it stays valid for the app's life.
var g_dispatch: ?MouseDispatch = null;

pub fn set_window(window: *native.IOSWindow) void {
    g_window = window;
}

pub fn mouse_dispatch() ?MouseDispatch {
    return g_dispatch;
}

// A finger drag the input layer routes through this handler: it scrolls the region
// under the touch (or drags a captured control). The paint loop registers it; the
// view's touch methods read it back.
const TouchMoveFn = *const fn (ctx: *anyopaque, x: f32, y: f32) void;
const TouchMove = struct { cb: TouchMoveFn, ctx: *anyopaque };
var g_touch: ?TouchMove = null;

pub fn register_touch_move(cb: TouchMoveFn, ctx: *anyopaque) void {
    g_touch = .{ .cb = cb, .ctx = ctx };
}

pub fn touch_move() ?TouchMove {
    return g_touch;
}

extern "c" fn UIAccessibilityIsReduceTransparencyEnabled() bool;
extern "c" fn UIAccessibilityIsReduceMotionEnabled() bool;

// Settings > Accessibility > Motion > Reduce Motion.
pub fn reduce_motion() bool {
    return UIAccessibilityIsReduceMotionEnabled();
}

pub fn system_dark() ?bool {
    return ios_app.system_dark();
}

// Reduce Transparency (Settings > Accessibility > Display & Text Size) asks for solid bars.
pub fn cupertino_glass() bool {
    return !UIAccessibilityIsReduceTransparencyEnabled();
}

const UIEdgeInsets = extern struct {
    top: objc.CGFloat,
    left: objc.CGFloat,
    bottom: objc.CGFloat,
    right: objc.CGFloat,
};

// Insets the paint loop carves off the body for the status bar, dynamic island,
// and home indicator. UIKit computes UIView.safeAreaInsets per device in points,
// so they are read live (they change with rotation and device), never hardcoded.
pub fn safe_area_insets() geometry.Insets {
    const w = g_window orelse return .{};
    const view = w.view orelse return .{};
    const e = objc.msg_send(UIEdgeInsets, view, "safeAreaInsets", .{});
    return .{
        .left = @floatCast(e.left),
        .top = @floatCast(e.top),
        .right = @floatCast(e.right),
        .bottom = @floatCast(e.bottom),
    };
}

pub fn window_controls_inset() geometry.Insets {
    const e = ios_app.window_controls();
    std.debug.assert(e.left >= 0);
    std.debug.assert(e.top >= 0);
    return .{ .left = @floatCast(e.left), .top = @floatCast(e.top) };
}

// How far the soft keyboard reaches up from the screen's bottom, in points (0 when it is
// closed), so a focused field or a dialog with one can stay above it. UIKit reports it only
// through a notification, so an observer keeps it, set up the first time it is asked for.
// UIKit names only the end frame and how long the move takes, so the inset is eased from
// where it stood toward that end over the same time: what rides on the keyboard (a button, a
// sheet, a scrolled field) moves with it instead of jumping before it arrives.
var g_kbd_from: f32 = 0;
var g_kbd_pt: f32 = 0;
var g_kbd_start_s: f64 = 0;
var g_kbd_dur_s: f64 = 0;
var g_kbd_observer: ?objc.Id = null;

extern "QuartzCore" fn CACurrentMediaTime() f64;

pub fn keyboard_inset() f32 {
    ensure_keyboard_observer();
    std.debug.assert(g_kbd_pt >= 0);
    std.debug.assert(!std.math.isNan(g_kbd_pt));
    if (g_kbd_dur_s <= 0) return g_kbd_pt;
    const t = (CACurrentMediaTime() - g_kbd_start_s) / g_kbd_dur_s;
    if (t >= 1) {
        g_kbd_dur_s = 0;
        return g_kbd_pt;
    }
    const k: f32 = @floatCast(keyboard_ease(@max(t, 0)));
    return g_kbd_from + (g_kbd_pt - g_kbd_from) * k;
}

// True until keyboard_inset has returned the end of UIKit's move.
pub fn keyboard_moving() bool {
    std.debug.assert(g_kbd_dur_s >= 0);
    std.debug.assert(g_kbd_pt >= 0);
    // keyboard_inset zeroes the duration on the frame it lands, so the loop stops only
    // after that exact end has been drawn.
    return g_kbd_dur_s > 0;
}

// The keyboard's own curve starts fast and settles long; an ease-out quartic tracks it
// closely enough that a button riding on it stays glued to the keyboard's top edge.
fn keyboard_ease(t: f64) f64 {
    std.debug.assert(t >= 0);
    std.debug.assert(t < 1);
    const u = 1 - t;
    return 1 - u * u * u * u;
}

fn ensure_keyboard_observer() void {
    if (g_kbd_observer != null) return;
    std.debug.assert(g_kbd_pt == 0); // nothing was observed before the observer existed
    const NSObject = objc.get_class("NSObject") orelse return;
    const Center = objc.get_class("NSNotificationCenter") orelse return;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiKeyboardObserver", 0) orelse return;
    _ = objc.class_addMethod(cls, objc.sel("keyboardFrame:"), @ptrCast(&keyboard_frame), "v@:@");
    objc.objc_registerClassPair(cls);
    const obs = objc.msg_send(objc.Id, objc.msg_send(objc.Id, cls, "alloc", .{}), "init", .{});
    const center = objc.msg_send(objc.Id, Center, "defaultCenter", .{});
    var buf: [64]u8 = undefined;
    const name = ns_string_stack(&buf, "UIKeyboardWillChangeFrameNotification");
    const nothing: ?objc.Id = null;
    const sel = "addObserver:selector:name:object:";
    std.debug.assert(@intFromPtr(obs) != 0);
    objc.msg_send(void, center, sel, .{ obs, objc.sel("keyboardFrame:"), name, nothing });
    g_kbd_observer = obs;
}

// The keyboard's frame at the end of its move, in screen points, taken into the view (an iPad
// window need not sit at the screen's origin): what is left of the view below its top edge is
// the inset, none when it has gone below the view. An iPad keyboard that floats or is undocked
// covers no edge, and UIKit reports it as a zero frame or one short of the bottom: it takes no
// room either, as with UIKit's own keyboard layout guide.
fn keyboard_frame(_: objc.Id, _: objc.Sel, note: objc.Id) callconv(.c) void {
    const w = g_window orelse return;
    const view = w.view orelse return;
    const info = objc.msg_send(?objc.Id, note, "userInfo", .{}) orelse return;
    var buf: [64]u8 = undefined;
    const key = ns_string_stack(&buf, "UIKeyboardFrameEndUserInfoKey");
    const value = objc.msg_send(?objc.Id, info, "objectForKey:", .{key}) orelse return;
    const reported = objc.msg_send(native.CGRect, value, "CGRectValue", .{});
    const end = keyboard_frame_in_view(view, reported);
    const bounds = objc.msg_send(native.CGRect, view, "bounds", .{});
    std.debug.assert(bounds.size.height >= 0);
    std.debug.assert(!std.math.isNan(end.origin.y));
    const docked = end.size.width > 0 and end.size.height > 0 and
        end.origin.y + end.size.height >= bounds.size.height - 1;
    const inset: f32 = if (docked) @floatCast(bounds.size.height - end.origin.y) else 0;
    // A move that interrupts another starts from where the last one was drawn.
    const from = keyboard_inset();
    g_kbd_pt = std.math.clamp(inset, 0, @as(f32, @floatCast(bounds.size.height)));
    g_kbd_from = from;
    g_kbd_start_s = CACurrentMediaTime();
    g_kbd_dur_s = keyboard_duration(info);
    request_redraw(); // layout follows the keyboard as it opens and closes
}

fn keyboard_frame_in_view(view: objc.Id, end: native.CGRect) native.CGRect {
    std.debug.assert(@intFromPtr(view) != 0);
    std.debug.assert(end.size.width >= 0);
    std.debug.assert(end.size.height >= 0);
    if (end.size.width == 0 or end.size.height == 0) return end;
    const window = objc.msg_send(?objc.Id, view, "window", .{}) orelse return end;
    const screen = objc.msg_send(?objc.Id, window, "screen", .{}) orelse return end;
    const space = objc.msg_send(objc.Id, screen, "coordinateSpace", .{});
    return objc.msg_send(native.CGRect, view, "convertRect:fromCoordinateSpace:", .{ end, space });
}

// The move's length from the notification, 0 (jump) when absent or out of reason.
fn keyboard_duration(info: objc.Id) f64 {
    std.debug.assert(@intFromPtr(info) != 0);
    var buf: [64]u8 = undefined;
    const key = ns_string_stack(&buf, "UIKeyboardAnimationDurationUserInfoKey");
    const value = objc.msg_send(?objc.Id, info, "objectForKey:", .{key}) orelse return 0;
    const d = objc.msg_send(f64, value, "doubleValue", .{});
    std.debug.assert(!std.math.isNan(d));
    return if (d > 0 and d < 2) d else 0;
}

pub const CustomShellHandle = struct {
    window: *anyopaque,
    metal_layer: objc.Id,
    height: f32,
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    fn win(self: CustomShellHandle) *native.IOSWindow {
        return @ptrCast(@alignCast(self.window));
    }

    // One fullscreen surface: the focus/state queries are constants - it is always
    // the key surface, never min/max/fullscreen in the desktop sense.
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

    pub fn backing_scale_factor(self: CustomShellHandle) f32 {
        const s = self.win().scale;
        std.debug.assert(s >= 1);
        return @floatFromInt(s);
    }

    pub fn sync_drawable_size(self: CustomShellHandle) ContentSize {
        const w = self.win();
        w.sync_extent();
        std.debug.assert(w.width_pt >= 1);
        return .{
            .width = @floatFromInt(w.width_pt),
            .height = @floatFromInt(w.height_pt),
        };
    }

    pub fn deinit(self: CustomShellHandle) void {
        _ = self;
        // UIKit owns the window and view; teardown drops the renderer side, so
        // there is nothing to free here.
    }
};

// The iOS surface arrives through the delegate, not an open() call, so this wraps
// the already-built view app.zig registered. Chrome is disabled: the body fills
// the whole surface.
pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    const window = g_window orelse return error.WindowCreateFailed;
    if (!window.in_use) return error.WindowCreateFailed;
    const layer = window.layer orelse return error.WindowCreateFailed;
    return .{
        .window = @ptrCast(window),
        .metal_layer = layer,
        .height = @floatCast(opts.height),
        .theme = opts.theme orelse types.Theme.default_dark(),
        .titlebar = .{ .enabled = false },
    };
}

// The paint loop registers a MouseDispatch here; the view's touch methods read it
// back to route a tap. The raw/grab/cursor hooks below have no iOS source and are
// accepted and dropped.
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

// The paint loop's redraw callback + its PaintContext, stored so an async napi result
// can wake an idle render loop (the CADisplayLink pauses when nothing is animating).
var g_redraw_cb: ?RedrawFn = null;
var g_redraw_ctx: ?*anyopaque = null;

pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    _ = hit_test_cb;
    g_redraw_cb = redraw_cb;
    g_redraw_ctx = ctx;
}

// Force the paint loop to render the next vsync. The napi calls this to surface an async
// result (e.g. a finished file pick) without the app polling while the loop idles.
pub fn request_redraw() void {
    if (g_redraw_cb) |cb| if (g_redraw_ctx) |c| cb(c);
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

pub fn apply_cursor(kind: CursorKind) void {
    _ = kind;
}

pub fn current_shift_down() bool {
    return false;
}

pub fn hovered_caption_button() CaptionButton {
    return .none;
}

// A native UITextField floats over the kit-drawn box (text_field_native_paint is
// true on iOS, as on macOS), so the OS owns caret placement, selection, the
// long-press edit menu, the magnifier, autocorrect, and dictation - editing a
// custom kit can't match by hand. The kit draws the box; this control draws the
// text + caret. It stays hidden until the kit focuses a field, so the first tap
// falls through to the kit (a hidden view is not hit-tested), which focuses and
// raises it; a re-seed runs only on a field change, keyed by id, so live typing is
// never clobbered. setFrame runs every frame so the control tracks the box (a field
// inside a scroll moves with it).
var g_field: ?objc.Id = null;
var g_visible: bool = false;
var g_active_id: u32 = 0;

const border_style_none: objc.NSInteger = 0;
const keyboard_type_default: objc.NSInteger = 0;
const keyboard_type_number_pad: objc.NSInteger = 4;
// UITextAutocorrectionTypeNo and its kin (spelling, smart quotes, smart dashes).
const type_no: objc.NSInteger = 1;
const capitalize_none: objc.NSInteger = 0;
const field_buf_max: usize = @import("../../field_size.zig").BYTES; // the kit's TextField

fn ensure_field(view: objc.Id) ?objc.Id {
    std.debug.assert(@intFromPtr(view) != 0);
    if (g_field) |f| return f;
    const cls = objc.get_class("UITextField") orelse return null;
    const f = objc.msg_send(objc.Id, objc.alloc(cls), "init", .{});
    std.debug.assert(@intFromPtr(f) != 0);
    objc.msg_send(void, f, "setBorderStyle:", .{border_style_none}); // the kit draws the box
    if (objc.get_class("UIColor")) |UIColor| {
        const clear = objc.msg_send(objc.Id, UIColor, "clearColor", .{});
        objc.msg_send(void, f, "setBackgroundColor:", .{clear});
    }
    objc.msg_send(void, f, "setHidden:", .{objc.YES});
    if (ensure_field_delegate()) |d| {
        objc.msg_send(void, f, "setDelegate:", .{d});
        // Typing, a paste, dictation: editingChanged catches what the selection change may not.
        const sel = objc.sel("fieldEdited:");
        const add = "addTarget:action:forControlEvents:";
        objc.msg_send(void, f, add, .{ d, sel, control_editing_changed });
    }
    objc.msg_send(void, view, "addSubview:", .{f});
    g_field = f;
    return f;
}

// The keyboard's Return, reported to the kit the way the desktop editors report Enter (a
// dialog's field submits on it), instead of UIKit's default of doing nothing.
var g_field_special: ?FieldKey = null;
var g_field_delegate: ?objc.Id = null;

pub fn text_field_special() ?FieldKey {
    defer g_field_special = null;
    std.debug.assert(g_field_delegate != null or g_field_special == null);
    if (g_field_special) |k| std.debug.assert(k == .enter); // iOS reports only Return
    return g_field_special;
}

fn ensure_field_delegate() ?objc.Id {
    if (g_field_delegate) |d| return d;
    std.debug.assert(g_field_special == null); // no Return before the delegate existed
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiFieldDelegate", 0) orelse return null;
    const sel = objc.sel("textFieldShouldReturn:");
    _ = objc.class_addMethod(cls, sel, @ptrCast(&field_should_return), "B@:@");
    // An edit or a caret move wakes the loop: the kit reads the field only on a frame, and
    // a focused field does not redraw at full rate to poll it.
    const changed = objc.sel("textFieldDidChangeSelection:");
    _ = objc.class_addMethod(cls, changed, @ptrCast(&field_changed), "v@:@");
    _ = objc.class_addMethod(cls, objc.sel("fieldEdited:"), @ptrCast(&field_changed), "v@:@");
    const takes = objc.sel("textField:shouldChangeCharactersInRange:replacementString:");
    _ = objc.class_addMethod(cls, takes, @ptrCast(&field_should_change), "B@:@{_NSRange=QQ}@");
    objc.objc_registerClassPair(cls);
    const d = objc.msg_send(objc.Id, objc.msg_send(objc.Id, cls, "alloc", .{}), "init", .{});
    std.debug.assert(@intFromPtr(d) != 0);
    g_field_delegate = d; // kept for the app's life: UITextField holds its delegate weakly
    return d;
}

const control_editing_changed: objc.NSUInteger = 1 << 17; // UIControlEventEditingChanged

fn field_changed(self: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(self) != 0);
    std.debug.assert(g_field_delegate != null);
    keep_field_room();
    request_redraw();
}

// A composition is let through while it is typed (field_takes), so what it commits can take
// the field past its size: the characters before the caret, the ones just committed, are
// taken out again. Deleting reports an edit of its own, which `g_holding` lets pass.
var g_holding = false;
const hold_steps: u32 = 64;

fn keep_field_room() void {
    std.debug.assert(hold_steps > 0);
    if (g_holding) return;
    const f = g_field orelse return;
    if (objc.msg_send(?objc.Id, f, "markedTextRange", .{}) != null) return;
    g_holding = true;
    defer g_holding = false;
    var step: u32 = 0;
    while (step < hold_steps) : (step += 1) {
        const text = objc.msg_send(?objc.Id, f, "text", .{}) orelse return;
        if (utf8_bytes(text) <= field_buf_max) return;
        objc.msg_send(void, f, "deleteBackward", .{});
    }
    std.debug.assert(step == hold_steps);
}

// UIKit asks before typing, a paste or a correction changes the field. An insert that would
// take the text past the kit's field is refused whole, so the field never shows text the app
// would read cut short.
fn field_should_change(
    _: objc.Id,
    _: objc.Sel,
    f: objc.Id,
    range: NSRange,
    with: ?objc.Id,
) callconv(.c) bool {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(g_field_delegate != null);
    return field_takes(f, range, with);
}

// Whether `f` still fits the kit's field once `with` replaces `range` (UTF-16 units). Taking
// text away is always allowed, and so is a composition in progress: its text is not final.
fn field_takes(f: objc.Id, range: NSRange, with: ?objc.Id) bool {
    std.debug.assert(@intFromPtr(f) != 0);
    const incoming = if (with) |w| utf8_bytes(w) else 0;
    if (incoming == 0) return true;
    if (objc.msg_send(?objc.Id, f, "markedTextRange", .{}) != null) return true;
    const text = objc.msg_send(?objc.Id, f, "text", .{}) orelse return incoming <= field_buf_max;
    const units = objc.msg_send(objc.NSUInteger, text, "length", .{});
    // A range outside the text is not ours to judge.
    if (range.location > units or range.length > units - range.location) return true;
    const leaving = utf8_bytes(objc.msg_send(objc.Id, text, "substringWithRange:", .{range}));
    // Text with half a surrogate pair has no UTF-8 length (0): the app's read bounds it then.
    const now = utf8_bytes(text);
    return (now -| leaving) + incoming <= field_buf_max;
}

fn utf8_bytes(string: objc.Id) usize {
    std.debug.assert(@intFromPtr(string) != 0);
    const count = "lengthOfBytesUsingEncoding:";
    const n = objc.msg_send(objc.NSUInteger, string, count, .{utf8_encoding});
    std.debug.assert(n <= std.math.maxInt(usize));
    return n;
}

const utf8_encoding: objc.NSUInteger = 4; // NSUTF8StringEncoding

// Records the Return and keeps the keyboard: the app decides what Return does.
fn field_should_return(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) bool {
    std.debug.assert(g_field != null);
    std.debug.assert(g_field_delegate != null);
    g_field_special = .enter;
    request_redraw();
    return false;
}

// Dev tools (dev_type.zig): a typed key, through the calls the soft keyboard makes on whatever
// holds it: the UITextField of a single-line field or the key-input view of a multi-line editor.
// With neither, the kit gets the key event, as a hardware keyboard's key reaches it.
pub fn dev_inject_key(ev: KeyEvent) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(!(g_visible and g_delta)); // one holder of the keyboard at a time
    if (g_visible) {
        const f = g_field orelse return;
        // The keyboard's Return asks the field's delegate; it never inserts a newline there.
        if (ev.code == .enter) {
            const d = g_field_delegate orelse return;
            _ = objc.msg_send(bool, d, "textFieldShouldReturn:", .{f});
            return;
        }
        // insertText: does not ask the delegate, so the typed character is checked here.
        if (ev.code == .char and !dev_char_fits(f, ev.ch)) return request_redraw();
        _ = keyboard_key(f, ev);
        return request_redraw();
    }
    if (g_delta) {
        if (key_input.responder()) |v| if (keyboard_key(v, ev)) return;
    }
    const d = g_dispatch orelse return;
    d.on_key(d.ctx, ev);
    request_redraw();
}

fn dev_char_fits(f: objc.Id, ch: u21) bool {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(ch != 0);
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(ch, &utf8) catch return true;
    var buf: [8]u8 = undefined;
    const sel = selection_offsets(f) orelse return true;
    if (sel[0] < 0 or sel[1] < sel[0]) return true;
    const range = NSRange{ .location = @intCast(sel[0]), .length = @intCast(sel[1] - sel[0]) };
    return field_takes(f, range, ns_string_stack(&buf, utf8[0..n]));
}

// The UIKeyInput call the keyboard makes for `ev`: Return and Tab arrive as their characters.
// False for a key the soft keyboard has none for (the arrows, Escape).
fn keyboard_key(holder: objc.Id, ev: KeyEvent) bool {
    std.debug.assert(@intFromPtr(holder) != 0);
    std.debug.assert(ev.code != .char or ev.ch != 0);
    var utf8: [4]u8 = undefined;
    const text: []const u8 = switch (ev.code) {
        .char => utf8[0 .. std.unicode.utf8Encode(ev.ch, &utf8) catch return true],
        .enter => "\n",
        .tab => "\t",
        .backspace => {
            objc.msg_send(void, holder, "deleteBackward", .{});
            return true;
        },
        else => return false,
    };
    var buf: [8]u8 = undefined;
    objc.msg_send(void, holder, "insertText:", .{ns_string_stack(&buf, text)});
    return true;
}

pub fn dev_rotate(landscape: bool) void {
    std.debug.assert(g_window != null);
    ios_app.dev_rotate(landscape);
}

// A multi-line editor holds the keyboard (key_input): its typing arrives as key events.
var g_delta = false;

// Who takes typed text now, for a hardware key to skip what that holder types itself.
pub fn keyboard_holder() key_filter.Holder {
    std.debug.assert(!(g_visible and g_delta)); // one holder of the keyboard at a time
    if (g_visible) return .field;
    if (g_delta) return .editor;
    std.debug.assert(!g_visible and !g_delta);
    return .none;
}

pub fn show_text_delta() bool {
    if (g_delta) return true;
    const w = g_window orelse return false;
    const view = w.view orelse return false;
    std.debug.assert(@intFromPtr(view) != 0);
    if (g_visible) hide_single(); // the editor takes the keyboard over from a field
    g_delta = key_input.show(view);
    std.debug.assert(!g_visible); // only one of the two holds the keyboard
    return g_delta;
}

// The keyboard's own hide key resigns the view without the kit knowing; a tap brings it back.
pub fn retake_text_delta() void {
    if (!g_delta) return;
    std.debug.assert(!g_visible); // the delta view, not a field, holds the keyboard
    std.debug.assert(g_window != null);
    key_input.retake();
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
    std.debug.assert(password or !secure); // only a password is masked
    const view = handle.win().view orelse return false;
    std.debug.assert(@intFromPtr(view) != 0);
    const f = ensure_field(view) orelse return false;
    objc.msg_send(void, f, "setFrame:", .{native.CGRect{
        .origin = .{ .x = x, .y = y },
        .size = .{ .width = w, .height = h },
    }});
    // A new field, or the same id turned from a secret into plain text or back, reseeds.
    if (!g_visible or g_active_id != id or password != g_active_secure) {
        if (g_delta) {
            key_input.hide(); // a field takes the keyboard over from the editor
            g_delta = false;
        }
        const took = objc.msg_send(bool, f, "isFirstResponder", .{});
        seed_field(f, initial, font_size, color, password, secure, numeric);
        // Still first responder from the last field: the keyboard keeps that field's traits
        // (no secure keyboard for a password) until it reloads them.
        if (took) objc.msg_send(void, f, "reloadInputViews", .{});
        g_active_secure = password; // a password is never restyled, revealed or not
        g_active_masked = secure;
        g_recolor_hash = 0; // setText reset the styling: the next color_text_field restyles
        objc.msg_send(void, f, "setHidden:", .{objc.NO});
        _ = objc.msg_send(bool, f, "becomeFirstResponder", .{});
        g_visible = true;
        g_active_id = id;
    } else if (secure != g_active_masked) {
        remask(f, secure);
        g_active_masked = secure;
    }
    return true;
}

// A reveal flipped on the focused field: the control masks or shows its text in place.
// UIKit clears a field that turns secure on its next keystroke, as if it were a new entry,
// so the text goes back in as typed input, which it then keeps.
fn remask(f: objc.Id, secure: bool) void {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(g_active_secure); // only a password flips its mask
    const keep = objc.msg_send(?objc.Id, f, "text", .{});
    objc.msg_send(void, f, "setSecureTextEntry:", .{if (secure) objc.YES else objc.NO});
    if (secure) if (keep) |t| {
        // insertText: only lands on the first responder; a field the user dismissed the
        // keyboard from takes the text back as it was.
        if (!objc.msg_send(bool, f, "isFirstResponder", .{})) {
            objc.msg_send(void, f, "setText:", .{t});
        } else {
            var empty: [1]u8 = undefined;
            objc.msg_send(void, f, "setText:", .{ns_string_stack(&empty, "")});
            objc.msg_send(void, f, "insertText:", .{t});
        }
    };
    objc.msg_send(void, f, "reloadInputViews", .{});
}

// Font, colour, and the secure/numeric traits hold steady while a field is focused,
// so apply them (and seed the text) only on a field change; the per-frame path in
// show_text_field just tracks the box.
fn seed_field(
    f: objc.Id,
    initial: []const u8,
    font_size: f32,
    color: types.Rgba,
    password: bool,
    secure: bool,
    numeric: bool,
) void {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(font_size > 0);
    // The previous field's text goes before the traits change: a secret must never sit in
    // the control while it stops being secure.
    var empty: [1]u8 = undefined;
    objc.msg_send(void, f, "setText:", .{ns_string_stack(&empty, "")});
    std.debug.assert(initial.len <= field_buf_max); // a field value never exceeds the buffer
    if (objc.get_class("UIFont")) |UIFont| {
        const fs = @as(objc.CGFloat, font_size);
        const font = objc.msg_send(objc.Id, UIFont, "systemFontOfSize:", .{fs});
        objc.msg_send(void, f, "setFont:", .{font});
    }
    if (objc.get_class("UIColor")) |UIColor| {
        const col = objc.msg_send(objc.Id, UIColor, "colorWithRed:green:blue:alpha:", .{
            @as(objc.CGFloat, color.r),
            @as(objc.CGFloat, color.g),
            @as(objc.CGFloat, color.b),
            @as(objc.CGFloat, color.a),
        });
        objc.msg_send(void, f, "setTextColor:", .{col});
    }
    objc.msg_send(void, f, "setSecureTextEntry:", .{if (secure) objc.YES else objc.NO});
    // A revealed password is still one to the keyboard (UITextContentTypePassword). A secret
    // that is the app's own and no login gets no content type, so the keyboard's password
    // bar neither offers to fill it nor to save it. The kit sets the hint right before every
    // call for a field that has one; a caller that sets none gets a login field.
    const manager = field_hint.password_manager;
    field_hint.password_manager = true;
    var kind: [16]u8 = undefined;
    const login = password and manager;
    const content: ?objc.Id = if (login) ns_string_stack(&kind, "password") else null;
    objc.msg_send(void, f, "setTextContentType:", .{content});
    // A single-line field holds names, URLs, keys and search terms, as on the desktop: iOS's
    // typing aids would rewrite them ("Get" became "Agent"), so they are off.
    objc.msg_send(void, f, "setAutocorrectionType:", .{type_no});
    objc.msg_send(void, f, "setSpellCheckingType:", .{type_no});
    objc.msg_send(void, f, "setAutocapitalizationType:", .{capitalize_none});
    objc.msg_send(void, f, "setSmartQuotesType:", .{type_no});
    objc.msg_send(void, f, "setSmartDashesType:", .{type_no});
    const kb = if (numeric) keyboard_type_number_pad else keyboard_type_default;
    objc.msg_send(void, f, "setKeyboardType:", .{kb});
    var buf: [field_buf_max + 1]u8 = undefined; // a full field and the terminator
    objc.msg_send(void, f, "setText:", .{ns_string_stack(&buf, initial)});
}

// The UITextField while it edits a field, for VoiceOver to read and edit in that field's place.
pub fn native_field() ?objc.Id {
    std.debug.assert(!g_visible or g_field != null);
    if (!g_visible) return null;
    return g_field;
}

pub fn hide_text_field(handle: CustomShellHandle) void {
    _ = handle;
    const held = g_delta or g_visible;
    if (g_delta) {
        key_input.hide();
        g_delta = false;
    }
    if (g_visible) hide_single();
    std.debug.assert(!g_delta);
    std.debug.assert(!g_visible);
    if (held) ios_app.take_hardware_keys(); // a hardware keyboard's presses come to the app again
}

fn hide_single() void {
    std.debug.assert(g_visible);
    std.debug.assert(g_field != null); // visible implies the field was created
    if (g_field) |f| {
        objc.msg_send(void, f, "setHidden:", .{objc.YES});
        _ = objc.msg_send(bool, f, "resignFirstResponder", .{});
        // A secret does not wait in the hidden control for the next field to clear it.
        if (g_active_secure) {
            var empty: [1]u8 = undefined;
            objc.msg_send(void, f, "setText:", .{ns_string_stack(&empty, "")});
        }
    }
    g_visible = false;
}

pub fn text_field_value(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const f = g_field orelse return "";
    const s = objc.msg_send(objc.Id, f, "text", .{});
    if (@intFromPtr(s) == 0) return ""; // an empty UITextField hands back nil
    const cstr = objc.msg_send([*:0]const u8, s, "UTF8String", .{});
    var i: usize = 0;
    while (i < buf.len and cstr[i] != 0) : (i += 1) buf[i] = cstr[i];
    std.debug.assert(i <= buf.len); // the copy never ran past the caller's buffer
    return buf[0..i];
}

// Hash of the text, colors and face color_text_field last applied: its dirty gate, so an
// unchanged field is not restyled each frame. Zeroed when a field is (re)seeded.
var g_recolor_hash: u64 = 0;
var g_active_secure: bool = false; // the focused field holds a password, masked or not
var g_active_masked: bool = false; // its control masks the text (secureTextEntry)

// Styles the focused field's text while it is edited: the kit's face (a mono URL) over the
// whole text and each span's color over its run, so typing reads like the idle field.
// UITextField draws the text itself, so this is the only way the tokens show while typing.
pub fn color_text_field(
    value: []const u8,
    spans: []const types.FieldSpan,
    base: types.Rgba,
    font: ?[]const u8,
    font_size: f32,
) void {
    std.debug.assert(font_size > 0);
    std.debug.assert(base.a >= 0);
    if (g_active_secure or !g_visible) return; // never restyle masked text
    const f = g_field orelse return;
    const h = recolor_hash(value, spans, base, font, font_size);
    if (h == g_recolor_hash) return;
    // Mid-composition the field holds marked text the byte spans don't describe.
    if (objc.msg_send(?objc.Id, f, "markedTextRange", .{}) != null) return;
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const styled = styled_text(f, value, spans, base, font, font_size) orelse return;
    // Replacing the text moves the caret to the end: put the user's selection back.
    const sel = selection_offsets(f);
    objc.msg_send(void, f, "setAttributedText:", .{styled});
    if (sel) |r| select_offsets(f, r[0], r[1]);
    g_recolor_hash = h;
}

fn recolor_hash(
    value: []const u8,
    spans: []const types.FieldSpan,
    base: types.Rgba,
    font: ?[]const u8,
    font_size: f32,
) u64 {
    std.debug.assert(font_size > 0);
    std.debug.assert(value.len <= field_buf_max);
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(value);
    hasher.update(std.mem.sliceAsBytes(spans));
    hasher.update(std.mem.asBytes(&base));
    hasher.update(font orelse "");
    hasher.update(std.mem.asBytes(&font_size));
    return hasher.final();
}

// The field's own text (what UIKit holds right now) with the face over all of it and each
// span's color over its run. Spans index UTF-8 bytes of `value`; NSString ranges count
// UTF-16 units, so each is mapped, and one past the live text is dropped (an out-of-range
// attribute raises, which would abort).
fn styled_text(
    f: objc.Id,
    value: []const u8,
    spans: []const types.FieldSpan,
    base: types.Rgba,
    font: ?[]const u8,
    size: f32,
) ?objc.Id {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(size > 0);
    const text = objc.msg_send(?objc.Id, f, "text", .{}) orelse return null;
    const len = objc.msg_send(objc.NSUInteger, text, "length", .{});
    if (len == 0) return null;
    const cls = objc.get_class("NSMutableAttributedString") orelse return null;
    const s = objc.msg_send(objc.Id, objc.alloc(cls), "initWithString:", .{text});
    _ = objc.msg_send(objc.Id, s, "autorelease", .{});
    // The attribute keys' string values (NSForegroundColorAttributeName, NSFontAttributeName).
    var ck: [8]u8 = undefined;
    const key_color = ns_string_stack(&ck, "NSColor");
    var fk: [8]u8 = undefined;
    const key_font = ns_string_stack(&fk, "NSFont");
    const full = NSRange{ .location = 0, .length = len };
    const add = "addAttribute:value:range:";
    objc.msg_send(void, s, add, .{ key_color, ui_color(base), full });
    if (face(font, size)) |fc| objc.msg_send(void, s, add, .{ key_font, fc, full });
    for (spans) |sp| {
        const b0 = @min(@as(usize, sp.start), value.len);
        const b1 = @min(@as(usize, sp.end), value.len);
        if (b1 <= b0) continue;
        const lo = utf16_units(value[0..b0]);
        const hi = utf16_units(value[0..b1]);
        if (lo >= len or hi <= lo) continue;
        const rng = NSRange{ .location = lo, .length = @min(hi, len) - lo };
        objc.msg_send(void, s, add, .{ key_color, ui_color(sp.color), rng });
    }
    return s;
}

const NSRange = extern struct { location: objc.NSUInteger, length: objc.NSUInteger };

fn ui_color(c: types.Rgba) objc.Id {
    std.debug.assert(c.a >= 0);
    std.debug.assert(c.a <= 1);
    const UIColor = objc.get_class("UIColor") orelse unreachable;
    return objc.msg_send(objc.Id, UIColor, "colorWithRed:green:blue:alpha:", .{
        @as(objc.CGFloat, c.r),
        @as(objc.CGFloat, c.g),
        @as(objc.CGFloat, c.b),
        @as(objc.CGFloat, c.a),
    });
}

// The kit's family when UIKit knows it, else the system mono face for a named family (the
// kit only names one for code), else the system face. Autoreleased.
fn face(font: ?[]const u8, size: f32) ?objc.Id {
    std.debug.assert(size > 0);
    std.debug.assert(font == null or font.?.len > 0);
    const UIFont = objc.get_class("UIFont") orelse return null;
    const fs = @as(objc.CGFloat, size);
    const fam = font orelse return objc.msg_send(?objc.Id, UIFont, "systemFontOfSize:", .{fs});
    var buf: [64]u8 = undefined;
    const name = ns_string_stack(&buf, fam);
    if (objc.msg_send(?objc.Id, UIFont, "fontWithName:size:", .{ name, fs })) |named| return named;
    const regular: objc.CGFloat = 0;
    return objc.msg_send(?objc.Id, UIFont, "monospacedSystemFontOfSize:weight:", .{ fs, regular });
}

// UTF-16 code units in a UTF-8 slice: an astral code point is a surrogate pair.
fn utf16_units(s: []const u8) objc.NSUInteger {
    std.debug.assert(s.len <= field_buf_max);
    var n: objc.NSUInteger = 0;
    for (s, 0..) |b, i| {
        if (b & 0xC0 != 0x80) n += 1; // a lead byte starts a code point
        // A complete 4-byte sequence is two units; the field value can end mid-sequence
        // (it is cut at the buffer), and that cut lead counts once.
        if (b >= 0xF0 and i + 3 < s.len) n += 1;
    }
    std.debug.assert(n <= s.len);
    return n;
}

// The selection as UTF-16 offsets from the start, so it survives the text being replaced.
fn selection_offsets(f: objc.Id) ?[2]objc.NSInteger {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(g_visible);
    const range = objc.msg_send(?objc.Id, f, "selectedTextRange", .{}) orelse return null;
    const doc = objc.msg_send(objc.Id, f, "beginningOfDocument", .{});
    const start = objc.msg_send(objc.Id, range, "start", .{});
    const end = objc.msg_send(objc.Id, range, "end", .{});
    const pos = "offsetFromPosition:toPosition:";
    return .{
        objc.msg_send(objc.NSInteger, f, pos, .{ doc, start }),
        objc.msg_send(objc.NSInteger, f, pos, .{ doc, end }),
    };
}

fn select_offsets(f: objc.Id, lo: objc.NSInteger, hi: objc.NSInteger) void {
    std.debug.assert(lo >= 0);
    std.debug.assert(hi >= lo);
    const doc = objc.msg_send(objc.Id, f, "beginningOfDocument", .{});
    const at = "positionFromPosition:offset:";
    const a = objc.msg_send(?objc.Id, f, at, .{ doc, lo }) orelse return;
    const b = objc.msg_send(?objc.Id, f, at, .{ doc, hi }) orelse return;
    const span = "textRangeFromPosition:toPosition:";
    const r = objc.msg_send(?objc.Id, f, span, .{ a, b }) orelse return;
    objc.msg_send(void, f, "setSelectedTextRange:", .{r});
}

fn ns_string_stack(buf: []u8, s: []const u8) objc.Id {
    std.debug.assert(buf.len > 0);
    const NSString = objc.get_class("NSString") orelse unreachable;
    const n = @min(s.len, buf.len - 1);
    std.debug.assert(n < buf.len);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    const cstr: [*:0]const u8 = @ptrCast(buf.ptr);
    return objc.msg_send(objc.Id, NSString, "stringWithUTF8String:", .{cstr});
}

// The kit's copy and paste go to UIPasteboard, as napi.clipboard does (one implementation).
pub fn pasteboard_read_into(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const got = clipboard.read(buf);
    std.debug.assert(got.len <= buf.len);
    return got;
}

pub fn pasteboard_write_string(text: []const u8) void {
    std.debug.assert(text.len < std.math.maxInt(u32));
    const was = clipboard.seeded();
    clipboard.write(text);
    // The app's own copy moves the baseline (it is not an outside change); never unsets it.
    std.debug.assert(!was or clipboard.seeded());
}

pub fn clipboard_changed_external() bool {
    const did = clipboard.changed();
    // A poll leaves the baseline set, unless there is no pasteboard to read.
    std.debug.assert(clipboard.seeded() or !clipboard.available());
    std.debug.assert(!did or clipboard.seeded());
    return did;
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
            .width = @floatFromInt(window.width_pt),
            .height = @floatFromInt(window.height_pt),
        },
    };
}

// The status bar's glyphs follow the theme: dark on a light surface, light on a dark one.
pub fn theme_applied(theme: types.Theme) void {
    ios_app.set_status_dark(theme.background.is_light());
}
