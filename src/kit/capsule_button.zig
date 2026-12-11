// The phones' own buttons: a capsule, filled with the tint (prominent), a light fill (gray),
// the label alone (plain) or red (destructive), in a regular or large size. iOS 26 draws them
// as UIButton.Configuration's filled / gray / plain capsules; Android as Material 3's filled /
// tonal / text buttons, both full-radius. The look picks by design language, never at runtime.
//
// Measured on iOS 27 (Settings, sheets) and M3 Expressive (button sizes S and M):
//   cupertino  regular 34pt, 15pt semibold, 14pt sides; large 50pt, 17pt semibold, 20pt sides
//   material   regular 40dp, 14sp medium,  24dp sides;   large 56dp, 16sp medium,  24dp sides

const std = @import("std");
const node = @import("../node.zig");
const types = @import("../window/types.zig");
const callbacks = @import("../callbacks.zig");
const mix = @import("theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;

const A = std.mem.Allocator;
const Node = node.Node;
const Theme = types.Theme;

pub const Style = enum { prominent, gray, plain, destructive };
pub const Size = enum { regular, large };
pub const Language = enum { cupertino, material };

pub const Options = struct {
    label: []const u8,
    style: Style = .prominent,
    size: Size = .regular,
    fill: bool = false, // as wide as its parent (a sheet's main action); else it hugs its label
    disabled: bool = false, // faded and inert
    on_click: ?callbacks.ClickFn = null,
    ctx: ?*anyopaque = null,
};

const Metrics = struct { height: f32, side: f32, text: f32, weight: node.FontWeight };

fn metrics(lang: Language, size: Size) Metrics {
    const m: Metrics = switch (lang) {
        .cupertino => switch (size) {
            .regular => .{ .height = 34, .side = 14, .text = 15, .weight = .semi_bold },
            .large => .{ .height = 50, .side = 20, .text = 17, .weight = .semi_bold },
        },
        .material => switch (size) {
            .regular => .{ .height = 40, .side = 24, .text = 14, .weight = .medium },
            .large => .{ .height = 56, .side = 24, .text = 16, .weight = .medium },
        },
    };
    std.debug.assert(m.height > m.text);
    std.debug.assert(m.side > 0);
    return m;
}

// A disabled control keeps its shape and fades, as both platforms dim one.
const DISABLED: f32 = 0.4;
// The fill a press lays over the capsule: darker on a light theme, lighter on a dark one.
const PRESS: f32 = 0.16;

pub fn view(a: A, t: *const Theme, lang: Language, o: Options) *Node {
    std.debug.assert(o.label.len > 0);
    std.debug.assert(t.primary.a >= 0);
    const m = metrics(lang, o.size);
    const red = t.destructive;
    // gray: iOS's tertiary fill under a tinted label; M3's tonal container, the tint thinned.
    const soft = switch (lang) {
        .cupertino => mix(t.background, t.foreground, 0.1),
        .material => mix(t.background, t.primary, 0.16),
    };
    var bg: ?Rgba = switch (o.style) {
        .prominent => t.primary,
        .gray => soft,
        .plain => null,
        .destructive => if (lang == .cupertino) mix(t.background, red, 0.14) else null,
    };
    var ink: Rgba = switch (o.style) {
        .prominent => t.primary_foreground,
        .gray, .plain => t.primary,
        .destructive => red,
    };
    if (o.disabled) {
        if (bg) |*b| b.a *= DISABLED;
        ink.a *= DISABLED;
    }
    const black = Rgba{ .r = 0, .g = 0, .b = 0, .a = 1 };
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    const over = if (t.background.is_light()) black else white;
    const lit = if (bg) |b| mix(b, over, PRESS) else mix(t.background, ink, 0.1);
    const press: ?Rgba = if (o.disabled) null else lit;
    const label = node.text(a, o.label, .{ .size = m.text, .weight = m.weight, .color = ink });
    const capsule = node.row(a, .{
        .height = m.height,
        .grow = if (o.fill) 1 else 0,
        .radius = m.height / 2,
        .bg = bg,
        .hover_bg = press,
        .justify = .center,
        .cross = .center,
        .shrink = 0,
        // Disabled, it is still a button to a screen reader, and the same one once enabled: it
        // keeps a tap that does nothing, so its label stays its name.
        .on_click = if (o.disabled) inert else o.on_click,
        .click_ctx = o.ctx,
        .semantics = &.{ .flags = .{ .disabled = o.disabled } },
    }, &.{
        // Sides only: zigui's pad is one value for all four, and a 40dp capsule has no room
        // for 24dp above and below its label.
        node.col(a, .{ .width = m.side, .shrink = 0 }, &.{}),
        // Roboto's line box sits its caps about 1dp low; a 2dp floor under the label lifts it
        // onto the capsule's optical center (measured on the M3 regular size).
        if (lang == .material) lifted(a, label) else label,
        node.col(a, .{ .width = m.side, .shrink = 0 }, &.{}),
    });
    std.debug.assert(m.height > m.text);
    // A column stretches its children: the row lets the capsule hug its label unless `fill`.
    return node.row(a, .{}, &.{capsule});
}

fn inert(ctx: ?*anyopaque) void {
    _ = ctx;
}

fn lifted(a: A, label: *Node) *Node {
    std.debug.assert(label.kind == .text);
    const floor = node.col(a, .{ .height = 2, .shrink = 0 }, &.{});
    std.debug.assert(floor.children.len == 0);
    return node.col(a, .{}, &.{ label, floor });
}

const testing = std.testing;
const semantics = @import("../semantics.zig");

test "both languages size their capsules, and a disabled one takes no tap" {
    try testing.expectEqual(@as(f32, 50), metrics(.cupertino, .large).height);
    try testing.expectEqual(@as(f32, 40), metrics(.material, .regular).height);
    try testing.expect(metrics(.cupertino, .regular).height < metrics(.cupertino, .large).height);
    try testing.expect(metrics(.material, .regular).height < metrics(.material, .large).height);
}

fn test_tap(ctx: ?*anyopaque) void {
    const taps: *u32 = @ptrCast(@alignCast(ctx.?));
    taps.* += 1;
}

test "a disabled capsule is still a button, said to be disabled, and the same one once enabled" {
    const layout = @import("../testing.zig");
    var t = layout.Layout.init(testing.allocator, 412, 200);
    defer t.deinit();
    var taps: u32 = 0;
    var ids: [2]u32 = undefined;
    for ([_]bool{ true, false }, 0..) |disabled, i| {
        t.begin(null);
        try t.layout(view(t.fc.arena, t.fc.theme, .material, .{
            .label = "Approve",
            .disabled = disabled,
            .on_click = test_tap,
            .ctx = &taps,
        }));
        _ = try t.collect_semantics();
        const s = t.semantics_state.snapshot().?;
        try testing.expectEqual(@as(u16, 1), s.count);
        try testing.expect(s.elements[0].role == .button);
        try testing.expectEqualStrings("Approve", s.string(s.elements[0].label));
        try testing.expectEqual(disabled, s.elements[0].flags.disabled);
        ids[i] = s.elements[0].id;
        // Activating it reaches the app only while it is enabled.
        const e = &s.elements[0];
        const ran = semantics.perform(&t.semantics_state, e.id, .activate, e.identity);
        try testing.expectEqual(!disabled, ran);
        try testing.expectEqual(@as(u32, if (disabled) 0 else 1), taps);
    }
    try testing.expectEqual(ids[0], ids[1]);
}
