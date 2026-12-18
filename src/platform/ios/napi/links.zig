// Outbound links: open a url in Safari (or whichever app claims the scheme), share text or a
// file through the share sheet.
const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const cs = @import("../custom_shell.zig");
const share_types = @import("../../../napi/share_types.zig");
const ShareOutcome = share_types.ShareOutcome;
const Id = objc.Id;

// [[UIApplication sharedApplication] openURL:options:completionHandler:] with an empty
// options dict and no completion handler.
pub fn open_url(url: []const u8) void {
    std.debug.assert(url.len > 0);
    var buf: [2048]u8 = undefined;
    const ns = util.nsstring(&buf, url) orelse return;
    const NSURL = objc.get_class("NSURL") orelse return;
    const nsurl = objc.msg_send(?Id, NSURL, "URLWithString:", .{ns}) orelse return;
    const UIApplication = objc.get_class("UIApplication") orelse return;
    const app = objc.msg_send(Id, UIApplication, "sharedApplication", .{});
    const NSDictionary = objc.get_class("NSDictionary") orelse return;
    const opts = objc.msg_send(Id, NSDictionary, "dictionary", .{});
    const no_handler: ?*anyopaque = null;
    objc.msg_send(void, app, "openURL:options:completionHandler:", .{ nsurl, opts, no_handler });
}

// Share text via the system share sheet (UIActivityViewController), presented modally
// from the key window's root view controller.
pub fn share_text(text: []const u8) void {
    std.debug.assert(text.len > 0);
    var buf: [4096]u8 = undefined;
    const ns = util.nsstring(&buf, text) orelse return;
    const NSArray = objc.get_class("NSArray") orelse return;
    const items = objc.msg_send(Id, NSArray, "arrayWithObject:", .{ns});
    const AVC = objc.get_class("UIActivityViewController") orelse return;
    const nil_acts: ?*anyopaque = null;
    const init_sel = "initWithActivityItems:applicationActivities:";
    const avc = objc.msg_send(Id, objc.alloc(AVC), init_sel, .{ items, nil_acts });
    const root = util.root_vc() orelse return;
    anchor_popover(avc, root);
    const no_completion: ?*anyopaque = null;
    const present_sel = "presentViewController:animated:completion:";
    objc.msg_send(void, root, present_sel, .{ avc, objc.YES, no_completion });
    _ = objc.msg_send(Id, avc, "autorelease", .{}); // present retained it; balance our alloc
}

// On iPad the share sheet is a popover, and UIKit throws when one has no anchor. The call names
// none, so it floats at the middle of the window without an arrow. iPhone has no popover here.
fn anchor_popover(controller: Id, root: Id) void {
    std.debug.assert(@intFromPtr(controller) != 0);
    std.debug.assert(@intFromPtr(root) != 0);
    const popover = objc.msg_send(?Id, controller, "popoverPresentationController", .{}) orelse
        return;
    const view = objc.msg_send(Id, root, "view", .{});
    const b = objc.msg_send(objc.NSRect, view, "bounds", .{});
    const mid: objc.NSRect = .{
        .origin = .{ .x = b.origin.x + b.size.width / 2, .y = b.origin.y + b.size.height / 2 },
        .size = .{ .width = 0, .height = 0 },
    };
    objc.msg_send(void, popover, "setSourceView:", .{view});
    objc.msg_send(void, popover, "setSourceRect:", .{mid});
    const no_arrow: objc.NSUInteger = 0;
    objc.msg_send(void, popover, "setPermittedArrowDirections:", .{no_arrow});
}

// UIKit calls the completion handler on the main thread, the one the render loop polls on, so
// the share state needs no lock.
var g_sharing: bool = false;
var g_share_result: ?ShareOutcome = null;
var g_share_sequence: u32 = 0;
var g_share_folder: [1024]u8 = undefined;
var g_share_folder_len: usize = 0;
var g_share_sheet: ?Id = null;
var g_share_desc: objc.BlockDescriptor = .{ .size = @sizeOf(objc.Block) };
var g_share_block: objc.Block = undefined;
const share_root = "zigui-share";

pub fn share_file(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    _ = mime; // the sheet and the receiving app type the file by its name's extension
    if (g_sharing) {
        if (sheet_up()) return;
        end_share(); // its sheet went without calling back (it never showed)
    }
    if (!share_types.name_ok(name)) return share_failed();
    if (bytes.len > share_types.share_bytes_max) return share_failed();
    const file = stage_share(name, bytes) orelse {
        unstage_share();
        return share_failed();
    };
    if (!present_share(file)) {
        unstage_share();
        return share_failed();
    }
    g_share_result = null;
    g_sharing = true;
}

// How the last share ended, once; null while the sheet is up.
pub fn share_outcome() ?ShareOutcome {
    if (g_sharing) std.debug.assert(g_share_result == null); // in flight: nothing to read yet
    if (g_share_result == .shared) std.debug.assert(g_share_folder_len == 0); // its file is gone
    defer g_share_result = null;
    return g_share_result;
}

// The file's URL in a fresh folder of its own; what an earlier share left (the app was ended
// while its sheet was up) goes first.
fn stage_share(name: []const u8, bytes: []const u8) ?Id {
    std.debug.assert(!g_sharing);
    std.debug.assert(g_share_sequence < std.math.maxInt(u32));
    g_share_folder_len = 0; // the root goes below, with any folder an earlier share kept
    const FM = objc.get_class("NSFileManager") orelse return null;
    const NSData = objc.get_class("NSData") orelse return null;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    const root = share_root_url(fm) orelse return null;
    const no_error: ?*anyopaque = null;
    _ = objc.msg_send(bool, fm, "removeItemAtURL:error:", .{ root, no_error });
    const seconds: i64 = @intFromFloat(@max(0, now_s()));
    g_share_sequence += 1;
    var fbuf: [share_types.folder_name_max]u8 = undefined;
    var fz: [share_types.folder_name_max + 1]u8 = undefined;
    const folder_name = share_types.folder_name(&fbuf, seconds, g_share_sequence);
    const folder_leaf = util.nsstring(&fz, folder_name) orelse return null;
    const folder = objc.msg_send(Id, root, "URLByAppendingPathComponent:", .{folder_leaf});
    const no_attributes: ?Id = null;
    const sel_mkdir = "createDirectoryAtURL:withIntermediateDirectories:attributes:error:";
    if (!objc.msg_send(bool, fm, sel_mkdir, .{ folder, objc.YES, no_attributes, no_error })) {
        return null;
    }
    const folder_path = objc.msg_send(Id, folder, "path", .{});
    g_share_folder_len = util.read_nsstring(folder_path, &g_share_folder).len;
    var nbuf: [share_types.share_name_max + 1]u8 = undefined;
    const leaf = util.nsstring(&nbuf, name) orelse return null;
    const file = objc.msg_send(Id, folder, "URLByAppendingPathComponent:", .{leaf});
    const len: objc.NSUInteger = bytes.len;
    const data = objc.msg_send(?Id, NSData, "dataWithBytes:length:", .{ bytes.ptr, len }) orelse
        return null;
    const complete_protection: objc.NSUInteger = 0x2000_0000; // NSDataWritingFileProtectionComplete
    const sel_write = "writeToURL:options:error:";
    const written = objc.msg_send(bool, data, sel_write, .{ file, complete_protection, no_error });
    if (!written) return null;
    return file;
}

// The shared file holds the app's data: its folder goes once the share is over.
fn unstage_share() void {
    std.debug.assert(g_share_folder_len <= g_share_folder.len);
    if (g_share_folder_len == 0) return;
    defer g_share_folder_len = 0;
    const FM = objc.get_class("NSFileManager") orelse return;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    var buf: [g_share_folder.len + 1]u8 = undefined;
    const path = util.nsstring(&buf, g_share_folder[0..g_share_folder_len]) orelse return;
    const no_error: ?*anyopaque = null;
    _ = objc.msg_send(bool, fm, "removeItemAtPath:error:", .{ path, no_error });
}

fn present_share(file: Id) bool {
    std.debug.assert(@intFromPtr(file) != 0);
    std.debug.assert(!g_sharing);
    const NSArray = objc.get_class("NSArray") orelse return false;
    const AVC = objc.get_class("UIActivityViewController") orelse return false;
    const top = util.top_vc() orelse return false;
    const items = objc.msg_send(Id, NSArray, "arrayWithObject:", .{file});
    const nil_acts: ?*anyopaque = null;
    const init_sel = "initWithActivityItems:applicationActivities:";
    const avc = objc.msg_send(Id, objc.alloc(AVC), init_sel, .{ items, nil_acts });
    std.debug.assert(g_share_sheet == null);
    g_share_sheet = avc; // the +1 from alloc, released by end_share
    anchor_popover(avc, top);
    g_share_block = objc.global_block(@ptrCast(&share_done), &g_share_desc);
    objc.msg_send(void, avc, "setCompletionWithItemsHandler:", .{&g_share_block});
    const no_completion: ?*anyopaque = null;
    const present_sel = "presentViewController:animated:completion:";
    objc.msg_send(void, top, present_sel, .{ avc, objc.YES, no_completion });
    return true;
}

// UIActivityViewController's completion: (activity type, completed, returned items, error).
// A destination the user backs out of (a mail draft discarded) calls it too while the sheet
// stays up for another pick; only no activity (the sheet dismissed), a completion or an error
// ends the share.
fn share_done(
    _: *objc.Block,
    activity: ?Id,
    completed: objc.BOOL,
    _: ?Id,
    err: ?Id,
) callconv(.c) void {
    std.debug.assert(g_share_folder_len <= g_share_folder.len);
    if (!g_sharing) return;
    const shared = completed != objc.NO;
    if (!shared and err == null and activity != null) return;
    end_share();
    g_share_result = if (shared) .shared else if (err != null) .failed else .cancelled;
    std.debug.assert(!g_sharing);
    cs.request_redraw(); // wake the idle loop so the app's next poll lands the outcome
}

fn now_s() f64 {
    const NSDate = objc.get_class("NSDate") orelse return 0;
    const now = objc.msg_send(Id, NSDate, "date", .{});
    return objc.msg_send(f64, now, "timeIntervalSince1970", .{});
}

fn sheet_up() bool {
    std.debug.assert(g_sharing);
    const sheet = g_share_sheet orelse return false;
    return objc.msg_send(?Id, sheet, "presentingViewController", .{}) != null;
}

fn end_share() void {
    std.debug.assert(g_sharing);
    unstage_share();
    if (g_share_sheet) |sheet| {
        // A late call from this sheet must not end the next share.
        const no_handler: ?*anyopaque = null;
        objc.msg_send(void, sheet, "setCompletionWithItemsHandler:", .{no_handler});
        objc.msg_send(void, sheet, "release", .{});
    }
    g_share_sheet = null;
    g_sharing = false;
    std.debug.assert(g_share_folder_len == 0);
}

// What a share left in tmp when the app ended with its sheet up goes at the next launch.
pub fn clear_share_root() void {
    std.debug.assert(!g_sharing);
    std.debug.assert(g_share_folder_len == 0);
    const FM = objc.get_class("NSFileManager") orelse return;
    const fm = objc.msg_send(Id, FM, "defaultManager", .{});
    const root = share_root_url(fm) orelse return;
    const no_error: ?*anyopaque = null;
    _ = objc.msg_send(bool, fm, "removeItemAtURL:error:", .{ root, no_error });
}

fn share_root_url(fm: Id) ?Id {
    const tmp = objc.msg_send(Id, fm, "temporaryDirectory", .{});
    var rbuf: [share_root.len + 1]u8 = undefined;
    const root_leaf = util.nsstring(&rbuf, share_root) orelse return null;
    return objc.msg_send(Id, tmp, "URLByAppendingPathComponent:", .{root_leaf});
}

fn share_failed() void {
    std.debug.assert(!g_sharing);
    std.debug.assert(g_share_folder_len <= g_share_folder.len);
    g_share_result = .failed;
    cs.request_redraw();
}
