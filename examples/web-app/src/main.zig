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

const blue = zigui.Rgba.from_hex(0x3B82F6);
const glass = zigui.Rgba.from_hex(0x3B82F666);
const ink = zigui.Rgba.from_hex(0x0F172A);
const white = zigui.Rgba.from_hex(0xFFFFFF);

const State = struct {
    clicks: u32 = 0,
    list: zigui.ScrollState = .{},
};

var state: State = .{};

export fn start() bool {
    const app = zigui.App.init(.{ .title = "zigui", .size = .{ 800, 600 } }) catch return false;
    app.run(&state, .{ .body = body }) catch return false;
    return true;
}

fn body(f: *zigui.Frame, s: *State) *zigui.Node {
    return zigui.col(.{ .pad = .lg, .gap = .xl }, &.{
        zigui.text("Hello, zigui.", .{ .size = 28 }),
        zigui.row(.{ .gap = .lg, .cross = .center }, &.{
            zigui.button("Click me", .{ .on_click = zigui.on(State, on_click) }),
            label(f, "Clicked {d} times", s.clicks),
        }),
        zigui.row(.{ .gap = .xl, .shrink = 0 }, &.{
            box(.{ .bg = blue }),
            box(.{ .bg = blue, .radius = 24 }),
            box(.{ .bg = blue, .radii = .{ 60, 0, 0, 60 } }),
            box(.{ .bg = white, .radius = 24, .border = ink, .border_width = 4 }),
        }),
        zigui.row(.{ .gap = .xl, .shrink = 0 }, &.{
            box(.{ .radius = 24, .border = blue, .border_width = 2, .border_dash = .{ 8, 6 } }),
            box(.{ .bg = white, .radius = 24, .shadow = .{ .color = ink, .blur = 16, .y = 8 } }),
            box(.{ .bg = glass, .radius = 60 }),
        }),
        zigui.scroll(&s.list, .{ .grow = 1 }, list(f)),
    });
}

fn list(f: *zigui.Frame) *zigui.Node {
    var rows: [100]*zigui.Node = undefined;
    for (&rows, 1..) |*row, n| row.* = label(f, "Row {d}", n);
    return zigui.col(.{ .gap = .md }, &rows);
}

fn label(f: *zigui.Frame, comptime words: []const u8, n: usize) *zigui.Node {
    return zigui.text(std.fmt.allocPrint(f.arena, words, .{n}) catch words, .{});
}

fn box(look: zigui.Config) *zigui.Node {
    var cfg = look;
    cfg.width = 120;
    cfg.height = 120;
    return zigui.col(cfg, &.{});
}

fn on_click(s: *State) void {
    s.clicks += 1;
}
