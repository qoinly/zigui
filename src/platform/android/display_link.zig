// Android vsync source: AChoreographer posts a frame callback that fires once
// on the next display refresh, so re-posting from inside it is the run loop -
// the same shape the standalone vsync example proved (12b8066). It fronts the
// cross-platform DisplayLink surface (init/start/stop/deinit) so start_paint_loop
// drives Android exactly as it drives the desktop links.
//
// One NativeActivity owns one fullscreen surface (native.MAX_WINDOWS == 1), so a
// single process-global slot holds the link state; the framework runs the
// looper this posts onto, on the same thread that builds the link.
//
// Idle pause: after each tick the paint loop publishes its frame demand. When nothing
// animates and nothing is dirty the chain stops re-posting, so an idle app takes no vsync
// wakeups; a delayed frame callback resumes it at the next scheduled redraw, or at the idle
// cap (the safety net for state other threads change, as on the desktop loops). Input, a
// redraw request and a finished background job resume it within one frame.

const std = @import("std");
const native = @import("native.zig");

pub const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;
pub const CGDirectDisplayID = u32;

pub const Error = error{NoVsyncSlots};

pub fn get_main_display_id() CGDirectDisplayID {
    return 0;
}

const Slot = struct {
    callback: ?dispatch_function_t = null,
    context: ?*anyopaque = null,
    chor: ?*native.AChoreographer = null,
    running: bool = false,
    // A frame callback is in flight; guards against posting two parallel chains.
    posted: bool = false,
    idle: bool = false, // the chain waits on a delayed callback, not the next vsync
};

var g_slot: Slot = .{};
// The live chain's id, carried as each callback's data. wake() starts a new chain without
// being able to cancel the old one, so a callback of an older chain ends it. Kept out of
// the slot so a teardown never hands a new link the id an old callback still carries.
var g_chain: usize = 1;

const IDLE_CAP_FLOOR_MS: u32 = 32;
const IDLE_CAP_CEIL_MS: u32 = 10_000;
// A wait shorter than this costs more as a delayed post than the frames it skips.
const FRAME_MS: i32 = 17;
var g_adaptive = true;
var g_idle_cap_ms: u32 = 250;

// wake_any off the main thread writes this eventfd; the main looper's callback resumes the
// chain there, as the Choreographer and the slot are main-thread only. Made once on the
// first start and kept for the process, so a worker never writes a closed fd.
var g_wake_fd = std.atomic.Value(i32).init(-1);
// The looper thread's id, 0 until the first start; workers read it to pick their path.
var g_main_tid = std.atomic.Value(i32).init(0);

pub const DisplayLink = struct {
    active: bool = false,

    pub fn init(
        display_id: CGDirectDisplayID,
        context: ?*anyopaque,
        callback: dispatch_function_t,
    ) Error!DisplayLink {
        std.debug.assert(display_id == 0); // per-display links are not wired
        std.debug.assert(@intFromPtr(callback) != 0);
        std.debug.assert(g_slot.callback == null); // one surface, one link
        g_slot = .{ .callback = callback, .context = context };
        g_chain = next_chain(g_chain);
        return .{ .active = true };
    }

    pub fn start(self: *DisplayLink) Error!void {
        std.debug.assert(self.active);
        if (g_slot.running) return resume_idle(); // a start also ends an idle pause
        g_slot.running = true;
        g_slot.chor = native.AChoreographer_getInstance();
        if (g_slot.chor != null) ensure_wake_fd();
        // No frame clock (a looper-less thread) cannot pace presents; draw one
        // frame so the surface at least shows its first content.
        if (g_slot.chor == null) {
            if (g_slot.callback) |cb| cb(g_slot.context);
            return;
        }
        // A fresh chain: a wait still pending from before a stop must not hold the first frame.
        wake();
        std.debug.assert(g_slot.posted); // a paced link always has its first frame queued
    }

    pub fn stop(self: *DisplayLink) void {
        std.debug.assert(self.active);
        g_slot.running = false;
        g_slot.idle = false;
        // A pending idle wait still fires; on_vsync sees the link stopped and ends there.
        std.debug.assert(!g_slot.running);
    }

    pub fn deinit(self: *DisplayLink) void {
        if (!self.active) return;
        g_slot = .{};
        self.active = false;
    }
};

// Force one more frame callback. Main-thread only (the Choreographer runs on the same
// thread as the JNI callbacks). A native result that lands app state off the render path
// (e.g. a document-picker result on resume) calls this so the loop draws even if a frame
// posted before backgrounding never fired, leaving the vsync chain stalled (posted stuck).
pub fn wake() void {
    if (!g_slot.running) return;
    const before = g_chain;
    g_chain = next_chain(before);
    std.debug.assert(g_chain != before);
    std.debug.assert(g_slot.callback != null); // running implies a link was built
    g_slot.idle = false; // the new chain supersedes a pending idle wait
    g_slot.posted = false;
    post();
}

// Main thread, after each tick: 0 keeps vsync pacing, >0 is the next scheduled redraw
// this many ms out, -1 is nothing scheduled.
pub fn publish_demand(ctx: *anyopaque, demand_ms: i32) void {
    _ = ctx; // one surface, one link
    std.debug.assert(demand_ms >= -1);
    std.debug.assert(on_main_thread());
    if (!g_slot.running) return;
    if (!g_adaptive or (demand_ms >= 0 and demand_ms < FRAME_MS)) return;
    const chor = g_slot.chor orelse return;
    const cap: i32 = @intCast(g_idle_cap_ms);
    const wait_ms: i32 = if (demand_ms < 0) cap else @min(demand_ms, cap);
    std.debug.assert(wait_ms >= FRAME_MS);
    // A fresh chain id orphans the vsync callback a wake may have posted during this tick;
    // posted stays set so on_vsync's re-post after the tick leaves the wait alone.
    g_chain = next_chain(g_chain);
    g_slot.idle = true;
    g_slot.posted = true;
    const data: *anyopaque = @ptrFromInt(g_chain);
    native.AChoreographer_postFrameCallbackDelayed(chor, on_vsync, data, wait_ms);
}

// Resume an idle chain for the next vsync. Any thread: off the main thread it signals the
// main looper, which resumes it there.
pub fn wake_any() void {
    const main = g_main_tid.load(.acquire);
    if (main == 0) return; // no link started yet: its first start posts a frame anyway
    std.debug.assert(main > 0);
    if (std.os.linux.gettid() == main) return resume_idle();
    const fd = g_wake_fd.load(.acquire);
    if (fd < 0) return; // eventfd refused: the idle cap still picks the change up
    const one: u64 = 1;
    const rc = std.os.linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
    // The fd is never closed, so only a full counter (EAGAIN, a wake already owed) can fail.
    std.debug.assert(std.os.linux.errno(rc) != .BADF);
}

// Main thread (root.set_idle_poll's caller): the cadence a paused chain wakes at.
pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    std.debug.assert(on_main_thread());
    g_adaptive = enabled;
    g_idle_cap_ms = std.math.clamp(interval_ms, IDLE_CAP_FLOOR_MS, IDLE_CAP_CEIL_MS);
    std.debug.assert(g_idle_cap_ms >= FRAME_MS);
    resume_idle(); // the next tick re-arms under the new cadence
}

fn resume_idle() void {
    if (!g_slot.running or !g_slot.idle) return;
    std.debug.assert(g_slot.chor != null); // only a paced chain goes idle
    wake();
    std.debug.assert(!g_slot.idle);
}

fn on_main_thread() bool {
    const main = g_main_tid.load(.acquire);
    std.debug.assert(main >= 0);
    // Before the first start nothing runs or pauses, so no thread can disturb the slot.
    if (main == 0) return true;
    const me = std.os.linux.gettid();
    std.debug.assert(me > 0);
    return me == main;
}

fn ensure_wake_fd() void {
    if (g_main_tid.load(.acquire) != 0) return; // set up once per process
    const tid = std.os.linux.gettid();
    std.debug.assert(tid > 0);
    // Without a looper or the fd a worker's wake waits for the idle cap instead; the tid
    // is still kept so main-thread wakes take the direct path.
    const looper = native.ALooper_forThread() orelse return g_main_tid.store(tid, .release);
    const flags = std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK;
    const rc = std.os.linux.eventfd(0, flags);
    if (std.os.linux.errno(rc) != .SUCCESS) return g_main_tid.store(tid, .release);
    const fd: i32 = @intCast(rc);
    std.debug.assert(fd >= 0);
    const ident = native.ALOOPER_POLL_CALLBACK;
    const events = native.ALOOPER_EVENT_INPUT;
    if (native.ALooper_addFd(looper, fd, ident, events, on_wake_fd, null) != 1) {
        _ = std.os.linux.close(fd);
        return g_main_tid.store(tid, .release);
    }
    g_wake_fd.store(fd, .release);
    g_main_tid.store(tid, .release); // last: a worker that sees the tid also sees the fd
}

// The main looper saw a wake_any from another thread; return 1 to stay registered.
fn on_wake_fd(fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int {
    _ = events;
    _ = data;
    std.debug.assert(fd >= 0);
    std.debug.assert(fd == g_wake_fd.load(.acquire));
    var count: u64 = 0;
    _ = std.os.linux.read(fd, std.mem.asBytes(&count), @sizeOf(u64)); // drain, else it refires
    resume_idle();
    return 1;
}

// Chain ids skip 0, so every callback's data is a non-null pointer.
fn next_chain(id: usize) usize {
    const n = id +% 1;
    const next = if (n == 0) 1 else n;
    std.debug.assert(next != 0);
    std.debug.assert(next != id);
    return next;
}

fn post() void {
    if (!g_slot.running or g_slot.posted) return;
    const chor = g_slot.chor orelse return;
    g_slot.posted = true;
    std.debug.assert(g_chain != 0);
    std.debug.assert(g_slot.callback != null);
    const data: *anyopaque = @ptrFromInt(g_chain);
    native.AChoreographer_postFrameCallback(chor, on_vsync, data);
}

fn on_vsync(frame_time_nanos: i64, data: ?*anyopaque) callconv(.c) void {
    _ = frame_time_nanos;
    const chain: usize = if (data) |p| @intFromPtr(p) else 0;
    std.debug.assert(chain != 0);
    // A chain wake() replaced: dropping it here keeps one callback per vsync, where
    // re-posting would leave both chains running and multiply with every wake.
    if (chain != g_chain) return;
    g_slot.posted = false;
    g_slot.idle = false; // an idle wait's deadline or cap came due
    // A teardown between the post and this fire clears the slot; do nothing then.
    if (!g_slot.running) return;
    std.debug.assert(g_slot.chor != null);
    if (g_slot.callback) |cb| cb(g_slot.context);
    post();
}
