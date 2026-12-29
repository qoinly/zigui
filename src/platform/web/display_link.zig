const std = @import("std");
const host = @import("host.zig");

pub const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;
pub const CGDirectDisplayID = u32;

pub const Error = error{};

// The host drives one canvas, so there is one link.
var g_running: ?DisplayLink = null;

const FRAME_MS: i32 = 17;
const IDLE_CAP_FLOOR_MS: u32 = 32;
const IDLE_CAP_CEIL_MS: u32 = 10_000;
var g_adaptive = true;
var g_idle_cap_ms: u32 = 250;

pub fn get_main_display_id() CGDirectDisplayID {
    return 0;
}

pub fn tick() void {
    const link = g_running orelse return;
    link.callback(link.context);
}

pub fn publish_demand(ctx: *anyopaque, demand_ms: i32) void {
    std.debug.assert(demand_ms >= -1);
    const link = g_running orelse return;
    std.debug.assert(link.context == ctx);
    if (!g_adaptive or (demand_ms >= 0 and demand_ms < FRAME_MS)) return host.schedule_frame(0);
    const wait_ms = if (demand_ms < 0) g_idle_cap_ms else @min(
        @as(u32, @intCast(demand_ms)),
        g_idle_cap_ms,
    );
    host.schedule_frame(wait_ms);
}

pub fn wake_any() void {
    if (g_running != null) host.schedule_frame(0);
}

pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    g_adaptive = enabled;
    g_idle_cap_ms = std.math.clamp(interval_ms, IDLE_CAP_FLOOR_MS, IDLE_CAP_CEIL_MS);
    wake_any();
}

pub const DisplayLink = struct {
    context: ?*anyopaque,
    callback: dispatch_function_t,

    pub fn init(
        display_id: CGDirectDisplayID,
        context: ?*anyopaque,
        callback: dispatch_function_t,
    ) Error!DisplayLink {
        std.debug.assert(display_id == 0);
        std.debug.assert(context != null);
        return .{ .context = context, .callback = callback };
    }

    pub fn start(self: *DisplayLink) Error!void {
        std.debug.assert(g_running == null);
        g_running = self.*;
        host.schedule_frame(0);
    }

    pub fn stop(self: *DisplayLink) void {
        const running = g_running orelse return;
        std.debug.assert(running.context == self.context);
        g_running = null;
    }

    pub fn deinit(self: *DisplayLink) void {
        self.stop();
    }
};
