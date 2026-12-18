// Outbound links: open a url, share text or a file.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("links");
const share_types = @import("share_types.zig");

pub const ShareOutcome = share_types.ShareOutcome;
pub const share_bytes_max = share_types.share_bytes_max;

pub fn open_url(url: []const u8) void {
    if (@hasDecl(impl, "open_url")) impl.open_url(url) else p.unsupported("links.open_url");
}
pub fn share_text(text: []const u8) void {
    if (@hasDecl(impl, "share_text")) impl.share_text(text) else p.unsupported("links.share_text");
}

// Share `bytes` as a file named `name` of type `mime` through the system share sheet (mail,
// messages, save to files, nearby devices). The bytes are copied into a file of the app's own
// before this returns; the file goes once the share is over (iOS) or at the next share
// (Android, where the receiving app may still be reading it). One share at a time: a call while
// one is in flight is ignored. `bytes` is not empty; a name that is not one plain file name,
// or more than share_bytes_max bytes, fails. The outcome comes through share_outcome.
pub fn share_file(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    if (@hasDecl(impl, "share_file")) {
        impl.share_file(name, mime, bytes);
    } else p.unsupported("links.share_file");
}

// How the last share ended, once; null while it is in flight or when none was made.
pub fn share_outcome() ?ShareOutcome {
    if (@hasDecl(impl, "share_outcome")) return impl.share_outcome();
    p.unsupported("links.share_outcome");
}
