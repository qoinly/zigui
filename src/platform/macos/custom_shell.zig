const std = @import("std");
const objc = @import("objc.zig");
const field_reach = @import("../../field_reach.zig");
const types = @import("../../window/types.zig");
const input = @import("../../input.zig");
const geometry = @import("../../geometry.zig");
const display_link = @import("../../display_link.zig");
const metal = @import("metal.zig");
const debug = @import("../../debug.zig");
const ime = @import("../../ime.zig");
const ime_keys = @import("ime_keys.zig");

const Id = objc.Id;
const Sel = objc.Sel;
const Class = objc.Class;

const NSRect = objc.NSRect;
const NSPoint = objc.NSPoint;
const NSSize = objc.NSSize;
const NSUInteger = objc.NSUInteger;
const NSInteger = objc.NSInteger;
const CGFloat = objc.CGFloat;

// System Settings > Accessibility > Display > Reduce motion. UI thread only.
pub fn reduce_motion() bool {
    const cls = objc.get_class("NSWorkspace") orelse return false;
    const ws = objc.msg_send(?Id, cls, "sharedWorkspace", .{}) orelse return false;
    return objc.msg_send(objc.BOOL, ws, "accessibilityDisplayShouldReduceMotion", .{}) == objc.YES;
}

const NSWindowStyleMaskTitled: NSUInteger = 1 << 0;
const NSWindowStyleMaskClosable: NSUInteger = 1 << 1;
const NSWindowStyleMaskMiniaturizable: NSUInteger = 1 << 2;
const NSWindowStyleMaskResizable: NSUInteger = 1 << 3;
const NSWindowStyleMaskFullScreen: NSUInteger = 1 << 14;
const NSWindowStyleMaskFullSizeContentView: NSUInteger = 1 << 15;
const NSBackingStoreBuffered: NSUInteger = 2;
const NSWindowOcclusionStateVisible: NSUInteger = 1 << 1;

const NSViewWidthSizable: NSUInteger = 1 << 1;
const NSViewHeightSizable: NSUInteger = 1 << 4;

const NSVisualEffectMaterialSidebar: NSUInteger = 7;
const NSVisualEffectMaterialUnderWindowBackground: NSUInteger = 21;
const NSVisualEffectBlendingModeBehindWindow: NSUInteger = 0;
const NSVisualEffectStateActive: NSUInteger = 1;

const NSWindowTitleVisible: NSUInteger = 0;
const NSWindowTitleHidden: NSUInteger = 1;
const NSWindowToolbarStyleUnified: NSInteger = 3;

const CGSize = extern struct { width: CGFloat, height: CGFloat };
const NSEdgeInsets = extern struct {
    top: CGFloat,
    left: CGFloat,
    bottom: CGFloat,
    right: CGFloat,
};

// Room for a field's whole text and its terminator.
const MAX_NSSTRING_BYTES: usize = @import("../../field_size.zig").BYTES + 1;

pub const Error = error{
    NoNSWindowClass,
    NoNSViewClass,
    NoCAMetalLayerClass,
    NSWindowInitFailed,
};

pub const KeyMods = packed struct {
    cmd: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

// Decoded from the first unichar of charactersIgnoringModifiers. .char carries a
// printable codepoint in KeyEvent.ch (Shift applied; Cmd/Opt/Ctrl ignored, so
// Cmd-K arrives as .char ch='k' mods.cmd). The rest are control/navigation keys.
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
    ch: u21 = 0, // codepoint when code == .char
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

// AppKit NSEventModifierFlag bits.
const MOD_SHIFT: NSUInteger = 1 << 17;
const MOD_CONTROL: NSUInteger = 1 << 18;
const MOD_OPTION: NSUInteger = 1 << 19;
const MOD_COMMAND: NSUInteger = 1 << 20;

var g_mouse_dispatch: ?MouseDispatch = null;
var g_custom_body_class: ?Class = null;

pub fn register_mouse_dispatch(d: MouseDispatch) void {
    g_mouse_dispatch = d;
}

// The view (ZigUICustomBody) holds a pointer to its window's render context in this
// ivar; an event imp reads it from its own `self` so each window routes to its own
// context. The dispatch fn-pointers are shared (the same thunks); only the ctx
// differs per window. Unset (or null) falls back to the registered global ctx.
const CTX_IVAR = "zg_ctx";

fn view_ctx(self: Id, fallback: *anyopaque) *anyopaque {
    return objc.get_ivar(anyopaque, self, CTX_IVAR) orelse fallback;
}

// Bind a window's content view to its render context, so its event imps resolve to
// the right window.
pub fn bind_surface_ctx(handle: CustomShellHandle, ctx: *anyopaque) void {
    std.debug.assert(@intFromPtr(handle.content_view) != 0);
    objc.set_ivar(handle.content_view, CTX_IVAR, ctx);
}

// Device-dependent modifier bits in NSEvent.modifierFlags - left and right keys
// reported apart, which a remote needs. The shared MOD_* above are device-neutral.
const NX_LSHIFT: NSUInteger = 0x00000002;
const NX_RSHIFT: NSUInteger = 0x00000004;
const NX_LCTRL: NSUInteger = 0x00000001;
const NX_RCTRL: NSUInteger = 0x00002000;
const NX_LOPT: NSUInteger = 0x00000020;
const NX_ROPT: NSUInteger = 0x00000040;
const NX_LCMD: NSUInteger = 0x00000008;
const NX_RCMD: NSUInteger = 0x00000010;
const MOD_CAPSLOCK: NSUInteger = 1 << 16;
const KVK_ESCAPE: u16 = 53;

// Raw input for the capture path (grab mode), separate from the UI dispatch.
pub const RawDispatch = struct {
    on_event: *const fn (ctx: *anyopaque, ev: input.InputEvent) void,
    ctx: *anyopaque,
};
var g_raw: ?RawDispatch = null;
var g_grabbed: bool = false;

pub fn register_raw_dispatch(d: RawDispatch) void {
    g_raw = d;
}

pub fn is_grabbed() bool {
    return g_grabbed;
}

// Enter/leave relative capture: decouple the cursor from the mouse so moves arrive
// as HID deltas, and hide it. While grabbed the event imps route to the raw
// dispatch instead of the UI, and Escape always releases (never forwarded).
pub fn set_grab(on: bool) void {
    if (on == g_grabbed) return;
    g_grabbed = on;
    _ = CGAssociateMouseAndMouseCursorPosition(@intFromBool(!on));
    const NSCursor = objc.get_class("NSCursor") orelse return;
    objc.msg_send(void, NSCursor, if (on) "hide" else "unhide", .{});
}

// Release the grab if the app is no longer active (the user switched away). A
// hidden, decoupled cursor would otherwise strand them; the paint loop polls this.
pub fn release_grab_if_blurred() void {
    if (!g_grabbed) return;
    const NSApplication = objc.get_class("NSApplication") orelse return;
    const app = objc.msg_send(Id, NSApplication, "sharedApplication", .{});
    const active: bool = objc.msg_send(bool, app, "isActive", .{});
    if (!active) set_grab(false);
}

fn mods_from(flags: NSUInteger) input.Mods {
    return .{
        .left_shift = (flags & NX_LSHIFT) != 0,
        .right_shift = (flags & NX_RSHIFT) != 0,
        .left_control = (flags & NX_LCTRL) != 0,
        .right_control = (flags & NX_RCTRL) != 0,
        .left_option = (flags & NX_LOPT) != 0,
        .right_option = (flags & NX_ROPT) != 0,
        .left_command = (flags & NX_LCMD) != 0,
        .right_command = (flags & NX_RCMD) != 0,
        .caps_lock = (flags & MOD_CAPSLOCK) != 0,
    };
}

// True while the device bit for the modifier `scancode` is set in `flags` - turns a
// flagsChanged event into a down (bit now set) or up (bit cleared).
fn modifier_down(scancode: u16, flags: NSUInteger) bool {
    const bit: NSUInteger = switch (scancode) {
        56 => NX_LSHIFT,
        60 => NX_RSHIFT,
        59 => NX_LCTRL,
        62 => NX_RCTRL,
        58 => NX_LOPT,
        61 => NX_ROPT,
        55 => NX_LCMD,
        54 => NX_RCMD,
        57 => MOD_CAPSLOCK,
        else => return false,
    };
    return (flags & bit) != 0;
}

fn raw_key(event: Id, down: bool) void {
    const d = g_raw orelse return;
    const scancode: u16 = objc.msg_send(u16, event, "keyCode", .{});
    if (down and scancode == KVK_ESCAPE) {
        set_grab(false); // mandatory release; never forwarded
        return;
    }
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    const repeat: bool = if (down) objc.msg_send(bool, event, "isARepeat", .{}) else false;
    d.on_event(d.ctx, .{ .key = .{
        .scancode = scancode,
        .down = down,
        .repeat = repeat,
        .mods = mods_from(flags),
    } });
}

fn raw_motion(event: Id) void {
    const d = g_raw orelse return;
    const dx: CGFloat = objc.msg_send(CGFloat, event, "deltaX", .{});
    const dy: CGFloat = objc.msg_send(CGFloat, event, "deltaY", .{});
    d.on_event(d.ctx, .{ .motion = .{ .dx = @floatCast(dx), .dy = @floatCast(dy) } });
}

fn raw_button(event: Id, button: input.Button, down: bool) void {
    const d = g_raw orelse return;
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    d.on_event(d.ctx, .{ .button = .{ .button = button, .down = down, .mods = mods_from(flags) } });
}

// The paint layer's titlebar hit-test, so a press on the band background can be
// told apart from one on a titlebar control. The band height is stashed at open.
pub const HitTestFn = *const fn (ctx: *anyopaque, x: f32, y: f32, band_h: f32) bool;
pub const RedrawFn = *const fn (ctx: *anyopaque) void;
var g_hit_test: ?HitTestFn = null;
var g_hit_ctx: ?*anyopaque = null;
var g_redraw: ?RedrawFn = null;
var g_titlebar_band_h: f32 = 0;

var g_paint_now: ?RedrawFn = null;

pub fn register_paint_now(cb: RedrawFn) void {
    g_paint_now = cb;
}

pub fn register_hit_test(hit_test_cb: HitTestFn, redraw_cb: RedrawFn, ctx: *anyopaque) void {
    g_hit_test = hit_test_cb;
    g_hit_ctx = ctx;
    g_redraw = redraw_cb; // occlusion flips poke exactly the flipped window with it
}

fn window_is_fullscreen(view: Id) bool {
    const win = objc.msg_send(?Id, view, "window", .{}) orelse return false;
    const mask: NSUInteger = objc.msg_send(NSUInteger, win, "styleMask", .{});
    return (mask & NSWindowStyleMaskFullScreen) != 0;
}

fn is_flipped_yes_imp(_: Id, _: Sel) callconv(.c) bool {
    return true;
}

fn custom_body_mouse_down_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_button(event, .left, true);
    const d = g_mouse_dispatch orelse return;
    const win_loc: NSPoint = objc.msg_send(NSPoint, event, "locationInWindow", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    const lx: f32 = @floatCast(loc.x);
    const ly: f32 = @floatCast(loc.y);
    // A press on the title-band background (not over a titlebar control) belongs to
    // AppKit: it owns window drag and the double-click zoom/minimize the system
    // preference selects. Our full-size body view would otherwise swallow both.
    // Fullscreen has no window to drag or zoom: a kept band is plain app content there.
    if (g_titlebar_band_h > 0 and ly < g_titlebar_band_h and !window_is_fullscreen(self)) {
        const over_ctrl = if (g_hit_test) |ht| blk: {
            std.debug.assert(g_hit_ctx != null); // set together with g_hit_test
            break :blk ht(view_ctx(self, g_hit_ctx.?), lx, ly, g_titlebar_band_h);
        } else false;
        const clicks: isize = objc.msg_send(isize, event, "clickCount", .{});
        if (!over_ctrl) {
            const win = objc.msg_send(Id, self, "window", .{});
            // performWindowDragWithEvent handles the drag but not the double-click
            // zoom, so dispatch that explicitly (full-size maximize / restore).
            if (clicks >= 2) {
                objc.msg_send(void, win, "zoom:", .{@as(?Id, null)});
            } else {
                objc.msg_send(void, win, "performWindowDragWithEvent:", .{event});
            }
            return;
        }
    }
    keep_composed(self);
    d.on_down(view_ctx(self, d.ctx), lx, ly);
}

fn custom_body_right_mouse_down_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_button(event, .right, true);
    const d = g_mouse_dispatch orelse return;
    const win_loc: NSPoint = objc.msg_send(NSPoint, event, "locationInWindow", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    keep_composed(self);
    d.on_right_down(view_ctx(self, d.ctx), @floatCast(loc.x), @floatCast(loc.y));
}

fn custom_body_mouse_moved_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_motion(event);
    const d = g_mouse_dispatch orelse return;
    const win_loc: NSPoint = objc.msg_send(NSPoint, event, "locationInWindow", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    d.on_move(view_ctx(self, d.ctx), @floatCast(loc.x), @floatCast(loc.y));
}

fn custom_body_mouse_dragged_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_motion(event);
    const d = g_mouse_dispatch orelse return;
    const win_loc: NSPoint = objc.msg_send(NSPoint, event, "locationInWindow", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    d.on_drag(view_ctx(self, d.ctx), @floatCast(loc.x), @floatCast(loc.y));
}

fn custom_body_mouse_up_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_button(event, .left, false);
    const d = g_mouse_dispatch orelse return;
    d.on_up(view_ctx(self, d.ctx));
}

fn custom_body_right_mouse_up_imp(_: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) raw_button(event, .right, false);
}

fn custom_body_other_mouse_down_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_button(event, .middle, true);
    // otherMouseDown fires for any non-left/right button; buttonNumber 2 is middle.
    if (objc.msg_send(isize, event, "buttonNumber", .{}) != 2) return;
    const d = g_mouse_dispatch orelse return;
    const win_loc: NSPoint = objc.msg_send(NSPoint, event, "locationInWindow", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    keep_composed(self);
    d.on_middle_down(view_ctx(self, d.ctx), @floatCast(loc.x), @floatCast(loc.y));
}

fn custom_body_other_mouse_up_imp(_: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) raw_button(event, .middle, false);
}

// Finder file drop (NSDraggingDestination on the body view). Each dropped file
// lands as one absolute path, newline-joined, matching the X11 XDND payload the
// shared parser accepts. The buffer matches the parser's cap; entries past it
// are dropped, and the callee consumes the bytes before the call returns, so a
// stack buffer suffices.
const NSDragOperationNone: NSUInteger = 0;
const NSDragOperationCopy: NSUInteger = 1;
const DROP_BUF_CAP = 8 * 1024;

// Whether the drag carries file URLs, via the same class filter the drop reads
// with - so entered/updated and perform can never disagree.
fn drop_url_classes(sender: Id) ?struct { pb: Id, classes: Id } {
    const pb = objc.msg_send(Id, sender, "draggingPasteboard", .{});
    if (@intFromPtr(pb) == 0) return null;
    const NSURL = objc.get_class("NSURL") orelse return null;
    const NSArray = objc.get_class("NSArray") orelse return null;
    const classes = objc.msg_send(Id, NSArray, "arrayWithObject:", .{@as(Id, @ptrCast(NSURL))});
    return .{ .pb = pb, .classes = classes };
}

fn dragging_entered_imp(_: Id, _: Sel, sender: Id) callconv(.c) NSUInteger {
    const c = drop_url_classes(sender) orelse return NSDragOperationNone;
    const ok = objc.msg_send(bool, c.pb, "canReadObjectForClasses:options:", .{
        c.classes, @as(?Id, null),
    });
    return if (ok) NSDragOperationCopy else NSDragOperationNone;
}

fn prepare_drag_operation_imp(_: Id, _: Sel, _: Id) callconv(.c) bool {
    return true;
}

fn perform_drag_operation_imp(self: Id, _: Sel, sender: Id) callconv(.c) bool {
    const d = g_mouse_dispatch orelse return false;
    const c = drop_url_classes(sender) orelse return false;
    const urls = objc.msg_send(Id, c.pb, "readObjectsForClasses:options:", .{
        c.classes, @as(?Id, null),
    });
    if (@intFromPtr(urls) == 0) return false;
    const count: NSUInteger = objc.msg_send(NSUInteger, urls, "count", .{});
    var buf: [DROP_BUF_CAP]u8 = undefined;
    var len: usize = 0;
    var i: NSUInteger = 0;
    while (i < count) : (i += 1) {
        const url = objc.msg_send(Id, urls, "objectAtIndex:", .{i});
        if (!objc.msg_send(bool, url, "isFileURL", .{})) continue;
        const path = objc.msg_send(Id, url, "path", .{});
        if (@intFromPtr(path) == 0) continue;
        const cstr = objc.msg_send([*:0]const u8, path, "UTF8String", .{});
        const plen = std.mem.len(cstr);
        if (len + plen + 1 > buf.len) break;
        if (len > 0) {
            buf[len] = '\n';
            len += 1;
        }
        @memcpy(buf[len..][0..plen], cstr[0..plen]);
        len += plen;
    }
    std.debug.assert(len <= buf.len);
    if (len == 0) return false;
    // draggingLocation is window coords; the flipped view conversion lands it
    // top-left origin like every mouse handler above.
    const win_loc: NSPoint = objc.msg_send(NSPoint, sender, "draggingLocation", .{});
    const loc: NSPoint = objc.msg_send(
        NSPoint,
        self,
        "convertPoint:fromView:",
        .{ win_loc, @as(?Id, null) },
    );
    d.on_file_drop(view_ctx(self, d.ctx), &buf, len, @floatCast(loc.x), @floatCast(loc.y));
    return true;
}

fn custom_body_mouse_exited_imp(self: Id, _: Sel, _: Id) callconv(.c) void {
    if (g_grabbed) return; // a hidden, decoupled cursor cannot exit the view
    const d = g_mouse_dispatch orelse return;
    d.on_exit(view_ctx(self, d.ctx));
}

fn custom_body_scroll_wheel_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    const dx: CGFloat = objc.msg_send(CGFloat, event, "scrollingDeltaX", .{});
    const dy: CGFloat = objc.msg_send(CGFloat, event, "scrollingDeltaY", .{});
    if (g_grabbed) {
        if (g_raw) |d| d.on_event(d.ctx, .{ .wheel = .{
            .dx = @floatCast(dx),
            .dy = @floatCast(dy),
        } });
        return;
    }
    const d = g_mouse_dispatch orelse return;
    d.on_scroll(view_ctx(self, d.ctx), @floatCast(dx), @floatCast(dy));
}

// YES so the body view gets keyDown: while it's the window's first responder. NO while it
// hosts the field being edited: AppKit hands first responder to the view a click lands in,
// which would end the field's editing on every click the app does not treat as a blur, and the
// field would draw plain until it was put back.
fn accepts_first_responder_imp(self: Id, _: Sel) callconv(.c) bool {
    const owner = g_field_owner orelse return true;
    return !(g_visible and @intFromPtr(owner) == @intFromPtr(self));
}

pub const CursorKind = enum { default, col_resize, row_resize, text };
var g_cursor: CursorKind = .default;

fn ns_cursor(kind: CursorKind) ?Id {
    const NSCursor = objc.get_class("NSCursor") orelse return null;
    return switch (kind) {
        .default => objc.msg_send(Id, NSCursor, "arrowCursor", .{}),
        .col_resize => objc.msg_send(Id, NSCursor, "resizeLeftRightCursor", .{}),
        .row_resize => objc.msg_send(Id, NSCursor, "resizeUpDownCursor", .{}),
        .text => objc.msg_send(Id, NSCursor, "IBeamCursor", .{}),
    };
}

// Consumer requests a cursor each frame; only act on a change so AppKit's own
// cursor management isn't fought every tick. Over a focused native text field
// AppKit re-asserts the I-beam via its cursor rects, so a one-shot arrow here is
// harmless and transient.
pub fn apply_cursor(kind: CursorKind) void {
    if (kind == g_cursor) return;
    g_cursor = kind;
    if (ns_cursor(kind)) |c| objc.msg_send(void, c, "set", .{});
}

const CFStringRef = ?*anyopaque;
const kCFStringEncodingUTF8: u32 = 0x08000100;
const kIOPMAssertionLevelOn: u32 = 255;
extern "CoreFoundation" fn CFStringCreateWithCString(
    alloc: ?*anyopaque,
    cstr: [*:0]const u8,
    encoding: u32,
) CFStringRef;
extern "CoreFoundation" fn CFRelease(cf: ?*anyopaque) void;
extern "IOKit" fn IOPMAssertionCreateWithName(
    assertion_type: CFStringRef,
    level: u32,
    name: CFStringRef,
    id: *u32,
) i32;
extern "IOKit" fn IOPMAssertionRelease(id: u32) i32;

// Hold a power-management assertion that prevents the idle display sleep (a stream
// wants this); release it on the way back. 0 = none held, so a re-asserted call is
// one create/release per change.
var g_assertion: u32 = 0;
pub fn set_keep_awake(on: bool) void {
    if ((g_assertion != 0) == on) return;
    if (on) {
        const kind = CFStringCreateWithCString(
            null,
            "PreventUserIdleDisplaySleep",
            kCFStringEncodingUTF8,
        ) orelse return;
        defer CFRelease(kind);
        const name = CFStringCreateWithCString(
            null,
            "zigui keep awake",
            kCFStringEncodingUTF8,
        ) orelse return;
        defer CFRelease(name);
        var id: u32 = 0;
        if (IOPMAssertionCreateWithName(kind, kIOPMAssertionLevelOn, name, &id) == 0) {
            g_assertion = id; // kIOReturnSuccess == 0
        }
    } else {
        _ = IOPMAssertionRelease(g_assertion);
        g_assertion = 0;
    }
}

// AppKit re-asserts the cursor as the mouse moves over the tracking area; keep
// it on the requested one.
fn custom_body_cursor_update_imp(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (ns_cursor(g_cursor)) |c| objc.msg_send(void, c, "set", .{});
}

// AppKit function-key unichars (NSEvent.h, 0xF7xx private-use range) plus the
// control chars charactersIgnoringModifiers returns for the editing keys.
const FK_UP: u16 = 0xF700;
const FK_DOWN: u16 = 0xF701;
const FK_LEFT: u16 = 0xF702;
const FK_RIGHT: u16 = 0xF703;
const FK_DELETE_FWD: u16 = 0xF728;
const FK_HOME: u16 = 0xF729;
const FK_END: u16 = 0xF72B;
const FK_PAGE_UP: u16 = 0xF72C;
const FK_PAGE_DOWN: u16 = 0xF72D;
const CH_TAB: u16 = 0x09;
const CH_BACK_TAB: u16 = 0x19; // Tab with Shift held
const CH_ENTER: u16 = 0x0D;
const CH_KEYPAD_ENTER: u16 = 0x03;
const CH_ESCAPE: u16 = 0x1B;
const CH_BACKSPACE: u16 = 0x7F; // the Backspace key reports DEL, not 0x08

fn key_code_for(ch: u16) KeyCode {
    return switch (ch) {
        FK_LEFT => .left,
        FK_RIGHT => .right,
        FK_UP => .up,
        FK_DOWN => .down,
        FK_DELETE_FWD => .delete_fwd,
        FK_HOME => .home,
        FK_END => .end,
        FK_PAGE_UP => .page_up,
        FK_PAGE_DOWN => .page_down,
        CH_TAB, CH_BACK_TAB => .tab,
        CH_ENTER, CH_KEYPAD_ENTER => .enter,
        CH_ESCAPE => .escape,
        CH_BACKSPACE => .backspace,
        else => .char,
    };
}

fn custom_body_key_down_imp(self: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) return raw_key(event, true);
    const d = g_mouse_dispatch orelse return;
    var ev = key_event_from(event);
    if (ime.spot_in(@intFromPtr(self)) != null) {
        if (ev.mods.cmd) keep_composed(self);
        if (ev.mods.cmd and ev.mods.ctrl and ev.ch == ' ') {
            return shared_app_send("orderFrontCharacterPalette:");
        }
        const composing = ime.preedit().len > 0;
        const key: ime_keys.Key = .{
            .types = ev.code == .char,
            .cmd = ev.mods.cmd,
            .ctrl = ev.mods.ctrl,
            .repeat = objc.msg_send(bool, event, "isARepeat", .{}),
        };
        if (ime_keys.offered(key, composing)) {
            const answer = offer_key(self, event, ev.mods);
            if (!ime_keys.passed_on(answer, composing)) return;
        } else if (key.types and !ev.mods.cmd and !ev.mods.ctrl) {
            ev.ch = first_char(objc.msg_send(?Id, event, "characters", .{})); // as the press typed
        }
    }
    if (ev.code == .char and ev.ch == 0) return;
    d.on_key(view_ctx(self, d.ctx), ev);
}

// `ch` stays 0 for a key with no character of its own, as a dead key.
fn key_event_from(event: Id) KeyEvent {
    std.debug.assert(@intFromPtr(event) != 0);
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    var ev: KeyEvent = .{ .mods = .{
        .cmd = (flags & MOD_COMMAND) != 0,
        .shift = (flags & MOD_SHIFT) != 0,
        .alt = (flags & MOD_OPTION) != 0,
        .ctrl = (flags & MOD_CONTROL) != 0,
    } };
    const ch = first_char(objc.msg_send(?Id, event, "charactersIgnoringModifiers", .{}));
    ev.code = key_code_for(ch);
    if (ev.code == .char) ev.ch = ch;
    return ev;
}

// 0 for no text or half a surrogate pair.
fn first_char(string: ?Id) u16 {
    const chars = string orelse return 0;
    if (objc.msg_send(NSUInteger, chars, "length", .{}) == 0) return 0;
    const ch: u16 = objc.msg_send(u16, chars, "characterAtIndex:", .{@as(NSUInteger, 0)});
    return if (std.unicode.utf16IsHighSurrogate(ch)) 0 else ch;
}

// The key being offered: its modifiers go on the text it brings, and the calls it causes tell
// what became of it.
var g_offer_mods: KeyMods = .{};
var g_offer_answer: ime_keys.Answer = .{};

fn offer_key(self: Id, event: Id, mods: KeyMods) ime_keys.Answer {
    std.debug.assert(@intFromPtr(self) != 0);
    const NSArray = objc.get_class("NSArray") orelse return .{};
    // Cmd and Ctrl stay off: a control would read the text as a shortcut.
    g_offer_mods = .{ .shift = mods.shift, .alt = mods.alt };
    defer g_offer_mods = .{};
    g_offer_answer = .{};
    const events = objc.msg_send(Id, NSArray, "arrayWithObject:", .{event});
    objc.msg_send(void, self, "interpretKeyEvents:", .{events});
    return g_offer_answer;
}

pub fn end_ime_frame(handle: CustomShellHandle) void {
    const view = handle.content_view;
    std.debug.assert(@intFromPtr(view) != 0);
    // Only when there is some: in a window that is not key it also silences the next keys.
    const marked = composed_units(view) > 0;
    const change = ime.end_frame(@intFromPtr(view), handle.is_key());
    if (marked and change == .switched) discard_marked(view);
}

// Ends the composition once its text is in the control.
pub fn end_composition(handle: CustomShellHandle) void {
    ime.set_preedit("");
    discard_marked(handle.content_view);
}

// The input method still holds what it was composing for the last control.
fn discard_marked(view: Id) void {
    const context = objc.msg_send(?Id, view, "inputContext", .{}) orelse return;
    objc.msg_send(void, context, "discardMarkedText", .{});
}

// Puts the composed text in where it stands, ahead of what would move the caret or the focus, or
// use the text: Korean has its last syllable marked until the next key.
fn keep_composed(self: Id) void {
    if (composed_units(self) == 0) return;
    text_unmark_imp(self, objc.sel("unmarkText"));
    discard_marked(self);
}

// AppKit asks this before it looks at the menu, whose shortcuts never reach keyDown:.
fn key_equivalent_imp(self: Id, sel: Sel, event: Id) callconv(.c) bool {
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    if (flags & MOD_COMMAND != 0) keep_composed(self);
    var super = custom_body_super(self);
    return objc.msg_send_super_sel(bool, &super, sel, .{event});
}

// NSTextInputClient. The text itself stays the control's: AppKit is told of the composed text
// alone, with the caret after it.
fn text_insert_imp(self: Id, _: Sel, string: ?Id, _: NSRange) callconv(.c) void {
    g_offer_answer.typed = true;
    if (ime.spot_in(@intFromPtr(self)) == null) return;
    const text = utf8_of(string);
    if (!ime.insert(text)) type_keys(self, text);
    ime.set_preedit("");
    redraw_view(self);
}

fn text_set_marked_imp(
    self: Id,
    _: Sel,
    string: ?Id,
    _: NSRange,
    _: NSRange,
) callconv(.c) void {
    g_offer_answer.typed = true;
    if (ime.spot_in(@intFromPtr(self)) == null) return;
    ime.set_preedit(utf8_of(string));
    redraw_view(self);
}

// AppKit's word for keeping the composed text as it stands.
fn text_unmark_imp(self: Id, _: Sel) callconv(.c) void {
    g_offer_answer.typed = true;
    if (ime.spot_in(@intFromPtr(self)) == null) return;
    if (!ime.insert(ime.preedit())) type_keys(self, ime.preedit());
    ime.set_preedit("");
    redraw_view(self);
}

fn type_keys(self: Id, text: []const u8) void {
    const d = g_mouse_dispatch orelse return;
    const ctx = view_ctx(self, d.ctx);
    var rest = text;
    while (ime.next_key(KeyEvent, &rest)) |key| {
        var ev = key;
        ev.mods = g_offer_mods;
        d.on_key(ctx, ev);
    }
}

fn redraw_view(self: Id) void {
    const cb = g_redraw orelse return;
    if (g_hit_ctx) |fallback| cb(view_ctx(self, fallback));
}

// The UTF-8 of an NSString or NSAttributedString, good until the autorelease pool drains.
// Empty for text with half a surrogate pair.
fn utf8_of(string: ?Id) []const u8 {
    const given = string orelse return "";
    const styled = objc.msg_send(bool, given, "respondsToSelector:", .{objc.sel("string")});
    const plain = if (styled) objc.msg_send(?Id, given, "string", .{}) orelse return "" else given;
    const utf8 = objc.msg_send(?[*:0]const u8, plain, "UTF8String", .{}) orelse return "";
    return std.mem.span(utf8);
}

fn composed_units(self: Id) NSUInteger {
    if (ime.spot_in(@intFromPtr(self)) == null) return 0;
    return NSUTF16.units_of(ime.preedit());
}

fn text_has_marked_imp(self: Id, _: Sel) callconv(.c) bool {
    return composed_units(self) > 0;
}

fn text_marked_range_imp(self: Id, _: Sel) callconv(.c) NSRange {
    const units = composed_units(self);
    if (units == 0) return .{ .location = NSNotFound, .length = 0 };
    return .{ .location = 0, .length = units };
}

fn text_selected_range_imp(self: Id, _: Sel) callconv(.c) NSRange {
    return .{ .location = composed_units(self), .length = 0 };
}

fn text_substring_imp(_: Id, _: Sel, _: NSRange, _: ?*NSRange) callconv(.c) ?Id {
    return null;
}

fn text_attributes_imp(_: Id, _: Sel) callconv(.c) ?Id {
    const NSArray = objc.get_class("NSArray") orelse return null;
    return objc.msg_send(Id, NSArray, "array", .{});
}

fn text_first_rect_imp(self: Id, _: Sel, _: NSRange, _: ?*NSRange) callconv(.c) NSRect {
    const none: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } };
    const spot = ime.spot_in(@intFromPtr(self)) orelse return none;
    const window = objc.msg_send(?Id, self, "window", .{}) orelse return none;
    const local: NSRect = .{
        .origin = .{ .x = spot.rect[0], .y = spot.rect[1] },
        .size = .{ .width = spot.rect[2], .height = spot.rect[3] },
    };
    const to: ?Id = null; // the window's own coordinates
    const in_window = objc.msg_send(NSRect, self, "convertRect:toView:", .{ local, to });
    return objc.msg_send(NSRect, window, "convertRectToScreen:", .{in_window});
}

fn text_index_at_imp(_: Id, _: Sel, _: NSPoint) callconv(.c) NSUInteger {
    return NSNotFound;
}

fn text_command_imp(_: Id, _: Sel, _: Sel) callconv(.c) void {
    g_offer_answer.command = true;
}

fn add_text_client(cls: Class) void {
    std.debug.assert(@intFromPtr(cls) != 0);
    const range = "{_NSRange=QQ}";
    const rect = "{CGRect={CGPoint=dd}{CGSize=dd}}";
    inline for (.{
        .{ "insertText:replacementRange:", &text_insert_imp, "v@:@" ++ range },
        .{
            "setMarkedText:selectedRange:replacementRange:",
            &text_set_marked_imp,
            "v@:@" ++ range ++ range,
        },
        .{ "unmarkText", &text_unmark_imp, "v@:" },
        .{ "hasMarkedText", &text_has_marked_imp, "B@:" },
        .{ "markedRange", &text_marked_range_imp, range ++ "@:" },
        .{ "selectedRange", &text_selected_range_imp, range ++ "@:" },
        .{
            "attributedSubstringForProposedRange:actualRange:",
            &text_substring_imp,
            "@@:" ++ range ++ "^" ++ range,
        },
        .{ "validAttributesForMarkedText", &text_attributes_imp, "@@:" },
        .{
            "firstRectForCharacterRange:actualRange:",
            &text_first_rect_imp,
            rect ++ "@:" ++ range ++ "^" ++ range,
        },
        .{ "characterIndexForPoint:", &text_index_at_imp, "Q@:{CGPoint=dd}" },
        .{ "doCommandBySelector:", &text_command_imp, "v@::" },
    }) |method| {
        const name = objc.sel(method[0]);
        const added = objc.class_addMethod(cls, name, @ptrCast(method[1]), method[2]);
        std.debug.assert(added);
    }
    if (objc.objc_getProtocol("NSTextInputClient")) |p| _ = objc.class_addProtocol(cls, p);
}

// Dev tools (dev_type.zig): a typed key. A focused native field edits through its field editor
// the way the input system hands it a key, a character as inserted text and any other key as its
// command; anything else gets the key event keyDown: makes, for the window's first responder.
pub fn dev_inject_key(ev: KeyEvent) void {
    comptime std.debug.assert(debug.tools);
    std.debug.assert(ev.code != .char or ev.ch != 0);
    if (g_visible) {
        const f = (if (g_active_secure) g_secure_field else g_field) orelse return;
        const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return;
        return editor_key(editor, ev);
    }
    const d = g_mouse_dispatch orelse return;
    const NSApp = objc.get_class("NSApplication") orelse return;
    const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
    const window = objc.msg_send(?Id, app, "keyWindow", .{}) orelse
        objc.msg_send(?Id, app, "mainWindow", .{});
    const first = if (window) |w| objc.msg_send(?Id, w, "firstResponder", .{}) else null;
    d.on_key(if (first) |v| view_ctx(v, d.ctx) else d.ctx, ev);
}

// Dev tools: the press script's {hide} step. The app shows itself again after dev_hide_s, so a
// run reads, at the first tick back, how many ticks the hidden spell took.
const dev_hide_s: i64 = 10;
extern "c" var _dispatch_main_q: anyopaque;
extern "c" fn dispatch_time(when: u64, delta: i64) u64;
extern "c" fn dispatch_after_f(
    when: u64,
    queue: *anyopaque,
    ctx: ?*anyopaque,
    work: *const fn (?*anyopaque) callconv(.c) void,
) void;

pub fn dev_hide_app() void {
    comptime std.debug.assert(debug.tools);
    shared_app_send("hide:");
    const when = dispatch_time(0, dev_hide_s * std.time.ns_per_s);
    dispatch_after_f(when, &_dispatch_main_q, null, &dev_unhide_app);
}

fn dev_unhide_app(_: ?*anyopaque) callconv(.c) void {
    comptime std.debug.assert(debug.tools);
    shared_app_send("unhide:");
}

fn shared_app_send(comptime selector: [:0]const u8) void {
    const NSApp = objc.get_class("NSApplication") orelse return;
    const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
    std.debug.assert(@intFromPtr(app) != 0);
    objc.msg_send(void, app, selector, .{@as(?Id, null)});
}

const NSNotFound: NSUInteger = std.math.maxInt(NSInteger);

fn editor_key(editor: Id, ev: KeyEvent) void {
    std.debug.assert(@intFromPtr(editor) != 0);
    std.debug.assert(g_visible);
    const command: [:0]const u8 = switch (ev.code) {
        .char => {
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ev.ch, &utf8) catch return;
            var buf: [8]u8 = undefined;
            const text = nsstring_from_stack(&buf, utf8[0..n]);
            const none = NSRange{ .location = NSNotFound, .length = 0 };
            return objc.msg_send(void, editor, "insertText:replacementRange:", .{ text, none });
        },
        .enter => "insertNewline:",
        .tab => "insertTab:",
        .backspace => "deleteBackward:",
        .escape => "cancelOperation:",
        .left => "moveLeft:",
        .right => "moveRight:",
        .up => "moveUp:",
        .down => "moveDown:",
        else => return,
    };
    objc.msg_send(void, editor, "doCommandBySelector:", .{objc.sel(command)});
}

fn custom_body_key_up_imp(_: Id, _: Sel, event: Id) callconv(.c) void {
    if (g_grabbed) raw_key(event, false); // the UI path is keyDown-only
}

fn custom_body_flags_changed_imp(_: Id, _: Sel, event: Id) callconv(.c) void {
    if (!g_grabbed) return; // the UI reads modifiers off each keyDown, not here
    const d = g_raw orelse return;
    const scancode: u16 = objc.msg_send(u16, event, "keyCode", .{});
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    d.on_event(d.ctx, .{ .key = .{
        .scancode = scancode,
        .down = modifier_down(scancode, flags),
        .mods = mods_from(flags),
    } });
}

const NSTrackingMouseEnteredAndExited: NSUInteger = 0x01;
const NSTrackingMouseMoved: NSUInteger = 0x02;
const NSTrackingCursorUpdate: NSUInteger = 0x04;
const NSTrackingActiveInActiveApp: NSUInteger = 0x40;
const NSTrackingInVisibleRect: NSUInteger = 0x200;

fn custom_body_update_tracking_areas_imp(self: Id, _: Sel) callconv(.c) void {
    const prior: Id = objc.msg_send(Id, self, "trackingAreas", .{});
    if (@intFromPtr(prior) != 0) {
        const count: NSUInteger = objc.msg_send(NSUInteger, prior, "count", .{});
        var i: NSUInteger = 0;
        while (i < count) : (i += 1) {
            const ta = objc.msg_send(Id, prior, "objectAtIndex:", .{i});
            objc.msg_send(void, self, "removeTrackingArea:", .{ta});
        }
    }
    const NSTrackingArea = objc.get_class("NSTrackingArea") orelse return;
    const bounds: NSRect = objc.msg_send(NSRect, self, "bounds", .{});
    const opts: NSUInteger = NSTrackingMouseEnteredAndExited |
        NSTrackingMouseMoved |
        NSTrackingCursorUpdate |
        NSTrackingActiveInActiveApp |
        NSTrackingInVisibleRect;
    const ta_alloc = objc.alloc(NSTrackingArea);
    const ta = objc.msg_send(Id, ta_alloc, "initWithRect:options:owner:userInfo:", .{
        bounds, opts, self, @as(?Id, null),
    });
    objc.msg_send(void, self, "addTrackingArea:", .{ta});
}

fn custom_body_super(self: Id) objc.objc_super {
    const cls = g_custom_body_class.?;
    const super_class = objc.class_getSuperclass(cls).?;
    return .{ .receiver = self, .super_class = super_class };
}

// AppKit commits each resize step's new geometry (a live drag, a tile, a zoom) in
// its own CATransaction. A frame presented later from the display link shows the
// old drawable stretched, or the window behind it, for a beat, so the frame for
// the new size renders right here and is presented inside that transaction.
fn custom_body_set_frame_size_imp(self: Id, sel: Sel, size: NSSize) callconv(.c) void {
    std.debug.assert(size.width >= 0);
    std.debug.assert(size.height >= 0);
    const old: NSRect = objc.msg_send(NSRect, self, "frame", .{});
    var super = custom_body_super(self);
    objc.msg_send_super_sel(void, &super, sel, .{size});
    if (old.size.width == size.width and old.size.height == size.height) return;
    const paint_now = g_paint_now orelse return;
    const ctx = objc.get_ivar(anyopaque, self, CTX_IVAR) orelse return;
    const layer = objc.msg_send(?Id, self, "layer", .{}) orelse return;
    // A resize nested inside this frame's own paint is drawn by the outer one.
    if (g_resize_painting) return;
    g_resize_painting = true;
    defer g_resize_painting = false;
    // A live resize keeps the flag on throughout; a one-off resize turns it on for this frame.
    const live = objc.msg_send(bool, layer, "presentsWithTransaction", .{});
    if (!live) objc.msg_send(void, layer, "setPresentsWithTransaction:", .{objc.YES});
    paint_now(ctx);
    if (!live) objc.msg_send(void, layer, "setPresentsWithTransaction:", .{objc.NO});
}

// Set while a resize step paints, so a resize nested in that paint is left to it.
var g_resize_painting: bool = false;

// During a live resize the window server holds an asynchronous present until the window's
// next transaction commits, and that commit needs the main thread: a later frame waiting in
// nextDrawable would stall up to its 1 s timeout. So every frame of a live resize, the
// display link's included, presents with the transaction.
fn custom_body_will_start_live_resize_imp(self: Id, sel: Sel) callconv(.c) void {
    var super = custom_body_super(self);
    objc.msg_send_super_sel(void, &super, sel, .{});
    custom_body_present_with_transaction(self, true);
    g_live_resize_view = self;
}

fn custom_body_did_end_live_resize_imp(self: Id, sel: Sel) callconv(.c) void {
    var super = custom_body_super(self);
    objc.msg_send_super_sel(void, &super, sel, .{});
    end_live_resize(self);
}

// The body view in a live resize, if any; AppKit runs one at a time.
var g_live_resize_view: ?Id = null;

fn end_live_resize(view: Id) void {
    custom_body_present_with_transaction(view, false);
    if (g_live_resize_view) |resizing| {
        if (@intFromPtr(resizing) == @intFromPtr(view)) g_live_resize_view = null;
    }
}

// Should AppKit ever skip viewDidEndLiveResize for a window that stays open, the resize mode
// would make every frame wait on the main thread for good; the paint tick ends it once the
// view is no longer resizing. Costs one query a frame, and only while a resize is on.
fn end_missed_live_resize(view: Id) void {
    const resizing = g_live_resize_view orelse return;
    if (@intFromPtr(resizing) != @intFromPtr(view)) return;
    if (objc.msg_send(bool, view, "inLiveResize", .{})) return;
    end_live_resize(view);
    std.debug.assert(g_live_resize_view == null);
}

// A live resize gets a third drawable: one waits in the uncommitted transaction and one is
// on screen, so with only two each step's nextDrawable waits a display refresh for the
// compositor to let one go. The frame semaphore still bounds the GPU work to two frames.
const LIVE_RESIZE_DRAWABLES: NSUInteger = 3;

fn custom_body_present_with_transaction(self: Id, on: bool) void {
    const layer = objc.msg_send(?Id, self, "layer", .{}) orelse return;
    std.debug.assert(@intFromPtr(layer) != 0);
    const drawables = if (on) LIVE_RESIZE_DRAWABLES else metal.max_frames_in_flight;
    objc.msg_send(void, layer, "setPresentsWithTransaction:", .{if (on) objc.YES else objc.NO});
    objc.msg_send(void, layer, "setMaximumDrawableCount:", .{drawables});
    std.debug.assert(objc.msg_send(bool, layer, "presentsWithTransaction", .{}) == on);
    std.debug.assert(objc.msg_send(NSUInteger, layer, "maximumDrawableCount", .{}) == drawables);
}

fn ensure_custom_body_class() ?Class {
    if (g_custom_body_class) |c| return c;
    const NSView_cls = objc.get_class("NSView") orelse return null;
    const cls = objc.objc_allocateClassPair(NSView_cls, "ZigUICustomBody", 0) orelse return null;
    const ptr_align: u8 = @ctz(@as(usize, @alignOf(?*anyopaque)));
    _ = objc.class_addIvar(cls, CTX_IVAR, @sizeOf(?*anyopaque), ptr_align, "^v");
    _ = objc.class_addMethod(cls, objc.sel("isFlipped"), @ptrCast(&is_flipped_yes_imp), "B@:");
    const key_equivalent = objc.sel("performKeyEquivalent:");
    _ = objc.class_addMethod(cls, key_equivalent, @ptrCast(&key_equivalent_imp), "B@:@");
    _ = objc.class_addMethod(
        cls,
        objc.sel("setFrameSize:"),
        @ptrCast(&custom_body_set_frame_size_imp),
        "v@:{CGSize=dd}",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("viewWillStartLiveResize"),
        @ptrCast(&custom_body_will_start_live_resize_imp),
        "v@:",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("viewDidEndLiveResize"),
        @ptrCast(&custom_body_did_end_live_resize_imp),
        "v@:",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("mouseDown:"),
        @ptrCast(&custom_body_mouse_down_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("rightMouseDown:"),
        @ptrCast(&custom_body_right_mouse_down_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("mouseDragged:"),
        @ptrCast(&custom_body_mouse_dragged_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("mouseUp:"),
        @ptrCast(&custom_body_mouse_up_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("mouseMoved:"),
        @ptrCast(&custom_body_mouse_moved_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("mouseExited:"),
        @ptrCast(&custom_body_mouse_exited_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("scrollWheel:"),
        @ptrCast(&custom_body_scroll_wheel_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("keyDown:"),
        @ptrCast(&custom_body_key_down_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(cls, objc.sel("keyUp:"), @ptrCast(&custom_body_key_up_imp), "v@:@");
    _ = objc.class_addMethod(
        cls,
        objc.sel("flagsChanged:"),
        @ptrCast(&custom_body_flags_changed_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("rightMouseUp:"),
        @ptrCast(&custom_body_right_mouse_up_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("otherMouseDown:"),
        @ptrCast(&custom_body_other_mouse_down_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("otherMouseUp:"),
        @ptrCast(&custom_body_other_mouse_up_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("acceptsFirstResponder"),
        @ptrCast(&accepts_first_responder_imp),
        "B@:",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("cursorUpdate:"),
        @ptrCast(&custom_body_cursor_update_imp),
        "v@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("updateTrackingAreas"),
        @ptrCast(&custom_body_update_tracking_areas_imp),
        "v@:",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("draggingEntered:"),
        @ptrCast(&dragging_entered_imp),
        "Q@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("draggingUpdated:"),
        @ptrCast(&dragging_entered_imp),
        "Q@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("prepareForDragOperation:"),
        @ptrCast(&prepare_drag_operation_imp),
        "B@:@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("performDragOperation:"),
        @ptrCast(&perform_drag_operation_imp),
        "B@:@",
    );
    add_text_client(cls);
    objc.objc_registerClassPair(cls);
    g_custom_body_class = cls;
    return cls;
}

pub const CustomShellHandle = struct {
    window: Id,
    content_view: Id,
    metal_layer: Id,
    height: f32,
    // Resolved at open: the paint loop reads these to draw the default titlebar
    // band + inset the body, with no per-frame option plumbing.
    theme: types.Theme,
    titlebar: types.TitlebarOptions,

    pub fn focus(self: CustomShellHandle) void {
        const NSApplication = objc.get_class("NSApplication") orelse return;
        const app = objc.msg_send(Id, NSApplication, "sharedApplication", .{});
        objc.msg_send(void, app, "activateIgnoringOtherApps:", .{objc.YES});
        objc.msg_send(void, self.window, "makeKeyAndOrderFront:", .{@as(?Id, null)});
    }

    pub fn is_fullscreen(self: CustomShellHandle) bool {
        const mask: NSUInteger = objc.msg_send(NSUInteger, self.window, "styleMask", .{});
        return (mask & NSWindowStyleMaskFullScreen) != 0;
    }

    pub fn is_occluded(self: CustomShellHandle) bool {
        const state: NSUInteger = objc.msg_send(NSUInteger, self.window, "occlusionState", .{});
        return (state & NSWindowOcclusionStateVisible) == 0;
    }

    // Whether this window currently has keyboard focus. With more than one window
    // the app uses this so only the key window drives the shared native editor.
    pub fn is_key(self: CustomShellHandle) bool {
        return objc.msg_send(bool, self.window, "isKeyWindow", .{});
    }

    // Native fullscreen (own Space); the window delegate re-centers the traffic
    // lights on exit. toggleFullScreen only toggles, so guard to make it absolute.
    pub fn set_fullscreen(self: CustomShellHandle, on: bool) void {
        std.debug.assert(@intFromPtr(self.window) != 0);
        if (self.is_fullscreen() == on) return;
        objc.msg_send(void, self.window, "toggleFullScreen:", .{@as(?Id, null)});
    }

    pub fn minimize(self: CustomShellHandle) void {
        std.debug.assert(@intFromPtr(self.window) != 0);
        objc.msg_send(void, self.window, "miniaturize:", .{@as(?Id, null)});
    }
    pub fn hide(_: CustomShellHandle) void {
        const app_class = objc.get_class("NSApplication") orelse return;
        const app = objc.msg_send(Id, app_class, "sharedApplication", .{});
        objc.msg_send(void, app, "hide:", .{@as(?Id, null)});
    }

    pub fn get_content_size(self: CustomShellHandle) NSSize {
        const frame: NSRect = objc.msg_send(NSRect, self.content_view, "frame", .{});
        return frame.size;
    }

    pub fn sync_drawable_size(self: CustomShellHandle) NSSize {
        end_missed_live_resize(self.content_view);
        const size = self.get_content_size();
        const scale: CGFloat = objc.msg_send(CGFloat, self.window, "backingScaleFactor", .{});
        const drawable = CGSize{ .width = size.width * scale, .height = size.height * scale };
        objc.msg_send(void, self.metal_layer, "setDrawableSize:", .{drawable});
        return size;
    }

    pub fn deinit(self: CustomShellHandle) void {
        objc.msg_send(void, self.window, "release", .{});
    }
};

const NSWindowCloseButton: NSUInteger = 0;
const NSWindowMiniaturizeButton: NSUInteger = 1;
const NSWindowZoomButton: NSUInteger = 2;

// center_y is top-down points; the button superview (theme frame) is not
// flipped, so convert y to bottom-up. dx is computed once from the close button
// and applied to all three so the cluster keeps its spacing while its left edge
// lands where the caller wants.
fn center_traffic_light(window: Id, which: NSUInteger, center_y: CGFloat, dx: CGFloat) void {
    const btn = objc.msg_send(?Id, window, "standardWindowButton:", .{which}) orelse return;
    if (@intFromPtr(btn) == 0) return;
    const sv = objc.msg_send(?Id, btn, "superview", .{}) orelse return;
    const svf: NSRect = objc.msg_send(NSRect, sv, "frame", .{});
    const bf: NSRect = objc.msg_send(NSRect, btn, "frame", .{});
    const new_y = svf.size.height - center_y - bf.size.height / 2.0;
    objc.msg_send(void, btn, "setFrameOrigin:", .{NSPoint{ .x = bf.origin.x + dx, .y = new_y }});
}

fn close_button_x(window: Id) CGFloat {
    const which = NSWindowCloseButton;
    const btn = objc.msg_send(?Id, window, "standardWindowButton:", .{which}) orelse return 0;
    if (@intFromPtr(btn) == 0) return 0;
    const bf: NSRect = objc.msg_send(NSRect, btn, "frame", .{});
    return bf.origin.x;
}

// Stashed so the delegate can re-apply after AppKit relays out the buttons
// (resize / fullscreen). _x = desired close button left edge; 0 leaves the
// horizontal default.
var g_traffic_light_y: CGFloat = 0;
var g_traffic_light_x: CGFloat = 0;
var g_window_delegate_class: ?Class = null;
var g_window_delegate: ?Id = null;

fn recenter_traffic_lights(window: Id) void {
    if (g_traffic_light_y <= 0) return;
    const dx = if (g_traffic_light_x > 0) g_traffic_light_x - close_button_x(window) else 0;
    center_traffic_light(window, NSWindowCloseButton, g_traffic_light_y, dx);
    center_traffic_light(window, NSWindowMiniaturizeButton, g_traffic_light_y, dx);
    center_traffic_light(window, NSWindowZoomButton, g_traffic_light_y, dx);
}

// A link stopped while idle draws the window's new state now, not at the idle interval.
fn window_wake_imp(_: Id, _: Sel, _: Id) callconv(.c) void {
    display_link.wake_any();
}

fn window_resign_key_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    display_link.wake_any();
    keep_composed_in(objc.msg_send(?Id, notif, "object", .{}));
}

fn menu_opened_imp(_: Id, _: Sel, _: Id) callconv(.c) void {
    const NSApp = objc.get_class("NSApplication") orelse return;
    const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
    keep_composed_in(objc.msg_send(?Id, app, "keyWindow", .{}));
}

fn keep_composed_in(window: ?Id) void {
    const root = objc.msg_send(?Id, window orelse return, "contentView", .{}) orelse return;
    if (body_view_of(root)) |body| keep_composed(body);
}

fn window_did_resize_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    display_link.wake_any(); // a link stopped while idle draws the new size, not a stretched frame
    const win = objc.msg_send(Id, notif, "object", .{});
    if (@intFromPtr(win) != 0) recenter_traffic_lights(win);
}

// Occlusion flips need one frame either way: on hide so a view can park its
// scheduled redraws (is_occluded), on reveal so the parked UI catches up. The
// flipped window's own context is armed via its content-view ivar; a global
// edge would race other windows' ticks and could leave this one stale. Strictly
// the ivar, no global fallback: both go stale when a closing window's context is
// freed, and the ivar is the one cleared on close.
fn window_redraw_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    const cb = g_redraw orelse return;
    const win = objc.msg_send(Id, notif, "object", .{});
    if (@intFromPtr(win) == 0) return;
    const root = objc.msg_send(?Id, win, "contentView", .{}) orelse return;
    const body = body_view_of(root) orelse return;
    const ctx = objc.get_ivar(anyopaque, body, CTX_IVAR) orelse return;
    cb(ctx);
}

// The window's content view is the plain root (or glass) view; the body view that
// holds the context ivar is its subview. Reading the ivar off the root finds none.
const ROOT_SUBVIEWS_MAX: NSUInteger = 16;

fn body_view_of(root: Id) ?Id {
    std.debug.assert(@intFromPtr(root) != 0);
    const body_class = g_custom_body_class orelse return null;
    if (objc.msg_send(bool, root, "isKindOfClass:", .{body_class})) return root;
    const subviews = objc.msg_send(?Id, root, "subviews", .{}) orelse return null;
    // AppKit owns this hierarchy, so its size is not ours to assert: the body view is
    // added first, and the search gives up past the bound instead.
    const count = @min(objc.msg_send(NSUInteger, subviews, "count", .{}), ROOT_SUBVIEWS_MAX);
    var i: NSUInteger = 0;
    while (i < count) : (i += 1) {
        const view = objc.msg_send(Id, subviews, "objectAtIndex:", .{i});
        if (objc.msg_send(bool, view, "isKindOfClass:", .{body_class})) return view;
    }
    return null;
}

// Fired when any of our windows is closing; the runtime stops that window's
// render loop so its display link can't keep driving a torn-down surface.
pub const WindowCloseFn = *const fn (ctx: *anyopaque, ns_window: ?*anyopaque) void;
var g_window_close: ?WindowCloseFn = null;
var g_window_close_ctx: ?*anyopaque = null;

pub fn register_window_close(cb: WindowCloseFn, ctx: *anyopaque) void {
    g_window_close = cb;
    g_window_close_ctx = ctx;
}

fn window_will_close_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    const win = objc.msg_send(Id, notif, "object", .{});
    var cv: ?Id = null;
    if (@intFromPtr(win) != 0) {
        if (objc.msg_send(?Id, win, "contentView", .{})) |root| cv = body_view_of(root);
        if (cv) |v| {
            release_editor_if_owned(v);
            ime.release(@intFromPtr(v));
        }
    }
    // The close callback frees the window's render context, but AppKit keeps the
    // window (and delegate) alive until the close finishes - clear the ivar first so
    // a late occlusion notification, or anything the callback triggers, finds none.
    if (cv) |v| objc.set_ivar(v, CTX_IVAR, @as(?*anyopaque, null));
    if (g_window_close) |cb| {
        if (g_window_close_ctx) |ctx| cb(ctx, win);
    }
}

// Drop the editor's owner when the owning window goes away, so a later window's
// hide/show pass doesn't compare against (or reuse) a torn-down view. The shared
// fields keep their create-time retain, so removeFromSuperview unparents without
// freeing them for the next window.
fn release_editor_if_owned(content_view: Id) void {
    const owner = g_field_owner orelse return;
    if (@intFromPtr(owner) != @intFromPtr(content_view)) return;
    if (g_field) |f| objc.msg_send(void, f, "removeFromSuperview", .{});
    if (g_secure_field) |f| objc.msg_send(void, f, "removeFromSuperview", .{});
    g_visible = false;
    g_field_owner = null;
}

fn ensure_window_delegate() ?Id {
    if (g_window_delegate) |d| return d;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = g_window_delegate_class orelse blk: {
        const c = objc.objc_allocateClassPair(
            NSObject,
            "ZigUICustomWindowDelegate",
            0,
        ) orelse return null;
        // AppKit resets standard-button frames on relayout; re-apply after.
        _ = objc.class_addMethod(
            c,
            objc.sel("windowDidResize:"),
            @ptrCast(&window_did_resize_imp),
            "v@:@",
        );
        _ = objc.class_addMethod(
            c,
            objc.sel("windowDidExitFullScreen:"),
            @ptrCast(&window_did_resize_imp),
            "v@:@",
        );
        _ = objc.class_addMethod(
            c,
            objc.sel("windowWillClose:"),
            @ptrCast(&window_will_close_imp),
            "v@:@",
        );
        _ = objc.class_addMethod(
            c,
            objc.sel("windowDidChangeOcclusionState:"),
            @ptrCast(&window_redraw_imp),
            "v@:@",
        );
        // State a view reads each frame without an input event: the screen it is on, and
        // whether it is the key window.
        inline for (.{
            .{ "windowDidChangeScreen:", &window_wake_imp },
            .{ "windowDidResignKey:", &window_resign_key_imp },
            .{ "menuOpened:", &menu_opened_imp },
        }) |m| _ = objc.class_addMethod(c, objc.sel(m[0]), @ptrCast(m[1]), "v@:@");
        // The input method follows the key window, and learns where from a frame.
        _ = objc.class_addMethod(
            c,
            objc.sel("windowDidBecomeKey:"),
            @ptrCast(&window_redraw_imp),
            "v@:@",
        );
        _ = objc.class_addMethod(
            c,
            objc.sel("windowWillReturnFieldEditor:toObject:"),
            @ptrCast(&window_field_editor_imp),
            "@@:@@",
        );
        objc.objc_registerClassPair(c);
        g_window_delegate_class = c;
        break :blk c;
    };
    const obj = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    if (objc.get_class("NSNotificationCenter")) |NSNotificationCenter| {
        const center = objc.msg_send(Id, NSNotificationCenter, "defaultCenter", .{});
        var buf: [64]u8 = undefined;
        const opened = nsstring_from_stack(&buf, "NSMenuDidBeginTrackingNotification");
        const any: ?Id = null;
        const args = .{ obj, objc.sel("menuOpened:"), opened, any };
        objc.msg_send(void, center, "addObserver:selector:name:object:", args);
    }
    g_window_delegate = obj;
    return obj;
}

// The plain field gets an editor whose copy and cut keep a shown secret off the clipboard
// history. The secure field keeps the editor AppKit gives it, which masks and never copies.
fn window_field_editor_imp(_: Id, _: objc.Sel, _: Id, client: ?Id) callconv(.c) ?Id {
    const field = g_field orelse return null;
    const object = client orelse return null;
    if (@intFromPtr(object) != @intFromPtr(field)) return null;
    return ensure_field_editor();
}

fn ensure_field_editor() ?Id {
    if (g_field_editor) |e| return e;
    const NSTextView = objc.get_class("NSTextView") orelse return null;
    const cls = g_field_editor_class orelse blk: {
        const c = objc.objc_allocateClassPair(NSTextView, "ZigUIFieldEditor", 0) orelse
            return null;
        _ = objc.class_addMethod(c, objc.sel("copy:"), @ptrCast(&field_editor_copy_imp), "v@:@");
        _ = objc.class_addMethod(c, objc.sel("cut:"), @ptrCast(&field_editor_cut_imp), "v@:@");
        objc.objc_registerClassPair(c);
        g_field_editor_class = c;
        break :blk c;
    };
    // A plain init gives TextKit 2 (macOS 13+), whose -layout can throw drawing a stale
    // selection (NSTextParagraph locationForCharacterIndex) and abort the app.
    const editor = objc.msg_send(Id, objc.alloc(cls), "initUsingTextLayoutManager:", .{objc.NO});
    std.debug.assert(objc.msg_send(?Id, editor, "textLayoutManager", .{}) == null);
    objc.msg_send(void, editor, "setFieldEditor:", .{objc.YES});
    // A hand-made text view keeps no undo, unlike the editor a window makes for itself.
    objc.msg_send(void, editor, "setAllowsUndo:", .{objc.YES});
    g_field_editor = editor;
    return editor;
}

fn field_editor_copy_imp(self: Id, _: objc.Sel, sender: ?Id) callconv(.c) void {
    if (g_active_secret) return copy_secret_selection(self);
    var super = objc.objc_super{ .receiver = self, .super_class = field_editor_super() };
    objc.msg_send_super(void, &super, "copy:", .{sender});
}

fn field_editor_cut_imp(self: Id, _: objc.Sel, sender: ?Id) callconv(.c) void {
    if (g_active_secret) {
        copy_secret_selection(self);
        objc.msg_send(void, self, "delete:", .{sender});
        return;
    }
    var super = objc.objc_super{ .receiver = self, .super_class = field_editor_super() };
    objc.msg_send_super(void, &super, "cut:", .{sender});
}

fn field_editor_super() objc.Class {
    const cls = g_field_editor_class.?;
    return objc.class_getSuperclass(cls).?;
}

fn copy_secret_selection(editor: Id) void {
    std.debug.assert(g_active_secret);
    std.debug.assert(@intFromPtr(editor) != 0);
    const range = objc.msg_send(NSRange, editor, "selectedRange", .{});
    if (range.length == 0) return;
    const whole = objc.msg_send(Id, editor, "string", .{});
    const part = objc.msg_send(Id, whole, "substringWithRange:", .{range});
    const cstr = objc.msg_send(?[*:0]const u8, part, "UTF8String", .{}) orelse return;
    pasteboard_write_sensitive(std.mem.span(cstr));
}

// The immediate-mode UI draws the box; a real NSTextField (NSSecureTextField for
// a masked password) sits over the focused field's text area so typing lands in
// place. One editor at a time, shared across every input: the caller's field id
// and secure flag drive when the text is re-seeded, so moving between inputs
// swaps cleanly.
var g_field: ?Id = null;
var g_secure_field: ?Id = null;
var g_visible: bool = false;
var g_active_secure: bool = false;
var g_active_id: u32 = 0;
// The field holds a secret, masked or shown (g_active_secure is only the masking).
var g_active_secret: bool = false;
var g_field_editor: ?Id = null;
var g_field_editor_class: ?objc.Class = null;
// The content view that currently hosts the editor. With more than one window
// this is the owner: only that window may move or hide the shared field, so a
// background window can't yank it off the one the user is typing in.
var g_field_owner: ?Id = null;

const NSFocusRingTypeNone: NSUInteger = 1;
const NSLineBreakByClipping: NSUInteger = 2;
const NSNumberFormatterDecimalStyle: NSUInteger = 1;

// Rejecting non-numeric keystrokes is what makes a number input numeric, not the
// steppers. NSTextField asks the formatter to validate each partial edit, so
// letters never land.
var g_int_fmt: ?Id = null;
fn int_formatter() ?Id {
    if (g_int_fmt) |f| return f;
    const NSNumberFormatter = objc.get_class("NSNumberFormatter") orelse return null;
    const f = objc.msg_send(Id, objc.alloc(NSNumberFormatter), "init", .{});
    objc.msg_send(void, f, "setNumberStyle:", .{NSNumberFormatterDecimalStyle});
    objc.msg_send(void, f, "setMaximumFractionDigits:", .{@as(NSUInteger, 0)});
    objc.msg_send(void, f, "setAllowsFloats:", .{objc.NO});
    objc.msg_send(void, f, "setUsesGroupingSeparator:", .{objc.NO});
    g_int_fmt = f;
    return f;
}

// Only one field is first responder at a time, so move the shared singleton to
// the window asking for it instead of keeping a separate editor per window.
fn reparent(f: Id, content_view: Id) void {
    std.debug.assert(@intFromPtr(f) != 0);
    std.debug.assert(@intFromPtr(content_view) != 0);
    const cur = objc.msg_send(?Id, f, "superview", .{});
    if (@intFromPtr(cur) == @intFromPtr(content_view)) return;
    objc.msg_send(void, f, "removeFromSuperview", .{});
    objc.msg_send(void, content_view, "addSubview:", .{f});
}

fn ensure_field(content_view: Id, secure: bool) ?Id {
    if (secure) {
        if (g_secure_field) |f| {
            reparent(f, content_view);
            return f;
        }
    } else {
        if (g_field) |f| {
            reparent(f, content_view);
            return f;
        }
    }
    const cls_name = if (secure) "NSSecureTextField" else "NSTextField";
    const cls = objc.get_class(cls_name) orelse return null;
    const f = objc.msg_send(Id, objc.alloc(cls), "initWithFrame:", .{NSRect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 100, .height = 22 },
    }});
    objc.msg_send(void, f, "setBordered:", .{objc.NO});
    objc.msg_send(void, f, "setBezeled:", .{objc.NO});
    objc.msg_send(void, f, "setDrawsBackground:", .{objc.NO});
    objc.msg_send(void, f, "setEditable:", .{objc.YES});
    objc.msg_send(void, f, "setSelectable:", .{objc.YES});
    objc.msg_send(void, f, "setFocusRingType:", .{NSFocusRingTypeNone});
    // initWithFrame: builds a wrapping cell, so a long value would break onto a second
    // line inside the one-line box; every input here is one line that scrolls with the caret.
    const cell = objc.msg_send(Id, f, "cell", .{});
    std.debug.assert(@intFromPtr(cell) != 0);
    objc.msg_send(void, cell, "setWraps:", .{objc.NO});
    objc.msg_send(void, cell, "setScrollable:", .{objc.YES});
    objc.msg_send(void, cell, "setUsesSingleLineMode:", .{objc.YES});
    objc.msg_send(void, cell, "setLineBreakMode:", .{NSLineBreakByClipping});
    objc.msg_send(void, f, "setHidden:", .{objc.YES});
    if (ensure_field_delegate()) |d| objc.msg_send(void, f, "setDelegate:", .{d});
    objc.msg_send(void, content_view, "addSubview:", .{f});
    if (secure) g_secure_field = f else g_field = f;
    return f;
}

// The line fragment padding of a text field's cell: how far inside its frame its text starts
// and ends.
const FIELD_TEXT_INSET: CGFloat = 2;

// (x,y,w,h) are content-view flipped coords = renderer points. Re-seeds the text
// only when the active field changes (id / secure), so live typing isn't
// clobbered each frame.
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
    std.debug.assert(id != 0); // 0 is the inactive sentinel for g_active_id
    std.debug.assert(@intFromPtr(handle.content_view) != 0);
    // Only the key window may host the shared editor; let a background window's
    // request fall through so it never steals the field from the focused window.
    if (!handle.is_key()) return false;
    const f = ensure_field(handle.content_view, secure) orelse return false;
    g_active_secret = password;
    // The field's cell starts its text FIELD_TEXT_INSET in from its frame, so the frame
    // starts that much before `x`: the editor's text is then where the kit draws the idle text.
    objc.msg_send(void, f, "setFrame:", .{NSRect{
        .origin = .{ .x = x - FIELD_TEXT_INSET, .y = y },
        .size = .{ .width = w + FIELD_TEXT_INSET * 2, .height = h },
    }});
    const owner_moved = g_field_owner == null or
        @intFromPtr(g_field_owner.?) != @intFromPtr(handle.content_view);
    if (!g_visible or g_active_secure != secure or g_active_id != id or owner_moved) {
        // The same field with only its masking flipped (the show-password button): the person
        // is in the middle of typing it, so the text is the other field's live one, not the
        // app's copy of a frame ago, and the caret goes back to its end.
        const flipped = g_visible and g_active_id == id and !owner_moved;
        // Font + colour stay constant while a field is focused, so resolve and
        // apply them only on (re)seed - colorWithRed: allocs an NSColor per call,
        // which on the per-frame path would be pure waste.
        if (objc.get_class("NSFont")) |NSFont| {
            const fs = @as(CGFloat, font_size);
            const font = objc.msg_send(Id, NSFont, "systemFontOfSize:", .{fs});
            objc.msg_send(void, f, "setFont:", .{font});
        }
        if (objc.get_class("NSColor")) |NSColor| {
            const col = objc.msg_send(Id, NSColor, "colorWithRed:green:blue:alpha:", .{
                @as(CGFloat, color.r),
                @as(CGFloat, color.g),
                @as(CGFloat, color.b),
                @as(CGFloat, color.a),
            });
            objc.msg_send(void, f, "setTextColor:", .{col});
        }
        if (g_active_secure != secure) {
            const other = if (secure) g_field else g_secure_field;
            if (other) |o| objc.msg_send(void, o, "setHidden:", .{objc.YES});
        }
        // Plain field is shared by text + numeric inputs; (un)set the formatter
        // per focus so only the number field rejects letters.
        if (!secure) {
            const formatter = if (numeric) int_formatter() else @as(?Id, null);
            objc.msg_send(void, f, "setFormatter:", .{formatter});
        }
        const live: ?Id = if (flipped) blk: {
            const other = (if (secure) g_field else g_secure_field) orelse break :blk null;
            break :blk objc.msg_send(?Id, other, "stringValue", .{});
        } else null;
        var buf: [MAX_NSSTRING_BYTES]u8 = undefined;
        const text = live orelse nsstring_from_stack(&buf, initial);
        objc.msg_send(void, f, "setStringValue:", .{text});
        objc.msg_send(void, f, "setHidden:", .{objc.NO});
        // Becoming first responder selects the whole text: right for a field just reached,
        // where typing replaces, and wrong mid-typing, where the next key would wipe it.
        objc.msg_send(void, handle.window, "makeFirstResponder:", .{f});
        if (flipped) {
            if (objc.msg_send(?Id, f, "currentEditor", .{})) |editor| {
                const len = objc.msg_send(objc.NSUInteger, text, "length", .{});
                const end = NSRange{ .location = len, .length = 0 };
                objc.msg_send(void, editor, "setSelectedRange:", .{end});
            }
        } else if (field_reach.take(id)) |at| {
            // The app gave this field back and asked for its caret where it was.
            if (objc.msg_send(?Id, f, "currentEditor", .{})) |editor| {
                const units = NSUTF16.units_of(initial[0..field_reach.char_start(initial, at)]);
                const len = objc.msg_send(objc.NSUInteger, text, "length", .{});
                const caret = NSRange{ .location = @min(units, len), .length = 0 };
                objc.msg_send(void, editor, "setSelectedRange:", .{caret});
            }
        }
        g_visible = true;
        g_active_secure = secure;
        g_active_id = id;
        g_field_owner = handle.content_view;
        // setStringValue: above reset the storage to the plain text color; force the
        // next color_text_field to reapply the token colors + mono font.
        g_recolor_hash = 0;
        g_kept_sel = .{ .location = 0, .length = 0 }; // never the last field's caret
    }
    keep_editing(handle.window, f);
    return true;
}

// The caret of the field being edited, as of the last frame it was.
var g_kept_sel: NSRange = .{ .location = 0, .length = 0 };

// Anything that ends the editing while the app still has this field focused (the canvas no
// longer takes first responder from it, but another path might) gets the editor back, caret and
// colours too.
fn keep_editing(window: Id, f: Id) void {
    std.debug.assert(@intFromPtr(window) != 0);
    std.debug.assert(@intFromPtr(f) != 0);
    if (objc.msg_send(?Id, f, "currentEditor", .{})) |editor| {
        g_kept_sel = objc.msg_send(NSRange, editor, "selectedRange", .{});
        return;
    }
    objc.msg_send(void, window, "makeFirstResponder:", .{f});
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return;
    const str = objc.msg_send(Id, editor, "string", .{});
    const n = objc.msg_send(objc.NSUInteger, str, "length", .{});
    const at = @min(g_kept_sel.location, n);
    const sel = NSRange{ .location = at, .length = @min(g_kept_sel.length, n - at) };
    objc.msg_send(void, editor, "setSelectedRange:", .{sel});
    g_recolor_hash = 0; // becoming the editor again restyled the text plain
}

pub fn hide_text_field(handle: CustomShellHandle) void {
    if (!g_visible) return;
    // Only the owning window may hide the editor, so a background window's hide
    // pass can't pull the field off the window the user is typing in.
    if (g_field_owner) |o| {
        if (@intFromPtr(o) != @intFromPtr(handle.content_view)) return;
    }
    if (g_field) |f| objc.msg_send(void, f, "setHidden:", .{objc.YES});
    if (g_secure_field) |f| objc.msg_send(void, f, "setHidden:", .{objc.YES});
    g_visible = false;
    g_field_owner = null;
    // The canvas would not take first responder while the field was up, so it takes it back
    // here; keys would otherwise go on to the hidden field.
    _ = objc.msg_send(bool, handle.window, "makeFirstResponder:", .{handle.content_view});
}

pub fn text_field_value(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const f = (if (g_active_secure) g_secure_field else g_field) orelse return "";
    const s = objc.msg_send(Id, f, "stringValue", .{});
    const cstr = objc.msg_send([*:0]const u8, s, "UTF8String", .{});
    var i: usize = 0;
    while (i < buf.len and cstr[i] != 0) : (i += 1) buf[i] = cstr[i];
    return buf[0..i];
}

const NSRange = extern struct { location: objc.NSUInteger, length: objc.NSUInteger };

const NSUTF16 = struct {
    // AppKit reports caret/selection offsets in UTF-16 code units; the kit works in
    // UTF-8 bytes. A 4-byte codepoint is one surrogate pair (2 units), otherwise 1.
    fn units_of(bytes: []const u8) NSUInteger {
        var units: NSUInteger = 0;
        var i: usize = 0;
        while (i < bytes.len) {
            const step = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
            std.debug.assert(step >= 1); // guarantees progress, so the loop is bounded by bytes.len
            std.debug.assert(step <= 4);
            if (i + step > bytes.len) break;
            units += if (step == 4) 2 else 1;
            i += step;
        }
        return units;
    }

    // The byte offset in `bytes` at `target` UTF-16 units in (clamped to the end).
    fn byte_at(bytes: []const u8, target: NSUInteger) usize {
        var units: NSUInteger = 0;
        var i: usize = 0;
        while (i < bytes.len and units < target) {
            const step = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
            std.debug.assert(step >= 1); // guarantees progress, so the loop is bounded by bytes.len
            std.debug.assert(step <= 4);
            if (i + step > bytes.len) break;
            units += if (step == 4) 2 else 1;
            i += step;
        }
        return i;
    }
};

// A completion popup drives the focused field with Up/Down while open; the field forwards
// them (plus the always-forwarded Enter, Escape, Tab and Shift+Tab) as specials the app
// polls once.
pub const FieldKey = enum { enter, shift_enter, escape, up, down, tab, shift_tab };
var g_field_special: ?FieldKey = null;
var g_field_intercept: bool = false;
var g_field_delegate: ?Id = null;
var g_field_delegate_class: ?Class = null;

pub fn text_field_special() ?FieldKey {
    defer g_field_special = null;
    return g_field_special;
}

pub fn set_field_intercept(on: bool) void {
    g_field_intercept = on;
}

// The field editor calls this for command keys (arrows, Tab, Enter, Escape), never for
// plain character input, so recording a special here is off the typing hot path. Return
// YES to swallow the key so the single-line editor does not act on it (the app does).
fn field_do_command_imp(_: Id, _: Sel, control: Id, _: Id, command: Sel) callconv(.c) bool {
    std.debug.assert(@intFromPtr(command) != 0);
    const dropped = command == objc.sel("noop:");
    const taken = field_command(command) or (dropped and forward_shortcut(control));
    // The app reads the key on its next frame, and a focused field does not redraw every
    // frame: wake its window now, or the key waits for the backstop and a fast repeat is lost.
    if (taken) wake_field_window(control);
    return taken;
}

// A Cmd or Ctrl key the field editor has no use for comes here as noop: and stops, where the
// canvas would have taken it as a shortcut (Cmd+Enter to send). Hand it to the canvas.
fn forward_shortcut(control: Id) bool {
    std.debug.assert(@intFromPtr(control) != 0);
    const NSApp = objc.get_class("NSApplication") orelse return false;
    const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
    const event = objc.msg_send(?Id, app, "currentEvent", .{}) orelse return false;
    const canvas = objc.msg_send(?Id, control, "superview", .{}) orelse return false;
    // An input method can send its noop: after the key that caused it; the event then is another.
    if (objc.msg_send(?Id, control, "currentEditor", .{})) |ed| {
        if (objc.msg_send(objc.BOOL, ed, "hasMarkedText", .{}) != objc.NO) return false;
    }
    std.debug.assert(@intFromPtr(canvas) != @intFromPtr(control));
    return forward_shortcut_event(canvas, event);
}

const NS_EVENT_KEY_DOWN: NSUInteger = 10;

fn forward_shortcut_event(canvas: Id, event: Id) bool {
    std.debug.assert(@intFromPtr(canvas) != 0);
    std.debug.assert(@intFromPtr(event) != 0);
    const kind = objc.msg_send(NSUInteger, event, "type", .{});
    const flags: NSUInteger = objc.msg_send(NSUInteger, event, "modifierFlags", .{});
    if (!is_shortcut(kind, flags)) return false;
    custom_body_key_down_imp(canvas, objc.sel("keyDown:"), event);
    return true;
}

fn is_shortcut(kind: NSUInteger, flags: NSUInteger) bool {
    std.debug.assert(kind < 64);
    std.debug.assert(MOD_COMMAND & MOD_CONTROL == 0);
    return kind == NS_EVENT_KEY_DOWN and flags & (MOD_COMMAND | MOD_CONTROL) != 0;
}

fn field_command(command: Sel) bool {
    std.debug.assert(@intFromPtr(command) != 0);
    std.debug.assert(g_field_delegate != null);
    if (g_field_intercept) {
        if (command == objc.sel("moveUp:")) {
            g_field_special = .up;
            return true;
        }
        if (command == objc.sel("moveDown:")) {
            g_field_special = .down;
            return true;
        }
    }
    // Tab is the app's: to move on to the next field, or to pick from an open popup.
    if (command == objc.sel("insertTab:")) {
        g_field_special = .tab;
        return true;
    }
    if (command == objc.sel("insertBacktab:")) {
        g_field_special = .shift_tab;
        return true;
    }
    if (command == objc.sel("insertNewline:")) {
        g_field_special = if (current_shift_down()) .shift_enter else .enter;
        return true;
    }
    if (command == objc.sel("cancelOperation:")) {
        g_field_special = .escape;
        return true;
    }
    return false;
}

fn field_changed_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(notif) != 0);
    const field = objc.msg_send(?Id, notif, "object", .{}) orelse return;
    keep_field_room(field);
    wake_field_window(field);
}

// What a kit field holds, in bytes of UTF-8 (the kit's TextField.buf).
const FIELD_BYTES: NSUInteger = @import("../../field_size.zig").BYTES;
const HOLD_STEPS = 64;

// After an edit: when the text no longer fits a field as UTF-8, what was just typed or pasted
// (the characters before the caret) is taken out again, so the field never shows text the app
// cannot hold. A unit of the text is at most three bytes, so taking a third of the excess in
// units never takes more than the excess; the last steps go a character at a time.
fn keep_field_room(field: Id) void {
    std.debug.assert(@intFromPtr(field) != 0);
    const editor = objc.msg_send(?Id, field, "currentEditor", .{}) orelse return;
    // A composition in progress is the input method's text: it is held once it is committed.
    if (objc.msg_send(bool, editor, "hasMarkedText", .{})) return;
    const NSString = objc.get_class("NSString") orelse return;
    const nothing = objc.msg_send(Id, NSString, "string", .{});
    var took = false;
    var step: u32 = 0;
    while (step < HOLD_STEPS) : (step += 1) {
        const text = objc.msg_send(Id, editor, "string", .{});
        const encoding = NSUTF8StringEncoding;
        const bytes = objc.msg_send(NSUInteger, text, "lengthOfBytesUsingEncoding:", .{encoding});
        if (bytes <= FIELD_BYTES) break;
        const sel: NSRange = objc.msg_send(NSRange, editor, "selectedRange", .{});
        const caret = sel.location + sel.length;
        if (caret == 0) break; // nothing before the caret to take back
        const want = @min(caret, @max(1, (bytes - FIELD_BYTES) / 3));
        const rough = NSRange{ .location = caret - want, .length = want };
        const whole_sel = "rangeOfComposedCharacterSequencesForRange:";
        const whole: NSRange = objc.msg_send(NSRange, text, whole_sel, .{rough});
        if (whole.length == 0) break;
        objc.msg_send(void, editor, "replaceCharactersInRange:withString:", .{ whole, nothing });
        const at = NSRange{ .location = whole.location, .length = 0 };
        objc.msg_send(void, editor, "setSelectedRange:", .{at});
        took = true;
    }
    if (!took) return;
    // The steps recorded for undo describe the text before it was cut: an undo of the paste
    // would act on a range the text no longer has.
    const undo = objc.msg_send(?Id, editor, "undoManager", .{}) orelse return;
    objc.msg_send(void, undo, "removeAllActions", .{});
}

// One frame for the window the field sits in, through the body view it was added to: that
// view holds the window's context (the window's contentView is its root, without the ivar),
// so another window's tick is not disturbed.
fn wake_field_window(field: Id) void {
    std.debug.assert(@intFromPtr(field) != 0);
    const cb = g_redraw orelse return;
    const body = objc.msg_send(?Id, field, "superview", .{}) orelse return;
    const ctx = objc.get_ivar(anyopaque, body, CTX_IVAR) orelse return;
    std.debug.assert(@intFromPtr(ctx) != 0);
    cb(ctx);
}

fn ensure_field_delegate() ?Id {
    if (g_field_delegate) |d| return d;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = g_field_delegate_class orelse blk: {
        const c = objc.objc_allocateClassPair(NSObject, "ZigUIFieldDelegate", 0) orelse return null;
        _ = objc.class_addMethod(
            c,
            objc.sel("control:textView:doCommandBySelector:"),
            @ptrCast(&field_do_command_imp),
            "B@:@@:",
        );
        // An edit wakes the field's window: the kit reads the field only on a frame, and a
        // focused field polls it at a low rate instead of redrawing at full rate.
        const changed = objc.sel("controlTextDidChange:");
        _ = objc.class_addMethod(c, changed, @ptrCast(&field_changed_imp), "v@:@");
        const moved = objc.sel("zigui_fieldSelectionChanged:");
        _ = objc.class_addMethod(c, moved, @ptrCast(&field_selection_changed_imp), "v@:@");
        objc.objc_registerClassPair(c);
        g_field_delegate_class = c;
        break :blk c;
    };
    const obj = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    std.debug.assert(@intFromPtr(obj) != 0);
    observe_field_selection(obj);
    g_field_delegate = obj;
    return obj;
}

// A caret moved by keys or a click changes no text, so controlTextDidChange: misses it; the
// field editor's selection notification catches it, and the focused field needs no poll.
fn observe_field_selection(delegate: Id) void {
    std.debug.assert(@intFromPtr(delegate) != 0);
    const NSNotificationCenter = objc.get_class("NSNotificationCenter") orelse return;
    const center = objc.msg_send(Id, NSNotificationCenter, "defaultCenter", .{});
    var buf: [48]u8 = undefined;
    const name = nsstring_from_stack(&buf, "NSTextViewDidChangeSelectionNotification");
    const selector = objc.sel("zigui_fieldSelectionChanged:");
    objc.msg_send(void, center, "addObserver:selector:name:object:", .{
        delegate,
        selector,
        name,
        @as(?Id, null),
    });
}

fn field_selection_changed_imp(_: Id, _: Sel, notif: Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(notif) != 0);
    const text_view = objc.msg_send(?Id, notif, "object", .{}) orelse return;
    const fields = [_]?Id{ g_field, g_secure_field };
    for (fields) |maybe| {
        const f = maybe orelse continue;
        const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse continue;
        if (editor == text_view) return wake_field_window(f);
    }
}

pub fn text_field_caret() usize {
    const f = (if (g_active_secure) g_secure_field else g_field) orelse return 0;
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return 0;
    const sel_range: NSRange = objc.msg_send(NSRange, editor, "selectedRange", .{});
    const caret_u16 = sel_range.location + sel_range.length;
    var buf: [MAX_NSSTRING_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // may hold a password
    const value = text_field_value(&buf);
    const off = NSUTF16.byte_at(value, caret_u16);
    std.debug.assert(off <= value.len);
    return off;
}

// The caret's window-abs rect (renderer points, top-left origin) for anchoring a popup.
// firstRectForCharacterRange: is in screen coords; convert through the window into the
// flipped content view, whose coordinate system is renderer points.
pub fn text_field_caret_rect() ?[4]f32 {
    const f = (if (g_active_secure) g_secure_field else g_field) orelse return null;
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return null;
    const win = objc.msg_send(?Id, f, "window", .{}) orelse return null;
    const cv = objc.msg_send(?Id, f, "superview", .{}) orelse return null;
    const sel_range: NSRange = objc.msg_send(NSRange, editor, "selectedRange", .{});
    const caret = NSRange{ .location = sel_range.location + sel_range.length, .length = 0 };
    const screen: NSRect = objc.msg_send(
        NSRect,
        editor,
        "firstRectForCharacterRange:actualRange:",
        .{ caret, @as(?*NSRange, null) },
    );
    const in_win: NSRect = objc.msg_send(NSRect, win, "convertRectFromScreen:", .{screen});
    const in_cv: NSRect = objc.msg_send(
        NSRect,
        cv,
        "convertRect:fromView:",
        .{ in_win, @as(?Id, null) },
    );
    std.debug.assert(in_cv.size.height >= 0);
    return .{
        @floatCast(in_cv.origin.x),
        @floatCast(in_cv.origin.y),
        1.5, // caret thickness, matching the overlay backend's published width
        @floatCast(in_cv.size.height),
    };
}

// Replace bytes [a, b) of the focused field with `text` and drop the caret after it
// (accepting a completion). Byte offsets cross into the field editor as UTF-16 ranges.
pub fn text_field_replace(a: usize, b: usize, text: []const u8) void {
    const f = (if (g_active_secure) g_secure_field else g_field) orelse return;
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return;
    // text_field_value caps at MAX_NSSTRING_BYTES; the kit's completion field is far
    // shorter, so a and b always land inside the copied prefix.
    var buf: [MAX_NSSTRING_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf); // may hold a password
    const value = text_field_value(&buf);
    const lo = @min(a, value.len);
    const hi = @min(@max(b, lo), value.len);
    std.debug.assert(lo <= hi);
    std.debug.assert(hi <= value.len);
    const u16_lo = NSUTF16.units_of(value[0..lo]);
    const u16_hi = NSUTF16.units_of(value[0..hi]);
    const range = NSRange{ .location = u16_lo, .length = u16_hi - u16_lo };
    objc.msg_send(void, editor, "setSelectedRange:", .{range});
    var ns: [MAX_NSSTRING_BYTES]u8 = undefined;
    objc.msg_send(void, editor, "insertText:", .{nsstring_from_stack(&ns, text)});
}

// Hash of the last text+color applied by color_text_field; its dirty gate. Reset to
// 0 on every show_text_field (re)seed so a newly seeded field always recolors.
var g_recolor_hash: u64 = 0;

// Live per-token coloring for the focused (non-secure) native editor: recolors the
// field editor's textStorage each frame and applies a mono font, so a single-line
// input highlights its {{var}} tokens while the user types (the NSTextField draws
// the text itself, so the kit's overlay path can't reach it). Everything allocated
// here is autoreleased and drained by a per-frame pool, so nothing is cached across
// frames (a cached NSColor/NSFont without an explicit retain would be a UAF).
pub fn color_text_field(
    value: []const u8,
    spans: []const types.FieldSpan,
    base: types.Rgba,
    font: ?[]const u8,
    font_size: f32,
) void {
    std.debug.assert(font_size > 0);
    if (g_active_secure) return; // never color masked plaintext
    // A field with a face of its own (a mono URL) restyles with no tokens too, or its
    // text falls back to the seed's system face as soon as it holds none.
    if (spans.len == 0 and font == null) return;
    // Dirty gate: recolor only when the text changed. Mutating textStorage every
    // frame restarts NSTextView's caret-blink timer, so an idle field's caret would
    // never blink; skipping unchanged frames lets the native blink run. Reset to 0
    // on every (re)seed (show_text_field) so a freshly seeded field always recolors.
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(value);
    hasher.update(std.mem.asBytes(&base));
    const h = hasher.final();
    if (h == g_recolor_hash) return;
    const f = g_field orelse return;
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return;
    // During IME / dead-key composition the field editor holds provisional marked
    // text our byte-offset spans don't describe; mutating it corrupts the compose.
    if (objc.msg_send(objc.BOOL, editor, "hasMarkedText", .{}) != objc.NO) return;
    const storage = objc.msg_send(?Id, editor, "textStorage", .{}) orelse return;
    const len = objc.msg_send(objc.NSUInteger, storage, "length", .{});
    if (len == 0) return;
    const NSColor = objc.get_class("NSColor") orelse return;

    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);

    // Attribute-name keys = the underlying string values of the
    // NSForegroundColorAttributeName / NSFontAttributeName constants (the working
    // pattern in status_bar.zig, rather than linking the AppKit globals).
    var ck: [8]u8 = undefined;
    const key_color = nsstring_from_stack(&ck, "NSColor");
    var fk: [8]u8 = undefined;
    const key_font = nsstring_from_stack(&fk, "NSFont");

    objc.msg_send(void, storage, "beginEditing", .{});

    // Reset the whole run to the base color (+ mono font) first, so a color from a
    // now-deleted or retyped token can't linger.
    const full = NSRange{ .location = 0, .length = len };
    objc.msg_send(void, storage, "addAttribute:value:range:", .{ key_color, ns_color(NSColor, base), full });
    if (mono_font(font, font_size)) |mf|
        objc.msg_send(void, storage, "addAttribute:value:range:", .{ key_font, mf, full });

    for (spans) |sp| {
        const b0 = @min(@as(usize, sp.start), value.len);
        const b1 = @min(@as(usize, sp.end), value.len);
        if (b1 <= b0) continue;
        // Offsets are UTF-8 bytes; NSTextStorage ranges are UTF-16 code units. Map,
        // and drop a range that falls outside the live text so addAttribute can't
        // raise NSRangeException (which would abort - Zig has no @catch for it).
        const lo = utf16_units(value[0..b0]);
        const hi = utf16_units(value[0..b1]);
        if (lo >= len or hi <= lo) continue;
        const rng = NSRange{ .location = lo, .length = @min(hi, len) - lo };
        objc.msg_send(void, storage, "addAttribute:value:range:", .{ key_color, ns_color(NSColor, sp.color), rng });
    }

    objc.msg_send(void, storage, "endEditing", .{});
    g_recolor_hash = h; // colored this text; skip until it changes so the caret blinks
}

fn ns_color(NSColor: objc.Class, c: types.Rgba) Id {
    return objc.msg_send(Id, NSColor, "colorWithSRGBRed:green:blue:alpha:", .{
        @as(CGFloat, c.r), @as(CGFloat, c.g), @as(CGFloat, c.b), @as(CGFloat, c.a),
    });
}

// A mono NSFont for `font` family; falls back to the system monospaced face, then
// the plain system face. Autoreleased - the caller's frame pool drains it.
fn mono_font(font: ?[]const u8, size: f32) ?Id {
    const NSFont = objc.get_class("NSFont") orelse return null;
    const fs = @as(CGFloat, size);
    if (font) |fam| {
        var buf: [MAX_NSSTRING_BYTES]u8 = undefined;
        const name = nsstring_from_stack(&buf, fam);
        if (objc.msg_send(?Id, NSFont, "fontWithName:size:", .{ name, fs })) |face| return face;
    }
    if (objc.msg_send(?Id, NSFont, "monospacedSystemFontOfSize:weight:", .{ fs, @as(CGFloat, 0) })) |m| return m;
    return objc.msg_send(?Id, NSFont, "systemFontOfSize:", .{fs});
}

// UTF-16 code-unit count of a UTF-8 slice (an astral codepoint is a surrogate pair).
fn utf16_units(s: []const u8) objc.NSUInteger {
    var n: objc.NSUInteger = 0;
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        const step: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
        n += if (step == 4) 2 else 1;
        i += step;
    }
    return n;
}

// Accept Finder drags on the body view. The modern file-URL UTI plus the legacy
// filenames type, so drags from older apps register too; both read back as NSURL
// through readObjectsForClasses.
fn register_file_drop(view: Id) void {
    const NSArray = objc.get_class("NSArray") orelse return;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const drag_types = [2]Id{
        nsstring_from_stack(&b1, "public.file-url"),
        nsstring_from_stack(&b2, "NSFilenamesPboardType"),
    };
    const arr = objc.msg_send(Id, NSArray, "arrayWithObjects:count:", .{
        @as([*]const Id, &drag_types), @as(NSUInteger, drag_types.len),
    });
    objc.msg_send(void, view, "registerForDraggedTypes:", .{arr});
}

fn nsstring_from_stack(buf: []u8, s: []const u8) Id {
    std.debug.assert(buf.len > 0); // buf.len - 1 below underflows on an empty buffer
    const NSString = objc.get_class("NSString") orelse unreachable;
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    const cstr_ptr: [*:0]const u8 = @ptrCast(buf.ptr);
    return objc.msg_send(Id, NSString, "stringWithUTF8String:", .{cstr_ptr});
}

// UTI for plain UTF-8 text (NSPasteboardTypeString). Built once as an NSString
// and cached; the read/write calls want an NSString type.
const PASTEBOARD_TYPE = "public.utf8-plain-text";
const PASTEBOARD_PNG_TYPE = "public.png";
const PASTEBOARD_TIFF_TYPE = "public.tiff";
const png_file = @import("../../image/png.zig");
var g_pb_type: ?Id = null;
var g_pb_png_type: ?Id = null;
var g_pb_tiff_type: ?Id = null;

fn cached_pb_type(slot: *?Id, name: [*:0]const u8) Id {
    if (slot.*) |t| return t;
    const NSString = objc.get_class("NSString") orelse unreachable;
    const t = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{name});
    std.debug.assert(@intFromPtr(t) != 0);
    // Retain so it survives past the autorelease pool of this call.
    _ = objc.msg_send(Id, t, "retain", .{});
    slot.* = t;
    return t;
}

fn pasteboard_type() Id {
    return cached_pb_type(&g_pb_type, PASTEBOARD_TYPE);
}

fn pasteboard_png_type() Id {
    return cached_pb_type(&g_pb_png_type, PASTEBOARD_PNG_TYPE);
}

fn pasteboard_tiff_type() Id {
    return cached_pb_type(&g_pb_tiff_type, PASTEBOARD_TIFF_TYPE);
}

// A test writes to a pasteboard of its own, never the person's clipboard.
var g_test_pasteboard: ?Id = null;

fn general_pasteboard() ?Id {
    if (@import("builtin").is_test) {
        if (g_test_pasteboard) |pb| return pb;
    }
    const NSPasteboard = objc.get_class("NSPasteboard") orelse return null;
    const pb = objc.msg_send(Id, NSPasteboard, "generalPasteboard", .{});
    return if (@intFromPtr(pb) == 0) null else pb;
}

// The UTF8String pointer is an inner pointer valid only until the autorelease
// pool drains, so the bytes are copied out immediately.
pub fn pasteboard_read_into(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const pb = general_pasteboard() orelse return "";
    const s = objc.msg_send(Id, pb, "stringForType:", .{pasteboard_type()});
    if (@intFromPtr(s) == 0) return "";
    const cstr = objc.msg_send([*:0]const u8, s, "UTF8String", .{});
    var i: usize = 0;
    while (i < buf.len and cstr[i] != 0) : (i += 1) buf[i] = cstr[i];
    return buf[0..i];
}

const NSUTF8StringEncoding: NSUInteger = 4;

// clearContents first, else other representations linger and a rich-text target
// pastes stale data. stringWithBytes:length:encoding: takes the slice directly
// (no NUL, no stack copy, no length cap) so a large body isn't truncated or cut
// mid-codepoint.
pub fn pasteboard_write_string(text: []const u8) void {
    const pb = general_pasteboard() orelse return;
    const NSString = objc.get_class("NSString") orelse return;
    const ns = objc.msg_send(Id, NSString, "stringWithBytes:length:encoding:", .{
        @as(?*const anyopaque, text.ptr), @as(NSUInteger, text.len), NSUTF8StringEncoding,
    });
    if (@intFromPtr(ns) == 0) return; // invalid UTF-8 -> leave the clipboard alone
    _ = objc.msg_send(NSInteger, pb, "clearContents", .{});
    _ = objc.msg_send(bool, pb, "setString:forType:", .{ ns, pasteboard_type() });
    // Mark this write so the next poll does not report it as an external change.
    g_pb_own = objc.msg_send(NSInteger, pb, "changeCount", .{});
}

// Current-host-only keeps the text off Universal Clipboard; the nspasteboard.org markers tell
// clipboard managers and history tools not to record it.
pub fn pasteboard_write_sensitive(text: []const u8) void {
    std.debug.assert(text.len <= std.math.maxInt(NSUInteger));
    const pb = general_pasteboard() orelse return;
    const before: NSInteger = objc.msg_send(NSInteger, pb, "changeCount", .{});
    const NSString = objc.get_class("NSString") orelse return;
    const NSData = objc.get_class("NSData") orelse return;
    const ns = objc.msg_send(Id, NSString, "stringWithBytes:length:encoding:", .{
        @as(?*const anyopaque, text.ptr), @as(NSUInteger, text.len), NSUTF8StringEncoding,
    });
    if (@intFromPtr(ns) == 0) return;
    const current_host_only: NSUInteger = 1;
    _ = objc.msg_send(NSInteger, pb, "prepareForNewContentsWithOptions:", .{current_host_only});
    _ = objc.msg_send(bool, pb, "setString:forType:", .{ ns, pasteboard_type() });
    const empty = objc.msg_send(Id, NSData, "data", .{});
    const markers = [_][*:0]const u8{
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
    };
    for (markers) |marker| {
        const kind = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{marker});
        _ = objc.msg_send(bool, pb, "setData:forType:", .{ empty, kind });
    }
    g_pb_own = objc.msg_send(NSInteger, pb, "changeCount", .{});
    std.debug.assert(g_pb_own > before);
}

pub fn pasteboard_has_image() bool {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const pb = general_pasteboard() orelse return false;
    const NSArray = objc.get_class("NSArray") orelse return false;
    const kinds = [_]Id{ pasteboard_png_type(), pasteboard_tiff_type() };
    const wanted = objc.msg_send(Id, NSArray, "arrayWithObjects:count:", .{
        @as([*]const Id, &kinds), @as(NSUInteger, kinds.len),
    });
    std.debug.assert(@intFromPtr(wanted) != 0);
    return objc.msg_send(?Id, pb, "availableTypeFromArray:", .{wanted}) != null;
}

pub fn pasteboard_read_image(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const pb = general_pasteboard() orelse return "";
    const data = objc.msg_send(?Id, pb, "dataForType:", .{pasteboard_png_type()}) orelse
        tiff_as_png(pb) orelse return "";
    const len: usize = objc.msg_send(NSUInteger, data, "length", .{});
    if (len > buf.len) return "";
    const bytes = objc.msg_send(?[*]const u8, data, "bytes", .{}) orelse return "";
    @memcpy(buf[0..len], bytes[0..len]);
    return buf[0..len];
}

// Many apps copy an image as TIFF alone.
fn tiff_as_png(pb: Id) ?Id {
    std.debug.assert(@intFromPtr(pb) != 0);
    const tiff = objc.msg_send(?Id, pb, "dataForType:", .{pasteboard_tiff_type()}) orelse
        return null;
    const NSBitmapImageRep = objc.get_class("NSBitmapImageRep") orelse return null;
    const NSDictionary = objc.get_class("NSDictionary") orelse return null;
    const rep = objc.msg_send(?Id, NSBitmapImageRep, "imageRepWithData:", .{tiff}) orelse
        return null;
    // Checked before anything is unpacked: a small TIFF can claim gigabytes.
    const width = objc.msg_send(NSInteger, rep, "pixelsWide", .{});
    const height = objc.msg_send(NSInteger, rep, "pixelsHigh", .{});
    if (width <= 0 or height <= 0 or !png_file.fits(@abs(width), @abs(height))) return null;
    const png_kind: NSUInteger = 4; // NSBitmapImageFileTypePNG
    const no_options = objc.msg_send(Id, NSDictionary, "dictionary", .{});
    return objc.msg_send(?Id, rep, "representationUsingType:properties:", .{
        png_kind, no_options,
    });
}

pub fn pasteboard_write_image(png: []const u8) bool {
    std.debug.assert(png.len > 0);
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const pb = general_pasteboard() orelse return false;
    const NSData = objc.get_class("NSData") orelse return false;
    const data = objc.msg_send(?Id, NSData, "dataWithBytes:length:", .{
        @as(?*const anyopaque, png.ptr), @as(NSUInteger, png.len),
    }) orelse return false;
    _ = objc.msg_send(NSInteger, pb, "clearContents", .{});
    const taken = objc.msg_send(bool, pb, "setData:forType:", .{ data, pasteboard_png_type() });
    // Clearing alone changed the clipboard, so this counts as the app's own write either way.
    g_pb_own = objc.msg_send(NSInteger, pb, "changeCount", .{});
    std.debug.assert(g_pb_own > 0);
    return taken;
}

// macOS has no clipboard-change event, only NSPasteboard.changeCount, so the app
// polls. These track the last count seen and the count after our own last write.
// One pasteboard serves the whole process, so this state is application-scoped,
// not per-window.
var g_pb_last_seen: NSInteger = 0;
var g_pb_own: NSInteger = 0;
var g_pb_primed: bool = false;

// True once each time the clipboard changes from outside this app. The first call
// only baselines (no spurious event for whatever was already on the clipboard); our
// own writes are recognised via g_pb_own and never reported. Edge-triggered: the
// call that sees a change consumes it, so with several windows poll it from one
// place rather than each window's frame, or only the first to poll learns of it.
pub fn clipboard_changed_external() bool {
    const pb = general_pasteboard() orelse return false;
    const c: NSInteger = objc.msg_send(NSInteger, pb, "changeCount", .{});
    std.debug.assert(c >= g_pb_last_seen); // changeCount only ever increases
    if (!g_pb_primed) {
        g_pb_primed = true;
        g_pb_last_seen = c;
        return false;
    }
    if (c == g_pb_last_seen) return false;
    g_pb_last_seen = c;
    return c != g_pb_own;
}

// The mouse dispatch carries no modifier flags, so a shift-click reads live
// state here. Polling +[NSEvent modifierFlags] (not a per-event field) is fine:
// if Shift releases between dispatch and this read it degrades to a plain click,
// which is harmless.
pub fn current_shift_down() bool {
    const NSEvent = objc.get_class("NSEvent") orelse return false;
    const flags: NSUInteger = objc.msg_send(NSUInteger, NSEvent, "modifierFlags", .{});
    return (flags & MOD_SHIFT) != 0;
}

pub fn open(opts: types.NativeShellOptions) Error!CustomShellHandle {
    std.debug.assert(opts.width > 0);
    std.debug.assert(opts.height > 0);

    const NSWindow = objc.get_class("NSWindow") orelse return Error.NoNSWindowClass;
    const NSView = objc.get_class("NSView") orelse return Error.NoNSViewClass;
    const NSVisualEffectView = objc.get_class("NSVisualEffectView") orelse
        return Error.NoNSViewClass;
    const CAMetalLayer = objc.get_class("CAMetalLayer") orelse return Error.NoCAMetalLayerClass;
    const NSColor = objc.get_class("NSColor") orelse return Error.NoNSWindowClass;

    const window_alloc = objc.alloc(NSWindow);
    const frame: NSRect = .{
        .origin = .{ .x = 100, .y = 100 },
        .size = .{ .width = opts.width, .height = opts.height },
    };
    var style: NSUInteger =
        NSWindowStyleMaskTitled |
        NSWindowStyleMaskClosable |
        NSWindowStyleMaskMiniaturizable |
        NSWindowStyleMaskFullSizeContentView;
    if (opts.resizable) style |= NSWindowStyleMaskResizable;

    const window = objc.msg_send(
        Id,
        window_alloc,
        "initWithContentRect:styleMask:backing:defer:",
        .{ frame, style, NSBackingStoreBuffered, objc.NO },
    );
    if (@intFromPtr(window) == 0) return Error.NSWindowInitFailed;
    _ = objc.msg_send(Id, window, "retain", .{});
    errdefer objc.msg_send(void, window, "release", .{});

    var title_buf: [MAX_NSSTRING_BYTES]u8 = undefined;
    objc.msg_send(void, window, "setTitle:", .{nsstring_from_stack(&title_buf, opts.title)});
    // Custom shells draw their own chrome, so hide the system title text - it
    // would collide with a full-width top bar.
    objc.msg_send(void, window, "setTitleVisibility:", .{NSWindowTitleHidden});
    objc.msg_send(void, window, "setTitlebarAppearsTransparent:", .{objc.YES});

    if (opts.feel != .flat) {
        const clear = objc.msg_send(Id, NSColor, "clearColor", .{});
        objc.msg_send(void, window, "setBackgroundColor:", .{clear});
        objc.msg_send(void, window, "setOpaque:", .{objc.NO});
    }

    const content_w = opts.width;
    const content_h = opts.height;
    const autoresize_mask = @as(c_uint, NSViewWidthSizable | NSViewHeightSizable);

    const root_view: Id = blk: {
        switch (opts.feel) {
            .liquid_glass => {
                const ve_alloc = objc.alloc(NSVisualEffectView);
                const ve = objc.msg_send(Id, ve_alloc, "initWithFrame:", .{NSRect{
                    .origin = .{ .x = 0, .y = 0 },
                    .size = .{ .width = content_w, .height = content_h },
                }});
                objc.msg_send(void, ve, "setMaterial:", .{
                    NSVisualEffectMaterialUnderWindowBackground,
                });
                objc.msg_send(void, ve, "setBlendingMode:", .{
                    NSVisualEffectBlendingModeBehindWindow,
                });
                objc.msg_send(void, ve, "setState:", .{NSVisualEffectStateActive});
                objc.msg_send(void, ve, "setAutoresizingMask:", .{autoresize_mask});
                break :blk ve;
            },
            .flat, .transparent => {
                const v_alloc = objc.alloc(NSView);
                const v = objc.msg_send(Id, v_alloc, "initWithFrame:", .{NSRect{
                    .origin = .{ .x = 0, .y = 0 },
                    .size = .{ .width = content_w, .height = content_h },
                }});
                objc.msg_send(void, v, "setAutoresizingMask:", .{autoresize_mask});
                break :blk v;
            },
        }
    };
    // Owned (retain 1) until setContentView below retains it; release on any error
    // return before then so it can't leak.
    errdefer objc.msg_send(void, root_view, "release", .{});

    const body_cls = ensure_custom_body_class() orelse return Error.NoNSViewClass;
    const metal_view_alloc = objc.alloc(body_cls);
    const metal_view = objc.msg_send(Id, metal_view_alloc, "initWithFrame:", .{NSRect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = content_w, .height = content_h },
    }});
    objc.msg_send(void, metal_view, "setAutoresizingMask:", .{autoresize_mask});
    objc.msg_send(void, metal_view, "setWantsLayer:", .{objc.YES});
    register_file_drop(metal_view);

    const metal_layer = objc.msg_send(Id, CAMetalLayer, "layer", .{});
    const scale: CGFloat = objc.msg_send(CGFloat, window, "backingScaleFactor", .{});
    objc.msg_send(void, metal_layer, "setContentsScale:", .{scale});
    objc.msg_send(void, metal_layer, "setDrawableSize:", .{CGSize{
        .width = content_w * scale,
        .height = content_h * scale,
    }});
    objc.msg_send(void, metal_layer, "setNeedsDisplayOnBoundsChange:", .{objc.YES});
    objc.msg_send(void, metal_layer, "setAutoresizingMask:", .{
        @as(c_uint, NSViewWidthSizable | NSViewHeightSizable),
    });
    objc.msg_send(void, metal_layer, "setOpaque:", .{objc.NO});
    objc.msg_send(void, metal_view, "setLayer:", .{metal_layer});
    objc.msg_send(void, root_view, "addSubview:", .{metal_view});

    objc.msg_send(void, window, "setContentView:", .{root_view});
    // Body view as first responder so it gets keyDown: for shortcuts; a native
    // text field takes over while a field is being edited.
    _ = objc.msg_send(bool, window, "makeFirstResponder:", .{metal_view});
    objc.msg_send(void, window, "setMinSize:", .{NSSize{
        .width = opts.min_width,
        .height = opts.min_height,
    }});
    objc.msg_send(void, window, "setAcceptsMouseMovedEvents:", .{objc.YES});
    objc.msg_send(void, window, "center", .{});

    // An explicit override wins, else derive from the default titlebar (centered
    // on the band, left edge at the content pad) so the lights align with zero
    // caller tuning.
    const tb = opts.titlebar;
    g_titlebar_band_h = if (tb.enabled) @floatCast(tb.height) else 0;
    const tl_y: f64 = if (opts.traffic_light_y > 0)
        opts.traffic_light_y
    else if (tb.enabled) tb.height / 2 else 0;
    const tl_x: f64 = if (opts.traffic_light_x > 0)
        opts.traffic_light_x
    else if (tb.enabled) tb.content_left else 0;
    if (tl_y > 0) {
        g_traffic_light_y = @floatCast(tl_y);
        g_traffic_light_x = @floatCast(tl_x);
        recenter_traffic_lights(window);
    }
    // The delegate also carries windowWillClose, where the runtime stops the
    // window's render loop before the OS releases it, so set it on every window.
    if (ensure_window_delegate()) |d| objc.msg_send(void, window, "setDelegate:", .{d});

    return .{
        .window = window,
        .content_view = metal_view,
        .metal_layer = metal_layer,
        .height = @floatCast(opts.height),
        .theme = opts.theme orelse types.Theme.default_dark(),
        .titlebar = tb,
    };
}

// Decouple/recouple the hardware mouse from the on-screen cursor (CGError).
extern "CoreGraphics" fn CGAssociateMouseAndMouseCursorPosition(connected: c_int) c_int;

fn screen_list() ?Id {
    const NSScreen = objc.get_class("NSScreen") orelse return null;
    const screens = objc.msg_send(Id, NSScreen, "screens", .{});
    return if (@intFromPtr(screens) == 0) null else screens;
}

pub fn display_count() u32 {
    const screens = screen_list() orelse return 0;
    const n: NSUInteger = objc.msg_send(NSUInteger, screens, "count", .{});
    std.debug.assert(n <= std.math.maxInt(u32));
    return @intCast(n);
}

// Display `index` frame in points, in the global screen space.
pub fn display_bounds(index: u32) geometry.BoundsF {
    const screens = screen_list() orelse return .{};
    const n: NSUInteger = objc.msg_send(NSUInteger, screens, "count", .{});
    if (index >= n) return .{};
    const s = objc.msg_send(Id, screens, "objectAtIndex:", .{@as(NSUInteger, index)});
    const f: NSRect = objc.msg_send(NSRect, s, "frame", .{});
    return geometry.BoundsF.init(
        @floatCast(f.origin.x),
        @floatCast(f.origin.y),
        @floatCast(f.size.width),
        @floatCast(f.size.height),
    );
}

test "the context ivar lives on the body view, found under the window's root view" {
    const NSView = objc.get_class("NSView") orelse return error.SkipZigTest;
    const body_class = ensure_custom_body_class() orelse return error.SkipZigTest;
    const frame: NSRect = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 10, .height = 10 },
    };
    const root = objc.msg_send(Id, objc.alloc(NSView), "initWithFrame:", .{frame});
    defer objc.msg_send(void, root, "release", .{});
    const body = objc.msg_send(Id, objc.alloc(body_class), "initWithFrame:", .{frame});
    defer objc.msg_send(void, body, "release", .{});
    objc.msg_send(void, root, "addSubview:", .{body});
    var marker: u8 = 0;
    objc.set_ivar(body, CTX_IVAR, @as(?*anyopaque, @ptrCast(&marker)));
    try std.testing.expect(objc.get_ivar(anyopaque, root, CTX_IVAR) == null);
    const found = body_view_of(root) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(body), @intFromPtr(found));
    try std.testing.expectEqual(@intFromPtr(body), @intFromPtr(body_view_of(body).?));
    const ctx = objc.get_ivar(anyopaque, found, CTX_IVAR) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(ctx));

    // Past the bound: the body still found first, and a body buried deeper gives up.
    var extra: [ROOT_SUBVIEWS_MAX + 4]Id = undefined;
    for (&extra) |*view| {
        view.* = objc.msg_send(Id, objc.alloc(NSView), "initWithFrame:", .{frame});
        objc.msg_send(void, root, "addSubview:", .{view.*});
    }
    defer for (extra) |view| objc.msg_send(void, view, "release", .{});
    try std.testing.expectEqual(@intFromPtr(body), @intFromPtr(body_view_of(root).?));
    objc.msg_send(void, body, "removeFromSuperview", .{});
    objc.msg_send(void, root, "addSubview:", .{body});
    const count = objc.msg_send(NSUInteger, objc.msg_send(Id, root, "subviews", .{}), "count", .{});
    try std.testing.expect(count > ROOT_SUBVIEWS_MAX);
    try std.testing.expect(body_view_of(root) == null);
}

test "a live resize AppKit never ends is ended by the paint tick, for that view only" {
    const CAMetalLayer = objc.get_class("CAMetalLayer") orelse return error.SkipZigTest;
    const body_class = ensure_custom_body_class() orelse return error.SkipZigTest;
    const frame: NSRect = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 10, .height = 10 },
    };
    const body = objc.msg_send(Id, objc.alloc(body_class), "initWithFrame:", .{frame});
    defer objc.msg_send(void, body, "release", .{});
    const other = objc.msg_send(Id, objc.alloc(body_class), "initWithFrame:", .{frame});
    defer objc.msg_send(void, other, "release", .{});
    objc.msg_send(void, body, "setWantsLayer:", .{objc.YES});
    const layer = objc.msg_send(Id, CAMetalLayer, "layer", .{});
    objc.msg_send(void, body, "setLayer:", .{layer});

    custom_body_will_start_live_resize_imp(body, objc.sel("viewWillStartLiveResize"));
    try std.testing.expect(objc.msg_send(bool, layer, "presentsWithTransaction", .{}));
    const drawables_live = objc.msg_send(NSUInteger, layer, "maximumDrawableCount", .{});
    try std.testing.expectEqual(LIVE_RESIZE_DRAWABLES, drawables_live);

    // Another window's tick leaves this resize alone.
    end_missed_live_resize(other);
    try std.testing.expect(g_live_resize_view != null);
    try std.testing.expect(objc.msg_send(bool, layer, "presentsWithTransaction", .{}));

    // No viewDidEndLiveResize came and the view is not resizing (it has no window).
    end_missed_live_resize(body);
    try std.testing.expect(g_live_resize_view == null);
    try std.testing.expect(!objc.msg_send(bool, layer, "presentsWithTransaction", .{}));
    const drawables_idle = objc.msg_send(NSUInteger, layer, "maximumDrawableCount", .{});
    try std.testing.expectEqual(metal.max_frames_in_flight, drawables_idle);

    // With the mode off the tick does nothing.
    end_missed_live_resize(body);
    try std.testing.expect(g_live_resize_view == null);
}

test "a field whose editing a canvas click ended gets its editor and caret back" {
    const NSWindow = objc.get_class("NSWindow") orelse return error.SkipZigTest;
    const NSTextField = objc.get_class("NSTextField") orelse return error.SkipZigTest;
    const NSString = objc.get_class("NSString") orelse return error.SkipZigTest;
    const NSView = objc.get_class("NSView") orelse return error.SkipZigTest;
    const rect = NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 300, .height = 80 } };
    const init_sel = "initWithContentRect:styleMask:backing:defer:";
    const win = objc.msg_send(Id, objc.alloc(NSWindow), init_sel, .{
        rect, @as(objc.NSUInteger, 1), @as(objc.NSUInteger, 2), objc.NO,
    });
    defer objc.msg_send(void, win, "close", .{});
    objc.msg_send(void, win, "setReleasedWhenClosed:", .{objc.NO});
    const content = objc.msg_send(Id, win, "contentView", .{});
    const f = objc.msg_send(Id, objc.alloc(NSTextField), "initWithFrame:", .{rect});
    objc.msg_send(void, content, "addSubview:", .{f});
    const other = objc.msg_send(Id, objc.alloc(NSView), "initWithFrame:", .{rect});
    objc.msg_send(void, content, "addSubview:", .{other});
    const text = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{"https://a/b"});
    objc.msg_send(void, f, "setStringValue:", .{text});
    if (!objc.msg_send(bool, win, "makeFirstResponder:", .{f})) return error.SkipZigTest;
    const editor = objc.msg_send(?Id, f, "currentEditor", .{}) orelse return error.SkipZigTest;
    objc.msg_send(void, editor, "setSelectedRange:", .{NSRange{ .location = 4, .length = 0 }});
    keep_editing(win, f);
    _ = objc.msg_send(bool, win, "makeFirstResponder:", .{@as(?Id, null)});
    try std.testing.expect(objc.msg_send(?Id, f, "currentEditor", .{}) == null);
    keep_editing(win, f);
    const back = objc.msg_send(?Id, f, "currentEditor", .{}) orelse
        return error.TestUnexpectedResult;
    const sel = objc.msg_send(NSRange, back, "selectedRange", .{});
    try std.testing.expectEqual(@as(objc.NSUInteger, 4), sel.location);
}

test "the canvas will not take first responder from the field it hosts" {
    const NSView = objc.get_class("NSView") orelse return error.SkipZigTest;
    const view = objc.msg_send(Id, objc.alloc(NSView), "init", .{});
    const other = objc.msg_send(Id, objc.alloc(NSView), "init", .{});
    const saved = .{ g_visible, g_field_owner };
    defer {
        g_visible = saved[0];
        g_field_owner = saved[1];
    }
    const s = objc.sel("acceptsFirstResponder");
    g_visible = false;
    g_field_owner = null;
    try std.testing.expect(accepts_first_responder_imp(view, s));
    g_visible = true;
    g_field_owner = view;
    try std.testing.expect(!accepts_first_responder_imp(view, s));
    try std.testing.expect(accepts_first_responder_imp(other, s)); // another window's canvas
}

test "only a cmd or ctrl key down counts as a shortcut to forward" {
    try std.testing.expect(is_shortcut(NS_EVENT_KEY_DOWN, MOD_COMMAND));
    try std.testing.expect(is_shortcut(NS_EVENT_KEY_DOWN, MOD_CONTROL | MOD_SHIFT));
    try std.testing.expect(!is_shortcut(NS_EVENT_KEY_DOWN, 0));
    try std.testing.expect(!is_shortcut(NS_EVENT_KEY_DOWN, MOD_OPTION | MOD_SHIFT));
    try std.testing.expect(!is_shortcut(NS_EVENT_KEY_DOWN + 1, MOD_COMMAND)); // a key up
}

test "the field editor is built on TextKit 1" {
    const editor = ensure_field_editor() orelse return error.SkipZigTest;
    try std.testing.expect(objc.msg_send(?Id, editor, "textLayoutManager", .{}) == null);
    try std.testing.expect(objc.msg_send(?Id, editor, "layoutManager", .{}) != null);
}

test "copy and cut out of a shown secret go to the clipboard marked concealed" {
    const NSPasteboard = objc.get_class("NSPasteboard") orelse return error.SkipZigTest;
    const NSString = objc.get_class("NSString") orelse return error.SkipZigTest;
    const pb = objc.msg_send(Id, NSPasteboard, "pasteboardWithUniqueName", .{});
    defer objc.msg_send(void, pb, "releaseGlobally", .{});
    g_test_pasteboard = pb;
    defer g_test_pasteboard = null;
    const editor = ensure_field_editor() orelse return error.SkipZigTest;
    const phrase = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{"alpha bravo"});
    objc.msg_send(void, editor, "setString:", .{phrase});
    objc.msg_send(void, editor, "setSelectedRange:", .{NSRange{ .location = 6, .length = 5 }});
    g_active_secret = true;
    defer g_active_secret = false;

    objc.msg_send(void, editor, "copy:", .{@as(?Id, null)});
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("bravo", pasteboard_read_into(&buf));
    const marker = objc.msg_send(Id, NSString, "stringWithUTF8String:", .{
        "org.nspasteboard.ConcealedType",
    });
    const kinds = objc.msg_send(Id, pb, "types", .{});
    try std.testing.expect(objc.msg_send(bool, kinds, "containsObject:", .{marker}));

    objc.msg_send(void, editor, "cut:", .{@as(?Id, null)});
    const left = objc.msg_send(Id, editor, "string", .{});
    const left_c = objc.msg_send([*:0]const u8, left, "UTF8String", .{});
    try std.testing.expectEqualStrings("alpha ", std.mem.span(left_c));
    try std.testing.expectEqualStrings("bravo", pasteboard_read_into(&buf));
}

test "an image goes to the clipboard and back, and text replaces it" {
    const clipboard = @import("../../napi/clipboard.zig");
    const NSPasteboard = objc.get_class("NSPasteboard") orelse return error.SkipZigTest;
    const pb = objc.msg_send(Id, NSPasteboard, "pasteboardWithUniqueName", .{});
    defer objc.msg_send(void, pb, "releaseGlobally", .{});
    g_test_pasteboard = pb;
    defer g_test_pasteboard = null;
    const sample = @embedFile("../../image/testdata/rgba_2x1.png");
    g_pb_primed = false;
    try std.testing.expect(!clipboard.changed());
    try std.testing.expect(!clipboard.has_image());
    try std.testing.expect(clipboard.write_image(sample));
    try std.testing.expect(!clipboard.changed());
    try std.testing.expect(clipboard.has_image());
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", clipboard.read(&buf));
    try std.testing.expectEqualSlices(u8, sample, clipboard.read_image(&buf));
    try std.testing.expectEqualStrings("", clipboard.read_image(buf[0 .. sample.len - 1]));
    try std.testing.expect(!clipboard.write_image("not a png"));
    try std.testing.expect(!clipboard.write_image(sample ++ "tail"));
    try std.testing.expect(clipboard.has_image());
    clipboard.write("text");
    try std.testing.expect(!clipboard.has_image());
    try std.testing.expectEqualStrings("", clipboard.read_image(&buf));
    try std.testing.expectEqualStrings("text", clipboard.read(&buf));
}

test "a clipboard with only a TIFF is read as PNG, and data after a PNG is left out" {
    const clipboard = @import("../../napi/clipboard.zig");
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const NSPasteboard = objc.get_class("NSPasteboard") orelse return error.SkipZigTest;
    const NSData = objc.get_class("NSData") orelse return error.SkipZigTest;
    const NSBitmapImageRep = objc.get_class("NSBitmapImageRep") orelse return error.SkipZigTest;
    const pb = objc.msg_send(Id, NSPasteboard, "pasteboardWithUniqueName", .{});
    defer objc.msg_send(void, pb, "releaseGlobally", .{});
    g_test_pasteboard = pb;
    defer g_test_pasteboard = null;
    const sample = @embedFile("../../image/testdata/rgb_3x2.png");
    const padded = sample ++ "tail";
    const data = objc.msg_send(Id, NSData, "dataWithBytes:length:", .{
        @as(?*const anyopaque, padded), @as(NSUInteger, padded.len),
    });
    const rep = objc.msg_send(Id, NSBitmapImageRep, "imageRepWithData:", .{data});
    const tiff = objc.msg_send(Id, rep, "TIFFRepresentation", .{});
    _ = objc.msg_send(NSInteger, pb, "clearContents", .{});
    _ = objc.msg_send(bool, pb, "setData:forType:", .{ tiff, pasteboard_tiff_type() });
    try std.testing.expect(clipboard.has_image());
    var buf: [4096]u8 = undefined;
    const got = png_file.inspect(clipboard.read_image(&buf)) orelse return error.NoImage;
    try std.testing.expectEqual(@as(u32, 3), got.width);
    try std.testing.expectEqual(@as(u32, 2), got.height);
    _ = objc.msg_send(NSInteger, pb, "clearContents", .{});
    _ = objc.msg_send(bool, pb, "setData:forType:", .{ data, pasteboard_png_type() });
    try std.testing.expectEqualSlices(u8, sample, clipboard.read_image(&buf));
}

const TestKeys = struct {
    var got: [16]KeyEvent = undefined;
    var len: usize = 0;
    var text: [64]u8 = undefined; // what went straight into the text control
    var text_len: usize = 0;

    fn on_key(_: *anyopaque, ev: KeyEvent) void {
        got[len] = ev;
        len += 1;
    }

    fn on_down(ctx: *anyopaque, _: f32, _: f32) void {
        on_key(ctx, TEST_DOWN);
    }

    fn insert(_: usize, new: []const u8) bool {
        @memcpy(text[text_len..][0..new.len], new);
        text_len += new.len;
        return true;
    }

    // What arrived since the last call.
    fn take() []const KeyEvent {
        defer len = 0;
        return got[0..len];
    }

    fn take_text() []const u8 {
        defer text_len = 0;
        return text[0..text_len];
    }
};

const TEST_DOWN: KeyEvent = .{ .code = .page_down }; // stands for a press in TestKeys

extern "CoreGraphics" fn CGEventCreateKeyboardEvent(?*anyopaque, u16, bool) ?*anyopaque;
extern "CoreGraphics" fn CGEventSetFlags(*anyopaque, u64) void;
extern "CoreGraphics" fn CGEventCreateMouseEvent(?*anyopaque, u32, NSPoint, u32) ?*anyopaque;
extern "CoreGraphics" fn CGEventSetIntegerValueField(*anyopaque, u32, i64) void;
const TEST_REPEAT_FIELD: u32 = 8; // kCGKeyboardEventAutorepeat

const TestKey = struct { code: u16, flags: u64 = 0, repeat: bool = false };

fn test_key_event(key: TestKey) !Id {
    const NSEvent = objc.get_class("NSEvent") orelse return error.SkipZigTest;
    const raw = CGEventCreateKeyboardEvent(null, key.code, true) orelse return error.SkipZigTest;
    defer CFRelease(raw);
    CGEventSetFlags(raw, key.flags);
    CGEventSetIntegerValueField(raw, TEST_REPEAT_FIELD, @intFromBool(key.repeat));
    return objc.msg_send(?Id, NSEvent, "eventWithCGEvent:", .{raw}) orelse error.SkipZigTest;
}

fn test_press(view: Id, key: TestKey) !void {
    objc.msg_send(void, view, "keyDown:", .{try test_key_event(key)});
}

// A body view in a window that is never shown, with its keys and presses going to TestKeys.
const TestView = struct {
    view: Id,
    window: Id,
    before: ?MouseDispatch,
    var owner: u8 = 0;

    fn init() !TestView {
        const cls = ensure_custom_body_class() orelse return error.SkipZigTest;
        const NSApp = objc.get_class("NSApplication") orelse return error.SkipZigTest;
        const NSWindow = objc.get_class("NSWindow") orelse return error.SkipZigTest;
        const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
        const prohibited: isize = 2; // NSApplicationActivationPolicyProhibited: no Dock icon
        _ = objc.msg_send(bool, app, "setActivationPolicy:", .{prohibited});
        const window = objc.msg_send(Id, objc.alloc(NSWindow), "init", .{});
        const view = objc.msg_send(Id, objc.alloc(cls), "init", .{});
        objc.msg_send(void, window, "setContentView:", .{view});
        _ = objc.msg_send(bool, window, "makeFirstResponder:", .{view});
        if (objc.msg_send(?Id, view, "inputContext", .{})) |context| {
            objc.msg_send(void, context, "activate", .{});
        }
        var dispatch: MouseDispatch = undefined;
        dispatch.on_key = TestKeys.on_key;
        dispatch.on_down = TestKeys.on_down;
        dispatch.ctx = &owner;
        defer g_mouse_dispatch = dispatch;
        TestKeys.len = 0;
        TestKeys.text_len = 0;
        return .{ .view = view, .window = window, .before = g_mouse_dispatch };
    }

    fn deinit(self: TestView) void {
        ime.release(@intFromPtr(self.view));
        g_mouse_dispatch = self.before;
    }

    fn focus_text(self: TestView) void {
        ime.publish(.{ .id = 5, .rect = .{ 0, 0, 1, 16 }, .insert = TestKeys.insert });
        _ = ime.end_frame(@intFromPtr(self.view), true);
    }

    fn notify(self: TestView, comptime method: [:0]const u8) void {
        const NSNotification = objc.get_class("NSNotification").?;
        var buf: [32]u8 = undefined;
        const name = nsstring_from_stack(&buf, "test");
        const with = "notificationWithName:object:";
        const note = objc.msg_send(Id, NSNotification, with, .{ name, self.window });
        objc.msg_send(void, ensure_window_delegate().?, method, .{note});
    }

    fn compose(self: TestView, text: []const u8) void {
        var buf: [32]u8 = undefined;
        const string = nsstring_from_stack(&buf, text);
        const set_marked = "setMarkedText:selectedRange:replacementRange:";
        objc.msg_send(void, self.view, set_marked, .{ string, TEST_NONE, TEST_NONE });
    }

    fn insert(self: TestView, text: []const u8) void {
        var buf: [32]u8 = undefined;
        const string = nsstring_from_stack(&buf, text);
        objc.msg_send(void, self.view, "insertText:replacementRange:", .{ string, TEST_NONE });
    }
};

const TEST_NONE: NSRange = .{ .location = NSNotFound, .length = 0 };

test "the body view answers an input method and keeps shortcuts out of it" {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const t = try TestView.init();
    defer t.deinit();
    const kana = "\u{306b}\u{1F600}";

    // With no control focused nothing is composed and no text becomes a key.
    t.insert(kana);
    try std.testing.expectEqual(@as(usize, 0), TestKeys.take().len);

    t.focus_text();
    t.compose(kana);
    try std.testing.expect(objc.msg_send(bool, t.view, "hasMarkedText", .{}));
    // Three UTF-16 units: the emoji is two.
    const marked = objc.msg_send(NSRange, t.view, "markedRange", .{});
    try std.testing.expectEqual(NSRange{ .location = 0, .length = 3 }, marked);
    try std.testing.expectEqual(@as(usize, 0), TestKeys.take().len);

    t.insert(kana);
    try std.testing.expect(!objc.msg_send(bool, t.view, "hasMarkedText", .{}));
    try std.testing.expectEqualStrings(kana, TestKeys.take_text());
    // A letter outside a composition is typing, and more than one is not.
    t.insert("a");
    try std.testing.expectEqualSlices(KeyEvent, &.{.{ .ch = 'a' }}, TestKeys.take());
    t.insert("ab");
    try std.testing.expectEqualStrings("ab", TestKeys.take_text());

    const slash: u16 = 44;
    try test_press(t.view, .{ .code = slash, .flags = MOD_COMMAND | MOD_OPTION });
    const chord = TestKeys.take();
    try std.testing.expectEqual(@as(usize, 1), chord.len);
    try std.testing.expect(chord[0].mods.cmd and chord[0].mods.alt);
    // The character without Option, on any layout: never the one Option makes.
    try std.testing.expect(chord[0].ch < 0x80);
}

test "composed text goes in before a Cmd key, a menu shortcut, a press and losing the keyboard" {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const t = try TestView.init();
    defer t.deinit();
    const syllable = "\u{c694}";
    t.focus_text();

    t.compose(syllable);
    try test_press(t.view, .{ .code = 36, .flags = MOD_COMMAND }); // Cmd+Enter
    try std.testing.expectEqualStrings(syllable, TestKeys.take_text());
    const send: KeyEvent = .{ .code = .enter, .mods = .{ .cmd = true } };
    try std.testing.expectEqualSlices(KeyEvent, &.{send}, TestKeys.take());

    t.compose(syllable);
    const cmd_s = try test_key_event(.{ .code = 1, .flags = MOD_COMMAND });
    _ = objc.msg_send(bool, t.view, "performKeyEquivalent:", .{cmd_s});
    try std.testing.expectEqualStrings(syllable, TestKeys.take_text());

    t.compose(syllable);
    const LEFT_DOWN: u32 = 1;
    const raw = CGEventCreateMouseEvent(null, LEFT_DOWN, .{ .x = 1, .y = 1 }, 0) orelse
        return error.SkipZigTest;
    defer CFRelease(raw);
    const NSEvent = objc.get_class("NSEvent").?;
    const press = objc.msg_send(?Id, NSEvent, "eventWithCGEvent:", .{raw}) orelse
        return error.SkipZigTest;
    objc.msg_send(void, t.view, "mouseDown:", .{press});
    try std.testing.expectEqualStrings(syllable, TestKeys.take_text());
    try std.testing.expectEqualSlices(KeyEvent, &.{TEST_DOWN}, TestKeys.take());

    t.compose(syllable);
    t.notify("windowDidResignKey:");
    try std.testing.expectEqualStrings(syllable, TestKeys.take_text());
    try std.testing.expectEqual(@as(usize, 0), ime.preedit().len);
}

test "keys through AppKit: letters, held keys, named keys, dead keys" {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const t = try TestView.init();
    defer t.deinit();
    t.focus_text();
    const CAPS_LOCK = 1 << 16;
    for ([_]u64{ 0, CAPS_LOCK }) |flags| {
        try test_press(t.view, .{ .code = 0, .flags = flags });
        try test_press(t.view, .{ .code = 0, .flags = flags, .repeat = true });
        const typed = TestKeys.take();
        try std.testing.expectEqual(@as(usize, 2), typed.len);
        try std.testing.expectEqual(KeyCode.char, typed[0].code);
        try std.testing.expectEqual(typed[0], typed[1]);
    }
    try test_press(t.view, .{ .code = 36 });
    try test_press(t.view, .{ .code = 76 }); // on the keypad
    try test_press(t.view, .{ .code = 48, .flags = MOD_SHIFT });
    try std.testing.expectEqualSlices(KeyEvent, &.{
        .{ .code = .enter },
        .{ .code = .enter },
        .{ .code = .tab, .mods = .{ .shift = true } },
    }, TestKeys.take());
    try test_press(t.view, .{ .code = 102 }); // Eisu
    try test_press(t.view, .{ .code = 104 }); // Kana
    try std.testing.expectEqual(@as(usize, 0), TestKeys.take().len);
    try test_press(t.view, .{ .code = 96 });
    try std.testing.expectEqualSlices(KeyEvent, &.{.{ .ch = 0xF708 }}, TestKeys.take()); // F5

    // Losing a spot with nothing composed leaves the next keys alone.
    var handle: CustomShellHandle = undefined;
    handle.content_view = t.view;
    handle.window = t.window;
    end_ime_frame(handle);
    t.focus_text();
    try test_press(t.view, .{ .code = 0 });
    try std.testing.expectEqual(@as(usize, 1), TestKeys.take().len);

    // The rest depends on the layout.
    const context = objc.msg_send(?Id, t.view, "inputContext", .{}) orelse return;
    const source = utf8_of(objc.msg_send(?Id, context, "selectedKeyboardInputSource", .{}));
    if (!std.mem.endsWith(u8, source, ".ABC") and !std.mem.endsWith(u8, source, ".US")) return;
    try test_press(t.view, .{ .code = 14, .flags = MOD_OPTION }); // the acute accent
    try std.testing.expectEqualStrings("\u{b4}", ime.preedit());
    try std.testing.expectEqual(@as(usize, 0), TestKeys.take().len);
    try test_press(t.view, .{ .code = 14 });
    try std.testing.expectEqualStrings("\u{e9}", TestKeys.take_text());
    const option_b: KeyEvent = .{ .ch = 0x222b, .mods = .{ .alt = true } };
    try test_press(t.view, .{ .code = 11, .flags = MOD_OPTION });
    try test_press(t.view, .{ .code = 11, .flags = MOD_OPTION, .repeat = true });
    try std.testing.expectEqualSlices(KeyEvent, &.{ option_b, option_b }, TestKeys.take());
}

test "closing the window lets go of its text control" {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const t = try TestView.init();
    defer t.deinit();
    t.focus_text();
    const saved = g_window_close;
    g_window_close = null;
    defer g_window_close = saved;
    t.notify("windowWillClose:");
    try std.testing.expect(ime.idle());
}
