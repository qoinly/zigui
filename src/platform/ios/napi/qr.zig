// The camera QR scanner. scan() asks for the camera if it has to, then presents a full-screen
// controller showing the camera with the prompt under it and a Close button. iOS reads the
// codes itself (AVCaptureMetadataOutput), so no frame comes to Zig; the first code it reports
// closes the scanner. The app reads how it ended once through take_result.
//
// Every callback lands on the main thread (the metadata delegate's queue is the main queue, and
// the permission reply hops there), the same thread the render loop polls on, so the state needs
// no lock. Starting and stopping the session block, so they run on a background queue.

const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const cs = @import("../custom_shell.zig");
const qr = @import("../../../qr/qr.zig");
const screen = @import("device.zig");
const Id = objc.Id;

pub const TEXT = 1;
pub const CANCELLED = 2;
pub const DENIED = 3;
pub const UNAVAILABLE = 4;

pub const Taken = struct { code: i32, text: []const u8 };

const PROMPT_MAX = 1024;
const TEXT_MAX = qr.max_text;

extern const AVMediaTypeVideo: Id;
extern const AVMetadataObjectTypeQRCode: Id;
extern const AVLayerVideoGravityResizeAspectFill: Id;
extern "c" var _dispatch_main_q: anyopaque;
const Work = *const fn (?*anyopaque) callconv(.c) void;
extern "c" fn dispatch_async_f(queue: *anyopaque, ctx: ?*anyopaque, work: Work) void;
extern "c" fn dispatch_queue_create(label: [*:0]const u8, attr: ?*anyopaque) ?*anyopaque;

var g_code: i32 = 0; // 0 = nothing since the last take
var g_text: [TEXT_MAX]u8 = undefined;
var g_text_len: usize = 0;
var g_prompt: [PROMPT_MAX + 1]u8 = undefined;
var g_prompt_len: usize = 0;
var g_open = false; // a scanner is asking for the camera or on screen
var g_granted = false;

var g_session: ?Id = null;
var g_output: ?Id = null; // the open scan's output: a closed scan's late reports are ignored
var g_queue: ?*anyopaque = null; // serial: a session's start always runs before its stop
var g_vc: ?Id = null;
var g_preview: ?Id = null;
var g_label: ?Id = null;
var g_close: ?Id = null;
var g_handler: ?Id = null;
var g_vc_class: ?objc.Class = null;

var g_block: objc.Block = undefined;
var g_desc: objc.BlockDescriptor = .{ .size = @sizeOf(objc.Block) };

const AUTHORIZED: objc.NSInteger = 3;
const NOT_DETERMINED: objc.NSInteger = 0;

pub fn scan(prompt: []const u8) void {
    scan_with(prompt, false);
}

// `secret`: what the camera will show is a secret (a recovery kit's code), so while the
// scanner is up the window is covered where napi.device.secure_screen covers it.
pub fn scan_with(prompt: []const u8, secret: bool) void {
    std.debug.assert(prompt.len <= PROMPT_MAX);
    std.debug.assert(std.unicode.utf8ValidateSlice(prompt));
    // A scanner already up takes the secret too: the person may show it the kit.
    if (g_open and !stuck()) return if (secret) screen.secure_scanner(true);
    if (g_open) close(CANCELLED);
    g_code = 0;
    @memcpy(g_prompt[0..prompt.len], prompt);
    g_prompt_len = prompt.len;
    const device_cls = objc.get_class("AVCaptureDevice") orelse return finish(UNAVAILABLE);
    g_open = true;
    screen.secure_scanner(secret);
    const status_sel = "authorizationStatusForMediaType:";
    const status = objc.msg_send(objc.NSInteger, device_cls, status_sel, .{AVMediaTypeVideo});
    if (status == AUTHORIZED) return present();
    if (status != NOT_DETERMINED) return finish(DENIED);
    g_block = objc.global_block(@ptrCast(&on_access), &g_desc);
    const sel = "requestAccessForMediaType:completionHandler:";
    objc.msg_send(void, device_cls, sel, .{ AVMediaTypeVideo, &g_block });
    std.debug.assert(g_open);
}

// The permission reply, on a private queue: hop to the main thread before touching UIKit.
fn on_access(block: *objc.Block, granted: objc.BOOL) callconv(.c) void {
    std.debug.assert(block == &g_block);
    std.debug.assert(granted == objc.NO or granted == objc.YES);
    g_granted = granted != objc.NO;
    dispatch_async_f(&_dispatch_main_q, null, &after_access);
}

fn after_access(ctx: ?*anyopaque) callconv(.c) void {
    std.debug.assert(ctx == null);
    if (!g_open) return; // a stuck scan was given up on meanwhile
    std.debug.assert(g_session == null);
    if (g_granted) present() else finish(DENIED);
}

// A scan whose screen never came up (UIKit drops a present made mid-transition) would block
// every later scan: one that holds a controller nobody presents is given up.
fn stuck() bool {
    std.debug.assert(g_open);
    const vc = g_vc orelse return false; // still asking for the camera
    const shown = objc.msg_send(?Id, vc, "presentingViewController", .{}) != null;
    const coming = objc.msg_send(bool, vc, "isBeingPresented", .{});
    return !shown and !coming;
}

fn present() void {
    std.debug.assert(g_open);
    std.debug.assert(g_session == null);
    const device_cls = objc.get_class("AVCaptureDevice") orelse return finish(UNAVAILABLE);
    // The simulator, and an iPad without a back camera, have no video device.
    const device_sel = "defaultDeviceWithMediaType:";
    const device = objc.msg_send(?Id, device_cls, device_sel, .{AVMediaTypeVideo}) orelse
        return finish(UNAVAILABLE);
    const input_cls = objc.get_class("AVCaptureDeviceInput") orelse return finish(UNAVAILABLE);
    const no_error: ?*anyopaque = null;
    const input_sel = "deviceInputWithDevice:error:";
    const input = objc.msg_send(?Id, input_cls, input_sel, .{ device, no_error }) orelse
        return finish(UNAVAILABLE);
    const session_cls = objc.get_class("AVCaptureSession") orelse return finish(UNAVAILABLE);
    const output_cls = objc.get_class("AVCaptureMetadataOutput") orelse return finish(UNAVAILABLE);
    const session = objc.msg_send(Id, objc.alloc(session_cls), "init", .{});
    g_session = session;
    const output = owned_by_pool(objc.msg_send(Id, objc.alloc(output_cls), "init", .{}));
    g_output = output;
    if (!objc.msg_send(bool, session, "canAddInput:", .{input})) return close(UNAVAILABLE);
    objc.msg_send(void, session, "addInput:", .{input});
    if (!objc.msg_send(bool, session, "canAddOutput:", .{output})) return close(UNAVAILABLE);
    objc.msg_send(void, session, "addOutput:", .{output});
    // The kinds an output reads can only be set once it is in a session.
    const NSArray = objc.get_class("NSArray") orelse return close(UNAVAILABLE);
    const kinds = objc.msg_send(Id, NSArray, "arrayWithObject:", .{AVMetadataObjectTypeQRCode});
    objc.msg_send(void, output, "setMetadataObjectTypes:", .{kinds});
    const handler = ensure_handler() orelse return close(UNAVAILABLE);
    const main_q: *anyopaque = &_dispatch_main_q;
    objc.msg_send(void, output, "setMetadataObjectsDelegate:queue:", .{ handler, main_q });
    if (!build_screen(session, handler)) return close(UNAVAILABLE);
    const q = camera_queue() orelse return close(UNAVAILABLE);
    // The queued start holds its own reference: the session may be closed before it runs.
    _ = objc.msg_send(Id, session, "retain", .{});
    dispatch_async_f(q, session, &start_running);
    std.debug.assert(g_vc != null);
}

// startRunning and stopRunning block, so they leave the main thread; one serial queue keeps a
// session's start before its stop, so a quick Close can't leave the camera on.
fn camera_queue() ?*anyopaque {
    if (g_queue) |q| return q;
    g_queue = dispatch_queue_create("zigui.qr.camera", null);
    std.debug.assert(g_queue == null or @intFromPtr(g_queue.?) != 0);
    return g_queue;
}

fn start_running(ctx: ?*anyopaque) callconv(.c) void {
    std.debug.assert(ctx != null);
    const session: Id = @ptrCast(ctx.?);
    std.debug.assert(@intFromPtr(session) != 0);
    objc.msg_send(void, session, "startRunning", .{});
    objc.msg_send(void, session, "release", .{});
}

// Stop and release a session off the main thread: stopRunning blocks until the camera is off.
fn stop_and_release(ctx: ?*anyopaque) callconv(.c) void {
    std.debug.assert(ctx != null);
    const session: Id = @ptrCast(ctx.?);
    std.debug.assert(@intFromPtr(session) != 0);
    objc.msg_send(void, session, "stopRunning", .{});
    objc.msg_send(void, session, "release", .{});
}

// The camera fills the screen; the prompt sits near the bottom, Close near the top.
fn build_screen(session: Id, handler: Id) bool {
    std.debug.assert(g_vc == null);
    const vc_cls = ensure_vc_class() orelse return false;
    const layer_cls = objc.get_class("AVCaptureVideoPreviewLayer") orelse return false;
    const UILabel = objc.get_class("UILabel") orelse return false;
    const UIButton = objc.get_class("UIButton") orelse return false;
    const UIColor = objc.get_class("UIColor") orelse return false;
    const vc = objc.msg_send(Id, objc.alloc(vc_cls), "init", .{});
    g_vc = vc;
    const view = objc.msg_send(Id, vc, "view", .{});
    const black = objc.msg_send(Id, UIColor, "blackColor", .{});
    objc.msg_send(void, view, "setBackgroundColor:", .{black});
    const preview = objc.msg_send(Id, layer_cls, "layerWithSession:", .{session});
    objc.msg_send(void, preview, "setVideoGravity:", .{AVLayerVideoGravityResizeAspectFill});
    objc.msg_send(void, objc.msg_send(Id, view, "layer", .{}), "addSublayer:", .{preview});
    g_preview = preview;
    const white = objc.msg_send(Id, UIColor, "whiteColor", .{});
    const label = owned_by_pool(objc.msg_send(Id, objc.alloc(UILabel), "init", .{}));
    var pbuf: [PROMPT_MAX + 1]u8 = undefined;
    if (util.nsstring(&pbuf, g_prompt[0..g_prompt_len])) |text| {
        objc.msg_send(void, label, "setText:", .{text});
    }
    objc.msg_send(void, label, "setTextColor:", .{white});
    objc.msg_send(void, label, "setNumberOfLines:", .{@as(objc.NSInteger, 0)});
    objc.msg_send(void, label, "setTextAlignment:", .{@as(objc.NSInteger, 1)}); // center
    objc.msg_send(void, view, "addSubview:", .{label});
    g_label = label;
    const system: objc.NSInteger = 1; // UIButtonTypeSystem
    const button = objc.msg_send(Id, UIButton, "buttonWithType:", .{system});
    var cbuf: [8]u8 = undefined;
    const title = util.nsstring(&cbuf, "Close") orelse return false;
    const normal: objc.NSUInteger = 0;
    objc.msg_send(void, button, "setTitle:forState:", .{ title, normal });
    objc.msg_send(void, button, "setTintColor:", .{white});
    const touch_up_inside: objc.NSUInteger = 1 << 6;
    const target_sel = "addTarget:action:forControlEvents:";
    objc.msg_send(void, button, target_sel, .{ handler, objc.sel("close:"), touch_up_inside });
    objc.msg_send(void, view, "addSubview:", .{button});
    g_close = button;
    const full_screen: objc.NSInteger = 0;
    objc.msg_send(void, vc, "setModalPresentationStyle:", .{full_screen});
    const top = top_vc() orelse return false;
    const no_completion: ?*anyopaque = null;
    const present_sel = "presentViewController:animated:completion:";
    objc.msg_send(void, top, present_sel, .{ vc, objc.YES, no_completion });
    screen.cover_on_top(); // the presentation went into the window above a cover already up
    std.debug.assert(g_preview != null);
    return true;
}

const Insets = extern struct { top: f64, left: f64, bottom: f64, right: f64 };

// UIViewController.viewDidLayoutSubviews: the camera layer has no autoresizing, so it and the
// two controls follow the view's bounds and safe area on every layout (rotation included).
fn did_layout(self: Id, cmd: objc.Sel) callconv(.c) void {
    _ = cmd;
    std.debug.assert(@intFromPtr(self) != 0);
    const base = objc.get_class("UIViewController").?;
    var sup = objc.objc_super{ .receiver = self, .super_class = base };
    objc.msg_send_super(void, &sup, "viewDidLayoutSubviews", .{});
    screen.cover_on_top(); // laid out means in the window: above a cover that was up before
    const view = objc.msg_send(Id, self, "view", .{});
    const b = objc.msg_send(objc.NSRect, view, "bounds", .{});
    const safe = objc.msg_send(Insets, view, "safeAreaInsets", .{});
    if (g_preview) |p| {
        objc.msg_send(void, p, "setFrame:", .{b});
        turn_preview(p, view);
    }
    const w = b.size.width;
    const h = b.size.height;
    const label_frame = rect(24, h - safe.bottom - 96, @max(w - 48, 0), 72);
    if (g_label) |l| objc.msg_send(void, l, "setFrame:", .{label_frame});
    if (g_close) |c| objc.msg_send(void, c, "setFrame:", .{rect(8, safe.top + 4, 88, 44)});
    std.debug.assert(w >= 0 and h >= 0);
}

// The camera's picture is landscape; turn it to the interface's orientation so the preview
// stands upright after a rotation (an iPad in landscape). Codes read either way.
fn turn_preview(preview: Id, view: Id) void {
    std.debug.assert(@intFromPtr(preview) != 0);
    std.debug.assert(@intFromPtr(view) != 0);
    const conn = objc.msg_send(?Id, preview, "connection", .{}) orelse return;
    const window = objc.msg_send(?Id, view, "window", .{}) orelse return;
    const scene = objc.msg_send(?Id, window, "windowScene", .{}) orelse return;
    const orientation = objc.msg_send(objc.NSInteger, scene, "interfaceOrientation", .{});
    if (orientation < 1 or orientation > 4) return; // unknown: leave the preview as it is
    // Rotation angles arrived in iOS 17; before, a connection takes an AVCaptureVideoOrientation,
    // whose raw values are UIInterfaceOrientation's.
    if (responds(conn, "setVideoRotationAngle:")) {
        const angle: f64 = switch (orientation) {
            2 => 270, // portrait upside down
            3 => 0, // landscape right
            4 => 180, // landscape left
            else => 90, // portrait
        };
        if (!objc.msg_send(bool, conn, "isVideoRotationAngleSupported:", .{angle})) return;
        objc.msg_send(void, conn, "setVideoRotationAngle:", .{angle});
    } else if (objc.msg_send(bool, conn, "isVideoOrientationSupported", .{})) {
        objc.msg_send(void, conn, "setVideoOrientation:", .{orientation});
    }
}

fn responds(obj: Id, comptime name: [:0]const u8) bool {
    std.debug.assert(@intFromPtr(obj) != 0);
    std.debug.assert(name.len > 0);
    return objc.msg_send(objc.BOOL, obj, "respondsToSelector:", .{objc.sel(name)}) != 0;
}

fn rect(x: f64, y: f64, w: f64, h: f64) objc.NSRect {
    std.debug.assert(w >= 0 and h >= 0);
    std.debug.assert(!std.math.isNan(x) and !std.math.isNan(y));
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

// AVCaptureMetadataOutputObjectsDelegate: the first QR read ends the scan.
fn did_output(self: Id, cmd: objc.Sel, output: Id, objects: Id, connection: Id) callconv(.c) void {
    _ = self;
    _ = cmd;
    _ = connection;
    std.debug.assert(@intFromPtr(objects) != 0);
    // A report from a scan already closed (its session drains on the camera queue).
    if (!g_open or g_output == null or output != g_output.?) return;
    const n = objc.msg_send(objc.NSUInteger, objects, "count", .{});
    if (n == 0) return;
    const first = objc.msg_send(Id, objects, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    // A code whose bytes are not text has no stringValue: keep looking.
    const s = objc.msg_send(?Id, first, "stringValue", .{}) orelse return;
    const utf8: objc.NSUInteger = 4;
    const bytes = objc.msg_send(objc.NSUInteger, s, "lengthOfBytesUsingEncoding:", .{utf8});
    if (bytes == 0 or bytes > TEXT_MAX) return;
    g_text_len = util.read_nsstring(s, &g_text).len;
    std.debug.assert(g_text_len <= TEXT_MAX);
    close(TEXT);
}

// The Close button's action.
fn on_close(self: Id, cmd: objc.Sel, sender: Id) callconv(.c) void {
    _ = cmd;
    std.debug.assert(@intFromPtr(self) != 0);
    std.debug.assert(@intFromPtr(sender) != 0);
    if (g_open) close(CANCELLED);
}

// End the scan: the camera goes off, the screen goes away, and the outcome waits for the app.
fn close(code: i32) void {
    std.debug.assert(code >= TEXT and code <= UNAVAILABLE);
    std.debug.assert(g_open);
    if (g_session) |s| {
        if (camera_queue()) |q| {
            dispatch_async_f(q, s, &stop_and_release);
        } else {
            objc.msg_send(void, s, "release", .{});
        }
    }
    g_session = null;
    g_output = null;
    if (g_vc) |vc| {
        const no_completion: ?*anyopaque = null;
        const dismiss_sel = "dismissViewControllerAnimated:completion:";
        objc.msg_send(void, vc, dismiss_sel, .{ objc.YES, no_completion });
        objc.msg_send(void, vc, "release", .{});
    }
    g_vc = null;
    g_preview = null;
    g_label = null;
    g_close = null;
    finish(code);
}

fn finish(code: i32) void {
    std.debug.assert(code >= TEXT and code <= UNAVAILABLE);
    std.debug.assert(g_session == null);
    g_code = code;
    g_open = false;
    screen.secure_scanner(false);
    cs.request_redraw(); // wake the idle loop so the app's next poll lands the outcome
}

pub fn wipe() void {
    std.crypto.secureZero(u8, &g_text);
    g_text_len = 0;
    std.debug.assert(std.mem.allEqual(u8, &g_text, 0));
}

pub fn take_result() ?Taken {
    if (g_code == 0) return null;
    const code = g_code;
    g_code = 0;
    std.debug.assert(code >= TEXT and code <= UNAVAILABLE);
    if (code != TEXT) return .{ .code = code, .text = "" };
    std.debug.assert(g_text_len <= TEXT_MAX);
    return .{ .code = code, .text = g_text[0..g_text_len] };
}

// A retained NSObject subclass that is both the metadata delegate and the Close target, built
// once. Neither the output nor the button retains it, so g_handler keeps it alive.
fn ensure_handler() ?Id {
    if (g_handler) |h| return h;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiQrScanHandler", 0) orelse return null;
    const output_sel = "captureOutput:didOutputMetadataObjects:fromConnection:";
    _ = objc.class_addMethod(cls, objc.sel(output_sel), @ptrCast(&did_output), "v@:@@@");
    _ = objc.class_addMethod(cls, objc.sel("close:"), @ptrCast(&on_close), "v@:@");
    objc.objc_registerClassPair(cls);
    const h = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    g_handler = h;
    std.debug.assert(g_handler != null);
    std.debug.assert(@intFromPtr(h) != 0);
    return h;
}

fn ensure_vc_class() ?objc.Class {
    if (g_vc_class) |c| return c;
    const UIViewController = objc.get_class("UIViewController") orelse return null;
    const name = "ZiguiQrScanController";
    const cls = objc.objc_allocateClassPair(UIViewController, name, 0) orelse return null;
    _ = objc.class_addMethod(cls, objc.sel("viewDidLayoutSubviews"), @ptrCast(&did_layout), "v@:");
    objc.objc_registerClassPair(cls);
    g_vc_class = cls;
    std.debug.assert(g_vc_class != null);
    std.debug.assert(@intFromPtr(cls) != 0);
    return cls;
}

// An object made with alloc/init that the current autorelease pool releases: the session, the
// view and the layer that hold it keep it alive as long as they need it.
fn owned_by_pool(obj: Id) Id {
    std.debug.assert(@intFromPtr(obj) != 0);
    const same = objc.msg_send(Id, obj, "autorelease", .{});
    std.debug.assert(same == obj);
    return same;
}

// The controller on top: the root, or the last one it (and each after it) presents.
fn top_vc() ?Id {
    var vc = util.root_vc() orelse return null;
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) { // a stack of presented controllers is shallow
        const next = objc.msg_send(?Id, vc, "presentedViewController", .{}) orelse return vc;
        vc = next;
    }
    std.debug.assert(depth == 8);
    std.debug.assert(@intFromPtr(vc) != 0);
    return vc;
}
