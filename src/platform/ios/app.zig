// The iOS app entry and lifecycle. Unlike the desktop backend there is no run
// loop to call: UIApplicationMain owns it and never returns, so run_main blocks
// like the desktop run. The surface is not handed over by the framework either -
// the delegate's didFinishLaunching builds the UIWindow and a CAMetalLayer-backed
// view, records them in g_window, and notifies the registered surface delegate.
//
// The delegate and the metal view are both built at runtime through the
// Objective-C runtime (the macOS custom-shell precedent), so the backend ships no
// .m and no bridge VM.

const std = @import("std");
const objc = @import("../macos/objc.zig");
const native = @import("native.zig");
const custom_shell = @import("custom_shell.zig");
const display_link = @import("display_link.zig");
const semantics = @import("../../semantics.zig");
const semantics_bridge = @import("semantics_bridge.zig");
const hardware_keys = @import("hardware_keys.zig");

const Id = objc.Id;

comptime {
    _ = @import("napi/swift.zig"); // exports the bridge's post when the app has one
}

// UIViewAutoresizing bits: the metal layer tracks the view through rotation.
const autoresize_flexible_width: objc.NSUInteger = 1 << 1;
const autoresize_flexible_height: objc.NSUInteger = 1 << 4;

pub const ActivationPolicy = enum { regular, accessory, prohibited };
pub const Error = error{InitFailed};

// One fullscreen surface per app; app_runtime.zig and the renderer both read this
// storage, so it lives here (the shell holds a pointer to it).
var g_window: native.IOSWindow = .{};

// The high-level App registers this to receive surface lifecycle events; the
// delegate callbacks below fan into it.
pub const SurfaceDelegate = struct {
    ctx: *anyopaque,
    on_ready: *const fn (ctx: *anyopaque, window: *native.IOSWindow) void,
    on_lost: *const fn (ctx: *anyopaque) void,
};

var g_delegate: ?SurfaceDelegate = null;

pub fn set_surface_delegate(delegate: SurfaceDelegate) void {
    g_delegate = delegate;
}

// The process-level platform app. iOS has no dock/activation, app menu, or
// last-window quit, and UIApplicationMain owns the run loop, so every method is a
// parity no-op - the high-level App in app_runtime.zig holds the real state.
pub const App = struct {
    pub fn init() Error!App {
        return .{};
    }

    pub fn deinit(self: App) void {
        _ = self;
    }

    pub fn set_activation_policy(self: App, policy: ActivationPolicy) void {
        _ = self;
        _ = policy;
    }

    pub fn install_edit_menu(self: App) void {
        _ = self;
    }

    pub fn quit_on_last_window_closed(self: App) void {
        _ = self;
    }

    pub fn run_forever(self: App) void {
        _ = self;
    }

    pub fn quit(self: App) void {
        _ = self;
    }
};

extern "c" fn UIApplicationMain(
    argc: c_int,
    argv: [*][*:0]u8,
    principal_class_name: ?Id,
    delegate_class_name: ?Id,
) c_int;

// Hands control to UIKit, naming the runtime-built delegate class. UIApplication
// instantiates it and drives the lifecycle; this never returns.
pub fn run_main() void {
    ensure_delegate_class();
    @import("entitlements.zig").keep();
    std.debug.assert(g_delegate != null); // run() registers it before this call
    std.debug.assert(g_delegate_class != null);
    const name = ns_string("ZiguiAppDelegate");
    // UIApplicationMain owns the loop and never returns, so this frame (and its
    // argv) stays live for the app's life. UIKit ignores argv beyond argv[0].
    var argv = [_][*:0]u8{@constCast(@as([*:0]const u8, "zigui"))};
    _ = UIApplicationMain(1, &argv, null, name);
}

var g_delegate_class: ?objc.Class = null;

fn ensure_delegate_class() void {
    if (g_delegate_class != null) return;
    const NSObject = objc.get_class("NSObject") orelse return;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiAppDelegate", 0) orelse return;
    _ = objc.class_addMethod(
        cls,
        objc.sel("application:didFinishLaunchingWithOptions:"),
        @ptrCast(&did_finish_launching),
        "B@:@@",
    );
    _ = objc.class_addMethod(
        cls,
        objc.sel("application:configurationForConnectingSceneSession:options:"),
        @ptrCast(&config_for_scene),
        "@@:@@@",
    );
    objc.objc_registerClassPair(cls);
    g_delegate_class = cls;
}

// UIKit calls this on launch. The window is built when the scene connects (scenes own
// sizing + rotation), so this only acknowledges launch.
fn did_finish_launching(_: Id, _: objc.Sel, _: Id, _: Id) callconv(.c) bool {
    @import("napi/links.zig").clear_share_root();
    return true;
}

var g_scene_delegate_class: ?objc.Class = null;

// The app delegate hands UIKit this configuration so the connecting scene uses our scene
// delegate (a runtime class). A scene-owned window resizes on rotation, so the surface and
// safe-area insets follow the interface orientation.
fn config_for_scene(_: Id, _: objc.Sel, _: Id, session: Id, _: Id) callconv(.c) Id {
    const Cfg = objc.get_class("UISceneConfiguration").?;
    const role = objc.msg_send(Id, session, "role", .{});
    const sel = "configurationWithName:sessionRole:";
    const cfg = objc.msg_send(Id, Cfg, sel, .{ ns_string("Default Configuration"), role });
    if (ensure_scene_delegate_class()) |scls| {
        objc.msg_send(void, cfg, "setDelegateClass:", .{scls});
    }
    return cfg;
}

fn ensure_scene_delegate_class() ?objc.Class {
    if (g_scene_delegate_class) |c| return c;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiSceneDelegate", 0) orelse return null;
    const sel = objc.sel("scene:willConnectToSession:options:");
    _ = objc.class_addMethod(cls, sel, @ptrCast(&scene_will_connect), "v@:@@@");
    // UIKit asserts the scene delegate conforms to UISceneDelegate (UIWindowSceneDelegate
    // incorporates it); declare both on the runtime class.
    if (objc.objc_getProtocol("UISceneDelegate")) |p| _ = objc.class_addProtocol(cls, p);
    if (objc.objc_getProtocol("UIWindowSceneDelegate")) |p| _ = objc.class_addProtocol(cls, p);
    objc.objc_registerClassPair(cls);
    g_scene_delegate_class = cls;
    return cls;
}

// UIKit calls this when the window scene attaches: build the window into that scene, then
// notify the registered surface delegate that the surface is ready.
fn scene_will_connect(_: Id, _: objc.Sel, scene: Id, _: Id, _: Id) callconv(.c) void {
    build_surface(scene);
}

fn build_surface(scene: Id) void {
    std.debug.assert(@intFromPtr(scene) != 0); // UIKit hands a live window scene
    std.debug.assert(!g_window.in_use); // the scene connects once
    if (!make_window(scene)) return;
    std.debug.assert(g_window.window != null);
    std.debug.assert(g_window.layer != null);
    g_window.in_use = true;
    g_window.sync_extent();
    std.debug.assert(g_window.width_pt >= 1);
    custom_shell.set_window(&g_window);
    if (g_delegate) |d| d.on_ready(d.ctx, &g_window);
}

// Dev tools (the press script's {portrait} and {landscape} steps): turn the interface as the
// device would. The app's own orientation mask stays as it was.
pub fn dev_rotate(landscape: bool) void {
    std.debug.assert(g_root_vc != null);
    std.debug.assert(g_window.window != null);
    force_geometry(if (landscape) 24 else 2);
}

fn make_window(scene: Id) bool {
    const UIScreen = objc.get_class("UIScreen") orelse return false;
    const screen = objc.msg_send(Id, UIScreen, "mainScreen", .{});
    const bounds = objc.msg_send(native.CGRect, screen, "bounds", .{});
    const scale = objc.msg_send(objc.CGFloat, screen, "scale", .{});
    std.debug.assert(scale >= 1);

    const vc = make_root_controller(bounds, scale) orelse return false;
    const UIWindow = objc.get_class("UIWindow") orelse return false;
    const window = objc.msg_send(Id, objc.alloc(UIWindow), "initWithWindowScene:", .{scene});
    objc.msg_send(void, window, "setRootViewController:", .{vc});
    objc.msg_send(void, window, "makeKeyAndVisible", .{});

    g_window.window = window;
    g_window.scale = @intFromFloat(scale);
    take_hardware_keys();
    return true;
}

// The root controller's view is the CAMetalLayer-backed surface the renderer
// draws into; record both the view and its layer for the shell to read.
fn make_root_controller(bounds: native.CGRect, scale: objc.CGFloat) ?Id {
    const cls = ensure_root_vc_class() orelse return null;
    const vc = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    std.debug.assert(@intFromPtr(vc) != 0);
    g_root_vc = vc;
    const view = make_metal_view(bounds, scale) orelse return null;
    objc.msg_send(void, vc, "setView:", .{view});
    g_window.view = view;
    g_window.layer = objc.msg_send(Id, view, "layer", .{});
    std.debug.assert(g_window.layer != null);
    return vc;
}

// Chrome the root controller reflects: the status-bar style and visibility (immersive). The
// napi (display.*) writes the state; the controller's overrides below read it.
var g_status_dark: bool = false;
var g_immersive: bool = false;
// UIInterfaceOrientationMaskAll: UIKit keeps only those the Info.plist lists for the device, so
// an iPhone plist still leaves out upside down while an iPad one can have all four.
var g_orientation: objc.NSUInteger = 30;
var g_root_vc: ?Id = null;
var g_root_vc_class: ?objc.Class = null;

// UIStatusBarStyle: 3 darkContent (dark icons on a light bar), 1 lightContent (light icons).
fn vc_status_style(_: Id, _: objc.Sel) callconv(.c) objc.NSInteger {
    return if (g_status_dark) 3 else 1;
}
fn vc_status_hidden(_: Id, _: objc.Sel) callconv(.c) objc.BOOL {
    return if (g_immersive) objc.YES else objc.NO;
}
fn vc_orientations(_: Id, _: objc.Sel) callconv(.c) objc.NSUInteger {
    return g_orientation;
}

// The view resized or its safe area moved (an iPad rotation, Split View, Stage Manager):
// a loop paused while idle draws the new size now, not a stretched old frame.
// UIKit lays the view out for other reasons too (the native text field moving), so only a
// real change asks for a frame: a redraw on every pass would keep the loop from idling.
const Layout = struct { w: objc.CGFloat, h: objc.CGFloat, top: objc.CGFloat, left: objc.CGFloat, bottom: objc.CGFloat, right: objc.CGFloat };
const EdgeInsets = extern struct { top: objc.CGFloat, left: objc.CGFloat, bottom: objc.CGFloat, right: objc.CGFloat };
var g_layout: ?Layout = null;

fn vc_did_layout(vc: Id, _: objc.Sel) callconv(.c) void {
    const view = objc.msg_send(?Id, vc, "view", .{}) orelse return;
    const b = objc.msg_send(native.CGRect, view, "bounds", .{});
    const e = objc.msg_send(EdgeInsets, view, "safeAreaInsets", .{});
    std.debug.assert(b.size.width >= 0 and b.size.height >= 0);
    const now = Layout{ .w = b.size.width, .h = b.size.height, .top = e.top, .left = e.left, .bottom = e.bottom, .right = e.right };
    const controls = window_controls_of(view, e);
    const controls_moved = !std.meta.eql(controls, g_window_controls);
    g_window_controls = controls;
    if (g_layout) |was| if (std.meta.eql(was, now) and !controls_moved) return;
    g_layout = now;
    custom_shell.request_redraw();
}

fn vc_can_become_first(_: Id, _: objc.Sel) callconv(.c) objc.BOOL {
    return objc.YES;
}

// A hardware key nothing below took (no field, or one that leaves it alone) arrives here. A
// set the app keeps on began is kept on changed, ended and cancelled too, as UIKit asks of a
// responder that does not pass its began on.
fn vc_presses_began(vc: Id, sel: objc.Sel, presses: Id, event: ?Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(vc) != 0);
    std.debug.assert(g_root_vc_class != null);
    if (hardware_keys.presses_began(presses)) return;
    presses_super(vc, sel, presses, event);
}

fn vc_presses_rest(vc: Id, sel: objc.Sel, presses: Id, event: ?Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(vc) != 0);
    std.debug.assert(g_root_vc_class != null);
    if (hardware_keys.presses_kept(presses)) return;
    presses_super(vc, sel, presses, event);
}

fn presses_super(vc: Id, sel: objc.Sel, presses: Id, event: ?Id) void {
    std.debug.assert(@intFromPtr(presses) != 0);
    const UIViewController = objc.get_class("UIViewController") orelse return;
    var super: objc.objc_super = .{ .receiver = vc, .super_class = UIViewController };
    objc.msg_send_super_sel(void, &super, sel, .{ presses, event });
}

// The root controller holds first responder whenever no text holder does, or a hardware
// keyboard's presses would reach no one.
pub fn take_hardware_keys() void {
    const vc = g_root_vc orelse return;
    std.debug.assert(@intFromPtr(vc) != 0);
    _ = objc.msg_send(bool, vc, "becomeFirstResponder", .{});
}

// The corner the system's window controls take (iPadOS 26+ windowed apps), beyond the safe
// area: left is how far leading content in the top bar's row starts from the safe edge, top how
// far the row would move down instead. UIKit gives both as the safe area adapted to the corner.
var g_window_controls: EdgeInsets = .{ .top = 0, .left = 0, .bottom = 0, .right = 0 };

pub fn window_controls() EdgeInsets {
    std.debug.assert(g_window_controls.left >= 0);
    std.debug.assert(g_window_controls.top >= 0);
    return g_window_controls;
}

// UIViewLayoutRegionAdaptivityAxis.
const adapt_horizontal: objc.NSUInteger = 1;
const adapt_vertical: objc.NSUInteger = 2;

fn window_controls_of(view: Id, safe: EdgeInsets) EdgeInsets {
    std.debug.assert(@intFromPtr(view) != 0);
    std.debug.assert(safe.top >= 0);
    const none: EdgeInsets = .{ .top = 0, .left = 0, .bottom = 0, .right = 0 };
    const Region = objc.get_class("UIViewLayoutRegion") orelse return none; // before iOS 26
    const insets_sel = objc.sel("edgeInsetsForLayoutRegion:");
    if (!objc.msg_send(bool, view, "respondsToSelector:", .{insets_sel})) return none;
    const sel = "safeAreaLayoutRegionWithCornerAdaptation:";
    const across = objc.msg_send(Id, Region, sel, .{adapt_horizontal});
    const down = objc.msg_send(Id, Region, sel, .{adapt_vertical});
    const h = objc.msg_send(EdgeInsets, view, "edgeInsetsForLayoutRegion:", .{across});
    const v = objc.msg_send(EdgeInsets, view, "edgeInsetsForLayoutRegion:", .{down});
    const top = @max(v.top - safe.top, 0);
    const left = @max(h.left - safe.left, 0);
    return .{ .top = top, .left = left, .bottom = 0, .right = 0 };
}

fn ensure_root_vc_class() ?objc.Class {
    if (g_root_vc_class) |c| return c;
    const UIViewController = objc.get_class("UIViewController") orelse return null;
    const name = "ZiguiViewController";
    const cls = objc.objc_allocateClassPair(UIViewController, name, 0) orelse return null;
    add_chrome_method(cls, "preferredStatusBarStyle", @ptrCast(&vc_status_style), "q@:");
    add_chrome_method(cls, "prefersStatusBarHidden", @ptrCast(&vc_status_hidden), "B@:");
    add_chrome_method(cls, "supportedInterfaceOrientations", @ptrCast(&vc_orientations), "Q@:");
    // UIViewController's own viewDidLayoutSubviews does nothing, so no super call is owed.
    add_chrome_method(cls, "viewDidLayoutSubviews", @ptrCast(&vc_did_layout), "v@:");
    add_chrome_method(cls, "canBecomeFirstResponder", @ptrCast(&vc_can_become_first), "B@:");
    add_chrome_method(cls, "pressesBegan:withEvent:", @ptrCast(&vc_presses_began), "v@:@@");
    const rest: *const anyopaque = @ptrCast(&vc_presses_rest);
    add_chrome_method(cls, "pressesChanged:withEvent:", rest, "v@:@@");
    add_chrome_method(cls, "pressesEnded:withEvent:", rest, "v@:@@");
    add_chrome_method(cls, "pressesCancelled:withEvent:", rest, "v@:@@");
    objc.objc_registerClassPair(cls);
    g_root_vc_class = cls;
    return cls;
}

fn add_chrome_method(
    cls: objc.Class,
    name: [:0]const u8,
    imp: *const anyopaque,
    enc: [:0]const u8,
) void {
    _ = objc.class_addMethod(cls, objc.sel(name), imp, enc);
}

pub fn set_status_dark(dark: bool) void {
    g_status_dark = dark;
    status_appearance_update();
}
pub fn set_immersive(on: bool) void {
    g_immersive = on;
    status_appearance_update();
}
// UIKit caches the status-bar appearance; this makes it re-query the overrides above.
fn status_appearance_update() void {
    const vc = g_root_vc orelse return;
    objc.msg_send(void, vc, "setNeedsStatusBarAppearanceUpdate", .{});
}

var g_geom_desc: objc.BlockDescriptor = .{ .size = @sizeOf(objc.Block) };
var g_geom_block: objc.Block = undefined;

// requestGeometryUpdate requires an error handler; a rejected update (the orientation is
// outside the supported set, or an iPad scene that shares the screen) leaves the app in its
// current orientation, and says why in the log.
fn geometry_error(block: *objc.Block, err: ?Id) callconv(.c) void {
    std.debug.assert(block == &g_geom_block);
    const e = err orelse return;
    const text = objc.msg_send(?Id, e, "localizedDescription", .{}) orelse return;
    const c = objc.msg_send(?[*:0]const u8, text, "UTF8String", .{}) orelse return;
    std.log.info("geometry refused: {s}", .{c});
}

// Set the allowed orientation mask, then ask the window scene to adopt it now (the override
// alone only constrains future rotations).
pub fn set_orientation(mask: objc.NSUInteger) void {
    g_orientation = mask;
    if (g_root_vc) |vc| {
        const sel = objc.sel("setNeedsUpdateOfSupportedInterfaceOrientations");
        if (objc.msg_send(objc.BOOL, vc, "respondsToSelector:", .{sel}) != 0) {
            objc.msg_send(void, vc, "setNeedsUpdateOfSupportedInterfaceOrientations", .{});
        }
    }
    force_geometry(mask);
}

fn force_geometry(mask: objc.NSUInteger) void {
    const window = g_window.window orelse return;
    const scene = objc.msg_send(?Id, window, "windowScene", .{}) orelse return;
    const PrefsCls = objc.get_class("UIWindowSceneGeometryPreferencesIOS") orelse return;
    const init_sel = "initWithInterfaceOrientations:";
    const prefs = objc.msg_send(Id, objc.alloc(PrefsCls), init_sel, .{mask});
    std.debug.assert(@intFromPtr(prefs) != 0);
    _ = objc.msg_send(Id, prefs, "autorelease", .{});
    g_geom_block = objc.global_block(@ptrCast(&geometry_error), &g_geom_desc);
    const sel = "requestGeometryUpdateWithPreferences:errorHandler:";
    objc.msg_send(void, scene, sel, .{ prefs, &g_geom_block });
}

fn make_metal_view(bounds: native.CGRect, scale: objc.CGFloat) ?Id {
    const cls = ensure_metal_view_class() orelse return null;
    const view = objc.msg_send(Id, objc.alloc(cls), "initWithFrame:", .{bounds});
    std.debug.assert(@intFromPtr(view) != 0);
    objc.msg_send(void, view, "setContentScaleFactor:", .{scale});
    const mask = autoresize_flexible_width | autoresize_flexible_height;
    objc.msg_send(void, view, "setAutoresizingMask:", .{mask});
    add_pointer_recognizers(view);
    return view;
}

// UIGestureRecognizerState.
const gesture_began: objc.NSInteger = 1;
const gesture_changed: objc.NSInteger = 2;
// UIScrollTypeMaskAll: a trackpad's continuous scroll and a wheel's discrete steps.
const scroll_type_mask_all: objc.NSInteger = 3;

// An iPad trackpad or mouse: a hovering pointer moves the kit's pointer (hover, and the region a
// scroll lands in), and a two-finger scroll or wheel scrolls. Neither is a touch, so without
// these UIKit delivers nothing for them. Touches still arrive as touches, clicks included.
fn add_pointer_recognizers(view: Id) void {
    std.debug.assert(@intFromPtr(view) != 0);
    const Hover = objc.get_class("UIHoverGestureRecognizer") orelse return;
    const Pan = objc.get_class("UIPanGestureRecognizer") orelse return;
    const init_sel = "initWithTarget:action:";
    const on_hover = objc.sel("pointerHovered:");
    const on_scroll = objc.sel("pointerScrolled:");
    const hover = objc.msg_send(Id, objc.alloc(Hover), init_sel, .{ view, on_hover });
    const pan = objc.msg_send(Id, objc.alloc(Pan), init_sel, .{ view, on_scroll });
    std.debug.assert(@intFromPtr(hover) != 0);
    std.debug.assert(@intFromPtr(pan) != 0);
    objc.msg_send(void, pan, "setAllowedScrollTypesMask:", .{scroll_type_mask_all});
    // No touch types: a finger drag stays the kit's own touch scroll, untouched by this pan.
    const NSArray = objc.get_class("NSArray") orelse return;
    objc.msg_send(void, pan, "setAllowedTouchTypes:", .{objc.msg_send(Id, NSArray, "array", .{})});
    for ([_]Id{ hover, pan }) |r| {
        objc.msg_send(void, r, "setCancelsTouchesInView:", .{objc.NO});
        objc.msg_send(void, view, "addGestureRecognizer:", .{r});
        _ = objc.msg_send(Id, r, "release", .{}); // the view keeps it
    }
}

fn add_pointer_methods(cls: objc.Class) void {
    _ = objc.class_addMethod(cls, objc.sel("pointerHovered:"), @ptrCast(&pointer_hovered), "v@:@");
    const scrolled: *const anyopaque = @ptrCast(&pointer_scrolled);
    _ = objc.class_addMethod(cls, objc.sel("pointerScrolled:"), scrolled, "v@:@");
}

// Hover end is not reported as an exit: a click ends the hover before its touch begins, and an
// exit then would drop the tap the touch is about to make.
fn pointer_hovered(view: Id, _: objc.Sel, recognizer: Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(view) != 0);
    const state = objc.msg_send(objc.NSInteger, recognizer, "state", .{});
    if (state != gesture_began and state != gesture_changed) return;
    const d = custom_shell.mouse_dispatch() orelse return;
    const p = objc.msg_send(native.CGPoint, recognizer, "locationInView:", .{view});
    display_link.wake_any();
    d.on_move(d.ctx, @floatCast(p.x), @floatCast(p.y));
}

// Each change reports the translation since the last one, as a wheel step: positive y moves the
// content down, the desktop's sign.
fn pointer_scrolled(view: Id, _: objc.Sel, recognizer: Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(view) != 0);
    const state = objc.msg_send(objc.NSInteger, recognizer, "state", .{});
    if (state != gesture_began and state != gesture_changed) return;
    const d = custom_shell.mouse_dispatch() orelse return;
    const p = objc.msg_send(native.CGPoint, recognizer, "locationInView:", .{view});
    const t = objc.msg_send(native.CGPoint, recognizer, "translationInView:", .{view});
    const zero: native.CGPoint = .{ .x = 0, .y = 0 };
    objc.msg_send(void, recognizer, "setTranslation:inView:", .{ zero, view });
    display_link.wake_any();
    d.on_move(d.ctx, @floatCast(p.x), @floatCast(p.y));
    d.on_scroll(d.ctx, @floatCast(t.x), @floatCast(t.y));
}

var g_metal_view_class: ?objc.Class = null;

// A UIView subclass whose +layerClass is CAMetalLayer, so the view's own backing
// layer is the drawable - it resizes with the view, no manual sublayer to track.
fn ensure_metal_view_class() ?objc.Class {
    if (g_metal_view_class) |c| return c;
    const UIView = objc.get_class("UIView") orelse return null;
    const cls = objc.objc_allocateClassPair(UIView, "ZiguiMetalView", 0) orelse return null;
    const meta = objc.object_getClass(@ptrCast(cls)) orelse return null;
    _ = objc.class_addMethod(meta, objc.sel("layerClass"), @ptrCast(&metal_layer_class), "#@:");
    add_touch_methods(cls);
    add_pointer_methods(cls);
    if (comptime semantics.enabled) semantics_bridge.add_view_methods(cls);
    // Light/dark switched (Control Center, a schedule): repaint so the app can follow.
    _ = objc.class_addMethod(
        cls,
        objc.sel("traitCollectionDidChange:"),
        @ptrCast(&trait_changed),
        "v@:@",
    );
    objc.objc_registerClassPair(cls);
    g_metal_view_class = cls;
    return cls;
}

fn trait_changed(_: Id, _: objc.Sel, _: ?Id) callconv(.c) void {
    custom_shell.request_redraw();
}

// The system's light/dark mode, or null before UIKit reports one.
pub fn system_dark() ?bool {
    // The root view controller's traits are current; the thread's currentTraitCollection is
    // only kept up to date inside UIKit's trait callbacks.
    const traits = blk: {
        if (g_root_vc) |vc| break :blk objc.msg_send(?Id, vc, "traitCollection", .{});
        const cls = objc.get_class("UITraitCollection") orelse return null;
        break :blk objc.msg_send(?Id, cls, "currentTraitCollection", .{});
    } orelse return null;
    // UIUserInterfaceStyle: 0 unspecified, 1 light, 2 dark.
    const style = objc.msg_send(isize, traits, "userInterfaceStyle", .{});
    std.debug.assert(style >= 0);
    if (style == 0) return null;
    return style == 2;
}

fn metal_layer_class(_: objc.Class, _: objc.Sel) callconv(.c) objc.Class {
    // CAMetalLayer is always present (QuartzCore is linked); the lookup cannot fail.
    return objc.get_class("CAMetalLayer").?;
}

fn add_touch_methods(cls: objc.Class) void {
    add_method(cls, "touchesBegan:withEvent:", @ptrCast(&touches_began));
    add_method(cls, "touchesMoved:withEvent:", @ptrCast(&touches_moved));
    add_method(cls, "touchesEnded:withEvent:", @ptrCast(&touches_ended));
    add_method(cls, "touchesCancelled:withEvent:", @ptrCast(&touches_cancelled));
}

// "v@:@@" = void return; self, _cmd, NSSet* touches, UIEvent* - the signature all
// four touch selectors share, so one helper installs them.
fn add_method(cls: objc.Class, name: [:0]const u8, imp: *const anyopaque) void {
    _ = objc.class_addMethod(cls, objc.sel(name), imp, "v@:@@");
}

// A touch down hit-tests and presses the control under the finger; the engine fires
// the click on the matching up. iOS view coords are top-left, y-down - the same
// space the engine hit-tests in - so the point passes through unscaled.
fn touches_began(self: Id, _: objc.Sel, touches: Id, _: Id) callconv(.c) void {
    display_link.wake_any(); // an idle-paused loop draws this touch's frame
    const p = touch_point(self, touches) orelse return;
    if (custom_shell.mouse_dispatch()) |d| d.on_down(d.ctx, @floatCast(p.x), @floatCast(p.y));
}

fn touches_moved(self: Id, _: objc.Sel, touches: Id, _: Id) callconv(.c) void {
    display_link.wake_any(); // an idle-paused loop draws this touch's frame
    const p = touch_point(self, touches) orelse return;
    if (custom_shell.touch_move()) |tm| tm.cb(tm.ctx, @floatCast(p.x), @floatCast(p.y));
}

fn touches_ended(_: Id, _: objc.Sel, _: Id, _: Id) callconv(.c) void {
    display_link.wake_any(); // an idle-paused loop draws this touch's frame
    const d = custom_shell.mouse_dispatch() orelse return;
    d.on_up(d.ctx);
    d.on_exit(d.ctx); // touch has no hover, so the release also clears pressed state
}

fn touches_cancelled(_: Id, _: objc.Sel, _: Id, _: Id) callconv(.c) void {
    display_link.wake_any(); // an idle-paused loop draws this touch's frame
    const d = custom_shell.mouse_dispatch() orelse return;
    d.on_exit(d.ctx); // first, so the pending tap drops (a cancel is not a release)
    d.on_up(d.ctx);
}

fn touch_point(view: Id, touches: Id) ?native.CGPoint {
    const touch = objc.msg_send(?Id, touches, "anyObject", .{}) orelse return null;
    return objc.msg_send(native.CGPoint, touch, "locationInView:", .{view});
}

fn ns_string(s: [:0]const u8) Id {
    const NSString = objc.get_class("NSString").?;
    return objc.msg_send(Id, NSString, "stringWithUTF8String:", .{@as([*:0]const u8, s.ptr)});
}
