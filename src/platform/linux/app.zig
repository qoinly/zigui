// run_forever owns a poll loop over the display fd: protocol listeners and the
// display-link ticks all run on this one thread, so rendering stays
// single-threaded - the same contract the Windows message loop keeps.

const std = @import("std");
const wl = @import("wayland.zig");
const xcb = @import("xcb.zig");
const loop = @import("loop.zig");
const backend = @import("backend.zig");
const shell = @import("custom_shell.zig");
const x11_shell = @import("x11_shell.zig");
const wayland_shell = @import("wayland_shell.zig");
const paint = @import("../../window/paint.zig");

const pollfd = extern struct { fd: i32, events: i16, revents: i16 };
extern "c" fn poll(fds: [*]pollfd, count: c_ulong, timeout_ms: c_int) c_int;
const POLLIN: i16 = 1;
const POLLOUT: i16 = 4;
const POLLERR: i16 = 8;
const POLLHUP: i16 = 16;
const POLLNVAL: i16 = 32;

// Set when the display server went away under the running app (the compositor or X server
// exited or crashed): run_forever then returns instead of polling a dead socket, which reports
// readable at once forever and would spin a core. App.run turns it into error.DisplayLost.
pub var display_lost: bool = false;

fn lose_display(server: []const u8, code: i32, revents: i16) void {
    std.debug.assert(!display_lost);
    std.debug.assert(server.len > 0);
    const fmt = "{s}: the display connection was lost (error {d}, poll 0x{x}); quitting";
    std.log.err(fmt, .{ server, code, @as(u16, @bitCast(revents)) });
    display_lost = true;
}

fn hung_up(fd: pollfd) bool {
    std.debug.assert(fd.fd >= 0);
    std.debug.assert(fd.events != 0);
    return (fd.revents & (POLLHUP | POLLERR | POLLNVAL)) != 0;
}
// Tick cadence: ~120Hz polling halves worst-case input latency vs one display
// frame; an idle tick costs two reads and a dirty check, and the FIFO
// swapchain paces real presents to the refresh rate.
const TICK_MS: c_int = 8;

// Adaptive idle poll (X11 and Wayland). When enabled (default) the loop sleeps up to
// `g_idle_cap_ms` between wakeups while nothing animates instead of the fixed TICK_MS,
// so an idle window wakes a few times a second rather than ~125. An animation still
// polls at TICK_MS, and a scheduled redraw (caret blink) is honoured within the cap.
// X11 autorepeat is server-side, so a held key still wakes the poll via its fd;
// Wayland's is the client's, so the sleep is cut short at the next repeat
// (wayland_timeout). The interval is floored so it can never become a busy-spin.
const IDLE_CAP_FLOOR_MS: c_int = 32;
const IDLE_CAP_CEIL_MS: c_int = 10_000;
var g_adaptive_poll: bool = true;
var g_idle_cap_ms: c_int = 250;

// Toggle adaptive idle polling and set the idle wakeup interval (ms). The interval
// is clamped to [32, 10000] so a caller can never request a busy-spin.
pub fn set_idle_poll(enabled: bool, interval_ms: u32) void {
    g_adaptive_poll = enabled;
    const req: c_int = @intCast(@min(interval_ms, @as(u32, @intCast(IDLE_CAP_CEIL_MS))));
    g_idle_cap_ms = std.math.clamp(req, IDLE_CAP_FLOOR_MS, IDLE_CAP_CEIL_MS);
}

// The next poll timeout from the render layer's reported state (set during the
// prior tick_all): TICK_MS while animating, the nearest scheduled redraw clamped
// into [TICK_MS, cap] otherwise, or the full cap when fully idle.
fn adaptive_timeout() c_int {
    if (!g_adaptive_poll) return TICK_MS;
    if (paint.wants_fast_poll) return TICK_MS;
    if (paint.soonest_deadline_ms < 0) return g_idle_cap_ms;
    return std.math.clamp(@as(c_int, paint.soonest_deadline_ms), TICK_MS, g_idle_cap_ms);
}

// The adaptive timeout, cut short while a held key is due to repeat: Wayland leaves key
// repeat to the client, so the loop must wake for it.
fn wayland_timeout() c_int {
    const t = adaptive_timeout();
    std.debug.assert(t >= 0);
    const wait = shell.key_repeat_wait_ms() orelse return t;
    std.debug.assert(wait >= 0);
    return @min(t, @as(c_int, @intCast(@min(wait, std.math.maxInt(c_int)))));
}

pub const ActivationPolicy = enum { regular, accessory, prohibited };

pub const Error = error{InitFailed};

pub const App = struct {
    pub fn init() Error!App {
        backend.resolve() catch return error.InitFailed;
        if (backend.active == .wayland) {
            std.debug.assert(wl.conn.display != null);
            std.debug.assert(wl.conn.compositor != null);
        } else {
            std.debug.assert(xcb.conn != null);
        }
        return .{};
    }

    pub fn deinit(self: App) void {
        _ = self;
        switch (backend.active) {
            .wayland => wl.disconnect(),
            .x11 => xcb.disconnect(),
        }
    }

    // No dock/activation concept on Linux; kept for API parity.
    pub fn set_activation_policy(self: App, policy: ActivationPolicy) void {
        _ = self;
        _ = policy;
    }

    // No app menu bar on Linux; kept for API parity so shared examples compile.
    pub fn install_edit_menu(self: App) void {
        _ = self;
    }

    // No-op: the custom shell's close path already requests quit for the first
    // window, so closing it ends run_forever. Kept for API parity.
    pub fn quit_on_last_window_closed(self: App) void {
        _ = self;
    }

    pub fn run_forever(self: App) void {
        _ = self;
        switch (backend.active) {
            .wayland => run_wayland(),
            .x11 => run_x11(),
        }
    }

    fn run_wayland() void {
        std.debug.assert(wl.conn.display != null);
        std.debug.assert(!wl.quit_requested);
        const wake = loop.wake_fd();
        var timeout: c_int = 0; // render the first frame immediately
        while (!wl.quit_requested) {
            // prepare_read drains queued events first; quit is set by listeners
            // on this thread, so the flag is re-checked every iteration.
            const dispatched = wl.prepare_read() orelse {
                lose_display("wayland", wl.display_error(), 0);
                break;
            };
            // Events another reader queued during the last tick were just handled; they may
            // have asked for a frame, so tick again before sleeping.
            if (dispatched > 0) timeout = 0;
            wl.flush();
            const send_fds = wayland_shell.g_clip.pipes();
            var fds: [2 + send_fds.len]pollfd = undefined; // poll skips an fd of -1
            fds[0] = .{ .fd = wl.display_fd(), .events = POLLIN, .revents = 0 };
            fds[1] = .{ .fd = wake, .events = POLLIN, .revents = 0 };
            for (fds[2..], send_fds) |*entry, fd| {
                entry.* = .{ .fd = fd, .events = POLLOUT, .revents = 0 };
            }
            const rc = poll(&fds, fds.len, timeout);
            if (rc > 0 and (fds[0].revents & POLLIN) != 0) {
                wl.read_events();
            } else {
                wl.cancel_read();
            }
            if (hung_up(fds[0]) or wl.display_error() != 0) {
                lose_display("wayland", wl.display_error(), fds[0].revents);
                break;
            }
            if (wake >= 0 and (fds[1].revents & POLLIN) != 0) loop.drain_wake(wake);
            wayland_shell.g_clip.continue_pipes();
            wayland_shell.flush_configures();
            shell.tick_key_repeat();
            // As on X11: the render layer reports its wakeup needs during tick_all, and the
            // next sleep is sized from them, so an idle window wakes a few times a second.
            paint.wants_fast_poll = false;
            paint.soonest_deadline_ms = -1;
            loop.tick_all();
            // A roundtrip inside the tick (a new window) can dispatch a configure;
            // ack it now rather than after the next sleep.
            wayland_shell.flush_configures();
            timeout = wayland_timeout();
        }
    }

    fn run_x11() void {
        std.debug.assert(xcb.conn != null);
        std.debug.assert(!x11_shell.quit_requested);
        const wake = loop.wake_fd();
        var timeout: c_int = 0; // render the first frame immediately
        while (!x11_shell.quit_requested) {
            xcb.flush();
            // poll skips a negative fd: no wake fd, or no input method.
            var fds = [_]pollfd{
                .{ .fd = xcb.connection_fd(), .events = POLLIN, .revents = 0 },
                .{ .fd = wake, .events = POLLIN, .revents = 0 },
                .{ .fd = x11_shell.ime_fd(), .events = POLLIN, .revents = 0 },
            };
            _ = poll(&fds, fds.len, timeout);
            if (hung_up(fds[0]) or xcb.connection_error() != 0) {
                lose_display("x11", xcb.connection_error(), fds[0].revents);
                break;
            }
            if (wake >= 0 and (fds[1].revents & POLLIN) != 0) loop.drain_wake(wake);
            x11_shell.process_events();
            x11_shell.process_ime();
            shell.tick_key_repeat();
            // The render layer reports its wakeup needs during tick_all; reset the
            // signals first, then size the next sleep from what it asked for.
            paint.wants_fast_poll = false;
            paint.soonest_deadline_ms = -1;
            loop.tick_all();
            timeout = adaptive_timeout();
        }
    }

    // Whether run_forever returned because the display server went away, not a quit.
    pub fn lost_display(self: App) bool {
        _ = self;
        std.debug.assert(!display_lost or backend.active == .wayland or backend.active == .x11);
        return display_lost;
    }

    pub fn quit(self: App) void {
        _ = self;
        switch (backend.active) {
            .wayland => {
                std.debug.assert(wl.conn.display != null);
                wl.quit_requested = true;
                wl.flush();
            },
            .x11 => {
                x11_shell.quit_requested = true;
            },
        }
    }
};
