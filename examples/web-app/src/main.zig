const std = @import("std");
const zigui = @import("zigui");

// The default sink writes to stderr, which a page does not have.
pub const std_options: std.Options = .{ .logFn = discard_log };

fn discard_log(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

const State = struct {
    clicks: u32 = 0,
};

var state: State = .{};
var app: *zigui.App = undefined;

export fn start() bool {
    app = zigui.App.init(.{ .title = "zigui", .size = .{ 800, 600 } }) catch return false;
    app.run(&state, .{ .body = body }) catch return false;
    return true;
}

export fn prims_drawn() u32 {
    return app.win.pc.renderer.prims_drawn;
}

fn body(_: *zigui.Frame, _: *State) *zigui.Node {
    return zigui.col(.{ .pad = .lg, .gap = .md }, &.{
        zigui.text("Hello, zigui.", .{ .size = 28 }),
        zigui.button("Click me", .{ .on_click = zigui.on(State, on_click) }),
    });
}

fn on_click(s: *State) void {
    s.clicks += 1;
}
