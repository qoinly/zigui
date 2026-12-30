// Clipboard via the shell's platform pasteboard.
const std = @import("std");
const cs = @import("../custom_shell.zig");
pub fn read(buf: []u8) []const u8 {
    return cs.pasteboard_read_into(buf);
}
pub fn write(text: []const u8) void {
    cs.pasteboard_write_string(text);
}
// Linux has no clipboard expiry, so the caller's own clear still applies.
pub fn write_sensitive(text: []const u8, expire_seconds: u32) void {
    std.debug.assert(expire_seconds > 0);
    std.debug.assert(text.len < std.math.maxInt(u32));
    cs.pasteboard_write_secret(text);
}
pub fn changed() bool {
    return cs.clipboard_changed_external();
}
pub fn has_image() bool {
    return cs.pasteboard_has_image();
}
pub fn read_image(buf: []u8) []const u8 {
    return cs.pasteboard_read_image(buf);
}
pub fn write_image(png: []const u8) bool {
    return cs.pasteboard_write_image(png);
}
