const std = @import("std");
const objc = @import("objc.zig");

pub const CVDisplayLink = opaque {};
pub const CVReturn = i32;
pub const CVOptionFlags = u64;
pub const CGDirectDisplayID = u32;

pub const kCVReturnSuccess: CVReturn = 0;

pub const CVTimeStamp = extern struct {
    version: u32,
    video_time_scale: i32,
    video_time: i64,
    host_time: u64,
    rate_scalar: f64,
    video_refresh_period: i64,
    smpte_time: CVSMPTETime,
    flags: u64,
    reserved: u64,
};

pub const CVSMPTETime = extern struct {
    subframes: i16,
    subframe_divisor: i16,
    counter: u32,
    time_type: u32,
    flags: u32,
    hours: i16,
    minutes: i16,
    seconds: i16,
    frames: i16,
};

pub const CVDisplayLinkOutputCallback = *const fn (
    display_link: *CVDisplayLink,
    in_now: *const CVTimeStamp,
    in_output_time: *const CVTimeStamp,
    flags_in: CVOptionFlags,
    flags_out: *CVOptionFlags,
    display_link_context: ?*anyopaque,
) callconv(.c) CVReturn;

pub const dispatch_queue_t = *opaque {};
pub const dispatch_source_t = *opaque {};
pub const dispatch_object_t = *opaque {};
pub const dispatch_source_type_t = *const opaque {};
pub const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;

extern "CoreVideo" fn CVDisplayLinkCreateWithActiveCGDisplays(
    display_link_out: **CVDisplayLink,
) CVReturn;
extern "CoreVideo" fn CVDisplayLinkSetOutputCallback(
    display_link: *CVDisplayLink,
    callback: CVDisplayLinkOutputCallback,
    user_info: ?*anyopaque,
) CVReturn;
extern "CoreVideo" fn CVDisplayLinkSetCurrentCGDisplay(
    display_link: *CVDisplayLink,
    display_id: CGDirectDisplayID,
) CVReturn;
extern "CoreVideo" fn CVDisplayLinkStart(display_link: *CVDisplayLink) CVReturn;
extern "CoreVideo" fn CVDisplayLinkStop(display_link: *CVDisplayLink) CVReturn;
extern "CoreVideo" fn CVDisplayLinkRelease(display_link: *CVDisplayLink) void;

// dispatch_get_main_queue() is a macro; underlying symbol is _dispatch_main_q.
extern "c" var _dispatch_main_q: anyopaque;

fn get_main_queue() dispatch_queue_t {
    return @ptrCast(&_dispatch_main_q);
}

extern "c" fn dispatch_source_create(
    type_: dispatch_source_type_t,
    handle: usize,
    mask: usize,
    queue: dispatch_queue_t,
) dispatch_source_t;
extern "c" fn dispatch_source_set_event_handler_f(
    source: dispatch_source_t,
    handler: dispatch_function_t,
) void;
extern "c" fn dispatch_set_context(object: dispatch_object_t, context: ?*anyopaque) void;
extern "c" fn dispatch_resume(object: dispatch_object_t) void;
extern "c" fn dispatch_suspend(object: dispatch_object_t) void;
extern "c" fn dispatch_source_merge_data(source: dispatch_source_t, value: usize) void;
extern "c" fn dispatch_source_cancel(source: dispatch_source_t) void;
extern "c" fn dispatch_release(object: dispatch_object_t) void;

extern "c" var _dispatch_source_type_data_add: anyopaque;
extern "c" fn dispatch_async_f(queue: dispatch_queue_t, ctx: ?*anyopaque, work: dispatch_function_t) void;
extern "c" fn dispatch_after_f(when: u64, queue: dispatch_queue_t, ctx: ?*anyopaque, work: dispatch_function_t) void;
extern "c" fn dispatch_time(when: u64, delta: i64) u64;
extern "c" fn pthread_main_np() c_int;

fn get_dispatch_source_type_data_add() dispatch_source_type_t {
    return @ptrCast(&_dispatch_source_type_data_add);
}

pub const Error = error{
    CVDisplayLinkCreateFailed,
    CVDisplayLinkSetCallbackFailed,
    CVDisplayLinkSetDisplayFailed,
    CVDisplayLinkStartFailed,
};

pub const DisplayLink = struct {
    cv_display_link: ?*CVDisplayLink = null,
    frame_requests: ?dispatch_source_t = null,
    running: bool = false,

    // CV callback fires on a background thread; coalesce frame requests
    // onto the main queue via a data-add dispatch source.
    pub fn init(
        display_id: CGDirectDisplayID,
        context: ?*anyopaque,
        callback: dispatch_function_t,
    ) Error!DisplayLink {
        var self = DisplayLink{};

        const frame_requests = dispatch_source_create(
            get_dispatch_source_type_data_add(),
            0,
            0,
            get_main_queue(),
        );
        self.frame_requests = frame_requests;
        errdefer dispatch_source_cancel(frame_requests); // tear down on any error return below
        dispatch_set_context(@ptrCast(frame_requests), context);
        dispatch_source_set_event_handler_f(frame_requests, callback);

        var cv_display_link: *CVDisplayLink = undefined;
        var result = CVDisplayLinkCreateWithActiveCGDisplays(&cv_display_link);
        if (result != kCVReturnSuccess) return Error.CVDisplayLinkCreateFailed;
        self.cv_display_link = cv_display_link;

        result = CVDisplayLinkSetOutputCallback(
            cv_display_link,
            display_link_callback,
            @ptrCast(frame_requests),
        );
        if (result != kCVReturnSuccess) {
            CVDisplayLinkRelease(cv_display_link);
            return Error.CVDisplayLinkSetCallbackFailed;
        }

        result = CVDisplayLinkSetCurrentCGDisplay(cv_display_link, display_id);
        if (result != kCVReturnSuccess) {
            CVDisplayLinkRelease(cv_display_link);
            return Error.CVDisplayLinkSetDisplayFailed;
        }

        // A link with no slot (more windows than slots) just never pauses.
        if (context) |ctx| _ = claim_slot(ctx, cv_display_link);
        return self;
    }

    pub fn deinit(self: *DisplayLink) void {
        self.stop();
        if (self.cv_display_link) |dl| if (slot_of(dl)) |slot| {
            slot.* = .{};
        };
        // Do NOT CVDisplayLinkRelease: the CV background thread may still
        // be in flight and releasing under that race crashes. Accept the
        // leak - DisplayLink.deinit runs at process exit.
        self.cv_display_link = null;

        if (self.frame_requests) |fr| {
            dispatch_source_cancel(fr);
        }
        self.frame_requests = null;
    }

    pub fn start(self: *DisplayLink) Error!void {
        if (self.running) {
            if (self.cv_display_link) |dl| if (slot_of(dl)) |slot| resume_slot(slot);
            return;
        }
        if (self.cv_display_link) |dl| if (slot_of(dl)) |slot| {
            slot.running = true;
            slot.idle = false;
            slot.quiet = 0;
            slot.timer = 0;
        };

        if (self.frame_requests) |fr| {
            dispatch_resume(@ptrCast(fr));
        }
        if (self.cv_display_link) |dl| {
            const result = CVDisplayLinkStart(dl);
            if (result != kCVReturnSuccess) return Error.CVDisplayLinkStartFailed;
        }
        self.running = true;
    }

    pub fn stop(self: *DisplayLink) void {
        if (!self.running) return;
        if (self.cv_display_link) |dl| if (slot_of(dl)) |slot| {
            slot.running = false;
            slot.idle = false;
            slot.timer = 0;
        };
        if (self.cv_display_link) |dl| _ = CVDisplayLinkStop(dl);
        if (self.frame_requests) |fr| dispatch_suspend(@ptrCast(fr));
        self.running = false;
    }
};

// Idle pause. After each tick the paint loop publishes its window's frame demand. Once a
// window has wanted no frame for QUIET_TICKS ticks in a row its CVDisplayLink stops, so an
// idle window takes no vsync wakeups on either the CV thread or the main thread; a one-shot
// main-queue timer restarts it at the next scheduled redraw, or at the idle cap (the safety
// net the other loops keep for state polled once per frame). Input, a redraw request and a
// finished background job restart it within a frame. The few quiet ticks spare a stop and
// start per event while the pointer moves or a window is resized. All slot state is
// main-thread only; wake_any hops there from other threads.
const MAX_SLOTS = 16;
const QUIET_TICKS = 6;
const FRAME_MS: i32 = 17;
const IDLE_CAP_FLOOR_MS: u32 = 32;
const IDLE_CAP_CEIL_MS: u32 = 10_000;
var g_adaptive = true;
var g_idle_cap_ms: u32 = 250;
// Timer ids, never 0: a dispatch_after cannot be cancelled, so a timer whose id is no longer
// its slot's does nothing when it fires.
var g_next_timer: usize = 0;

const Slot = struct {
    ctx: ?*anyopaque = null, // the paint loop's RunState, as publish_demand names it
    link: ?*CVDisplayLink = null,
    running: bool = false,
    idle: bool = false, // stopped by the idle demand, not by DisplayLink.stop
    quiet: u8 = 0, // ticks in a row that wanted no frame
    timer: usize = 0,
};

var g_slots: [MAX_SLOTS]Slot = @splat(.{});

fn claim_slot(ctx: *anyopaque, link: *CVDisplayLink) ?*Slot {
    std.debug.assert(pthread_main_np() != 0);
    for (&g_slots) |*slot| {
        if (slot.link != null) continue;
        slot.* = .{ .ctx = ctx, .link = link };
        return slot;
    }
    return null;
}

fn slot_of(link: *CVDisplayLink) ?*Slot {
    for (&g_slots) |*slot| if (slot.link == link) return slot;
    return null;
}

fn new_timer() usize {
    g_next_timer +%= 1;
    if (g_next_timer == 0) g_next_timer = 1;
    std.debug.assert(g_next_timer != 0);
    return g_next_timer;
}

// Main thread, after each tick of the window whose RunState is `ctx`: 0 keeps vsync
// pacing, >0 is its next scheduled redraw this many ms out, -1 is nothing scheduled, and
// DEMAND_HIDDEN is nothing scheduled in a hidden window (no idle wakeups).
const DEMAND_HIDDEN: i32 = @import("../../display_link.zig").demand_hidden;
pub fn publish_demand(ctx: *anyopaque, demand_ms: i32) void {
    std.debug.assert(pthread_main_np() != 0);
    std.debug.assert(demand_ms >= DEMAND_HIDDEN);
    const slot = for (&g_slots) |*sl| {
        if (sl.ctx == ctx and sl.link != null) break sl;
    } else return;
    if (!slot.running) return;
    if (!g_adaptive or (demand_ms >= 0 and demand_ms < FRAME_MS)) {
        // A tick already queued when the link stopped can still start an animation.
        if (slot.idle) return resume_slot(slot);
        slot.quiet = 0;
        return;
    }
    if (slot.idle) return;
    if (slot.quiet < QUIET_TICKS) {
        slot.quiet += 1;
        return;
    }
    _ = CVDisplayLinkStop(slot.link.?);
    slot.idle = true;
    // Hidden with nothing scheduled: no timer, the next redraw request restarts the link.
    if (demand_ms == DEMAND_HIDDEN) {
        slot.timer = 0;
        return;
    }
    const cap: i32 = @intCast(g_idle_cap_ms);
    const wait_ms: i32 = if (demand_ms < 0) cap else @min(demand_ms, cap);
    std.debug.assert(wait_ms >= FRAME_MS);
    slot.timer = new_timer();
    const when = dispatch_time(0, @as(i64, wait_ms) * std.time.ns_per_ms);
    dispatch_after_f(when, get_main_queue(), @ptrFromInt(slot.timer), &on_timer);
}

// Restart every idle-stopped link for its next vsync. Any thread.
pub fn wake_any() void {
    if (pthread_main_np() == 0) return dispatch_async_f(get_main_queue(), null, &wake_main);
    wake_main(null);
}

pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    std.debug.assert(pthread_main_np() != 0);
    g_adaptive = enabled;
    g_idle_cap_ms = std.math.clamp(interval_ms, IDLE_CAP_FLOOR_MS, IDLE_CAP_CEIL_MS);
    wake_main(null); // the next ticks re-arm under the new cadence
}

fn wake_main(_: ?*anyopaque) callconv(.c) void {
    for (&g_slots) |*slot| resume_slot(slot);
}

// A timer's tick finds the window as idle as it left it unless something changed, so it
// may stop again on that very tick; input and redraws reset the count instead.
fn on_timer(ctx: ?*anyopaque) callconv(.c) void {
    const id: usize = @intFromPtr(ctx);
    std.debug.assert(id != 0);
    for (&g_slots) |*slot| if (slot.timer == id) {
        resume_slot(slot);
        slot.quiet = QUIET_TICKS;
        return;
    };
}

// A running link needs nothing here: a tick that wants a frame resets its quiet count.
fn resume_slot(slot: *Slot) void {
    std.debug.assert(pthread_main_np() != 0);
    if (!slot.running or !slot.idle) return;
    const link = slot.link orelse return;
    slot.idle = false;
    slot.quiet = 0;
    slot.timer = 0;
    _ = CVDisplayLinkStart(link);
}

// Runs on a CV background thread - signal only, never render here.
fn display_link_callback(
    _: *CVDisplayLink,
    _: *const CVTimeStamp,
    _: *const CVTimeStamp,
    _: CVOptionFlags,
    _: *CVOptionFlags,
    context: ?*anyopaque,
) callconv(.c) CVReturn {
    const frame_requests: dispatch_source_t = @ptrCast(@alignCast(context));
    dispatch_source_merge_data(frame_requests, 1);
    return kCVReturnSuccess;
}

pub fn get_main_display_id() CGDirectDisplayID {
    return CGMainDisplayID();
}

extern "CoreGraphics" fn CGMainDisplayID() CGDirectDisplayID;
