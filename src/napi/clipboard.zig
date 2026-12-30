// Clipboard text and PNG image access, plus an external-change poll.
const std = @import("std");
const p = @import("platform.zig");
const png_file = @import("../image/png.zig");
const impl = p.domain("clipboard");

/// The largest PNG that is read or written.
pub const image_bytes_max: usize = 32 * 1024 * 1024;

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

pub fn has_image() bool {
    if (@hasDecl(impl, "has_image")) return impl.has_image();
    p.unsupported("clipboard.has_image");
}

/// Copies the clipboard image into `buf` as PNG. Empty when there is none, it is broken, it does
/// not fit, or its app takes too long to send it.
pub fn read_image(buf: []u8) []const u8 {
    if (!@hasDecl(impl, "read_image")) p.unsupported("clipboard.read_image");
    if (buf.len == 0) return "";
    const bytes = impl.read_image(buf[0..@min(buf.len, image_bytes_max)]);
    std.debug.assert(bytes.len <= buf.len);
    // Another app wrote these: only a whole PNG gets through, without what may follow it.
    const info = png_file.inspect(bytes) orelse return "";
    return bytes[0..info.len];
}

/// Puts a PNG of at most `image_bytes_max` on the clipboard. False when `png` is not one whole PNG
/// or the clipboard did not take it.
pub fn write_image(png: []const u8) bool {
    if (!@hasDecl(impl, "write_image")) p.unsupported("clipboard.write_image");
    if (png.len > image_bytes_max) return false;
    const info = png_file.inspect(png) orelse return false;
    if (info.len != png.len) return false;
    return impl.write_image(png);
}
