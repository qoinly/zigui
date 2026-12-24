// A row of code keys flush above the soft keyboard while a code editor (a textarea with
// code_edits) holds the keyboard on Android: Tab, brackets, quotes and punctuation, and caret
// arrows that repeat while held. It is part of the app's layout, not an input method view.
// The keys type into the editor the way the keyboard does, so its pairing rules apply. One row
// box takes the touches (its ctx is the focused editor, so a key never takes the focus away):
// a tap types the key under the finger, a drag across scrolls the row.

const std = @import("std");
const builtin = @import("builtin");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const custom_shell = @import("../custom_shell.zig");
const mix = @import("theme_resolve.zig").mix;
const paint = @import("../window/paint.zig");
const haptics = @import("../napi/haptics.zig");

const Node = node.Node;

pub const HEIGHT: f32 = 44;
const CHIP_H: f32 = 34;
const CHIP_W: f32 = 40;
const WIDE_W: f32 = 56; // Tab
const GAP: f32 = 6;
const EDGE: f32 = 8;
const SLOP: f32 = 8; // a press that moves further scrolls the row instead
const REPEAT_DELAY: f64 = 0.4;
const REPEAT_EVERY: f64 = 0.05;

const Key = struct {
    label: []const u8,
    ev: custom_shell.KeyEvent,
    wide: bool = false,
    repeats: bool = false,
};

fn ch(c: u21) custom_shell.KeyEvent {
    return .{ .code = .char, .ch = c };
}

const keys = [_]Key{
    .{ .label = "Tab", .ev = .{ .code = .tab }, .wide = true },
    .{ .label = "{", .ev = ch('{') },
    .{ .label = "}", .ev = ch('}') },
    .{ .label = "(", .ev = ch('(') },
    .{ .label = ")", .ev = ch(')') },
    .{ .label = "[", .ev = ch('[') },
    .{ .label = "]", .ev = ch(']') },
    .{ .label = ";", .ev = ch(';') },
    .{ .label = ":", .ev = ch(':') },
    .{ .label = ".", .ev = ch('.') },
    .{ .label = ",", .ev = ch(',') },
    .{ .label = "\"", .ev = ch('"') },
    .{ .label = "'", .ev = ch('\'') },
    .{ .label = "=", .ev = ch('=') },
    .{ .label = "/", .ev = ch('/') },
    .{ .label = "\u{2190}", .ev = .{ .code = .left }, .repeats = true },
    .{ .label = "\u{2192}", .ev = .{ .code = .right }, .repeats = true },
};

// The row's touch and scroll, kept across frames (one row on screen at a time).
const State = struct {
    scroll_x: f32 = 0,
    press_x: f32 = 0, // where the finger went down, in the row's own coordinates
    last_x: f32 = 0,
    pressed: ?usize = null, // the key under a press that has not moved past the slop
    scrolling: bool = false,
    held_t0: f64 = 0, // a repeating key: when it went down
    repeats: u32 = 0, // repeats already sent for the held key
    row_x: f32 = 0, // the row's screen x, last drawn
    content_w: f32 = 0,
    view_w: f32 = 0,
    pc: ?*paint.PaintContext = null, // where the keys go, as the keyboard's own do
};
var g: State = .{};

fn key_w(k: Key) f32 {
    return if (k.wide) WIDE_W else CHIP_W;
}

fn content_width() f32 {
    var w: f32 = EDGE * 2 - GAP;
    for (keys) |k| w += key_w(k) + GAP;
    return w;
}

// The key at `x` along the row's content (scroll included), or null in a gap or the edges.
fn key_at(x: f32) ?usize {
    var at: f32 = EDGE;
    for (keys, 0..) |k, i| {
        const w = key_w(k);
        if (x >= at - GAP / 2 and x < at + w + GAP / 2) return i;
        at += w + GAP;
    }
    return null;
}

fn send(i: usize) void {
    std.debug.assert(i < keys.len);
    const p = g.pc orelse return;
    p.on_key(keys[i].ev);
    p.request_redraw();
}

fn on_drag(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = ctx;
    _ = y;
    const local = x - g.row_x;
    if (g.pressed == null and !g.scrolling) {
        // The press itself: a repeating key acts at once, the others on release.
        g.press_x = local;
        g.last_x = local;
        g.pressed = key_at(local + g.scroll_x);
        if (g.pressed) |i| if (keys[i].repeats) {
            g.held_t0 = if (g.pc) |p| p.now_s else 0; // a callback: no frame to read
            g.repeats = 0;
            haptics.feedback(.selection);
            send(i);
        };
        return;
    }
    if (!g.scrolling and @abs(local - g.press_x) > SLOP) {
        g.scrolling = true;
        g.pressed = null;
    }
    if (g.scrolling) {
        const max = @max(0, g.content_w - g.view_w);
        g.scroll_x = std.math.clamp(g.scroll_x - (local - g.last_x), 0, max);
    }
    g.last_x = local;
    if (g.pc) |p| p.request_redraw();
}

fn on_drag_end(ctx: ?*anyopaque) void {
    _ = ctx;
    if (g.pressed) |i| if (!keys[i].repeats) {
        haptics.feedback(.selection);
        send(i);
    };
    g.pressed = null;
    g.scrolling = false;
    if (g.pc) |p| p.request_redraw();
}

fn on_drag_cancel(ctx: ?*anyopaque) void {
    _ = ctx;
    g.pressed = null;
    g.scrolling = false;
}

// Repeats of a held arrow due by `now`, counted since it went down.
fn repeats_due(held_for: f64) u32 {
    if (held_for < REPEAT_DELAY) return 0;
    return @intFromFloat(@floor((held_for - REPEAT_DELAY) / REPEAT_EVERY + 1e-6) + 1);
}

// The row for a hud: null unless a code editor holds the soft keyboard on Android this frame
// (build the hud after the body). Its height (HEIGHT) rides on the keyboard: anything else the
// app floats there goes above it.
pub fn view(f: anytype) ?*Node {
    if (comptime !builtin.abi.isAndroid()) return null;
    const fc = frame_ctx.get();
    const p = fc.paint;
    const kbd = custom_shell.keyboard_inset();
    const editor = p.text_focus_ctx orelse return null;
    if (!p.code_focus or kbd <= 0) {
        g.pressed = null;
        return null;
    }
    // A held arrow repeats while the finger stays down.
    if (g.pressed) |i| if (keys[i].repeats) {
        const due = repeats_due(p.now_s - g.held_t0);
        // A build has drained this frame's keys already: these reach the next one.
        while (g.repeats < due) : (g.repeats += 1) p.on_key_next_frame(keys[i].ev);
        p.move();
    };
    p.kbd_riders = @max(p.kbd_riders, HEIGHT);
    g.pc = p;
    const t = fc.theme;
    g.view_w = f.size.width;
    g.content_w = content_width();
    g.row_x = 0;
    g.scroll_x = std.math.clamp(g.scroll_x, 0, @max(0, g.content_w - g.view_w));
    const surface = mix(t.background, t.foreground, 0.08); // surface container
    const chip_bg = mix(t.background, t.foreground, 0.14);
    const pressed_bg = mix(t.background, t.foreground, 0.26); // the press state layer
    var chips: [keys.len + 2]*Node = undefined;
    chips[0] = node.col(fc.arena, .{ .width = EDGE - GAP, .shrink = 0 }, &.{});
    for (keys, 0..) |k, i| {
        chips[i + 1] = node.col(fc.arena, .{
            .width = key_w(k),
            .height = CHIP_H,
            .shrink = 0,
            .radius = 8,
            .bg = if (g.pressed == i) pressed_bg else chip_bg,
            .cross = .center,
            .justify = .center,
        }, &.{node.text(fc.arena, k.label, .{ .size = 16, .color = t.foreground })});
    }
    chips[keys.len + 1] = node.col(fc.arena, .{ .width = EDGE, .shrink = 0 }, &.{});
    const strip_cfg: node.Cfg = .{ .gap = .{ .px = GAP }, .cross = .center, .shrink = 0 };
    const strip = node.row(fc.arena, strip_cfg, &chips);
    const row = node.row(fc.arena, .{
        .height = HEIGHT,
        .shrink = 0,
        .bg = surface,
        .clip = true,
        .cross = .center,
        .backdrop_mask = true, // the page's glyphs under the row do not show through it
        .on_drag = on_drag,
        .on_drag_end = on_drag_end,
        .on_drag_cancel = on_drag_cancel,
        .click_ctx = editor, // the editor's own ctx: a press here keeps its focus
        .semantics = &.{ .hidden = true }, // a screen reader edits through the keyboard
    }, &.{node.slide(fc.arena, .{ .width = @max(g.view_w, 1), .dx = -g.scroll_x }, &.{strip})});
    return node.col(fc.arena, .{ .grow = 1, .justify = .flex_end }, &.{
        row,
        node.col(fc.arena, .{ .height = kbd, .shrink = 0 }, &.{}),
    });
}

test "a key is found by where it sits along the row" {
    try std.testing.expectEqual(@as(?usize, 0), key_at(EDGE + 1)); // Tab
    try std.testing.expectEqual(@as(?usize, 1), key_at(EDGE + WIDE_W + GAP + 1)); // {
    try std.testing.expectEqual(@as(?usize, null), key_at(content_width() + 10));
}

test "a held arrow waits, then repeats at its rate" {
    try std.testing.expectEqual(@as(u32, 0), repeats_due(0.39));
    try std.testing.expectEqual(@as(u32, 1), repeats_due(0.4));
    try std.testing.expectEqual(@as(u32, 3), repeats_due(0.5));
}
