// Plain-text clipboard via UIPasteboard.generalPasteboard, plus an external-change poll.
const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const Id = objc.Id;

var g_last_count: objc.NSInteger = -1;

fn general() ?Id {
    const cls = objc.get_class("UIPasteboard") orelse return null;
    return objc.msg_send(Id, cls, "generalPasteboard", .{});
}

pub fn read(buf: []u8) []const u8 {
    const pb = general() orelse return buf[0..0];
    const s = objc.msg_send(?Id, pb, "string", .{}) orelse return buf[0..0];
    return util.read_nsstring(s, buf);
}

// The string is made from the bytes as they are: a copied response body runs far past any
// stack buffer, and one that did not fit used to leave the clipboard unchanged. The app's own
// write moves the change baseline, so changed() reports only other apps' writes.
pub fn write(text: []const u8) void {
    std.debug.assert(text.len < std.math.maxInt(u32));
    const pb = general() orelse return;
    const NSString = objc.get_class("NSString") orelse return;
    const utf8: objc.NSUInteger = 4; // NSUTF8StringEncoding
    const len: objc.NSUInteger = text.len;
    const init = "initWithBytes:length:encoding:";
    const fresh = objc.alloc(NSString);
    const raw = objc.msg_send(?Id, fresh, init, .{ text.ptr, len, utf8 }) orelse return;
    objc.msg_send(void, pb, "setString:", .{raw});
    objc.msg_send(void, raw, "release", .{});
    g_last_count = objc.msg_send(objc.NSInteger, pb, "changeCount", .{});
    std.debug.assert(g_last_count >= 0);
}

// Whether a change baseline is set (after a poll or one of the app's own writes).
pub fn seeded() bool {
    return g_last_count >= 0;
}

// Whether the system pasteboard can be reached at all.
pub fn available() bool {
    return general() != null;
}

// UIPasteboard.changeCount bumps when any app writes the clipboard; reading it (unlike
// .string) raises no paste-permission prompt, so a loop can poll for an external change
// cheaply and read() only when it flips. The first call seeds the baseline.
pub fn changed() bool {
    const pb = general() orelse return false;
    const count = objc.msg_send(objc.NSInteger, pb, "changeCount", .{});
    if (g_last_count < 0) {
        g_last_count = count;
        return false;
    }
    const did = count != g_last_count;
    g_last_count = count;
    return did;
}
