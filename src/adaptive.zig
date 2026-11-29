// Adaptive: one call that picks the design language at compile time, cupertino on iOS and
// material elsewhere (Flutter's .adaptive), so an app's screens carry no platform branches.

const std = @import("std");
const builtin = @import("builtin");
const frame_ctx = @import("frame_ctx.zig");
const node = @import("node.zig");
const cupertino = @import("cupertino/root.zig");
const material = @import("material/root.zig");

const is_cupertino = builtin.os.tag == .ios;

pub const Bar = struct {
    title: []const u8,
    large: bool = false, // cupertino's large title, collapsing with `scroll`; material has one
    scroll: ?*node.ScrollState = null,
    show_back: bool = false, // raises the back request handle_back pops, on either bar
    trailing: ?*node.Node = null, // a control at the bar's end, centered in its row
};

// A page under its bar. Cupertino floats the bar over the body, which scrolls under it and
// starts its content at body_inset; material stacks the bar above the body.
pub fn page(f: anytype, bar: Bar, body: *node.Node) *node.Node {
    const fc = frame_ctx.get();
    if (comptime is_cupertino) {
        const nav = cupertino.nav_bar(bar.title, .{
            .style = if (bar.large) .large else .inline_,
            .scroll = bar.scroll,
            .show_back = bar.show_back,
        });
        const end = bar.trailing orelse return node.layers(fc.arena, &.{ body, nav });
        const top: f32 = f.body.origin.y;
        std.debug.assert(top >= 0);
        const row_h = cupertino.nav_bar_inset(.inline_, false);
        const end_row = trailing_row(top, row_h, cupertino_edge, end);
        return node.layers(fc.arena, &.{ body, nav, end_row });
    }
    const app_bar = material.app_bar(bar.title, .{ .show_back = bar.show_back });
    const head = if (bar.trailing) |end| node.layers(fc.arena, &.{
        app_bar,
        trailing_row(0, material.app_bar_height - 1, material_edge, end),
    }) else app_bar;
    return node.col(fc.arena, .{ .grow = 1 }, &.{
        node.col(fc.arena, .{ .height = material.app_bar_height, .shrink = 0 }, &.{head}),
        node.col(fc.arena, .{ .grow = 1 }, &.{body}),
    });
}

// The room a body leaves at its top for its bar, from the frame's top: the safe area plus
// the floating cupertino bar; 0 under material's stacked one, which takes its own space.
pub fn body_inset(f: anytype, large: bool) f32 {
    if (comptime !is_cupertino) return 0;
    const top: f32 = f.body.origin.y;
    std.debug.assert(top >= 0);
    return top + cupertino.nav_bar_inset(if (large) .large else .inline_, false);
}

// A trailing control's gap to the screen edge: iOS's 16pt glass-button inset; material's
// controls carry their own 48dp touch box, so the bar adds less.
const cupertino_edge: f32 = 16;
const material_edge: f32 = 8;

// A row of `height` at `top`, its control at the end, `edge` in from the screen edge.
fn trailing_row(top: f32, height: f32, edge: f32, control: *node.Node) *node.Node {
    const fc = frame_ctx.get();
    std.debug.assert(height > 0);
    std.debug.assert(top >= 0);
    std.debug.assert(edge >= 0);
    return node.col(fc.arena, .{}, &.{
        node.col(fc.arena, .{ .height = top, .shrink = 0 }, &.{}),
        node.row(fc.arena, .{ .height = height, .cross = .center, .justify = .flex_end }, &.{
            control,
            node.col(fc.arena, .{ .width = edge, .shrink = 0 }, &.{}),
        }),
    });
}
