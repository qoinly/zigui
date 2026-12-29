const builtin = @import("builtin");
const is_web = @import("web.zig").is_web;

// Android's vsync source is AChoreographer, not the Linux poll-loop cadence, so
// it gets its own arm ahead of the os.tag switch (Android is os.tag == .linux).
const impl = if (builtin.abi.isAndroid())
    @import("platform/android/display_link.zig")
else if (is_web)
    @import("platform/web/display_link.zig")
else switch (builtin.os.tag) {
    .macos => @import("platform/macos/display_link.zig"),
    .ios => @import("platform/ios/display_link.zig"),
    .windows => @import("platform/windows/display_link.zig"),
    .linux => @import("platform/linux/display_link.zig"),
    else => @compileError("zigui: unsupported OS for display_link"),
};

pub const DisplayLink = impl.DisplayLink;
pub const Error = impl.Error;
pub const PaintCallback = impl.dispatch_function_t;
pub const DisplayId = impl.CGDirectDisplayID;
pub const get_main_display_id = impl.get_main_display_id;

// Idle pause on a display-link-driven platform. One that has it stops a window's link
// while that window's paint loop reports no demand (publish_demand, keyed by the loop's
// RunState) and restarts it on wake_any (callable from any thread); elsewhere both are
// no-ops and the platform's own loop paces itself.
pub const pauses_when_idle = @hasDecl(impl, "publish_demand");

// A window that is hidden and has nothing scheduled: its link parks with no idle wakeups and
// waits for a redraw request, input or a finished background job (the reveal is a redraw).
pub const demand_hidden: i32 = -2;

pub fn publish_demand(ctx: *anyopaque, demand_ms: i32) void {
    if (comptime pauses_when_idle) impl.publish_demand(ctx, demand_ms);
}

pub fn wake_any() void {
    if (comptime pauses_when_idle) impl.wake_any();
}

pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    if (comptime pauses_when_idle) impl.set_idle_poll(enabled, interval_ms);
}
