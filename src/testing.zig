// Unit-test a view's layout without a window. Build the tree with the normal builders
// between begin() and layout(), then check the boxes by name. See docs/debugging.md.
const std = @import("std");
const node = @import("node.zig");
const layout_engine = @import("layout.zig");
const frame_ctx = @import("frame_ctx.zig");
const paint = @import("window/paint.zig");
const types = @import("window/types.zig");
const geometry = @import("geometry.zig");
const semantics = @import("semantics.zig");

pub const Rect = node.Rect;

// Builders keep a paint pointer for hover and clicks, which only matter when drawing.
// Nothing here draws, so they get this placeholder and never read it.
var no_paint: paint.PaintContext = undefined;

pub const Layout = struct {
    arena: std.heap.ArenaAllocator,
    eng: layout_engine.LayoutEngine,
    theme: types.Theme,
    fc: frame_ctx.FrameCtx = undefined,
    size: geometry.SizeF,
    rects: std.ArrayList(Rect) = .empty,
    building: bool = false,
    root: ?*node.Node = null,
    gpa: std.mem.Allocator,
    // The screen-reader table of the last layout, filled by collect_semantics.
    semantics_state: semantics.State = .{},

    pub fn init(gpa: std.mem.Allocator, width: f32, height: f32) Layout {
        return .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .eng = layout_engine.LayoutEngine.init(gpa),
            .theme = types.Theme.default_dark(),
            .size = .{ .width = width, .height = height },
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *Layout) void {
        if (self.building) frame_ctx.leave();
        semantics.deinit(&self.semantics_state, self.gpa);
        self.eng.deinit();
        self.arena.deinit();
    }

    // Make the builders usable. `state` is what callbacks would receive; pass null if
    // the view has no clicks to wire.
    pub fn begin(self: *Layout, state: ?*anyopaque) void {
        std.debug.assert(!self.building);
        self.fc = .{
            .arena = self.arena.allocator(),
            .theme = &self.theme,
            .paint = &no_paint,
            .state = state,
            .semantics = true, // builders attach theirs, so collect_semantics sees them
        };
        frame_ctx.enter(&self.fc);
        self.building = true;
    }

    // Lay out the tree built since begin() and record every node.
    pub fn layout(self: *Layout, root: *node.Node) !void {
        std.debug.assert(self.building);
        frame_ctx.leave();
        self.building = false;
        self.rects.clearRetainingCapacity();
        try node.layout_rects(&self.eng, self.arena.allocator(), root, self.size, &self.rects);
        self.root = root;
    }

    // What a screen reader would get from the tree laid out last: read it through
    // `semantics_state.snapshot()`. Returns what changed since the previous call.
    pub fn collect_semantics(self: *Layout) error{ NothingLaidOut, OutOfMemory }!semantics.Change {
        std.debug.assert(!self.building);
        const root = self.root orelse return error.NothingLaidOut;
        return semantics.collect_frame(&self.semantics_state, self.gpa, &self.eng, root);
    }

    // The first node with this name, in draw order.
    pub fn find(self: *const Layout, name: []const u8) ?Rect {
        for (self.rects.items) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    // Like find, but fails the test with a clear message when the name is missing.
    pub fn get(self: *const Layout, name: []const u8) !Rect {
        return self.find(name) orelse {
            std.debug.print("zigui.testing: no node named \"{s}\"\n", .{name});
            return error.NodeNotFound;
        };
    }
};

const zigui = @import("root.zig");
const expectEqual = std.testing.expectEqual;

test "two grow cells with basis 0 split a row exactly" {
    var t = Layout.init(std.testing.allocator, 400, 100);
    defer t.deinit();
    t.begin(null);
    const root = zigui.row(.{ .gap = .{ .px = 10 } }, &.{
        zigui.col(.{ .name = "a", .grow = 1, .basis = 0 }, &.{zigui.text("Short", .{})}),
        zigui.col(.{ .name = "b", .grow = 1, .basis = 0 }, &.{zigui.text("A much longer label", .{})}),
    });
    try t.layout(root);
    const a = try t.get("a");
    const b = try t.get("b");
    try expectEqual(@as(f32, 195), a.w);
    try expectEqual(a.w, b.w);
    try expectEqual(@as(f32, 205), b.x);
}

test "a shrink 0 badge keeps its width next to a long truncating label" {
    var t = Layout.init(std.testing.allocator, 300, 100);
    defer t.deinit();
    t.begin(null);
    const root = zigui.row(.{}, &.{
        zigui.col(.{ .name = "label", .grow = 1, .min_width = 0 }, &.{
            zigui.text("A label far too long to fit in a three hundred point row at all", .{ .truncate = true }),
        }),
        zigui.col(.{ .name = "badge", .width = 48, .height = 22, .shrink = 0 }, &.{}),
    });
    try t.layout(root);
    try expectEqual(@as(f32, 48), (try t.get("badge")).w);
    try expectEqual(@as(f32, 252), (try t.get("label")).w);
}

test "a layers box is as wide as its widest child" {
    var t = Layout.init(std.testing.allocator, 200, 200);
    defer t.deinit();
    t.begin(null);
    const root = zigui.col(.{ .width = 44, .height = 44, .cross = .center }, &.{zigui.layers(&.{
        zigui.col(.{ .name = "disc", .width = 34, .height = 34 }, &.{}),
        zigui.row(.{ .name = "badge_row", .width = 34, .height = 10, .justify = .flex_end }, &.{}),
    })});
    try t.layout(root);
    const disc = try t.get("disc");
    try expectEqual(@as(f32, 34), disc.w);
    try expectEqual(@as(f32, 5), disc.x);
}

test "a badge hangs over the rim when the layers box is padded out (docs/layout.md)" {
    var t = Layout.init(std.testing.allocator, 200, 200);
    defer t.deinit();
    t.begin(null);
    const out = 4;
    const root = zigui.col(.{ .width = 34 + 2 * out, .height = 34 + 2 * out, .shrink = 0 }, &.{zigui.layers(&.{
        zigui.col(.{ .pad = .{ .px = out } }, &.{zigui.col(.{ .name = "disc", .width = 34, .height = 34 }, &.{})}),
        zigui.row(.{ .justify = .flex_end }, &.{zigui.col(.{ .name = "badge", .width = 14, .height = 14 }, &.{})}),
    })});
    try t.layout(root);
    const disc = try t.get("disc");
    const badge = try t.get("badge");
    try expectEqual(@as(f32, 4), disc.x);
    try expectEqual(@as(f32, 4), disc.y);
    // The badge's right edge is 4 past the disc's, and its top is 4 above it.
    try expectEqual(disc.x + disc.w + out, badge.x + badge.w);
    try expectEqual(disc.y - out, badge.y);
}

// Nested rows and columns of wrapping text, grow and shrink: each level measures its
// children with different proposals, the case the layout memo serves.
fn memo_sample() *node.Node {
    return memo_sample_of("The quick brown fox jumps over the lazy dog again and again");
}

fn memo_sample_of(words: []const u8) *node.Node {
    std.debug.assert(words.len >= 20);
    var rows: [6]*node.Node = undefined;
    for (&rows, 0..) |*r, i| {
        r.* = zigui.row(.{ .gap = .{ .px = 6 } }, &.{
            zigui.col(.{ .grow = 1, .basis = 0, .min_width = 0 }, &.{
                zigui.text(words[0 .. words.len * (3 + i) / 10], .{}),
            }),
            zigui.col(.{ .shrink = 1 }, &.{
                zigui.row(.{}, &.{
                    zigui.text("Label", .{}),
                    zigui.col(.{ .grow = 1 }, &.{zigui.text(words, .{})}),
                }),
                zigui.text(words[0 .. words.len * (2 + i) / 8], .{}),
            }),
            zigui.col(.{ .width = 40, .shrink = 0 }, &.{zigui.text("fixed", .{})}),
        });
    }
    return zigui.col(.{ .gap = .{ .px = 4 }, .pad = .{ .px = 8 } }, &rows);
}

fn memo_rects(gpa: std.mem.Allocator, width: f32, memo: bool, out: *std.ArrayList(Rect)) !void {
    var t = Layout.init(gpa, width, 600);
    defer t.deinit();
    t.eng.memo_enabled = memo;
    t.begin(null);
    try t.layout(memo_sample());
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, t.rects.items);
}

fn expect_same_rects(a: []const Rect, b: []const Rect) !void {
    try expectEqual(a.len, b.len);
    for (a, b) |ra, rb| {
        try expectEqual(ra.x, rb.x);
        try expectEqual(ra.y, rb.y);
        try expectEqual(ra.w, rb.w);
        try expectEqual(ra.h, rb.h);
    }
}

test "the layout memo changes no rect of nested flex with wrapping text" {
    const gpa = std.testing.allocator;
    var on: std.ArrayList(Rect) = .empty;
    defer on.deinit(gpa);
    var off: std.ArrayList(Rect) = .empty;
    defer off.deinit(gpa);
    for ([_]f32{ 520, 360, 240 }) |w| {
        try memo_rects(gpa, w, true, &on);
        try memo_rects(gpa, w, false, &off);
        try std.testing.expect(on.items.len > 30);
        try expect_same_rects(on.items, off.items);
    }
}

test "a new compute reads no measure of the last one, at another width or the same" {
    const gpa = std.testing.allocator;
    var t = Layout.init(gpa, 520, 600);
    defer t.deinit();
    t.begin(null);
    try t.layout(memo_sample());
    const wide_h = t.rects.items[0].h;
    // Same engine, narrower: the wrapped text grows taller, which a stale memo would miss.
    t.size.width = 240;
    t.begin(null);
    try t.layout(memo_sample());
    try std.testing.expect(t.rects.items[0].h > wide_h);
    var fresh: std.ArrayList(Rect) = .empty;
    defer fresh.deinit(gpa);
    try memo_rects(gpa, 240, false, &fresh);
    try expect_same_rects(t.rects.items, fresh.items);
    // Same width, so the same proposals, but longer words: only the generation tells the
    // memo that the last compute's sizes are stale.
    const long = "Antidisestablishmentarianism notwithstanding, extraordinarily verbose paragraphs";
    t.begin(null);
    try t.layout(memo_sample_of(long));
    var plain = Layout.init(gpa, 240, 600);
    defer plain.deinit();
    plain.eng.memo_enabled = false;
    plain.begin(null);
    try plain.layout(memo_sample_of(long));
    try expect_same_rects(t.rects.items, plain.rects.items);
    // The longer words do change the layout, so a reused size would have shown.
    var differs = false;
    for (t.rects.items, fresh.items) |a, b| differs = differs or a.w != b.w or a.h != b.h;
    try std.testing.expect(differs);
}

const ListRows = struct {
    fn row(_: void, i: usize) *node.Node {
        // Odd rows carry a different name, so the test can tell which were built.
        return zigui.col(.{ .name = if (i % 2 == 0) "even" else "odd", .grow = 1 }, &.{});
    }
};

test "a virtual list of a million rows builds the visible slice at its place" {
    var l = Layout.init(std.testing.allocator, 300, 200);
    defer l.deinit();
    l.begin(null);
    var st: zigui.VirtualListState = .{};
    st.scroll.viewport_h = 200;
    st.scroll.y = 20 * 1000; // row 1000 at the top
    const keep = [_]usize{3};
    const root = zigui.virtual_list(&st, .{
        .count = 1_000_000,
        .row_height = 20,
        .overscan_px = 0,
        .keep = &keep,
    }, {}, ListRows.row);
    try l.layout(root);
    var built: usize = 0;
    var first_y: f32 = std.math.inf(f32);
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "even") and !std.mem.eql(u8, r.name, "odd")) continue;
        built += 1;
        if (r.y > 100) first_y = @min(first_y, r.y);
    }
    // Rows 1000..1010 for the 200 px view, and kept row 3: no others.
    try expectEqual(@as(usize, 12), built);
    // Positions ignore the scroll offset: row 1000 sits 20000 down the content.
    try expectEqual(@as(f32, 20_000), first_y);
    try expectEqual(@as(f32, 60), (try l.get("odd")).y); // row 3, where it belongs
    try std.testing.expect(l.rects.items.len < 40);
}

test "a virtual list building more rows than a box holds nests them and keeps their places" {
    var l = Layout.init(std.testing.allocator, 300, 1500);
    defer l.deinit();
    l.begin(null);
    var st: zigui.VirtualListState = .{};
    st.scroll.viewport_h = 1500;
    const root = zigui.virtual_list(&st, .{
        .count = 1000,
        .row_height = 10,
        .overscan_px = 0,
    }, {}, ListRows.row);
    try l.layout(root);
    var built: usize = 0;
    var last_y: f32 = 0;
    for (l.rects.items) |r| {
        if (!std.mem.eql(u8, r.name, "even") and !std.mem.eql(u8, r.name, "odd")) continue;
        built += 1;
        last_y = @max(last_y, r.y);
        try std.testing.expectEqual(@as(f32, 10), r.h);
        try std.testing.expectEqual(@as(f32, 300), r.w); // stretched across, nested or not
    }
    // Rows 0..150 (151 of them, past one box's 128) at 10 apart.
    try expectEqual(@as(usize, 151), built);
    try expectEqual(@as(f32, 1500), last_y);
}
