// macOS notifications via UNUserNotificationCenter and Dock unread badge.
const std = @import("std");
const objc = @import("../objc.zig");
const clean = @import("../../../napi/clean_text.zig").clean;
const Id = objc.Id;

const TITLE_BYTES_MAX: usize = 256;
const BODY_BYTES_MAX: usize = 1024;
var g_delegate: ?Id = null;
var g_notif_seq: u32 = 0;

extern "c" var _NSConcreteStackBlock: anyopaque;
extern "c" fn time(out: ?*c_long) c_long;

// A block holding the request it was made for. The system copies it, `request` along.
const AuthBlock = extern struct { block: objc.Block, request: Id };
const auth_desc: objc.BlockDescriptor = .{ .size = @sizeOf(AuthBlock) };

// UNUserNotificationCenter throws in a program that is not an app bundle, an Info.plist embedded
// in the executable or not.
fn is_app_bundle() bool {
    const NSBundle = objc.get_class("NSBundle") orelse return false;
    const bundle = objc.msg_send(?Id, NSBundle, "mainBundle", .{}) orelse return false;
    if (objc.msg_send(?Id, bundle, "bundleIdentifier", .{}) == null) return false;
    const path = objc.msg_send(?Id, bundle, "bundlePath", .{}) orelse return false;
    const utf8 = objc.msg_send(?[*:0]const u8, path, "UTF8String", .{}) orelse return false;
    return std.mem.endsWith(u8, std.mem.span(utf8), ".app");
}

fn center() ?Id {
    if (!is_app_bundle()) return null;
    const cls = objc.get_class("UNUserNotificationCenter") orelse return null;
    const c = objc.msg_send(?Id, cls, "currentNotificationCenter", .{});
    std.debug.assert(c == null or @intFromPtr(c.?) != 0);
    return c;
}

fn will_present(_: Id, _: objc.Sel, _: Id, _: Id, completion: Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(completion) != 0);
    const blk: *objc.Block = @ptrCast(@alignCast(completion));
    const Invoke = *const fn (*anyopaque, objc.NSUInteger) callconv(.c) void;
    const invoke: Invoke = @ptrCast(@alignCast(blk.invoke));
    std.debug.assert(@intFromPtr(blk.invoke) != 0);
    invoke(@ptrCast(completion), 26); // banner (16) | list (8) | sound (2)
}

// Runs on a system queue, once for each block. A refused request goes nowhere, as the user chose.
fn auth_done(self: *AuthBlock, granted: objc.BOOL, _: ?Id) callconv(.c) void {
    const none: ?*anyopaque = null;
    if (granted != objc.NO) if (center()) |c| {
        const add = "addNotificationRequest:withCompletionHandler:";
        objc.msg_send(void, c, add, .{ self.request, none });
    };
    objc.msg_send(void, self.request, "release", .{});
}

fn ensure_delegate(c: Id) void {
    if (g_delegate != null) return;
    const NSObject = objc.get_class("NSObject") orelse return;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiMacNotifDelegate", 0) orelse return;
    const sel = "userNotificationCenter:willPresentNotification:withCompletionHandler:";
    _ = objc.class_addMethod(cls, objc.sel(sel), @ptrCast(&will_present), "v@:@@@");
    objc.objc_registerClassPair(cls);
    const d = objc.msg_send(Id, objc.alloc(cls), "init", .{});
    g_delegate = d; // the center keeps no hold on it
    objc.msg_send(void, c, "setDelegate:", .{d});
}

fn nsstring_clamped(buf: []u8, s: []const u8) ?Id {
    std.debug.assert(buf.len >= 2);
    const text = clean(buf[0 .. buf.len - 1], s);
    buf[text.len] = 0;
    const NSString = objc.get_class("NSString") orelse return null;
    const cstr: [*:0]const u8 = @ptrCast(buf.ptr);
    return objc.msg_send(?Id, NSString, "stringWithUTF8String:", .{cstr});
}

pub fn post(title: []const u8, body: []const u8) void {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const c = center() orelse return;
    ensure_delegate(c);
    const Content = objc.get_class("UNMutableNotificationContent") orelse return;
    const content = objc.msg_send(Id, objc.alloc(Content), "init", .{});
    _ = objc.msg_send(Id, content, "autorelease", .{});
    var tbuf: [TITLE_BYTES_MAX + 1]u8 = undefined;
    var bbuf: [BODY_BYTES_MAX + 1]u8 = undefined;
    if (nsstring_clamped(&tbuf, title)) |t| objc.msg_send(void, content, "setTitle:", .{t});
    if (nsstring_clamped(&bbuf, body)) |b| objc.msg_send(void, content, "setBody:", .{b});
    const Req = objc.get_class("UNNotificationRequest") orelse return;
    g_notif_seq +%= 1;
    // The time too: an alert of the last run with the same id would be replaced.
    var ibuf: [48]u8 = undefined;
    const at = .{ time(null), g_notif_seq };
    const id_s = std.fmt.bufPrint(&ibuf, "zigui.{d}.{d}", at) catch return;
    var iz: [49]u8 = undefined;
    const ident = nsstring_clamped(&iz, id_s) orelse return;
    const none: ?*anyopaque = null;
    const req = objc.msg_send(
        Id,
        Req,
        "requestWithIdentifier:content:trigger:",
        .{ ident, content, none },
    );
    // Asked every time: the system prompts only once, and holds the answer back until the user
    // gave it, so the first alert waits for them too.
    var block: AuthBlock = .{
        .block = .{
            .isa = &_NSConcreteStackBlock,
            .flags = 0,
            .invoke = @ptrCast(&auth_done),
            .descriptor = &auth_desc,
        },
        .request = objc.msg_send(Id, req, "retain", .{}),
    };
    const badge_sound_alert: objc.NSUInteger = 7;
    objc.msg_send(
        void,
        c,
        "requestAuthorizationWithOptions:completionHandler:",
        .{ badge_sound_alert, &block },
    );
}

pub fn set_badge(count: u32) void {
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const NSApp = objc.get_class("NSApplication") orelse return;
    const app = objc.msg_send(Id, NSApp, "sharedApplication", .{});
    std.debug.assert(@intFromPtr(app) != 0);
    const tile = objc.msg_send(?Id, app, "dockTile", .{}) orelse return;
    std.debug.assert(@intFromPtr(tile) != 0);
    if (count == 0) {
        objc.msg_send(void, tile, "setBadgeLabel:", .{@as(?Id, null)});
        return;
    }
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{count}) catch return;
    std.debug.assert(text.len > 0 and text.len <= buf.len);
    var zbuf: [17]u8 = undefined;
    const ns = nsstring_clamped(&zbuf, text) orelse return;
    objc.msg_send(void, tile, "setBadgeLabel:", .{ns});
}
