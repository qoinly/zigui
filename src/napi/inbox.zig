// The messages an app's own platform code (napi.java's Java, napi.swift's Swift) posted for
// its Zig, waiting for take(). Posted from any thread; taken on the UI thread. A full inbox
// drops what arrives, and one channel holds at most CHANNEL_QUEUE_MAX, so a channel nobody
// reads can't starve the others. A body can be a secret (a sign-in code, an invite), so every
// heap copy of one is zeroed before it is freed. take() hands the caller the last copy, in its
// own buffer: zeroing that one, and anything copied from it, is the caller's.

const std = @import("std");

pub const BODY_MAX: usize = 64 * 1024;
pub const CHANNEL_MAX: usize = 64;
pub const QUEUE_MAX = 32;
pub const CHANNEL_QUEUE_MAX = 16;

pub const Drop = enum { too_big, out_of_memory, full, longer_than_buffer };

const Message = struct { channel_len: u8, channel: [CHANNEL_MAX]u8, body: []u8 };

pub const Inbox = struct {
    lock_flag: std.atomic.Value(bool) = .init(false),
    queue: [QUEUE_MAX]Message = undefined,
    len: usize = 0,
    dropped: std.atomic.Value(u64) = .init(0),

    fn lock(box: *Inbox) void {
        while (box.lock_flag.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(box: *Inbox) void {
        box.lock_flag.store(false, .release);
    }

    // Counts a message dropped before it reached the inbox (its copy couldn't be made).
    pub fn record(box: *Inbox, why: Drop) Drop {
        _ = box.dropped.fetchAdd(1, .monotonic);
        return why;
    }

    // Whether a message this size may be posted; false counts it dropped (too_big).
    pub fn admits(box: *Inbox, channel_len: usize, body_len: usize) bool {
        if (channel_len > 0 and channel_len <= CHANNEL_MAX and body_len <= BODY_MAX) return true;
        _ = box.record(.too_big);
        return false;
    }

    // Queues `body`, which the inbox now owns (allocated with `gpa`); null when queued, else
    // why it was dropped (counted, and the body freed).
    pub fn post_owned(box: *Inbox, gpa: std.mem.Allocator, channel: []const u8, body: []u8) ?Drop {
        std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
        std.debug.assert(body.len <= BODY_MAX);
        var m: Message = .{ .channel_len = @intCast(channel.len), .channel = undefined, .body = body };
        @memcpy(m.channel[0..channel.len], channel);
        box.lock();
        var same: usize = 0;
        for (box.queue[0..box.len]) |q| {
            if (std.mem.eql(u8, q.channel[0..q.channel_len], channel)) same += 1;
        }
        const full = box.len == QUEUE_MAX or same == CHANNEL_QUEUE_MAX;
        if (!full) {
            box.queue[box.len] = m;
            box.len += 1;
        }
        std.debug.assert(box.len <= QUEUE_MAX);
        box.unlock();
        if (!full) return null;
        free_body(gpa, body);
        return box.record(.full);
    }

    // Copies the message in, as post_owned.
    pub fn post(box: *Inbox, gpa: std.mem.Allocator, channel: []const u8, body: []const u8) ?Drop {
        if (!box.admits(channel.len, body.len)) return .too_big;
        const copy = gpa.alloc(u8, body.len) catch return box.record(.out_of_memory);
        @memcpy(copy, body);
        return box.post_owned(gpa, channel, copy);
    }

    pub const Taken = union(enum) { none, body: []const u8, dropped: Drop };

    // The oldest message on `channel`, copied into `out`.
    pub fn take(box: *Inbox, gpa: std.mem.Allocator, channel: []const u8, out: []u8) Taken {
        std.debug.assert(channel.len > 0 and channel.len <= CHANNEL_MAX);
        box.lock();
        var found: ?Message = null;
        for (box.queue[0..box.len], 0..) |m, i| {
            if (!std.mem.eql(u8, m.channel[0..m.channel_len], channel)) continue;
            found = m;
            std.mem.copyForwards(Message, box.queue[i .. box.len - 1], box.queue[i + 1 .. box.len]);
            box.len -= 1;
            break;
        }
        std.debug.assert(box.len < QUEUE_MAX or found == null);
        box.unlock();
        const m = found orelse return .none;
        defer free_body(gpa, m.body);
        if (m.body.len > out.len) return .{ .dropped = box.record(.longer_than_buffer) };
        @memcpy(out[0..m.body.len], m.body);
        return .{ .body = out[0..m.body.len] };
    }

    pub fn dropped_count(box: *Inbox) u64 {
        return box.dropped.load(.monotonic);
    }
};

// A body may hold a secret: nothing of it is left in freed memory. rawFree, as free would only
// write its debug filler over the zeros.
fn free_body(gpa: std.mem.Allocator, body: []u8) void {
    std.crypto.secureZero(u8, body);
    if (body.len > 0) gpa.rawFree(body, .@"1", @returnAddress());
}

pub fn describe(why: Drop) []const u8 {
    return switch (why) {
        .too_big => "a message over its size limit",
        .out_of_memory => "a message, out of memory",
        .full => "a message, its channel or the queue is full",
        .longer_than_buffer => "a message longer than the caller's buffer",
    };
}

const testing = std.testing;

test "messages come out per channel in order, and a full channel drops" {
    var box: Inbox = .{};
    const gpa = testing.allocator;
    var out: [16]u8 = undefined;
    try testing.expect(box.post(gpa, "a", "one") == null);
    try testing.expect(box.post(gpa, "b", "two") == null);
    try testing.expect(box.post(gpa, "a", "three") == null);
    try testing.expectEqualStrings("one", box.take(gpa, "a", &out).body);
    try testing.expectEqualStrings("three", box.take(gpa, "a", &out).body);
    try testing.expect(box.take(gpa, "a", &out) == .none);
    try testing.expectEqualStrings("two", box.take(gpa, "b", &out).body);
    for (0..CHANNEL_QUEUE_MAX) |_| try testing.expect(box.post(gpa, "c", "x") == null);
    try testing.expectEqual(@as(?Drop, .full), box.post(gpa, "c", "x"));
    try testing.expect(box.post(gpa, "d", "y") == null);
    try testing.expectEqual(@as(u64, 1), box.dropped_count());
    while (box.take(gpa, "c", &out) != .none) {}
    try testing.expectEqualStrings("y", box.take(gpa, "d", &out).body);
}

test "too big, too long for the buffer, and no channel are dropped" {
    var box: Inbox = .{};
    const gpa = testing.allocator;
    var small: [2]u8 = undefined;
    try testing.expectEqual(@as(?Drop, .too_big), box.post(gpa, "", "x"));
    const long_channel: [CHANNEL_MAX + 1]u8 = @splat('c');
    try testing.expectEqual(@as(?Drop, .too_big), box.post(gpa, &long_channel, "x"));
    try testing.expect(box.post(gpa, "a", "long") == null);
    try testing.expectEqual(Drop.longer_than_buffer, box.take(gpa, "a", &small).dropped);
    try testing.expectEqual(@as(u64, 3), box.dropped_count());
}

// Fails the test when a buffer is freed with any byte still set: what it held is gone by then.
const ZeroOnFree = struct {
    inner: std.mem.Allocator,
    freed: usize = 0,

    fn allocator(self: *ZeroOnFree) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ZeroOnFree = @ptrCast(@alignCast(ctx));
        return self.inner.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *ZeroOnFree = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *ZeroOnFree = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *ZeroOnFree = @ptrCast(@alignCast(ctx));
        for (m) |b| if (b != 0) @panic("a message body was freed unzeroed");
        self.freed += 1;
        self.inner.rawFree(m, a, ra);
    }
};

test "a message body is zeroed before it is freed, taken or dropped" {
    var check: ZeroOnFree = .{ .inner = testing.allocator };
    const gpa = check.allocator();
    var box: Inbox = .{};
    var out: [16]u8 = undefined;
    var small: [2]u8 = undefined;
    try testing.expect(box.post(gpa, "auth", "code=secret") == null);
    try testing.expectEqualStrings("code=secret", box.take(gpa, "auth", &out).body);
    try testing.expect(box.post(gpa, "auth", "long secret") == null);
    try testing.expectEqual(Drop.longer_than_buffer, box.take(gpa, "auth", &small).dropped);
    for (0..CHANNEL_QUEUE_MAX) |_| try testing.expect(box.post(gpa, "c", "secret") == null);
    try testing.expectEqual(@as(?Drop, .full), box.post(gpa, "c", "secret")); // freed on the spot
    while (box.take(gpa, "c", &out) != .none) {}
    try testing.expectEqual(@as(usize, 3 + CHANNEL_QUEUE_MAX), check.freed);
}
