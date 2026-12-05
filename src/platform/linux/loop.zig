// Internal glue between run_forever's poll loop (consumer) and display links
// (producers). Everything is single-threaded: ticks run inline from the poll
// loop between dispatch rounds, so all Vulkan + Wayland work stays on the one
// thread - the windows loop.zig contract without the thread hop.

const std = @import("std");

pub const MAX_VSYNC_LINKS: u32 = 16;

pub const VsyncCallback = *const fn (?*anyopaque) callconv(.c) void;

pub const VsyncSlot = struct {
    callback: ?VsyncCallback = null,
    context: ?*anyopaque = null,
    running: bool = false,
};

pub var vsync_slots: [MAX_VSYNC_LINKS]VsyncSlot = @splat(.{});

pub fn alloc_vsync_slot(callback: VsyncCallback, context: ?*anyopaque) ?u32 {
    std.debug.assert(@intFromPtr(callback) != 0);
    var index: u32 = 0;
    while (index < MAX_VSYNC_LINKS) : (index += 1) {
        const slot = &vsync_slots[index];
        if (slot.callback != null) continue;
        std.debug.assert(!slot.running);
        slot.callback = callback;
        slot.context = context;
        return index + 1;
    }
    return null;
}

pub fn get_vsync_slot(token: u32) ?*VsyncSlot {
    std.debug.assert(token != 0);
    if (token > MAX_VSYNC_LINKS) return null;
    return &vsync_slots[token - 1];
}

pub fn free_vsync_slot(token: u32) void {
    std.debug.assert(token != 0);
    const slot = get_vsync_slot(token) orelse return;
    slot.running = false;
    slot.callback = null;
    slot.context = null;
}

pub fn tick_all() void {
    std.debug.assert(vsync_slots.len == MAX_VSYNC_LINKS);
    for (&vsync_slots) |*slot| {
        if (!slot.running) continue;
        if (slot.callback) |cb| cb(slot.context);
    }
}

// Wakes the poll loop from any thread: a finished background job writes the eventfd and the
// loop, which polls it beside the display fd, ticks at once instead of after its idle sleep.
extern "c" fn eventfd(initval: c_uint, flags: c_int) c_int;
extern "c" fn write(fd: c_int, buf: *const anyopaque, count: usize) isize;
extern "c" fn read(fd: c_int, buf: *anyopaque, count: usize) isize;
const EFD_CLOEXEC: c_int = 0o2000000;
const EFD_NONBLOCK: c_int = 0o4000;

var g_wake_fd = std.atomic.Value(c_int).init(-1);

// The loop's wake fd, made on first use by the loop's own thread; -1 when eventfd failed,
// and the loop then picks completions up at its idle interval as before.
pub fn wake_fd() c_int {
    const have = g_wake_fd.load(.acquire);
    if (have >= 0) return have;
    const fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    std.debug.assert(fd >= -1);
    if (fd >= 0) g_wake_fd.store(fd, .release);
    return fd;
}

pub fn wake() void {
    const fd = g_wake_fd.load(.acquire);
    if (fd < 0) return; // no loop running yet: it will tick on its own
    const one: u64 = 1;
    _ = write(fd, &one, @sizeOf(u64));
}

// Clears the counter after a wake, so the next poll sleeps again.
pub fn drain_wake(fd: c_int) void {
    std.debug.assert(fd >= 0);
    var count: u64 = 0;
    _ = read(fd, &count, @sizeOf(u64));
}

const TestPollFd = extern struct { fd: c_int, events: i16, revents: i16 };
extern "c" fn poll(fds: [*]TestPollFd, count: c_ulong, timeout_ms: c_int) c_int;

test "a wake from another thread ends the loop's sleep, and a drained fd sleeps again" {
    const fd = wake_fd();
    if (fd < 0) return error.SkipZigTest; // no eventfd here: the loop falls back to its interval
    try std.testing.expectEqual(fd, wake_fd()); // made once
    const t = try std.Thread.spawn(.{}, wake, .{});
    var fds = [_]TestPollFd{.{ .fd = fd, .events = 1, .revents = 0 }}; // POLLIN
    try std.testing.expectEqual(@as(c_int, 1), poll(&fds, 1, 5000));
    t.join();
    drain_wake(fd);
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(c_int, 0), poll(&fds, 1, 0));
}
