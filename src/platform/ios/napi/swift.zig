// The app's own Swift (iosApp's swift_sources). call runs an @objc static method of an app
// class by name; the class answers through ZiguiBridge.post(channel, body) from any thread,
// which reaches post() below and waits in the inbox until take() reads it.

const std = @import("std");
const objc = @import("../../macos/objc.zig");
const util = @import("util.zig");
const background = @import("../../../background.zig");
const inbox = @import("../../../napi/inbox.zig");
const app = @import("ios_app");

pub const BODY_MAX = inbox.BODY_MAX;
pub const CHANNEL_MAX = inbox.CHANNEL_MAX;
const NAME_MAX: usize = 255;

var g_inbox: inbox.Inbox = .{};

extern "c" fn class_getClassMethod(cls: objc.Class, name: objc.Sel) ?*anyopaque;

// `class`.`method:`, an `@objc static func method(_ arg: String)`, with `arg`, on this thread.
// False when the class or method isn't there.
pub fn call(class: []const u8, method: []const u8, arg: []const u8) bool {
    std.debug.assert(class.len > 0 and class.len <= NAME_MAX);
    std.debug.assert(method.len > 0 and method.len <= NAME_MAX);
    var class_z: [NAME_MAX + 1]u8 = undefined;
    @memcpy(class_z[0..class.len], class);
    class_z[class.len] = 0;
    const cls = objc.get_class(class_z[0..class.len :0]) orelse return false;
    var sel_z: [NAME_MAX + 2]u8 = undefined;
    @memcpy(sel_z[0..method.len], method);
    sel_z[method.len] = ':';
    sel_z[method.len + 1] = 0;
    const sel = objc.sel(sel_z[0 .. method.len + 1 :0]);
    if (class_getClassMethod(cls, sel) == null) return false;
    const gpa = std.heap.c_allocator;
    const buf = gpa.alloc(u8, arg.len + 1) catch return false;
    defer gpa.free(buf);
    const ns = util.nsstring(buf, arg) orelse return false;
    objc.msg_send_sel(void, cls, sel, .{ns});
    return true;
}

// Swift's withUTF8 hands over a null pointer for an empty string.
fn post(channel: ?[*]const u8, channel_len: usize, body: ?[*]const u8, body_len: usize) callconv(.c) void {
    if (!g_inbox.admits(channel_len, body_len)) return log_drop(.too_big);
    const name = channel orelse return log_drop(g_inbox.record(.too_big));
    const gpa = std.heap.c_allocator;
    const copy = gpa.alloc(u8, body_len) catch return log_drop(g_inbox.record(.out_of_memory));
    if (body_len > 0) {
        const bytes = body orelse {
            gpa.free(copy);
            return log_drop(g_inbox.record(.too_big));
        };
        @memcpy(copy, bytes[0..body_len]);
    }
    if (g_inbox.post_owned(gpa, name[0..channel_len], copy)) |why| return log_drop(why);
    background.nudge();
}

comptime {
    if (app.swift_bridge) @export(&post, .{ .name = "zigui_bridge_post" });
}

fn log_drop(why: inbox.Drop) void {
    std.log.warn("napi.swift: dropped {s}", .{inbox.describe(why)});
}

pub fn dropped() u64 {
    return g_inbox.dropped_count();
}

// The oldest message on `channel`, copied into `out`; null when none waits. A body longer
// than `out` is dropped, logged, so `out` sized BODY_MAX always fits.
pub fn take(channel: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
    std.debug.assert(out.len > 0);
    return switch (g_inbox.take(std.heap.c_allocator, channel, out)) {
        .none => null,
        .body => |b| b,
        .dropped => |why| {
            log_drop(why);
            return null;
        },
    };
}
