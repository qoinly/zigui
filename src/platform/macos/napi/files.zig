// The Trash through NSFileManager, so the item lands where Finder's Put Back can restore it.
const std = @import("std");
const objc = @import("../objc.zig");
const Id = objc.Id;

pub fn move_to_trash(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    // A zero byte would end the C string early and name another item.
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const cstr: [*:0]const u8 = @ptrCast(&buf);
    const pool = objc.autorelease_pool_push();
    defer objc.autorelease_pool_pop(pool);
    const NSString = objc.get_class("NSString") orelse return false;
    const NSURL = objc.get_class("NSURL") orelse return false;
    const NSFileManager = objc.get_class("NSFileManager") orelse return false;
    const ns = objc.msg_send(?Id, NSString, "stringWithUTF8String:", .{cstr}) orelse return false;
    const url = objc.msg_send(?Id, NSURL, "fileURLWithPath:", .{ns}) orelse return false;
    const fm = objc.msg_send(?Id, NSFileManager, "defaultManager", .{}) orelse return false;
    const no_result: ?*?Id = null;
    const no_err: ?*?Id = null;
    const sel = "trashItemAtURL:resultingItemURL:error:";
    const ok = objc.msg_send(objc.BOOL, fm, sel, .{ url, no_result, no_err });
    return ok != objc.NO;
}
