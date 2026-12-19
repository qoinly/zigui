// The system file picker. open_file launches it; pending() reports whether a pick is in
// flight (drive a spinner off it - and, since a spinner keeps the loop animating, the
// result lands the moment the pick finishes); take_file yields the chosen file's name
// plus a local path (the picker imports a copy the app can read) once, a few frames
// later. The returned slices live until the next open_file/take_file. Each copy has a folder
// of its own and stays until the app deletes it (the system may still clear tmp and cache);
// a later pick removes only the folders left empty.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("picker");

pub const PickedFile = @import("picker_types.zig").PickedFile;

pub fn open_file() void {
    if (@hasDecl(impl, "open_file")) impl.open_file() else p.unsupported("picker.open_file");
}
pub fn pending() bool {
    if (@hasDecl(impl, "pending")) return impl.pending();
    p.unsupported("picker.pending");
}
pub fn take_file() ?PickedFile {
    if (@hasDecl(impl, "take_file")) return impl.take_file();
    p.unsupported("picker.take_file");
}

// Save `src_path`'s contents to a user-chosen location via the system save picker (async:
// Android's create-document, iOS's document picker in export mode). save_result yields the
// outcome once, a few frames later: true written, false cancelled or failed.
pub fn save_file(name: []const u8, src_path: []const u8) void {
    if (@hasDecl(impl, "save_file")) impl.save_file(name, src_path) else p.unsupported("picker.save_file");
}
pub fn save_result() ?bool {
    if (@hasDecl(impl, "save_result")) return impl.save_result();
    p.unsupported("picker.save_result");
}

pub const SaveOutcome = @import("picker_types.zig").SaveOutcome;

// Save `bytes` to a file the user picks, named `name`, of type `mime`, with no copy of them
// on the app's own disk: for content that must not outlive the save there (a secret, a
// recovery kit). Android's create-document written from memory; iOS's document picker
// choosing a folder the bytes are written into; the desktop save dialog, then a direct
// write. The bytes are copied before this returns, so the caller may (and for a secret,
// should) wipe its buffer right after; the copy zigui holds is zeroed once the save is over.
// One save at a time: a call while one is in flight is ignored. Android takes at most
// 64 MiB and fails a larger save. The outcome comes through save_outcome or save_result.
pub fn save_bytes(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    if (@hasDecl(impl, "save_bytes")) {
        impl.save_bytes(name, mime, bytes);
    } else p.unsupported("picker.save_bytes");
}

// save_result, telling a cancel from a failure where the platform can (iOS, Android, and
// save_bytes on the desktops); elsewhere a false reads as failed. Read it instead of
// save_result, not both: each yields once.
pub fn save_outcome() ?SaveOutcome {
    if (@hasDecl(impl, "save_outcome")) return impl.save_outcome();
    const ok = save_result() orelse return null;
    const out: SaveOutcome = if (ok) .saved else .failed;
    std.debug.assert(out != .cancelled); // a bool can not tell a cancel apart
    std.debug.assert((out == .saved) == ok);
    return out;
}
