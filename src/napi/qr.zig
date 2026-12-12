// Scan a QR code with the camera. scan opens the platform scanner over the app (it asks for
// the camera permission itself); poll result on later frames for how it ended.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("qr");

pub const Outcome = union(enum) {
    // The code's bytes, valid until the next scan.
    text: []const u8,
    // The user closed the scanner (Back, or its close button).
    cancelled,
    // The camera permission was refused.
    denied,
    // No camera, or the app was built without the scanner.
    unavailable,
};

pub const Options = struct {
    // The code is a secret (a recovery phrase on a printed kit): keep the scanner's window, with
    // the camera picture of it, out of screenshots, screen recordings, casts and the recent apps
    // card. Android sets FLAG_SECURE on the scanner's window. A platform with no such protection
    // still opens the scanner.
    secret: bool = false,
};

// Opens the scanner with `prompt` shown under the viewfinder.
pub fn scan(prompt: []const u8) void {
    scan_with(prompt, .{});
}

pub fn scan_with(prompt: []const u8, opts: Options) void {
    std.debug.assert(prompt.len <= 1024); // a line of guidance, not a document
    std.debug.assert(std.unicode.utf8ValidateSlice(prompt));
    if (@hasDecl(impl, "scan_with")) return impl.scan_with(prompt, opts.secret);
    if (@hasDecl(impl, "scan")) impl.scan(prompt) else p.unsupported("qr.scan");
}

// Zeroes every copy of the last scan's bytes zigui keeps, for a code that held a secret (a
// recovery phrase); managed-memory copies (the Java string, AVFoundation's results) can't be.
// The text result() handed out reads as zeros after.
pub fn wipe() void {
    if (@hasDecl(impl, "wipe")) impl.wipe();
}

// The scan's outcome, read once; null until the scanner closes.
pub fn result() ?Outcome {
    if (@hasDecl(impl, "take_result")) {
        const r = impl.take_result() orelse return null;
        std.debug.assert(r.code >= impl.TEXT);
        std.debug.assert(r.code <= impl.UNAVAILABLE);
        std.debug.assert(r.code == impl.TEXT or r.text.len == 0);
        return switch (r.code) {
            impl.TEXT => .{ .text = r.text },
            impl.CANCELLED => .cancelled,
            impl.DENIED => .denied,
            else => .unavailable,
        };
    }
    p.unsupported("qr.result");
}

test "a scan is not a secret one unless asked" {
    try std.testing.expect(!(Options{}).secret);
    try std.testing.expect((Options{ .secret = true }).secret);
}
