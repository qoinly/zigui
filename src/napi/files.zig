// Files the app hands to the system: to the Trash, where the person can still take them back.
const std = @import("std");
const p = @import("platform.zig");
const impl = p.domain("files");

// Move the file or folder at the absolute `path` to the Trash. True when it is there now; false
// when it is missing, the Trash refused it, or the path is too long or holds a zero byte. Never
// deletes. Only macOS has it, so the path is a POSIX one.
pub fn move_to_trash(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');
    if (@hasDecl(impl, "move_to_trash")) return impl.move_to_trash(path);
    p.unsupported("files.move_to_trash");
}
