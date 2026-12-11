// Android Settings' feature switch and footer note (settingslib's MainSwitchBar and its
// "about" footer), as a feature page opens and closes on Android 16.
//
// Measured on Android 16 Settings (Location, Dark theme), in dp:
//   bar      24 from each side, 16 above and below; the fill 74.9 tall, radius 28, in
//            primaryContainer whether on or off; label 20sp regular in onPrimaryContainer, 20
//            inside the fill; the switch 20 inside its right edge
//   footer   an info glyph 24 at x24 with 16 above it, the text 20 under it: 14sp regular,
//            24 from each side, glyph and text in onSurfaceVariant

const std = @import("std");
const node = @import("../node.zig");
const types = @import("../window/types.zig");
const callbacks = @import("../callbacks.zig");
const kit_nodes = @import("../kit_nodes.zig");
const Rgba = @import("../color.zig").Rgba;
const mix = @import("../kit/theme_resolve.zig").mix;
const list_kit = @import("list.zig");

const A = std.mem.Allocator;
const Node = node.Node;
const Theme = types.Theme;

const SIDE: f32 = 24;
const ABOVE: f32 = 16;
const FILL_H: f32 = 74.9;
const RADIUS: f32 = 28;
const INSIDE: f32 = 20;
const LABEL: f32 = 20;
const NOTE_TOP: f32 = 16;
const NOTE_ICON: f32 = 24;
const NOTE_GAP: f32 = 21; // Settings sets its text 16dp under the glyph's 44dp frame
const NOTE_TEXT: f32 = 14;

pub const Options = struct {
    title: []const u8,
    on: bool,
    on_click: ?callbacks.ClickFn = null, // the whole bar flips it, as Settings' does
    ctx: ?*anyopaque = null,
};

// primaryContainer and onPrimaryContainer, from the theme's tint: a pale wash of it under a deep
// ink on a light theme, a deep wash under a pale ink on a dark one.
const Tones = struct { fill: Rgba, ink: Rgba };

fn colors(t: *const Theme) Tones {
    const light = t.background.is_light();
    const fill = mix(t.background, t.primary, if (light) 0.18 else 0.42);
    const ink = if (light)
        mix(t.primary, t.foreground, 0.45)
    else
        mix(t.foreground, t.primary, 0.12);
    std.debug.assert(fill.a > 0);
    std.debug.assert(ink.a > 0);
    return .{ .fill = fill, .ink = ink };
}

pub fn bar(a: A, t: *const Theme, o: Options) *Node {
    std.debug.assert(o.title.len > 0);
    std.debug.assert(o.on_click == null or o.title.len <= 256);
    const c = colors(t);
    const fill = node.row(a, .{
        .height = FILL_H,
        .grow = 1,
        .radius = RADIUS,
        .bg = c.fill,
        .cross = .center,
        .on_click = o.on_click,
        .click_ctx = o.ctx,
        .semantics = &.{
            .role = .switch_,
            .flags = .{ .checked = if (o.on) .on else .off },
        },
    }, &.{
        node.col(a, .{ .width = INSIDE, .shrink = 0 }, &.{}),
        node.col(a, .{ .grow = 1, .min_width = 0 }, &.{
            node.text(a, o.title, .{ .size = LABEL, .color = c.ink, .truncate = true }),
        }),
        list_kit.toggle(a, t, o.on),
        node.col(a, .{ .width = INSIDE, .shrink = 0 }, &.{}),
    });
    return node.col(a, .{}, &.{
        node.col(a, .{ .height = ABOVE, .shrink = 0 }, &.{}),
        node.row(a, .{}, &.{
            node.col(a, .{ .width = SIDE, .shrink = 0 }, &.{}),
            fill,
            node.col(a, .{ .width = SIDE, .shrink = 0 }, &.{}),
        }),
        node.col(a, .{ .height = ABOVE, .shrink = 0 }, &.{}),
    });
}

pub fn footer_note(a: A, t: *const Theme, text: []const u8) *Node {
    std.debug.assert(text.len > 0);
    const ink = t.muted_foreground;
    const info = kit_nodes.icon(a, .info, .{ .size = NOTE_ICON, .color = ink });
    std.debug.assert(ink.a > 0);
    return node.col(a, .{}, &.{
        node.col(a, .{ .height = NOTE_TOP, .shrink = 0 }, &.{}),
        node.row(a, .{}, &.{
            node.col(a, .{ .width = SIDE, .shrink = 0 }, &.{}),
            node.col(a, .{ .grow = 1, .min_width = 0, .gap = .{ .px = NOTE_GAP } }, &.{
                node.col(a, .{ .width = NOTE_ICON, .height = NOTE_ICON }, &.{info}),
                node.text(a, text, .{ .size = NOTE_TEXT, .color = ink }),
            }),
            node.col(a, .{ .width = SIDE, .shrink = 0 }, &.{}),
        }),
    });
}

const testing = std.testing;

test "the bar's fill and ink come from the tint on both themes" {
    const light = Theme.default_light();
    const dark = Theme.default_dark();
    const cl = colors(&light);
    const cd = colors(&dark);
    try testing.expect(cl.fill.r + cl.fill.g + cl.fill.b > cl.ink.r + cl.ink.g + cl.ink.b);
    try testing.expect(cd.fill.r + cd.fill.g + cd.fill.b < cd.ink.r + cd.ink.g + cd.ink.b);
}

fn test_flip(ctx: ?*anyopaque) void {
    _ = ctx;
}

test "the bar is a switch named by its title, on or off" {
    const layout = @import("../testing.zig");
    var t = layout.Layout.init(testing.allocator, 412, 200);
    defer t.deinit();
    var flips: u32 = 0;
    for ([_]bool{ true, false }) |on| {
        t.begin(null);
        try t.layout(bar(t.fc.arena, t.fc.theme, .{
            .title = "Auto-sync",
            .on = on,
            .on_click = test_flip,
            .ctx = &flips,
        }));
        _ = try t.collect_semantics();
        const s = t.semantics_state.snapshot().?;
        try testing.expectEqual(@as(u16, 1), s.count);
        try testing.expect(s.elements[0].role == .switch_);
        try testing.expectEqualStrings("Auto-sync", s.string(s.elements[0].label));
        try testing.expectEqual(on, s.elements[0].flags.checked == .on);
        try testing.expectEqual(!on, s.elements[0].flags.checked == .off);
    }
}
