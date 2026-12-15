// The Android alert dialog: a rounded card over a dimmed page, the title on its leading
// edge, an optional message and text field under it, and text buttons on the trailing edge.
// Only a button closes it: a tap on the page does nothing (the dialog keeps a typed name).
// Measured on Android 15's AlertDialog (Settings, Device name): the card 26.5dp in from the
// screen's sides (at most 560dp wide), 28dp corners, 24dp padding, a 20sp title, an 18sp
// field over a primary underline, 14sp medium buttons at least 64dp wide, the page dimmed by
// 60% black. It takes the iOS alert's options, so zigui.adaptive.alert picks per platform.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const kit_nodes = @import("../kit_nodes.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;
const ca = @import("../cupertino/alert.zig");
const pd = @import("../cupertino/pull_down.zig");
const semantics = @import("../semantics.zig");

const Node = node.Node;
pub const Options = ca.Options;
const EDGE: f32 = 26.5;
const MAX_W: f32 = 560;
const RADIUS: f32 = 28;
const PAD: f32 = 24;
const TOP: f32 = 20; // the card's top to the title's line box
const TITLE: f32 = 20;
const MESSAGE: f32 = 14;
const GAP: f32 = 16; // between the title, the message and the field
const MAX_LINES = 16; // message lines kept apart, blank ones included
const FIELD_TEXT: f32 = 18;
const FIELD_H: f32 = 44; // the field's line, its underline at the bottom
const EDITOR_INSET = @import("../kit/input.zig").PAD; // where the kit's editor sets its text
const ACTIONS_GAP: f32 = 14; // the field (or the text) to the buttons
const BTN_H: f32 = 48;
const BTN_MIN_W: f32 = 64;
const BTN_PAD: f32 = 12;
const BTN_TEXT: f32 = 14;
const ACTIONS_X: f32 = 12; // the buttons' row to the card's trailing edge
const BOTTOM: f32 = 8;
const DIM: f32 = 0.6;
const SCALE: f32 = 0.1; // the card starts this much smaller as it fades in
const TIMING = pd.Timing{ .open_s = 0.2, .close_s = 0.15 };

// A full-size layer for `layers`: the dimmed page and the card, centered in what the
// keyboard leaves of the safe area.
pub fn overlay(f: anytype, o: Options) *Node {
    const fc = frame_ctx.get();
    const st = o.state;
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= ca.MAX_ACTIONS);
    if (pd.step(st, f.time, TIMING, o.on_close, o.ctx)) {
        return node.col(fc.arena, .{ .grow = 1 }, &.{});
    }
    if (o.field != null) if (fc.paint.text_field_special()) |k| ca.on_key(o, k);
    const v = visible(st);
    const w = @min(MAX_W, @max(f.size.width - 2 * EDGE, 1));
    const kbd = f.size.height - @min(fc.paint.kbd_top_y, f.size.height);
    const below = @max(f.size.height - f.body.origin.y - f.body.size.height, kbd);
    const page = node.col(fc.arena, .{
        .grow = 1,
        .layer = true,
        .bg = .{ .r = 0, .g = 0, .b = 0, .a = DIM * v },
        // The page under it is inert, and a tap on it leaves the dialog open.
        .on_click = pd.swallow,
        .click_ctx = st,
        .semantics = &.{ .role = .dialog, .merge = false, .flags = .{ .modal = true } },
    }, &.{
        node.col(fc.arena, .{ .height = @max(f.body.origin.y, 0), .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .justify = .center, .cross = .center }, &.{
            card(o, w, v, !fit_row(f, o.actions, w - ACTIONS_X)),
        }),
        node.col(fc.arena, .{ .height = @max(below, 0), .shrink = 0 }, &.{}),
    });
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: a second tap on a button must not act.
    const block = node.col(fc.arena, .{
        .grow = 1,
        .on_click = pd.swallow,
        .click_ctx = st,
        .semantics = &.{ .hidden = true },
    }, &.{});
    return node.layers(fc.arena, &.{ page, block });
}

// How far in the dialog is: 0 gone, 1 settled. It decelerates in and fades out quickly.
fn visible(st: *const pd.State) f32 {
    std.debug.assert(st.k >= 0);
    std.debug.assert(st.k <= 1);
    const u = 1 - st.k;
    return switch (st.phase) {
        .start, .closed => 0,
        .opening => 1 - u * u,
        .open => 1,
        .closing => u,
    };
}

fn card(o: Options, w: f32, v: f32, stack: bool) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(w > 2 * PAD);
    std.debug.assert(v >= 0);
    const light = t.background.is_light();
    var fill = mix(t.background, t.foreground, if (light) 0.05 else 0.1);
    fill.a = v;
    const shrink = if (o.state.phase == .opening) SCALE * (1 - v) else 0;
    var kids: Kids(9) = .{};
    kids.add(node.col(fc.arena, .{ .height = TOP, .shrink = 0 }, &.{}));
    const title = node.text(fc.arena, o.title, .{
        .size = TITLE,
        .color = ink(t.foreground, v),
        .heading = true,
    });
    kids.add(padded(title));
    const msg = ca.message_body(o.message);
    if (msg) |m| {
        kids.add(node.col(fc.arena, .{ .height = GAP, .shrink = 0 }, &.{}));
        var quiet = t.foreground;
        quiet.a = 0.7 * v;
        kids.add(paragraphs(m, quiet));
    }
    if (o.field) |fd| {
        kids.add(node.col(fc.arena, .{ .height = GAP / 2, .shrink = 0 }, &.{}));
        kids.add(field_row(o.state, fd, v));
    }
    kids.add(node.col(fc.arena, .{ .height = ACTIONS_GAP, .shrink = 0 }, &.{}));
    kids.add(if (stack) stacked(o, v) else buttons(o, v));
    kids.add(node.col(fc.arena, .{ .height = BOTTOM, .shrink = 0 }, &.{}));
    return node.col(fc.arena, .{
        .width = w * (1 - shrink),
        .shrink = 0,
        .bg = fill,
        .radius = RADIUS,
        .clip = true,
        .on_click = pd.swallow,
        .click_ctx = o.state,
        .name = "material_alert",
        .semantics = &.{ .role = .none },
    }, kids.slice());
}

fn ink(c: Rgba, v: f32) Rgba {
    std.debug.assert(v >= 0);
    std.debug.assert(v <= 1);
    var out = c;
    out.a *= v;
    return out;
}

// The message, a paragraph per line, as the platform's TextView breaks it: text wraps only at
// spaces, so a line break drawn as one run would join a host to a path and clip the path.
fn paragraphs(m: []const u8, ink_c: Rgba) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(m.len > 0);
    std.debug.assert(ink_c.a >= 0);
    var kids: Kids(MAX_LINES) = .{};
    var it = std.mem.splitScalar(u8, m, '\n');
    var start: usize = 0;
    while (it.next()) |line| {
        // At the cap the rest joins the last paragraph rather than being lost.
        const last = kids.len + 1 == MAX_LINES;
        const text = ca.line_text(if (last) m[start..] else line);
        start += line.len + 1;
        // An empty line keeps a line of the message's own height, as TextView leaves it.
        const shown = if (text.len == 0) " " else text;
        kids.add(padded(node.text(fc.arena, shown, .{ .size = MESSAGE, .color = ink_c })));
        if (last) break;
    }
    return node.col(fc.arena, .{ .shrink = 0 }, kids.slice());
}

// A line between the card's side paddings, wrapping there.
fn padded(child: *Node) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(PAD > 0);
    std.debug.assert(child.kind == .text);
    return node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .width = PAD, .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{child}),
        node.col(fc.arena, .{ .width = PAD, .shrink = 0 }, &.{}),
    });
}

// The field: the text on a line with an underline, primary and thicker while it types.
fn field_row(st: *pd.State, fd: ca.Field, v: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(fd.id != 0);
    std.debug.assert(v >= 0);
    const live = st.phase != .closing and st.phase != .closed;
    const input = kit_nodes.text_input(fc.arena, t, fd.text, .{
        .id = fd.id,
        .size = .sm,
        .frameless = true,
        .focused = live,
        .font_size = FIELD_TEXT,
        .placeholder = fd.placeholder,
        .kind = ca.field_editor(fd).kind,
        .reveal = ca.field_editor(fd).reveal,
        .password_manager = ca.field_editor(fd).password_manager,
        .paint = fc.paint,
    });
    const line = node.col(fc.arena, .{
        .grow = 1,
        .height = if (live) 2 else 1,
        .bg = ink(if (live) t.primary else t.muted_foreground, v),
    }, &.{});
    // The kit's editor sets its text in by its own inset: the field starts that much before
    // the padding, so the text lines up with the title and the line spans the padding.
    return node.col(fc.arena, .{ .height = FIELD_H, .shrink = 0, .justify = .flex_end }, &.{
        node.row(fc.arena, .{ .shrink = 0 }, &.{
            node.col(fc.arena, .{ .width = PAD - EDITOR_INSET, .shrink = 0 }, &.{}),
            node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{input}),
            node.col(fc.arena, .{ .width = PAD - EDITOR_INSET, .shrink = 0 }, &.{}),
        }),
        node.row(fc.arena, .{ .shrink = 0 }, &.{
            node.col(fc.arena, .{ .width = PAD, .shrink = 0 }, &.{}),
            line,
            node.col(fc.arena, .{ .width = PAD, .shrink = 0 }, &.{}),
        }),
    });
}

// The text buttons on the trailing edge, in the order given (Cancel first reads as Android
// writes it: the dismissive action leads the confirming one).
fn buttons(o: Options, v: f32) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= ca.MAX_ACTIONS);
    var kids: Kids(ca.MAX_ACTIONS + 2) = .{};
    kids.add(node.col(fc.arena, .{ .grow = 1 }, &.{}));
    for (o.actions, 0..) |a, i| kids.add(button(o, i, a, v));
    kids.add(node.col(fc.arena, .{ .width = ACTIONS_X, .shrink = 0 }, &.{}));
    return node.row(fc.arena, .{ .shrink = 0, .cross = .center }, kids.slice());
}

// Whether the buttons fit side by side in `room`, each as wide as its label needs.
fn fit_row(f: anytype, acts: []const ca.Action, room: f32) bool {
    std.debug.assert(acts.len > 0);
    std.debug.assert(room > 0);
    var need: f32 = 0;
    for (acts) |a| {
        const label = f.text_width(a.label, .{ .size = BTN_TEXT, .weight = .medium });
        need += @max(BTN_MIN_W, label + 2 * BTN_PAD);
    }
    return need <= room;
}

// Labels too long for one row stack on the trailing edge, as Android stacks them: the
// confirming action on top, the dismissive one under it.
fn stacked(o: Options, v: f32) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= ca.MAX_ACTIONS);
    var kids: Kids(ca.MAX_ACTIONS) = .{};
    var i = o.actions.len;
    while (i > 0) {
        i -= 1;
        kids.add(button(o, i, o.actions[i], v));
    }
    return node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .grow = 1, .min_width = 0, .cross = .flex_end }, kids.slice()),
        node.col(fc.arena, .{ .width = ACTIONS_X, .shrink = 0 }, &.{}),
    });
}

const Pick = struct {
    st: *pd.State,
    index: usize,
    on_pick: ?*const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
};

fn button(o: Options, i: usize, a: ca.Action, v: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(i < o.actions.len);
    std.debug.assert(a.label.len > 0);
    const tone = if (a.style == .destructive) t.destructive else t.primary;
    var c = ink(tone, v);
    if (a.disabled) c = ink(t.foreground, 0.38 * v);
    var press = tone;
    press.a = 0.1 * v;
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .st = o.state, .index = i, .on_pick = o.on_pick, .ctx = o.ctx orelse fc.state };
    return node.row(fc.arena, .{
        .min_width = BTN_MIN_W,
        .height = BTN_H,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
        .pad = .{ .px = BTN_PAD },
        .radius = BTN_H / 2,
        .hover_bg = if (a.disabled) null else press,
        .on_click = if (a.disabled) pd.swallow else pick,
        .click_ctx = if (a.disabled) @as(*anyopaque, o.state) else @as(*anyopaque, p),
        .semantics = &.{
            .key = semantics.key_of(a.label),
            .key_derived = true,
            .flags = .{ .disabled = a.disabled },
        },
    }, &.{node.text(fc.arena, a.label, .{ .size = BTN_TEXT, .weight = .medium, .color = c })});
}

fn pick(ctx: ?*anyopaque) void {
    const p: *const Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < ca.MAX_ACTIONS);
    std.debug.assert(p.st.k >= 0);
    ca.act(p.st, p.index, p.on_pick, p.ctx);
}

const TestFrame = struct {
    time: f64 = 0,
    size: struct { width: f32, height: f32 } = .{ .width = 411, .height = 914 },
    body: struct {
        origin: struct { x: f32, y: f32 },
        size: struct { width: f32, height: f32 },
    } = .{ .origin = .{ .x = 0, .y = 24 }, .size = .{ .width = 411, .height = 866 } },

    fn text_width(self: TestFrame, s: []const u8, o: node.Txt) f32 {
        std.debug.assert(self.size.width > 0);
        std.debug.assert(o.size > 0);
        return @as(f32, @floatFromInt(s.len)) * o.size / 2;
    }
};

var test_closed: u32 = 0;
fn test_close(ctx: ?*anyopaque, picked: ?usize) void {
    _ = ctx;
    _ = picked;
    test_closed += 1;
}

test "material alert: each message line is its own block, a blank one included" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_light();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the fields read only
    pc.kbd_top_y = 1e9;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    const msg = paragraphs("Send to host.\n/data/user/\n0/app\n\nRemembered.", theme.foreground);
    try std.testing.expectEqual(@as(usize, 5), msg.children.len);
    const blank = msg.children[3].children[1].children[0];
    try std.testing.expectEqualStrings(" ", blank.text);
    var many: [40]u8 = @splat('\n');
    many[0] = 'a';
    many[39] = 'z';
    const capped = paragraphs(&many, theme.foreground);
    try std.testing.expectEqual(@as(usize, MAX_LINES), capped.children.len);
    const body = ca.message_body("Send to host.\r\n\r\nRemembered.\n").?;
    const crlf = paragraphs(body, theme.foreground);
    try std.testing.expectEqual(@as(usize, 3), crlf.children.len);
    const head = crlf.children[0].children[1].children[0];
    try std.testing.expectEqualStrings("Send to host.", head.text);
    const tail = crlf.children[2].children[1].children[0];
    try std.testing.expectEqualStrings("Remembered.", tail.text);
}

test "material alert: title, message, field and buttons build; a pick closes it once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_light();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the fields read only
    pc.kbd_top_y = 1e9;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var name = kit_nodes.TextField{};
    name.set("List Posts");
    var st = pd.State{};
    const acts = [_]ca.Action{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Rename", .preferred = true },
    };
    const o = Options{
        .state = &st,
        .title = "Rename",
        .message = "Give this item a new name.",
        .actions = &acts,
        .field = .{ .text = &name, .id = 900 },
        .on_close = test_close,
    };
    var f = TestFrame{};
    test_closed = 0;
    _ = overlay(f, o);
    f.time = 1;
    _ = overlay(f, o);
    try std.testing.expect(st.phase == .open);
    var p = Pick{ .st = &st, .index = 1, .on_pick = null, .ctx = null };
    pick(&p);
    f.time = 2;
    _ = overlay(f, o);
    f.time = 3;
    _ = overlay(f, o);
    _ = overlay(f, o);
    try std.testing.expect(test_closed == 1);
}

test "material alert: buttons sit side by side while they fit, and stack when they don't" {
    const f = TestFrame{};
    const short = [_]ca.Action{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Rename", .preferred = true },
    };
    const long = [_]ca.Action{
        .{ .label = "Keep the old name", .style = .cancel },
        .{ .label = "Rename everywhere it is used", .preferred = true },
    };
    const room = f.size.width - 2 * EDGE - ACTIONS_X;
    try std.testing.expect(fit_row(f, &short, room));
    try std.testing.expect(!fit_row(f, &long, room));
}

test "material alert: a modal dialog over the page, its title a heading, a disabled action marked" {
    const testing = @import("../testing.zig");
    var t = testing.Layout.init(std.testing.allocator, 411, 914);
    defer t.deinit();
    var pc: @import("../window/paint.zig").PaintContext = undefined;
    pc.kbd_top_y = 1e9;
    var st = pd.State{};
    const acts = [_]ca.Action{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Create", .preferred = true, .disabled = true },
    };
    const o = Options{
        .state = &st,
        .title = "New Environment",
        .message = "Name it.",
        .actions = &acts,
        .on_close = test_close,
    };
    for ([_]f64{ 0, 1 }) |now| {
        t.begin(null);
        t.fc.paint = &pc;
        try t.layout(node.layers(t.fc.arena, &.{
            node.text(t.fc.arena, "Behind", .{}),
            overlay(TestFrame{ .time = now }, o),
        }));
        _ = try t.collect_semantics();
    }
    try std.testing.expect(st.phase == .open);
    const s = t.semantics_state.snapshot().?;
    const shown = s.exposed();
    try std.testing.expectEqual(@as(usize, 5), shown.len);
    try std.testing.expect(s.exposed_start() == 1);
    try std.testing.expect(shown[0].role == .dialog);
    try std.testing.expect(shown[1].role == .heading);
    try std.testing.expectEqualStrings("New Environment", s.string(shown[1].label));
    try std.testing.expectEqualStrings("Name it.", s.string(shown[2].label));
    try std.testing.expect(shown[3].role == .button);
    try std.testing.expect(!shown[3].flags.disabled);
    try std.testing.expectEqualStrings("Create", s.string(shown[4].label));
    try std.testing.expect(shown[4].flags.disabled);
}
