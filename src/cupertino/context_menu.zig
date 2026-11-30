// The iOS context menu: a long press lifts the held row out of a dimmed page into a rounded
// preview, and the menu grows out of the preview's edge, below it (above it when only that
// side has the room). A tap on a row closes it and then reports the row; a tap anywhere else
// closes it with none. Measured on iOS 27's Contacts: the preview spans the screen 16pt in
// from each side with 28pt corners, the 250pt menu sits 16pt from it on its leading edge,
// and the page dims by about 20% black on a light theme, 50% on a dark one.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const pd = @import("pull_down.zig");

const Node = node.Node;
const GAP: f32 = 16; // between the preview and the menu
const RADIUS: f32 = 28;
const LIFT_PAD: f32 = 6; // the preview's room above and below the row it lifts

pub const Options = struct {
    state: *pd.State, // reset to .{} each time it opens
    source: [4]f32, // the held row's rect (x, y, w, h), as it was drawn
    source_radius: f32 = 10,
    preview: *Node, // the row's content, at its own size, drawn inside the preview
    items: []const pd.Item,
    // Runs once the menu is gone, with the row tapped (null: closed from outside).
    on_close: *const fn (ctx: ?*anyopaque, picked: ?usize) void,
    ctx: ?*anyopaque = null, // default: the run state
};

const Layout = struct {
    preview: [4]f32,
    menu: pd.Place,
};

// A full-size layer for `layers`: the dimmed page, the preview over the held row, the menu.
pub fn overlay(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.items.len > 0);
    std.debug.assert(o.items.len <= pd.MAX_ITEMS);
    const po = pd.Options{
        .state = st,
        .anchor = o.source,
        .items = o.items,
        .on_close = o.on_close,
        .ctx = o.ctx,
    };
    if (pd.advance(st, f.time, po)) return node.col(fc.arena, .{ .grow = 1 }, &.{});
    const want = if (st.rows_rect[3] > 0) st.rows_rect[3] else pd.estimate(o.items);
    const end = layout(f, o.source, want);
    const s = pd.shape(st);
    const pr = pd.lerp_rect(o.source, end.preview, s);
    const mr = pd.lerp_rect(seed(end), end.menu.rect, s);
    const page = node.layers(fc.arena, &.{
        scrim(st, s),
        at(pr, preview_box(o, pr, s)),
        at(mr, pd.panel(po, mr, end.menu, s)),
    });
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: rows under the finger must not act a second time.
    const block = node.col(fc.arena, .{ .grow = 1, .on_click = pd.swallow, .click_ctx = st }, &.{});
    return node.layers(fc.arena, &.{ page, block });
}

// The preview keeps the row's place, widened to the screen's; the menu goes below it, or
// above when only that side has the room, or else the preview rises to make room below.
fn layout(f: anytype, src: [4]f32, want: f32) Layout {
    std.debug.assert(want > 0);
    std.debug.assert(f.size.width > 2 * pd.EDGE);
    const top = f.body.origin.y + pd.SAFE_GAP;
    const bottom = f.body.origin.y + f.body.size.height - pd.SAFE_GAP;
    const pw = f.size.width - 2 * pd.EDGE;
    const ph = @max(@min(src[3] + 2 * LIFT_PAD, bottom - top), 1);
    var py = std.math.clamp(src[1] - LIFT_PAD, top, @max(bottom - ph, top));
    const below = bottom - (py + ph + GAP);
    const above = py - GAP - top;
    const up = want > below and want <= above;
    if (!up and want > below) py = @max(top, bottom - want - GAP - ph);
    const room = if (up) above else bottom - (py + ph + GAP);
    // A body too short for the menu still gets a sliver of it, scrolling, inside the room.
    const mh = @max(@min(want, room), 1);
    const my = if (up) py - GAP - mh else py + ph + GAP;
    return .{
        .preview = .{ pd.EDGE, py, pw, ph },
        .menu = .{ .rect = .{ pd.EDGE, my, @min(pd.W, pw), mh }, .up = up, .right = false },
    };
}

// Where the menu grows from: the preview's edge that faces it, full width.
fn seed(end: Layout) [4]f32 {
    const p = end.preview;
    std.debug.assert(p[2] > 0);
    std.debug.assert(p[3] > 0);
    const y = if (end.menu.up) p[1] else p[1] + p[3];
    return .{ p[0], y, p[2], 0 };
}

// The dimmed page: taps on it close the menu.
fn scrim(st: *pd.State, s: f32) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(!std.math.isNan(s));
    std.debug.assert(st.k >= 0);
    const dim: f32 = if (fc.theme.background.is_light()) 0.2 else 0.5;
    return node.col(fc.arena, .{
        .grow = 1,
        .layer = true,
        .bg = .{ .r = 0, .g = 0, .b = 0, .a = dim * std.math.clamp(s, 0, 1) },
        .on_click = pd.outside,
        .click_ctx = st,
    }, &.{});
}

// A child whose box starts at r's origin in a full-size layer.
fn at(r: [4]f32, child: *Node) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(r[2] > 0);
    std.debug.assert(r[3] > 0);
    return node.col(fc.arena, .{ .grow = 1 }, &.{
        node.col(fc.arena, .{ .height = @max(r[1], 0), .shrink = 0 }, &.{}),
        node.row(fc.arena, .{ .shrink = 0 }, &.{
            node.col(fc.arena, .{ .width = @max(r[0], 0), .shrink = 0 }, &.{}),
            child,
        }),
    });
}

// The lifted row: it starts as the row itself (no fill, the row's corners) and settles into
// an opaque rounded card, white on a light theme and a step off black on a dark one.
fn preview_box(o: Options, r: [4]f32, s: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(r[2] > 0);
    std.debug.assert(o.source[2] > 0);
    const k = std.math.clamp(s, 0, 1);
    const light = t.background.is_light();
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    var fill = if (light) white else mix(t.background, t.foreground, 0.11);
    fill.a = std.math.clamp(s * 2, 0, 1);
    const shade = Rgba{ .r = 0, .g = 0, .b = 0, .a = @as(f32, if (light) 0.1 else 0) * k };
    const radius = o.source_radius + (@min(RADIUS, r[3] / 2) - o.source_radius) * k;
    return node.col(fc.arena, .{
        .width = r[2],
        .height = r[3],
        .shrink = 0,
        .justify = .center,
        .cross = .center,
        .bg = fill,
        .radius = @max(radius, 0),
        .shadow = if (light) .{ .color = shade, .blur = 18, .y = 4 } else null,
        .clip = true,
        .name = "context_preview",
    }, &.{node.col(fc.arena, .{
        .width = o.source[2],
        .height = o.source[3],
        .shrink = 0,
    }, &.{o.preview})});
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 402, .height = 874 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 62 }, .size = .{ .width = 402, .height = 778 } },
};

var test_closed: u32 = 0;
var test_picked: ?usize = null;
fn test_close(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    test_closed += 1;
    test_picked = picked;
}

test "context menu: lifts the row, puts the menu where it fits, reports the pick once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // only `animating` is set
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const items = [_]pd.Item{
        .{ .label = "Open", .icon = .pencil },
        .{ .label = "Delete", .icon = .trash, .destructive = true, .group_start = true },
    };
    var f = TestFrame{};
    const want = pd.estimate(&items);
    // A high row: the menu below, on the preview's leading edge.
    const high = layout(f, .{ 12, 200, 378, 60 }, want);
    try std.testing.expect(!high.menu.up);
    try std.testing.expect(high.menu.rect[0] == pd.EDGE);
    try std.testing.expect(high.menu.rect[1] == high.preview[1] + high.preview[3] + GAP);
    // A low row: the menu above it.
    const low = layout(f, .{ 12, 760, 378, 60 }, want);
    try std.testing.expect(low.menu.up);
    try std.testing.expect(low.menu.rect[1] + low.menu.rect[3] + GAP == low.preview[1]);
    // A menu too tall for either side: the preview rises and the menu stays inside the room.
    const tall = layout(f, .{ 12, 400, 378, 60 }, 600);
    try std.testing.expect(!tall.menu.up);
    try std.testing.expect(tall.menu.rect[1] + tall.menu.rect[3] <= 62 + 778 - pd.SAFE_GAP);
    var st = pd.State{};
    const preview = node.col(fc.arena, .{}, &.{});
    const o = Options{
        .state = &st,
        .source = .{ 12, 200, 378, 60 },
        .preview = preview,
        .items = &items,
        .on_close = test_close,
    };
    test_closed = 0;
    _ = overlay(f, o);
    f.time = 1;
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .open);
    pd.outside(&st);
    f.time = 2;
    _ = overlay(f, o); // stamps the close's start
    f.time = 3;
    _ = overlay(f, o);
    _ = overlay(f, o);
    try std.testing.expect(test_closed == 1);
    try std.testing.expect(test_picked == null);
}
