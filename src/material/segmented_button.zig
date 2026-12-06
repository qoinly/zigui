// The Material 3 segmented button, single select: a 40dp pill outlined at 1dp, segments split
// by the outline, the selected one filled with the secondary container and led by an 18dp
// check, labels 14sp medium. It takes cupertino.segmented's options, so zigui.adaptive gives
// one call; the state is cupertino's and goes unused here.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const kit_nodes = @import("../kit_nodes.zig");
const Kids = @import("../kit/kids.zig").Kids;
const segmented = @import("../cupertino/segmented.zig");

const Node = node.Node;
pub const Options = segmented.Options;

const H: f32 = 40;
const OUTLINE: f32 = 1;
const PAD: f32 = 12;
const ICON: f32 = 18;
const ICON_GAP: f32 = 8;
const LABEL: f32 = 14;
const DOT: f32 = 6;

const Pick = struct {
    on_select: segmented.SelectFn,
    ctx: ?*anyopaque,
    index: usize,
};

fn tap(ctx: ?*anyopaque) void {
    const p: *const Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < segmented.MAX_SEGMENTS);
    std.debug.assert(@intFromPtr(p.on_select) != 0);
    p.on_select(p.ctx, p.index);
}

pub fn view(o: Options) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(o.items.len >= 2);
    std.debug.assert(o.items.len <= segmented.MAX_SEGMENTS);
    std.debug.assert(o.selected < o.items.len);
    // The segments sit inside the outline, so a selected end's fill leaves it showing.
    const r = H / 2 - OUTLINE;
    var kids: Kids(2 * segmented.MAX_SEGMENTS) = .{};
    for (o.items, 0..) |item, i| {
        if (i > 0) kids.add(node.col(fc.arena, .{ .width = OUTLINE, .shrink = 0, .bg = t.border }, &.{}));
        const first = i == 0;
        const last = i == o.items.len - 1;
        // Only the pill's ends are round, so a selected end segment's fill follows the outline.
        const radii: [4]f32 = .{ if (first) r else 0, if (last) r else 0, if (first) r else 0, if (last) r else 0 };
        kids.add(segment(o, item, i, radii));
    }
    return node.row(fc.arena, .{
        .height = H,
        .shrink = 0,
        .radius = H / 2,
        .pad = .{ .px = OUTLINE },
        .border = t.border,
        .border_width = OUTLINE,
        .clip = true,
        .name = "segmented-button",
    }, kids.slice());
}

fn segment(o: Options, item: segmented.Segment, index: usize, radii: [4]f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(item.label.len > 0);
    std.debug.assert(index < o.items.len);
    const on = index == o.selected;
    const ink = if (on) t.secondary_foreground else t.foreground;
    var kids: Kids(6) = .{};
    kids.add(node.col(fc.arena, .{ .width = PAD - ICON_GAP, .shrink = 0 }, &.{}));
    if (on) kids.add(kit_nodes.icon(fc.arena, .check, .{ .size = ICON, .color = ink }));
    kids.add(node.text(fc.arena, item.label, .{ .size = LABEL, .weight = .medium, .color = ink, .truncate = true }));
    if (item.detail.len > 0) {
        kids.add(node.text(fc.arena, item.detail, .{ .size = LABEL, .color = t.muted_foreground }));
    } else if (item.dot) {
        kids.add(node.col(fc.arena, .{ .width = DOT, .height = DOT, .shrink = 0, .radius = DOT / 2, .bg = t.primary }, &.{}));
    }
    kids.add(node.col(fc.arena, .{ .width = PAD - ICON_GAP, .shrink = 0 }, &.{}));
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .on_select = o.on_select, .ctx = o.ctx orelse fc.state, .index = index };
    return node.row(fc.arena, .{
        .grow = 1,
        .basis = 0,
        .min_width = 0,
        .gap = .{ .px = ICON_GAP },
        .justify = .center,
        .cross = .center,
        .bg = if (on) t.secondary else null,
        .radii = radii,
        .on_click = if (on) null else tap,
        .click_ctx = p,
        .semantics = &.{
            .role = .tab,
            .key = @as(u64, index) + 1,
            .key_derived = true,
            .merge = true,
            .flags = .{ .selected = on },
        },
    }, kids.slice());
}
