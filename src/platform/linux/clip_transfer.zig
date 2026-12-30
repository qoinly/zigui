// The app's own clip, and transfers with other apps. A peer may stall, trickle or vanish, so a
// read has one deadline for the whole transfer, and a write never waits.
const std = @import("std");
const builtin = @import("builtin");
const frame_stats = @import("../../frame_stats.zig");
const gpa = @import("../../heap.zig").gpa;
const c = std.c;

pub const TEXT_TIMEOUT_MS: i64 = 500;
// Some apps encode the PNG only when asked, which takes a second or so for a 4K image. Past
// this the window looks hung.
pub const IMAGE_TIMEOUT_MS: i64 = 2000;

const TEXT_BYTES_MAX: usize = 64 * 1024;
const SENDS_MAX = 4;
const PIPE_BYTES: c_int = 1024 * 1024; // the most Linux gives without privileges
// A reader this long without taking anything gives up its slot when another needs one.
const READER_SILENT_MS: i64 = 5000;

pub fn now_ms() i64 {
    return @intCast(frame_stats.now_ns() / std.time.ns_per_ms);
}

pub const Kind = enum { none, text, png };

/// A copy on its way to one reader, with the bytes it started with.
pub const Send = struct {
    reader: u64 = 0, // 0 marks a free slot
    bytes: []const u8 = "",
    offset: usize = 0,
    moved_ms: i64 = 0,
};

/// What this app has on the clipboard, and its copies still going out. A clip replaced while a
/// reader is on it stays until that reader is done; a second one like it cuts the first off, so
/// no more than two are ever held.
pub const Clip = struct {
    kind: Kind = .none,
    bytes: []const u8 = "",
    secret: bool = false,
    replaced: []const u8 = "",
    sends: [SENDS_MAX]Send = @splat(.{}),
    /// Lets go of a reader whose slot was just freed.
    on_end: *const fn (reader: u64) void,

    /// Replaces the clip with a copy of `bytes`. False when memory ran out, which leaves no clip:
    /// keeping the old one until the copy is made would hold a third.
    pub fn hold(clip: *Clip, kind: Kind, bytes: []const u8, secret: bool) bool {
        std.debug.assert(kind != .none);
        std.debug.assert(!secret or kind == .text);
        const len = if (kind == .text) @min(bytes.len, TEXT_BYTES_MAX) else bytes.len;
        clip.release();
        clip.bytes = gpa.dupe(u8, bytes[0..len]) catch return false;
        clip.kind = kind;
        clip.secret = secret;
        return true;
    }

    pub fn release(clip: *Clip) void {
        const bytes = clip.bytes;
        clip.kind = .none;
        clip.bytes = "";
        clip.secret = false;
        if (!clip.is_sending(bytes)) return gpa.free(bytes);
        clip.cut_off(clip.replaced);
        std.debug.assert(clip.replaced.len == 0);
        clip.replaced = bytes;
    }

    /// Copies the clip into `buf`: text as far as it fits, an image whole or not at all.
    pub fn read(clip: *const Clip, kind: Kind, buf: []u8) []const u8 {
        std.debug.assert(kind != .none);
        if (clip.kind != kind) return "";
        if (kind == .png and clip.bytes.len > buf.len) return "";
        const len = @min(clip.bytes.len, buf.len);
        @memcpy(buf[0..len], clip.bytes[0..len]);
        return buf[0..len];
    }

    pub fn find(clip: *Clip, reader: u64) ?*Send {
        std.debug.assert(reader != 0);
        for (&clip.sends) |*send| {
            if (send.reader == reader) return send;
        }
        return null;
    }

    /// Starts over for a reader already known; false when every slot has a live reader.
    pub fn start(clip: *Clip, reader: u64, offset: usize) bool {
        std.debug.assert(clip.kind != .none);
        std.debug.assert(offset < clip.bytes.len);
        const now = now_ms();
        const send = clip.find(reader) orelse clip.find_room(now) orelse return false;
        if (send.reader != 0) clip.end(send);
        send.* = .{ .reader = reader, .bytes = clip.bytes, .offset = offset, .moved_ms = now };
        return true;
    }

    fn find_room(clip: *Clip, now: i64) ?*Send {
        for (&clip.sends) |*send| {
            if (send.reader == 0) return send;
        }
        for (&clip.sends) |*send| {
            std.debug.assert(send.moved_ms <= now);
            if (now - send.moved_ms > READER_SILENT_MS) return send;
        }
        return null;
    }

    pub fn end(clip: *Clip, send: *Send) void {
        std.debug.assert(send.reader != 0);
        const reader = send.reader;
        send.* = .{};
        clip.on_end(reader);
        if (clip.is_sending(clip.replaced)) return;
        gpa.free(clip.replaced);
        clip.replaced = "";
    }

    fn is_sending(clip: *const Clip, bytes: []const u8) bool {
        for (&clip.sends) |*send| {
            if (send.reader != 0 and send.bytes.ptr == bytes.ptr) return true;
        }
        return false;
    }

    fn cut_off(clip: *Clip, bytes: []const u8) void {
        for (&clip.sends) |*send| {
            if (send.reader != 0 and send.bytes.ptr == bytes.ptr) clip.end(send);
        }
        std.debug.assert(!clip.is_sending(bytes));
    }

    /// Sends the clip down `fd` and closes it. What the pipe does not hold at once follows from
    /// continue_pipes. The slot's reader is the pipe, counted from 1.
    pub fn start_pipe(clip: *Clip, fd: c.fd_t) void {
        std.debug.assert(fd >= 0);
        var offset: usize = 0;
        const reader = @as(u64, @intCast(fd)) + 1;
        if (prepare_write(fd) and write_some(fd, clip.bytes, &offset)) {
            if (clip.start(reader, offset)) return;
        }
        close_pipe(reader);
    }

    pub fn continue_pipes(clip: *Clip) void {
        for (&clip.sends, clip.pipes()) |*send, fd| {
            if (fd < 0) continue;
            const before = send.offset;
            if (write_some(fd, send.bytes, &send.offset)) {
                if (send.offset > before) send.moved_ms = now_ms();
            } else clip.end(send);
        }
    }

    /// The pipe each unfinished copy waits on, -1 where there is none.
    pub fn pipes(clip: *const Clip) [SENDS_MAX]c.fd_t {
        var fds: [SENDS_MAX]c.fd_t = undefined;
        for (&fds, &clip.sends) |*fd, *send| fd.* = @intCast(@as(i64, @intCast(send.reader)) - 1);
        return fds;
    }
};

pub fn close_pipe(reader: u64) void {
    std.debug.assert(reader != 0);
    _ = c.close(@intCast(reader - 1));
}

/// Reads until the writer closes, `buf` is full or the time is up; returns what arrived.
pub fn read_pipe(fd: c.fd_t, buf: []u8, timeout_ms: i64) []u8 {
    std.debug.assert(fd >= 0);
    std.debug.assert(timeout_ms > 0);
    const deadline = now_ms() + timeout_ms;
    var len: usize = 0;
    while (len < buf.len) {
        const left = deadline - now_ms();
        if (left <= 0) break;
        var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        const ready = c.poll(&fds, 1, @intCast(left));
        if (ready == 0) break;
        if (ready < 0) {
            if (c.errno(ready) == .INTR) continue;
            break;
        }
        const got = c.read(fd, buf.ptr + len, buf.len - len);
        if (got < 0 and c.errno(got) == .INTR) continue;
        if (got <= 0) break;
        len += @intCast(got);
    }
    std.debug.assert(len <= buf.len);
    return buf[0..len];
}

fn on_sigpipe(_: c.SIG) callconv(.c) void {}

// A reader that closes early must not end the app. A handler rather than SIG_IGN: a child
// process would inherit the ignored signal, while exec resets a handler to the default.
fn guard_sigpipe() void {
    var now: c.Sigaction = undefined;
    if (c.sigaction(.PIPE, null, &now) != 0) return;
    if (now.handler.handler != c.SIG.DFL) return;
    const guard: c.Sigaction = .{
        .handler = .{ .handler = on_sigpipe },
        .mask = std.posix.sigemptyset(),
        .flags = c.SA.RESTART,
    };
    _ = c.sigaction(.PIPE, &guard, null);
}

pub fn prepare_write(fd: c.fd_t) bool {
    std.debug.assert(fd >= 0);
    guard_sigpipe();
    // The loop writes once per frame, so the usual 64 KiB pipe would drag an image out.
    if (builtin.os.tag == .linux) _ = c.fcntl(fd, c.F.SETPIPE_SZ, PIPE_BYTES);
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return false;
    const nonblock: u32 = @bitCast(c.O{ .NONBLOCK = true });
    return c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(nonblock))) == 0;
}

/// Writes what the pipe takes now, moving `offset`. False once the transfer is over: all of it
/// is written or the reader is gone.
pub fn write_some(fd: c.fd_t, bytes: []const u8, offset: *usize) bool {
    std.debug.assert(fd >= 0);
    std.debug.assert(offset.* <= bytes.len);
    while (offset.* < bytes.len) {
        const put = c.write(fd, bytes.ptr + offset.*, bytes.len - offset.*);
        if (put < 0) {
            const err = c.errno(put);
            if (err == .INTR) continue;
            return err == .AGAIN;
        }
        if (put == 0) return false;
        offset.* += @intCast(put);
    }
    return false;
}

const testing = std.testing;

fn open_pipe() ![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    return fds;
}

fn sleep_ms(ms: c_int) void {
    var none: [0]c.pollfd = .{};
    _ = c.poll(&none, 0, ms);
}

const Trickle = struct {
    fd: c.fd_t,
    enough: std.atomic.Value(bool) = .init(false),

    // Ends on its own long after the reader's deadline, in case the reader follows every byte.
    fn run(trickle: *Trickle) void {
        for (0..200) |_| {
            if (trickle.enough.load(.acquire)) break;
            _ = c.write(trickle.fd, "x", 1);
            sleep_ms(10);
        }
        _ = c.close(trickle.fd);
    }
};

test "a writer that trickles is cut off at the deadline, not kept alive by each byte" {
    const fds = try open_pipe();
    defer _ = c.close(fds[0]);
    var trickle: Trickle = .{ .fd = fds[1] };
    try testing.expectEqual(@as(isize, 1), c.write(fds[1], "x", 1));
    const writer = try std.Thread.spawn(.{}, Trickle.run, .{&trickle});
    var buf: [512]u8 = undefined;
    const start = now_ms();
    const got = read_pipe(fds[0], &buf, 100);
    const took = now_ms() - start;
    trickle.enough.store(true, .release);
    writer.join();
    try testing.expect(got.len > 0);
    try testing.expect(took >= 100);
    try testing.expect(took < 1000);
}

test "a writer that stalls leaves what it sent, and a full buffer returns at once" {
    const fds = try open_pipe();
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    try testing.expectEqual(@as(isize, 5), c.write(fds[1], "hello", 5));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("hello", read_pipe(fds[0], &buf, 50));
    try testing.expectEqual(@as(isize, 5), c.write(fds[1], "hello", 5));
    const start = now_ms();
    try testing.expectEqualStrings("hell", read_pipe(fds[0], buf[0..4], 5000));
    try testing.expect(now_ms() - start < 2500);
}

fn is_nonblocking(fd: c.fd_t) bool {
    const flags: c.O = @bitCast(c.fcntl(fd, c.F.GETFL));
    return flags.NONBLOCK;
}

fn pattern(buf: []u8, seed: usize) void {
    for (buf, 0..) |*b, i| b.* = @truncate(i / 251 + i + seed);
}

const TestReader = struct {
    fd: c.fd_t,
    got: []u8,
    len: usize = 0,

    fn open(clip: *Clip, got: []u8) !TestReader {
        const fds = try open_pipe();
        try testing.expect(prepare_write(fds[1]));
        try testing.expect(is_nonblocking(fds[1])); // else the next line could wait forever
        clip.start_pipe(fds[1]);
        return .{ .fd = fds[0], .got = got };
    }

    // Takes what is there and lets the clip go on, until the pipe closes.
    fn finish(reader: *TestReader, clip: *Clip) ![]const u8 {
        defer _ = c.close(reader.fd);
        for (0..10_000) |_| {
            var fds = [_]c.pollfd{.{ .fd = reader.fd, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&fds, 1, 0) > 0) {
                const room = reader.got[reader.len..];
                const got = c.read(reader.fd, room.ptr, room.len);
                if (got <= 0) return reader.got[0..reader.len];
                reader.len += @intCast(got);
            }
            clip.continue_pipes();
        }
        return error.NeverClosed;
    }
};

test "a reader gets the whole clip it asked for, though another one replaces it meanwhile" {
    const len = 3 * 1024 * 1024; // more than any pipe takes at once
    const bytes = try testing.allocator.alloc(u8, len * 2);
    defer testing.allocator.free(bytes);
    const a = bytes[0..len];
    const b = bytes[len..][0..len];
    pattern(a, 0);
    pattern(b, 1);
    const room = len + 1;
    const got = try testing.allocator.alloc(u8, room * 2);
    defer testing.allocator.free(got);
    var clip: Clip = .{ .on_end = close_pipe };
    defer clip.release();

    try testing.expect(clip.hold(.png, a, false));
    var first = try TestReader.open(&clip, got[0..room]);
    try testing.expect(clip.hold(.png, b, false));
    var second = try TestReader.open(&clip, got[room..][0..room]);
    try testing.expectEqualSlices(u8, a, try first.finish(&clip));
    try testing.expectEqual(@as(usize, 0), clip.replaced.len);
    try testing.expect(clip.hold(.text, "text", false));
    try testing.expectEqualSlices(u8, b, try second.finish(&clip));
    try testing.expectEqualStrings("text", clip.bytes);

    // Two at most: with b replaced too, the reader of a is cut off.
    try testing.expect(clip.hold(.png, a, false));
    first = try TestReader.open(&clip, got[0..room]);
    try testing.expect(clip.hold(.png, b, false));
    second = try TestReader.open(&clip, got[room..][0..room]);
    clip.release();
    try testing.expect((try first.finish(&clip)).len < len);
    try testing.expectEqualSlices(u8, b, try second.finish(&clip));
    for (clip.pipes()) |fd| try testing.expectEqual(@as(c.fd_t, -1), fd);
    try testing.expectEqual(@as(usize, 0), clip.replaced.len);
}

test "a reader that closes early ends the copy, not the app, and a child still gets SIGPIPE" {
    var before: c.Sigaction = undefined;
    try testing.expectEqual(@as(c_int, 0), c.sigaction(.PIPE, null, &before));
    defer _ = c.sigaction(.PIPE, &before, null);
    var default = before;
    default.handler = .{ .handler = c.SIG.DFL };
    default.flags = 0;
    try testing.expectEqual(@as(c_int, 0), c.sigaction(.PIPE, &default, null));
    const fds = try open_pipe();
    defer _ = c.close(fds[1]);
    _ = c.close(fds[0]);
    try testing.expect(prepare_write(fds[1]));
    var offset: usize = 0;
    try testing.expect(!write_some(fds[1], "gone", &offset));
    try testing.expectEqual(@as(usize, 0), offset);
    var after: c.Sigaction = undefined;
    try testing.expectEqual(@as(c_int, 0), c.sigaction(.PIPE, null, &after));
    try testing.expect(after.handler.handler != c.SIG.IGN);
}

fn ignore_reader(_: u64) void {}

test "each reader has its own slot, and only a silent one gives way" {
    var clip: Clip = .{ .on_end = ignore_reader };
    defer clip.release();
    try testing.expect(clip.hold(.png, "image", false));
    for (1..SENDS_MAX + 1) |reader| try testing.expect(clip.start(reader, 0));
    try testing.expect(clip.start(2, 3)); // the same reader again takes its own slot
    try testing.expectEqual(@as(usize, 3), clip.find(2).?.offset);
    try testing.expect(!clip.start(99, 0));
    clip.find(3).?.moved_ms -= READER_SILENT_MS + 1;
    try testing.expect(clip.start(99, 0));
    try testing.expectEqual(@as(?*Send, null), clip.find(3));
    for (&clip.sends) |*send| clip.end(send);
}

test "text is cut to what fits, an image is not" {
    var clip: Clip = .{ .on_end = ignore_reader };
    defer clip.release();
    var buf: [3]u8 = undefined;
    try testing.expect(clip.hold(.text, "text", true));
    try testing.expectEqualStrings("tex", clip.read(.text, &buf));
    try testing.expectEqualStrings("", clip.read(.png, &buf));
    try testing.expect(clip.hold(.png, "image", false));
    try testing.expect(!clip.secret);
    try testing.expectEqualStrings("", clip.read(.png, &buf));
}
