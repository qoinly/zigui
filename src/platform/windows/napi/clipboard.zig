// Clipboard via the shell's platform pasteboard.
const cs = @import("../custom_shell.zig");
pub fn read(buf: []u8) []const u8 {
    return cs.pasteboard_read_into(buf);
}
pub fn write(text: []const u8) void {
    cs.pasteboard_write_string(text);
}
// Kept out of clipboard history, the cloud clipboard and monitoring apps. Windows has no
// expiry, so the caller still clears it (expire_seconds is iOS only).
pub fn write_sensitive(text: []const u8, expire_seconds: u32) void {
    _ = expire_seconds;
    cs.pasteboard_write_sensitive(text);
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
