const paint = @import("../../window/paint.zig");
const display_link = @import("display_link.zig");

pub const ActivationPolicy = enum { regular, accessory, prohibited };

pub const Error = error{InitFailed};

pub const App = struct {
    pub fn init() Error!App {
        return .{};
    }

    pub fn deinit(_: App) void {}
    pub fn set_activation_policy(_: App, _: ActivationPolicy) void {}
    pub fn install_edit_menu(_: App) void {}
    pub fn quit_on_last_window_closed(_: App) void {}
    pub fn quit(_: App) void {}

    // Returns at once: the page freezes while wasm holds its thread, so the host calls
    // zigui_frame instead. The app and its state must outlive the caller.
    pub fn run_forever(_: App) void {}
};

export fn zigui_frame() void {
    paint.wants_fast_poll = false;
    paint.soonest_deadline_ms = -1;
    display_link.tick();
}
