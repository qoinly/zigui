// Device status: battery + charging via UIDevice, the app's bundle version, and network
// reachability + transport via NWPathMonitor (the Network framework).
const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const cs = @import("../custom_shell.zig");
const Id = objc.Id;

// UIDevice.currentDevice with battery monitoring enabled (idempotent).
fn current() ?Id {
    const cls = objc.get_class("UIDevice") orelse return null;
    const d = objc.msg_send(Id, cls, "currentDevice", .{});
    objc.msg_send(void, d, "setBatteryMonitoringEnabled:", .{objc.YES});
    return d;
}

// UIDevice.batteryLevel is 0..1 (-1 when unknown); scaled to a 0..100 percent.
pub fn battery_level() u8 {
    const d = current() orelse return 0;
    const lvl = objc.msg_send(f32, d, "batteryLevel", .{});
    if (lvl < 0) return 0; // unknown on this device / not monitoring yet
    return @intFromFloat(@min(lvl * 100, 100));
}

// UIDeviceBatteryState: 2 = charging, 3 = full (both on external power).
pub fn charging() bool {
    const d = current() orelse return false;
    const state = objc.msg_send(objc.NSInteger, d, "batteryState", .{});
    return state == 2 or state == 3;
}

// CFBundleShortVersionString from the main bundle's Info.plist - the app's marketing
// version (e.g. "1.2.0"); empty when the key is absent.
// UIDevice's name: since iOS 16 the generic model ("iPhone") unless the app holds the
// user-assigned-name entitlement.
pub fn name(buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const UIDevice = objc.get_class("UIDevice") orelse return buf[0..0];
    const dev = objc.msg_send(?Id, UIDevice, "currentDevice", .{}) orelse return buf[0..0];
    const s = objc.msg_send(?Id, dev, "name", .{}) orelse return buf[0..0];
    const out = util.read_nsstring(s, buf);
    std.debug.assert(out.len <= buf.len);
    return out;
}

pub const exclude_from_backup = @import("../../macos/napi/device.zig").exclude_from_backup;

pub fn app_version(buf: []u8) []const u8 {
    const NSBundle = objc.get_class("NSBundle") orelse return "";
    const bundle = objc.msg_send(?Id, NSBundle, "mainBundle", .{}) orelse return "";
    var kbuf: [40]u8 = undefined;
    const key = util.nsstring(&kbuf, "CFBundleShortVersionString") orelse return "";
    const val = objc.msg_send(?Id, bundle, "objectForInfoDictionaryKey:", .{key}) orelse return "";
    return util.read_nsstring(val, buf);
}

// --- network reachability via NWPathMonitor (Network framework, a plain C API) ---

const NwMonitor = *opaque {};
const NwPath = *opaque {};
extern "c" fn nw_path_monitor_create() ?NwMonitor;
extern "c" fn nw_path_monitor_set_queue(monitor: NwMonitor, queue: *anyopaque) void;
extern "c" fn nw_path_monitor_set_update_handler(
    monitor: NwMonitor,
    handler: *const objc.Block,
) void;
extern "c" fn nw_path_monitor_start(monitor: NwMonitor) void;
extern "c" fn nw_path_get_status(path: NwPath) c_int;
extern "c" fn nw_path_uses_interface_type(path: NwPath, t: c_int) bool;
extern "c" fn dispatch_get_global_queue(identifier: isize, flags: usize) ?*anyopaque;

const PATH_SATISFIED: c_int = 1; // nw_path_status_satisfied
const IFACE_WIFI: c_int = 1; // nw_interface_type_wifi
const IFACE_CELLULAR: c_int = 2; // nw_interface_type_cellular

var g_started: bool = false;
var g_online: bool = false;
var g_net: u8 = 0; // device.Network code: 0 none, 1 wifi, 2 cellular, 3 other
var g_desc: objc.BlockDescriptor = .{ .size = @sizeOf(objc.Block) };
var g_block: objc.Block = undefined;
var g_monitor: ?NwMonitor = null;

// The path-update handler runs on a background queue: cache reachability + transport, wake.
fn path_update(_: *objc.Block, path: ?NwPath) callconv(.c) void {
    const p = path orelse return;
    const sat = nw_path_get_status(p) == PATH_SATISFIED;
    @atomicStore(bool, &g_online, sat, .release);
    var net: u8 = 0;
    if (sat) {
        if (nw_path_uses_interface_type(p, IFACE_WIFI)) {
            net = 1;
        } else if (nw_path_uses_interface_type(p, IFACE_CELLULAR)) {
            net = 2;
        } else net = 3;
    }
    std.debug.assert(net <= 3);
    @atomicStore(u8, &g_net, net, .release);
    cs.request_redraw();
}

// Create + start one monitor on first query; its handler then keeps the cache current.
fn ensure_monitor() void {
    if (g_started) return;
    g_started = true;
    const m = nw_path_monitor_create() orelse return;
    g_monitor = m;
    const q = dispatch_get_global_queue(0, 0) orelse return;
    g_block = objc.global_block(@ptrCast(&path_update), &g_desc);
    nw_path_monitor_set_update_handler(m, &g_block);
    nw_path_monitor_set_queue(m, q);
    nw_path_monitor_start(m);
}

pub fn online() bool {
    ensure_monitor();
    return @atomicLoad(bool, &g_online, .acquire);
}

pub fn network_code() u8 {
    ensure_monitor();
    return @atomicLoad(u8, &g_net, .acquire);
}

// --- a secret kept from capture ---
//
// iOS gives an app no way to refuse a screenshot. What it can do is not be in the picture
// where one is taken without the user looking at the app: the app switcher's snapshot, taken
// as the app stops being active, and a recording or a mirror of the screen. While the app
// asks for it and either holds, an opaque view lies over the window.

var g_secure: bool = false;
var g_scanner: bool = false; // the scanner is up for a code that is a secret
var g_inactive: bool = false;
var g_cover: ?Id = null;
var g_secure_observer: ?Id = null;

pub fn secure_screen(on: bool) void {
    ensure_secure_observer();
    g_secure = on;
    // Every call, not only on a change: a cover that found no window, or one a missed
    // notification left up, is put right by the next frame.
    apply_cover();
}

// Asked after something was put into the window: a cover that is up goes back on top.
pub fn cover_on_top() void {
    apply_cover();
}

// The QR scanner asks for the same cover while it shows a secret code, whatever the app asks.
pub fn secure_scanner(on: bool) void {
    ensure_secure_observer();
    g_scanner = on;
    apply_cover();
}

fn ensure_secure_observer() void {
    if (g_secure_observer != null) return;
    const NSObject = objc.get_class("NSObject") orelse return;
    const Center = objc.get_class("NSNotificationCenter") orelse return;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiSecureObserver", 0) orelse return;
    _ = objc.class_addMethod(cls, objc.sel("resigned:"), @ptrCast(&on_resigned), "v@:@");
    _ = objc.class_addMethod(cls, objc.sel("became:"), @ptrCast(&on_became), "v@:@");
    _ = objc.class_addMethod(cls, objc.sel("captured:"), @ptrCast(&on_captured), "v@:@");
    objc.objc_registerClassPair(cls);
    const obs = objc.msg_send(Id, objc.msg_send(Id, cls, "alloc", .{}), "init", .{});
    const center = objc.msg_send(Id, Center, "defaultCenter", .{});
    const pairs = [_]struct { sel: [:0]const u8, name: []const u8 }{
        .{ .sel = "resigned:", .name = "UIApplicationWillResignActiveNotification" },
        .{ .sel = "became:", .name = "UIApplicationDidBecomeActiveNotification" },
        .{ .sel = "captured:", .name = "UIScreenCapturedDidChangeNotification" },
    };
    const nothing: ?Id = null;
    for (pairs) |pair| {
        var buf: [64]u8 = undefined;
        const note = util.nsstring(&buf, pair.name) orelse continue;
        const add = "addObserver:selector:name:object:";
        objc.msg_send(void, center, add, .{ obs, objc.sel(pair.sel), note, nothing });
    }
    g_secure_observer = obs;
}

fn on_resigned(_: Id, _: objc.Sel, _: Id) callconv(.c) void {
    g_inactive = true;
    apply_cover();
}

fn on_became(_: Id, _: objc.Sel, _: Id) callconv(.c) void {
    g_inactive = false;
    apply_cover();
}

fn on_captured(_: Id, _: objc.Sel, _: Id) callconv(.c) void {
    apply_cover();
    cs.request_redraw();
}

// The screen is being recorded or mirrored (UIScreen.isCaptured).
fn captured() bool {
    const UIScreen = objc.get_class("UIScreen") orelse return false;
    const screen = objc.msg_send(?Id, UIScreen, "mainScreen", .{}) orelse return false;
    return objc.msg_send(objc.BOOL, screen, "isCaptured", .{}) != 0;
}

// Whether the cover is up, from what was asked and where the picture could go.
pub fn covers(secure: bool, inactive: bool, recorded: bool) bool {
    return secure and (inactive or recorded);
}

fn apply_cover() void {
    const want = covers(g_secure or g_scanner, g_inactive, captured());
    // A cover already up is kept on top: a view presented after it (the scanner, opened while
    // a recording runs) is added to the window above it.
    // One the system took out of its window covers nothing: it is let go and made again.
    if (want) if (g_cover) |cover| {
        if (objc.msg_send(?Id, cover, "superview", .{})) |window| {
            const views = objc.msg_send(Id, window, "subviews", .{});
            const last = objc.msg_send(?Id, views, "lastObject", .{});
            if (last != cover) objc.msg_send(void, window, "bringSubviewToFront:", .{cover});
        } else {
            objc.msg_send(void, cover, "release", .{});
            g_cover = null;
        }
    };
    if (want == (g_cover != null)) return;
    if (!want) {
        const cover = g_cover.?;
        objc.msg_send(void, cover, "removeFromSuperview", .{});
        objc.msg_send(void, cover, "release", .{});
        g_cover = null;
        return;
    }
    const window = util.key_window() orelse return; // no window yet: nothing to be seen
    const UIView = objc.get_class("UIView") orelse return;
    const UIColor = objc.get_class("UIColor") orelse return;
    const cover = objc.msg_send(Id, objc.msg_send(Id, UIView, "alloc", .{}), "init", .{});
    objc.msg_send(void, cover, "setFrame:", .{objc.msg_send(objc.NSRect, window, "bounds", .{})});
    // Follows the window through a rotation: flexible width and height.
    objc.msg_send(void, cover, "setAutoresizingMask:", .{@as(objc.NSUInteger, 2 | 16)});
    const black = objc.msg_send(Id, UIColor, "blackColor", .{});
    objc.msg_send(void, cover, "setBackgroundColor:", .{black});
    objc.msg_send(void, window, "addSubview:", .{cover});
    g_cover = cover;
    std.debug.assert(g_cover != null);
}

test "the cover is up only while a secret is asked kept and the picture could leave the screen" {
    try std.testing.expect(!covers(false, true, true));
    try std.testing.expect(!covers(true, false, false));
    try std.testing.expect(covers(true, true, false));
    try std.testing.expect(covers(true, false, true));
}
