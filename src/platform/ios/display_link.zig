// iOS vsync source: CADisplayLink fires a target selector once per display
// refresh on the run loop it is added to (the main thread here). It fronts the
// cross-platform DisplayLink surface (init/start/stop/deinit) so start_paint_loop
// drives iOS exactly as the desktop links do. CADisplayLink runs on the main
// thread, so - unlike the macOS CVDisplayLink - the paint callback fires directly
// with no cross-thread coalescing.
//
// One fullscreen surface per app, so a single process-global slot holds the link
// state; the target object and selector are built once through the objc runtime.
//
// Idle pause: after each tick the paint loop publishes its frame demand. When nothing
// animates and nothing is dirty the link pauses, so an idle app takes no vsync wakeups;
// a one-shot main-queue timer resumes it at the next scheduled redraw, or at the idle
// cap (the same safety net the desktop loops keep for state polled once per frame).
// Input, a redraw request and a finished background job resume it within one frame.

const std = @import("std");
const objc = @import("../macos/objc.zig");

pub const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;
pub const CGDirectDisplayID = u32;

pub const Error = error{DisplayLinkCreateFailed};

pub fn get_main_display_id() CGDirectDisplayID {
    return 0;
}

const Slot = struct {
    callback: ?dispatch_function_t = null,
    context: ?*anyopaque = null,
    link: ?objc.Id = null, // CADisplayLink, retained while active
    running: bool = false,
    added: bool = false, // already in the run loop (start pauses/unpauses after)
    idle: bool = false, // paused by the idle demand, not by stop
};

var g_slot: Slot = .{};
// The armed idle timer's id. A dispatch_after cannot be cancelled, so a timer whose id
// is no longer current does nothing when it fires. Never 0, so a context is non-null.
var g_timer: usize = 1;

const IDLE_CAP_FLOOR_MS: u32 = 32;
const IDLE_CAP_CEIL_MS: u32 = 10_000;
// A wait shorter than this costs more as a timer than the frames it skips.
const FRAME_MS: i32 = 17;
var g_adaptive = true;
var g_idle_cap_ms: u32 = 250;

extern "c" var _dispatch_main_q: anyopaque;
const Work = *const fn (?*anyopaque) callconv(.c) void;
extern "c" fn dispatch_async_f(queue: *anyopaque, ctx: ?*anyopaque, work: Work) void;
extern "c" fn dispatch_after_f(when: u64, queue: *anyopaque, ctx: ?*anyopaque, work: Work) void;
extern "c" fn dispatch_time(when: u64, delta: i64) u64;
extern "c" fn pthread_main_np() c_int;

pub const DisplayLink = struct {
    active: bool = false,

    pub fn init(
        display_id: CGDirectDisplayID,
        context: ?*anyopaque,
        callback: dispatch_function_t,
    ) Error!DisplayLink {
        std.debug.assert(display_id == 0); // per-display links are not wired
        std.debug.assert(g_slot.callback == null); // one surface, one link
        g_slot = .{ .callback = callback, .context = context };
        g_slot.link = make_link() orelse {
            g_slot = .{};
            return Error.DisplayLinkCreateFailed;
        };
        return .{ .active = true };
    }

    pub fn start(self: *DisplayLink) Error!void {
        std.debug.assert(self.active);
        if (g_slot.running) return resume_link(); // a start also ends an idle pause
        const link = g_slot.link orelse return Error.DisplayLinkCreateFailed;
        g_slot.idle = false;
        g_timer = next_timer(g_timer);
        if (g_slot.added) {
            objc.msg_send(void, link, "setPaused:", .{objc.NO});
        } else {
            const NSRunLoop = objc.get_class("NSRunLoop") orelse
                return Error.DisplayLinkCreateFailed;
            const runloop = objc.msg_send(objc.Id, NSRunLoop, "mainRunLoop", .{});
            objc.msg_send(void, link, "addToRunLoop:forMode:", .{ runloop, default_mode() });
            g_slot.added = true;
        }
        g_slot.running = true;
    }

    pub fn stop(self: *DisplayLink) void {
        std.debug.assert(self.active);
        if (!g_slot.running) return;
        if (g_slot.link) |link| objc.msg_send(void, link, "setPaused:", .{objc.YES});
        g_slot.running = false;
        g_slot.idle = false;
        g_timer = next_timer(g_timer);
    }

    pub fn deinit(self: *DisplayLink) void {
        if (!self.active) return;
        if (g_slot.link) |link| {
            objc.msg_send(void, link, "invalidate", .{}); // drops the link's target retain
            objc.msg_send(void, link, "release", .{});
        }
        g_slot = .{};
        g_timer = next_timer(g_timer);
        self.active = false;
    }
};

// Main thread, after each tick: 0 keeps vsync pacing, >0 is the next scheduled redraw
// this many ms out, -1 is nothing scheduled.
pub fn publish_demand(ctx: *anyopaque, demand_ms: i32) void {
    _ = ctx; // one surface, one link
    std.debug.assert(pthread_main_np() != 0);
    std.debug.assert(demand_ms >= -1);
    if (!g_slot.running) return;
    if (!g_adaptive or (demand_ms >= 0 and demand_ms < FRAME_MS)) return resume_link();
    const cap: i32 = @intCast(g_idle_cap_ms);
    const wait_ms: i32 = if (demand_ms < 0) cap else @min(demand_ms, cap);
    std.debug.assert(wait_ms >= FRAME_MS);
    const link = g_slot.link orelse return;
    if (!g_slot.idle) objc.msg_send(void, link, "setPaused:", .{objc.YES});
    g_slot.idle = true;
    g_timer = next_timer(g_timer);
    const when = dispatch_time(0, @as(i64, wait_ms) * std.time.ns_per_ms);
    dispatch_after_f(when, &_dispatch_main_q, @ptrFromInt(g_timer), &on_timer);
}

// Resume an idle-paused link for the next vsync. Any thread: off the main thread it
// hops there first, as the link and its state are main-thread only.
pub fn wake_any() void {
    if (pthread_main_np() == 0) return dispatch_async_f(&_dispatch_main_q, null, &wake_main);
    resume_link();
}

pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    std.debug.assert(pthread_main_np() != 0);
    g_adaptive = enabled;
    g_idle_cap_ms = std.math.clamp(interval_ms, IDLE_CAP_FLOOR_MS, IDLE_CAP_CEIL_MS);
    resume_link(); // the next tick re-arms under the new cadence
}

fn wake_main(_: ?*anyopaque) callconv(.c) void {
    resume_link();
}

fn on_timer(ctx: ?*anyopaque) callconv(.c) void {
    const id: usize = @intFromPtr(ctx);
    std.debug.assert(id != 0);
    if (id != g_timer) return; // superseded by a wake, a stop or a newer wait
    resume_link();
}

fn resume_link() void {
    if (!g_slot.running or !g_slot.idle) return;
    const link = g_slot.link orelse return;
    g_slot.idle = false;
    g_timer = next_timer(g_timer);
    objc.msg_send(void, link, "setPaused:", .{objc.NO});
}

fn next_timer(id: usize) usize {
    const n = id +% 1;
    const next = if (n == 0) 1 else n;
    std.debug.assert(next != id);
    return next;
}

var g_target_class: ?objc.Class = null;

fn make_link() ?objc.Id {
    const cls = ensure_target_class() orelse return null;
    const target = objc.msg_send(objc.Id, objc.alloc(cls), "init", .{});
    const CADisplayLink = objc.get_class("CADisplayLink") orelse {
        objc.msg_send(void, target, "release", .{});
        return null;
    };
    const link = objc.msg_send(
        objc.Id,
        CADisplayLink,
        "displayLinkWithTarget:selector:",
        .{ target, objc.sel("tick:") },
    );
    std.debug.assert(@intFromPtr(link) != 0);
    // The link retains its target, so drop our init reference; retain the link
    // itself so it outlives the launch autorelease pool. deinit's invalidate then
    // releases the target, leaving nothing live.
    const retained = objc.msg_send(objc.Id, link, "retain", .{});
    objc.msg_send(void, target, "release", .{});
    return retained;
}

fn ensure_target_class() ?objc.Class {
    if (g_target_class) |c| return c;
    const NSObject = objc.get_class("NSObject") orelse return null;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiDisplayTarget", 0) orelse return null;
    _ = objc.class_addMethod(cls, objc.sel("tick:"), @ptrCast(&tick), "v@:@");
    objc.objc_registerClassPair(cls);
    g_target_class = cls;
    return cls;
}

fn tick(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    if (!g_slot.running) return;
    if (g_slot.callback) |cb| cb(g_slot.context);
}

// The default run-loop mode, matched by value (NSRunLoop compares mode strings),
// so a freshly built string is equivalent to NSDefaultRunLoopMode.
fn default_mode() objc.Id {
    const NSString = objc.get_class("NSString").?;
    return objc.msg_send(objc.Id, NSString, "stringWithUTF8String:", .{
        @as([*:0]const u8, "kCFRunLoopDefaultMode"),
    });
}
