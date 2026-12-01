// The iOS alert: a glass card centered in the safe area over a dimmed page, its title and
// message on the leading edge and its actions as capsules below them. Two actions that fit
// sit side by side with Cancel leading; more stack with Cancel last. Only an action closes
// it: a tap on the page does nothing. Measured on iOS 27's UIAlertController: 320pt wide,
// 32pt corners, text 30pt in, capsules 48pt tall 17pt in, 10pt apart side by side and 8pt
// stacked; it opens shrinking from about 107% as it fades in and closes by fading out.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;
const pd = @import("pull_down.zig");

const Node = node.Node;
pub const MAX_ACTIONS = 6;
const W: f32 = 320;
const MARGIN: f32 = 24; // the least gap to the screen's sides on a narrow screen
const RADIUS: f32 = 32;
const TEXT_X: f32 = 30;
const TOP: f32 = 22; // the card's top to the title's line box
const TEXT_GAP: f32 = 6; // the title's line box to the message's
const BODY_GAP: f32 = 20; // the last text line's box to the actions
const BTN_X: f32 = 17;
const BTN_H: f32 = 48;
const BTN_GAP_X: f32 = 10;
const BTN_GAP_Y: f32 = 8;
const BTN_LABEL_X: f32 = 12; // the least room beside a capsule's label
const BOTTOM: f32 = 16;
const PARA_GAP: f32 = 8; // a blank line in the message
const MAX_LINES = 16; // message paragraphs, blank lines included
const TITLE: f32 = 17;
const MESSAGE: f32 = 15;
const GROW: f32 = 0.07; // how much larger the card starts, over its size
const TIMING = pd.Timing{ .open_s = 0.3, .close_s = 0.28 };

pub const Style = enum { default, cancel, destructive };

pub const Action = struct {
    label: []const u8,
    style: Style = .default,
};

pub const Options = struct {
    state: *pd.State, // reset to .{} each time it opens
    title: []const u8,
    message: ?[]const u8 = null,
    actions: []const Action, // at most one .cancel
    // Runs as an action is tapped, between frames, with its index into `actions`: its work
    // goes here, so it is done before the alert has faded (the page may change under it).
    on_pick: ?*const fn (ctx: ?*anyopaque, index: usize) void = null,
    // Runs once the alert is gone, with the index into `actions` of the one tapped.
    on_close: pd.CloseFn,
    ctx: ?*anyopaque = null, // default: the run state
};

// A full-size layer for `layers`: the dimmed page and the card centered on the safe area.
pub fn overlay(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= MAX_ACTIONS);
    if (pd.step(st, f.time, TIMING, o.on_close, o.ctx)) {
        return node.col(fc.arena, .{ .grow = 1 }, &.{});
    }
    const v = visible(st);
    const w = @min(W, @max(f.size.width - 2 * MARGIN, 1));
    const dim: f32 = if (fc.theme.background.is_light()) 0.2 else 0.5;
    const below = f.size.height - f.body.origin.y - f.body.size.height;
    const page = node.col(fc.arena, .{
        .grow = 1,
        .layer = true,
        .bg = .{ .r = 0, .g = 0, .b = 0, .a = dim * v },
        // The page under it is inert, and a tap on it leaves the alert open.
        .on_click = pd.swallow,
        .click_ctx = st,
    }, &.{
        node.col(fc.arena, .{ .height = @max(f.body.origin.y, 0), .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .justify = .center, .cross = .center }, &.{
            card(f, o, w, v),
        }),
        node.col(fc.arena, .{ .height = @max(below, 0), .shrink = 0 }, &.{}),
    });
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: a second tap on an action must not act.
    const block = node.col(fc.arena, .{ .grow = 1, .on_click = pd.swallow, .click_ctx = st }, &.{});
    return node.layers(fc.arena, &.{ page, block });
}

// How far in the alert is: 0 gone, 1 settled. It eases in and fades out on a curve.
fn visible(st: *const pd.State) f32 {
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    const u = 1 - st.k;
    return switch (st.phase) {
        .start, .closed => 0,
        .opening => 1 - u * u * u,
        .open => 1,
        .closing => u * u,
    };
}

// The card at its open size, grown around its content while it opens.
fn card(f: anytype, o: Options, w: f32, v: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(w > 0);
    std.debug.assert(v >= 0);
    const light = t.background.is_light();
    const grow = if (o.state.phase == .opening) GROW * (1 - v) else 0;
    const h = o.state.rows_rect[3];
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    var fill = if (light) white else mix(t.background, t.foreground, 0.2);
    fill.a = @as(f32, if (light) 0.6 else 0.5) * v;
    var rim = t.foreground;
    rim.a = @as(f32, if (light) 0.22 else 0.16) * v;
    const shade = Rgba{ .r = 0, .g = 0, .b = 0, .a = @as(f32, if (light) 0.12 else 0.3) * v };
    const pad_y = grow * h / 2;
    return node.col(fc.arena, .{
        .width = w * (1 + grow),
        .shrink = 0,
        .cross = .center,
        .bg = fill,
        .border = rim,
        .border_width = 0.5,
        .radius = RADIUS,
        .shadow = .{ .color = shade, .blur = 28, .y = 10 },
        .frost = true,
        .clip = true,
        .on_click = pd.swallow,
        .click_ctx = o.state,
        .name = "alert",
    }, &.{
        node.col(fc.arena, .{ .height = pad_y, .shrink = 0 }, &.{}),
        content(f, o, w, v),
        node.col(fc.arena, .{ .height = pad_y, .shrink = 0 }, &.{}),
    });
}

fn content(f: anytype, o: Options, w: f32, v: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(o.title.len > 0);
    std.debug.assert(w > 2 * TEXT_X);
    var ink = t.foreground;
    ink.a *= v;
    var quiet = t.foreground;
    quiet.a *= @as(f32, if (t.background.is_light()) 0.45 else 0.36) * v;
    var kids: Kids(7) = .{};
    kids.add(node.col(fc.arena, .{ .height = TOP, .shrink = 0 }, &.{}));
    kids.add(inset(node.text(fc.arena, o.title, .{
        .size = TITLE,
        .weight = .semi_bold,
        .color = ink,
    })));
    // An empty message is no message: no gap is left for it.
    if (o.message) |m| if (m.len > 0) {
        kids.add(node.col(fc.arena, .{ .height = TEXT_GAP, .shrink = 0 }, &.{}));
        kids.add(paragraphs(m, quiet));
    };
    kids.add(node.col(fc.arena, .{ .height = BODY_GAP, .shrink = 0 }, &.{}));
    kids.add(actions(f, o, w, v));
    kids.add(node.col(fc.arena, .{ .height = BOTTOM, .shrink = 0 }, &.{}));
    return node.col(fc.arena, .{
        .width = w,
        .shrink = 0,
        .rect_out = &o.state.rows_rect,
    }, kids.slice());
}

// The message, a paragraph per line: a blank line between them leaves a gap.
fn paragraphs(m: []const u8, ink: Rgba) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(m.len > 0);
    std.debug.assert(ink.a >= 0);
    var kids: Kids(MAX_LINES) = .{};
    var it = std.mem.splitScalar(u8, m, '\n');
    var start: usize = 0;
    while (it.next()) |line| {
        // At the cap the rest joins the last paragraph rather than being lost.
        const last = kids.len + 1 == MAX_LINES;
        const text = if (last) m[start..] else line;
        start += line.len + 1;
        kids.add(if (text.len == 0)
            node.col(fc.arena, .{ .height = PARA_GAP, .shrink = 0 }, &.{})
        else
            inset(node.text(fc.arena, text, .{ .size = MESSAGE, .color = ink })));
        if (last) break;
    }
    return node.col(fc.arena, .{ .shrink = 0 }, kids.slice());
}

// A text line block, wrapping between the card's text insets.
fn inset(text: *Node) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(text.kind == .text);
    std.debug.assert(TEXT_X > 0);
    return node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .width = TEXT_X, .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{text}),
        node.col(fc.arena, .{ .width = TEXT_X, .shrink = 0 }, &.{}),
    });
}

// The capsules in the order iOS shows them, side by side when two fit.
fn actions(f: anytype, o: Options, w: f32, v: f32) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(w > 2 * BTN_X);
    var order: [MAX_ACTIONS]usize = undefined;
    const n = arrange(o.actions, &order);
    const half = (w - 2 * BTN_X - BTN_GAP_X) / 2;
    const side = n == 2 and
        fits(f, o.actions[order[0]], half) and fits(f, o.actions[order[1]], half);
    var kids: Kids(2 * MAX_ACTIONS) = .{};
    for (order[0..n], 0..) |i, at| {
        if (at > 0) kids.add(node.col(fc.arena, .{
            .width = if (side) BTN_GAP_X else 0,
            .height = if (side) 0 else BTN_GAP_Y,
            .shrink = 0,
        }, &.{}));
        kids.add(capsule(o, i, v, if (side) half else w - 2 * BTN_X));
    }
    const group = if (side) node.row(fc.arena, .{}, kids.slice()) else node.col(
        fc.arena,
        .{},
        kids.slice(),
    );
    return node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .width = BTN_X, .shrink = 0 }, &.{}),
        group,
        node.col(fc.arena, .{ .width = BTN_X, .shrink = 0 }, &.{}),
    });
}

// Indices into `acts` in display order: Cancel leads a pair and ends a stack.
fn arrange(acts: []const Action, out: *[MAX_ACTIONS]usize) usize {
    std.debug.assert(acts.len > 0);
    std.debug.assert(acts.len <= MAX_ACTIONS);
    var cancel: ?usize = null;
    var n: usize = 0;
    for (acts, 0..) |a, i| {
        if (a.style == .cancel) {
            std.debug.assert(cancel == null);
            cancel = i;
            continue;
        }
        out[n] = i;
        n += 1;
    }
    const c = cancel orelse return n;
    if (acts.len == 2) {
        out[1] = out[0];
        out[0] = c;
    } else out[n] = c;
    return acts.len;
}

fn fits(f: anytype, a: Action, room: f32) bool {
    std.debug.assert(a.label.len > 0);
    std.debug.assert(room > 0);
    return f.text_width(a.label, .{ .size = TITLE }) + 2 * BTN_LABEL_X <= room;
}

const Pick = struct {
    st: *pd.State,
    index: usize,
    on_pick: ?*const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
};

fn capsule(o: Options, i: usize, v: f32, width: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    const a = o.actions[i];
    std.debug.assert(i < o.actions.len);
    std.debug.assert(a.label.len > 0);
    var ink = if (a.style == .destructive) t.destructive else t.foreground;
    ink.a *= v;
    var bg = t.foreground;
    bg.a = 0.12 * v;
    var press = t.foreground;
    press.a = 0.22 * v;
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .st = o.state, .index = i, .on_pick = o.on_pick, .ctx = o.ctx orelse fc.state };
    return node.col(fc.arena, .{
        .width = width,
        .height = BTN_H,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
        .bg = bg,
        .hover_bg = press,
        .radius = BTN_H / 2,
        .on_click = pick,
        .click_ctx = p,
    }, &.{node.text(fc.arena, a.label, .{ .size = TITLE, .color = ink, .truncate = true })});
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < MAX_ACTIONS);
    std.debug.assert(p.st.k >= 0);
    if (p.st.phase == .closing or p.st.phase == .closed) return;
    p.st.picked = p.index;
    pd.dismiss(p.st);
    if (p.on_pick) |run| run(p.ctx, p.index);
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 402, .height = 874 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 62 }, .size = .{ .width = 402, .height = 778 } },

    fn text_width(self: TestFrame, s: []const u8, o: node.Txt) f32 {
        std.debug.assert(self.size.width > 0);
        std.debug.assert(o.size > 0);
        return @as(f32, @floatFromInt(s.len)) * o.size / 2;
    }
};

var test_closed: u32 = 0;
var test_pick_at: ?usize = null;
fn test_pick(ctx: ?*anyopaque, index: usize) void {
    _ = ctx;
    test_pick_at = index;
}
var test_picked: ?usize = null;
fn test_close(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    test_closed += 1;
    test_picked = picked;
}

test "alert: Cancel leads a pair and ends a stack, a tap on the page keeps it, a pick reports" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only `animating` is set
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var order: [MAX_ACTIONS]usize = undefined;
    const pair = [_]Action{
        .{ .label = "Delete", .style = .destructive },
        .{ .label = "Cancel", .style = .cancel },
    };
    try std.testing.expect(arrange(&pair, &order) == 2);
    try std.testing.expect(order[0] == 1);
    const three = [_]Action{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Delete" },
        .{ .label = "Copy" },
    };
    try std.testing.expect(arrange(&three, &order) == 3);
    try std.testing.expect(order[0] == 1);
    try std.testing.expect(order[2] == 0);
    var st = pd.State{};
    var f = TestFrame{};
    const o = Options{
        .state = &st,
        .title = "Delete?",
        .message = "It goes.\n\nFor good.",
        .actions = &pair,
        .on_close = test_close,
    };
    try std.testing.expect(paragraphs(o.message.?, theme.foreground).children.len == 3);
    var bare = o;
    bare.message = "";
    try std.testing.expect(content(f, bare, W, 1).children.len == 5);
    test_closed = 0;
    _ = overlay(f, o);
    f.time = 1;
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .open);
    pd.swallow(&st); // a tap on the page
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .open);
    test_pick_at = null;
    var p = Pick{ .st = &st, .index = 0, .on_pick = test_pick, .ctx = null };
    pick(&p);
    try std.testing.expect(test_pick_at.? == 0); // at the tap, before the fade
    try std.testing.expect(test_closed == 0);
    f.time = 2;
    _ = overlay(f, o); // stamps the close's start
    f.time = 3;
    _ = overlay(f, o);
    _ = overlay(f, o);
    try std.testing.expect(test_closed == 1);
    try std.testing.expect(test_picked.? == 0);
}
