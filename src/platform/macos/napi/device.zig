// The one device call a Mac has: marking a path as left out of backups. iOS shares it.
const std = @import("std");
const objc = @import("../objc.zig");
const Id = objc.Id;

extern "c" var NSURLIsExcludedFromBackupKey: Id;

// NSURLIsExcludedFromBackupKey on the path: Time Machine and iCloud and computer backups skip it.
pub fn exclude_from_backup(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const cstr: [*:0]const u8 = @ptrCast(&buf);
    const NSString = objc.get_class("NSString") orelse return false;
    const NSURL = objc.get_class("NSURL") orelse return false;
    const NSNumber = objc.get_class("NSNumber") orelse return false;
    const ns = objc.msg_send(?Id, NSString, "stringWithUTF8String:", .{cstr}) orelse return false;
    const url = objc.msg_send(?Id, NSURL, "fileURLWithPath:", .{ns}) orelse return false;
    const yes = objc.msg_send(Id, NSNumber, "numberWithBool:", .{objc.YES});
    const no_err: ?*?Id = null;
    const ok = objc.msg_send(objc.BOOL, url, "setResourceValue:forKey:error:", .{ yes, NSURLIsExcludedFromBackupKey, no_err });
    std.debug.assert(ok == objc.YES or ok == objc.NO);
    return ok == objc.YES;
}
