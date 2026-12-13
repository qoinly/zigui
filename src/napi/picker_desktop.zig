// The save half of napi.picker on the desktops: the modal save dialog Window.save_file
// raises, then the bytes written straight from memory to the chosen path (no temp file
// beside it). Shared by the macOS, Windows and Linux napi aggregates. The dialog blocks,
// so the outcome is ready when save_bytes returns; save_outcome still yields it once,
// the same as on the phones.
const std = @import("std");
const builtin = @import("builtin");
const window = @import("../window.zig");
const SaveOutcome = @import("picker_types.zig").SaveOutcome;

var g_save_outcome: ?SaveOutcome = null;

// A chosen path, UTF-8; the platform dialogs return at most this much.
const path_max: usize = 1024;

pub fn save_bytes(name: []const u8, mime: []const u8, bytes: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(bytes.len > 0);
    _ = mime; // the dialog filters by the name's extension
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const extension = if (dot) |i| name[i + 1 ..] else "";
    const filter = [_][]const u8{extension};
    const extensions: []const []const u8 = if (extension.len > 0) &filter else &.{};
    var buf: [path_max]u8 = undefined;
    const path = window.save_file(.{
        .default_filename = name,
        .allowed_extensions = extensions,
    }, &buf);
    g_save_outcome = if (path.len == 0)
        .cancelled
    else if (write_file(path, bytes))
        .saved
    else
        .failed;
    std.debug.assert(g_save_outcome != null);
}

pub fn save_outcome() ?SaveOutcome {
    defer g_save_outcome = null;
    return g_save_outcome;
}

pub fn save_result() ?bool {
    const out = save_outcome() orelse return null;
    std.debug.assert(g_save_outcome == null); // yielded once
    return out == .saved;
}

// Write `bytes` to `path`, replacing what is there; a write that fails part way removes
// the file rather than leave a truncated one.
fn write_file(path: []const u8, bytes: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(bytes.len > 0);
    if (path.len >= path_max) return false;
    if (builtin.os.tag == .windows) return write_file_windows(path, bytes);
    return write_file_posix(path, bytes);
}

// Created owner-only: the bytes that come this way are the kind kept from other users.
// A file the user chose to replace keeps its own mode.
const posix_mode: std.c.mode_t = 0o600;

fn write_file_posix(path: []const u8, bytes: []const u8) bool {
    std.debug.assert(path.len < path_max);
    var zbuf: [path_max]u8 = undefined;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&zbuf);
    const flags: std.c.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    };
    const fd = std.c.open(path_z, flags, posix_mode);
    if (fd < 0) return false;
    const ok = write_all_posix(fd, bytes);
    if (std.c.close(fd) != 0 or !ok) {
        _ = std.c.unlink(path_z);
        return false;
    }
    return true;
}

fn write_all_posix(fd: std.c.fd_t, bytes: []const u8) bool {
    std.debug.assert(fd >= 0);
    std.debug.assert(bytes.len > 0);
    var done: usize = 0;
    var attempts: usize = 0;
    // Each pass writes a byte or more, or is a signal's EINTR; a few hundred of those
    // in a row means something else is wrong.
    const attempts_max = bytes.len + 256;
    while (done < bytes.len) : (attempts += 1) {
        if (attempts == attempts_max) return false;
        const rest = bytes[done..];
        const rc = std.c.write(fd, rest.ptr, rest.len);
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return false;
        }
        if (rc == 0) return false;
        done += @intCast(rc);
    }
    std.debug.assert(done == bytes.len);
    return true;
}

const win = struct {
    const HANDLE = *opaque {};
    const GENERIC_WRITE: u32 = 0x40000000;
    const CREATE_ALWAYS: u32 = 2;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    const invalid_handle: usize = std.math.maxInt(usize);
    extern "kernel32" fn CreateFileW(
        name: [*:0]const u16,
        access: u32,
        share: u32,
        security: ?*anyopaque,
        disposition: u32,
        flags: u32,
        template: ?HANDLE,
    ) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn WriteFile(
        file: HANDLE,
        buffer: [*]const u8,
        len: u32,
        written: *u32,
        overlapped: ?*anyopaque,
    ) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(file: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) i32;
};

fn write_file_windows(path: []const u8, bytes: []const u8) bool {
    // UTF-16 never takes more units than the UTF-8 has bytes, and the conversion below writes
    // without checking its room: a path that might not fit is refused, in every build.
    if (path.len >= path_max) return false;
    std.debug.assert(bytes.len <= std.math.maxInt(u32)); // one WriteFile call
    var wbuf: [path_max]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], path) catch return false;
    wbuf[n] = 0;
    const path_w: [*:0]const u16 = @ptrCast(&wbuf);
    const no_share: u32 = 0;
    const file = win.CreateFileW(
        path_w,
        win.GENERIC_WRITE,
        no_share,
        null,
        win.CREATE_ALWAYS,
        win.FILE_ATTRIBUTE_NORMAL,
        null,
    ) orelse return false;
    if (@intFromPtr(file) == win.invalid_handle) return false;
    var written: u32 = 0;
    const wrote = win.WriteFile(file, bytes.ptr, @intCast(bytes.len), &written, null) != 0;
    const closed = win.CloseHandle(file) != 0;
    if (!wrote or !closed or written != bytes.len) {
        _ = win.DeleteFileW(path_w);
        return false;
    }
    return true;
}

test "write_file writes the bytes and replaces what was there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [path_max]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    var path_buf: [path_max]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/kit.pdf", .{dir_buf[0..dir_len]});
    try std.testing.expect(write_file(path, "a longer first body"));
    try std.testing.expect(write_file(path, "second"));
    var read_buf: [64]u8 = undefined;
    const read = try tmp.dir.readFile(std.testing.io, "kit.pdf", &read_buf);
    try std.testing.expectEqualStrings("second", read);
}

test "write_file fails on a missing directory and leaves nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expect(!write_file("/nonexistent-zigui-dir/kit.pdf", "x"));
}

test "save_outcome yields once" {
    g_save_outcome = .saved;
    try std.testing.expectEqual(@as(?SaveOutcome, .saved), save_outcome());
    try std.testing.expectEqual(@as(?SaveOutcome, null), save_outcome());
    g_save_outcome = .cancelled;
    try std.testing.expectEqual(@as(?bool, false), save_result());
    try std.testing.expectEqual(@as(?bool, null), save_result());
}
