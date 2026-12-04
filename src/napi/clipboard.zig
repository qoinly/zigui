// Plain-text clipboard, plus an external-change poll for a remote-control loop.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("clipboard");

pub fn read(buf: []u8) []const u8 {
    if (@hasDecl(impl, "read")) return impl.read(buf);
    p.unsupported("clipboard.read");
}
pub fn write(text: []const u8) void {
    if (@hasDecl(impl, "write")) impl.write(text) else p.unsupported("clipboard.write");
}
// A plain write where the platform has no sensitive flag, so callers still clear it themselves.
pub fn write_sensitive(text: []const u8, expire_seconds: u32) void {
    std.debug.assert(expire_seconds > 0);
    std.debug.assert(text.len < std.math.maxInt(u32));
    if (@hasDecl(impl, "write_sensitive")) {
        impl.write_sensitive(text, expire_seconds);
    } else {
        write(text);
    }
}
pub fn changed() bool {
    if (@hasDecl(impl, "changed")) return impl.changed();
    p.unsupported("clipboard.changed");
}
