const std = @import("std");

pub const dispatch_function_t = *const fn (?*anyopaque) callconv(.c) void;
pub const CGDirectDisplayID = u32;

pub const Error = error{};

// The host drives one canvas, so there is one link: the window that started last.
var g_running: ?DisplayLink = null;

pub fn get_main_display_id() CGDirectDisplayID {
    return 0;
}

pub fn tick() void {
    const link = g_running orelse return;
    link.callback(link.context);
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
