// What the share sheet's file share has in common on every phone: how it ended, its limits,
// and the checks on the name the file is shared under.
const std = @import("std");

// How a share through the system sheet ended: handed to an app or a destination, dismissed
// by the user (no error, show nothing), or failed. Fixed values: Android's activity reports
// them as plain ints.
pub const ShareOutcome = enum(u8) { shared = 0, cancelled = 1, failed = 2 };

// The bytes cross JNI as one byte[] on Android and are held as one NSData on iOS.
pub const share_bytes_max: u32 = 64 * 1024 * 1024;
pub const share_name_max: u32 = 200;
// "<seconds>-<sequence>", unique per call in a process and across launches.
pub const folder_name_max: u32 = 48;

// A name that is one plain file name: not empty, not hidden, no folder part, no control byte.
// The receiving app shows it and may save the file under it.
pub fn name_ok(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name.len > share_name_max) return false;
    if (name[0] == '.') return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7F) return false;
        if (c == '/' or c == '\\' or c == ':') return false;
    }
    std.debug.assert(name.len <= share_name_max);
    return std.unicode.utf8ValidateSlice(name);
}

// The per-share folder the file is written into, so each share has its own path and an older
// one still being read by the receiving app is never overwritten.
pub fn folder_name(buf: *[folder_name_max]u8, now_s: i64, sequence: u32) []const u8 {
    std.debug.assert(now_s >= 0);
    const out = std.fmt.bufPrint(buf, "{d}-{d}", .{ now_s, sequence }) catch unreachable;
    std.debug.assert(out.len > 2);
    std.debug.assert(out.len <= folder_name_max);
    return out;
}

const testing = std.testing;

test "share: a name is one plain file name" {
    try testing.expect(name_ok("notes.txt"));
    try testing.expect(name_ok("Report 2.pdf"));
    try testing.expect(name_ok("r\xc3\xa9sum\xc3\xa9.txt"));
    try testing.expect(!name_ok(""));
    try testing.expect(!name_ok(".hidden"));
    try testing.expect(!name_ok(".."));
    try testing.expect(!name_ok("a/b.txt"));
    try testing.expect(!name_ok("..\\b.txt"));
    try testing.expect(!name_ok("c:x"));
    try testing.expect(!name_ok("a\nb"));
    try testing.expect(!name_ok("bad\xff.txt"));
    var long: [share_name_max + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expect(name_ok(long[0..share_name_max]));
    try testing.expect(!name_ok(&long));
}

test "share: each call gets its own folder" {
    var a: [folder_name_max]u8 = undefined;
    var b: [folder_name_max]u8 = undefined;
    const first = folder_name(&a, 1_797_602_568, 1);
    const second = folder_name(&b, 1_797_602_568, 2);
    try testing.expectEqualStrings("1797602568-1", first);
    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expect(std.mem.indexOfAny(u8, first, "/\\.") == null);
    const widest = folder_name(&a, std.math.maxInt(i64), std.math.maxInt(u32));
    try testing.expect(widest.len <= folder_name_max);
}
