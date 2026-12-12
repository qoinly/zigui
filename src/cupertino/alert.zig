// The iOS alert: a glass card centered in the safe area over a dimmed page, its title and
// message on the leading edge (a title alone is centered) and its actions as capsules below
// them. Two actions that fit sit side by side with Cancel leading; more stack with Cancel
// last. Only an action closes it: a tap on the page does nothing. It can hold a text field
// (a name to give): then it sits above the keyboard, Return runs the preferred action and
// Escape the cancel one. Measured on iOS 27's UIAlertController: 320pt wide, 32pt corners,
// text 30pt in, capsules 48pt tall 17pt in, 10pt apart side by side and 8pt stacked, the
// field a 48pt capsule 16pt in; it opens shrinking from about 107% as it fades in and closes
// by fading out.

const std = @import("std");
const node = @import("../node.zig");
const semantics = @import("../semantics.zig");
const frame_ctx = @import("../frame_ctx.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Kids = @import("../kit/kids.zig").Kids;
const kit_nodes = @import("../kit_nodes.zig");
const pd = @import("pull_down.zig");
const FieldKey = @import("../custom_shell.zig").FieldKey;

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
const FIELD_X: f32 = 16;
const FIELD_H: f32 = 48;
const FIELD_GAP: f32 = 20; // the field to the actions
const CLEAR: f32 = 17; // the field's clear button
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
    // The action the alert leads to: a filled capsule in the app's tint, and what Return
    // runs from the field (where the platform reports Return). At most one.
    preferred: bool = false,
    disabled: bool = false, // dimmed and inert (an empty name, say)
};

// A text field in the alert, focused while it is up.
pub const Field = struct {
    text: *kit_nodes.TextField, // caller-owned, holds the value across frames
    // The native editor's id; the clear also uses id + 1, so keep both free.
    id: u32,
    placeholder: []const u8 = "",
    // A secret the user types or pastes (a recovery phrase, an invite): shown, but the keyboard
    // treats it as a password, so it offers no suggestions and learns nothing from it.
    secret: bool = false,
    // A password or passphrase: masked as typed (UIKit's secureTextEntry, Android's password
    // input type), and like `secret` never suggested or learned. Wins over `secret`.
    secure: bool = false,
    // A password manager may fill the field and offer to save it (TextInputOpts). Off for a
    // secret that is the app's own: a recovery phrase, an invite link.
    password_manager: bool = true,
};

pub const Options = struct {
    state: *pd.State, // reset to .{} each time it opens
    title: []const u8,
    message: ?[]const u8 = null,
    actions: []const Action, // at most one .cancel
    field: ?Field = null,
    // Runs as an action is tapped, between frames, with its index into `actions`: its work
    // goes here, so it is done before the alert has faded (the page may change under it).
    // From the field's Return it runs while the overlay builds: defer store changes.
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
    if (o.field != null) keys(o);
    const v = visible(st);
    const w = @min(W, @max(f.size.width - 2 * MARGIN, 1));
    const dim: f32 = if (fc.theme.background.is_light()) 0.2 else 0.5;
    // Centered in what the keyboard leaves of the safe area, as iOS keeps it above it.
    const kbd = f.size.height - @min(fc.paint.kbd_top_y, f.size.height);
    const below = @max(f.size.height - f.body.origin.y - f.body.size.height, kbd);
    const page = node.col(fc.arena, .{
        .grow = 1,
        .layer = true,
        .bg = .{ .r = 0, .g = 0, .b = 0, .a = dim * v },
        // The page under it is inert, and a tap on it leaves the alert open.
        .on_click = pd.swallow,
        .click_ctx = st,
        .semantics = &.{ .role = .dialog, .merge = false, .flags = .{ .modal = true } },
    }, &.{
        node.col(fc.arena, .{ .height = @max(f.body.origin.y, 0), .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .grow = 1, .justify = .center, .cross = .center }, &.{
            card(f, o, w, v),
        }),
        node.col(fc.arena, .{ .height = @max(below, 0), .shrink = 0 }, &.{}),
    });
    if (st.phase != .closing and st.phase != .closed) return page;
    // Leaving: a second tap on an action must not act.
    const block = node.col(fc.arena, .{
        .grow = 1,
        .on_click = pd.swallow,
        .click_ctx = st,
        .semantics = &.{ .hidden = true },
    }, &.{});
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

// The field's keyboard: Return runs the preferred action, Escape the cancel one, as a tap
// on them would.
fn keys(o: Options) void {
    const fc = frame_ctx.get();
    std.debug.assert(o.field != null);
    std.debug.assert(o.actions.len > 0);
    if (fc.paint.text_field_special()) |k| on_key(o, k);
}

pub fn on_key(o: Options, k: FieldKey) void {
    const fc = frame_ctx.get();
    std.debug.assert(o.actions.len > 0);
    std.debug.assert(o.actions.len <= MAX_ACTIONS);
    for (o.actions, 0..) |a, i| {
        const hit = switch (k) {
            .enter => a.preferred,
            .escape => a.style == .cancel,
            else => false,
        };
        if (hit and !a.disabled) return act(o.state, i, o.on_pick, o.ctx orelse fc.state);
    }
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
        .semantics = &.{ .role = .none },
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
    var kids: Kids(9) = .{};
    kids.add(node.col(fc.arena, .{ .height = TOP, .shrink = 0 }, &.{}));
    // An empty message is no message: no gap is left for it, and the title centers.
    const msg = message_body(o.message);
    const title = node.text(fc.arena, o.title, .{
        .size = TITLE,
        .weight = .semi_bold,
        .color = ink,
    });
    kids.add(if (msg == null) centered(title) else inset(title));
    if (msg) |m| {
        kids.add(node.col(fc.arena, .{ .height = TEXT_GAP, .shrink = 0 }, &.{}));
        kids.add(paragraphs(m, quiet));
    }
    kids.add(node.col(fc.arena, .{ .height = BODY_GAP, .shrink = 0 }, &.{}));
    if (o.field) |fd| {
        kids.add(field_row(o.state, fd, v));
        kids.add(node.col(fc.arena, .{ .height = FIELD_GAP, .shrink = 0 }, &.{}));
    }
    kids.add(actions(f, o, w, v));
    kids.add(node.col(fc.arena, .{ .height = BOTTOM, .shrink = 0 }, &.{}));
    return node.col(fc.arena, .{
        .width = w,
        .shrink = 0,
        .rect_out = &o.state.rows_rect,
    }, kids.slice());
}

// The message without its trailing line breaks, which would leave an empty last line, or null
// when nothing else is left. Shared with the Android alert.
pub fn message_body(message: ?[]const u8) ?[]const u8 {
    const m = message orelse return null;
    const body = std.mem.trimEnd(u8, m, "\r\n");
    std.debug.assert(body.len <= m.len);
    std.debug.assert(body.len == 0 or body[body.len - 1] != '\n');
    return if (body.len > 0) body else null;
}

// One message line as drawn: a CRLF text keeps its "\r" after the split.
pub fn line_text(line: []const u8) []const u8 {
    const out = if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
    std.debug.assert(out.len + 1 >= line.len);
    std.debug.assert(out.len <= line.len);
    return out;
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
        const text = line_text(if (last) m[start..] else line);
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

// A line on its own, centered between the card's text insets.
fn centered(text: *Node) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(text.kind == .text);
    std.debug.assert(TEXT_X > 0);
    return node.row(fc.arena, .{ .shrink = 0, .justify = .center }, &.{
        node.col(fc.arena, .{ .width = TEXT_X, .shrink = 0 }, &.{}),
        node.col(fc.arena, .{ .shrink = 1, .min_width = 0 }, &.{text}),
        node.col(fc.arena, .{ .width = TEXT_X, .shrink = 0 }, &.{}),
    });
}

// The field's editor: a password one for a secret or a secure field (no suggestions, nothing
// learned), its text masked only when secure. The Android alert shares it.
pub const Editor = struct { kind: InputKind, reveal: bool, password_manager: bool };

pub fn field_editor(fd: Field) Editor {
    const manager = fd.password_manager;
    if (fd.secure) return .{ .kind = .password, .reveal = false, .password_manager = manager };
    if (fd.secret) return .{ .kind = .password, .reveal = true, .password_manager = manager };
    return .{ .kind = .text, .reveal = false, .password_manager = manager };
}
const InputKind = @FieldType(kit_nodes.TextInputOpts, "kind");

const Clear = struct { st: *pd.State, text: *kit_nodes.TextField };

// The field: a capsule with the text at 17pt and, once it holds some, a clear button.
fn field_row(st: *pd.State, fd: Field, v: f32) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(fd.id != 0);
    std.debug.assert(v >= 0);
    var bg = t.foreground;
    bg.a = 0.12 * v;
    const live = st.phase != .closing and st.phase != .closed;
    var kids: Kids(3) = .{};
    kids.add(node.col(fc.arena, .{ .grow = 1, .min_width = 0 }, &.{kit_nodes.text_input(
        fc.arena,
        t,
        fd.text,
        .{
            .id = fd.id + @intFromBool(st.alt),
            .size = .sm,
            .frameless = true,
            // Leaving, it lets go of the editor, so the keyboard goes as the card fades.
            .focused = live,
            .font_size = TITLE,
            .placeholder = fd.placeholder,
            .kind = field_editor(fd).kind,
            .reveal = field_editor(fd).reveal,
            .password_manager = field_editor(fd).password_manager,
            .paint = fc.paint,
        },
    )}));
    if (fd.text.len > 0 and live) kids.add(clear_button(st, fd.text));
    return node.row(fc.arena, .{ .shrink = 0 }, &.{
        node.col(fc.arena, .{ .width = FIELD_X, .shrink = 0 }, &.{}),
        node.row(fc.arena, .{
            .grow = 1,
            .height = FIELD_H,
            .cross = .center,
            .pad = .{ .px = 4 },
            .bg = bg,
            .radius = FIELD_H / 2,
        }, kids.slice()),
        node.col(fc.arena, .{ .width = FIELD_X, .shrink = 0 }, &.{}),
    });
}

fn clear_button(st: *pd.State, text: *kit_nodes.TextField) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(text.len > 0);
    std.debug.assert(CLEAR > 0);
    var mark = fc.theme.foreground;
    mark.a = 0.45;
    const c = fc.arena.create(Clear) catch @panic("node arena oom");
    c.* = .{ .st = st, .text = text };
    return node.col(fc.arena, .{
        .width = 36,
        .height = FIELD_H,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
        .on_click = clear,
        .click_ctx = c,
    }, &.{node.col(fc.arena, .{
        .width = CLEAR,
        .height = CLEAR,
        .radius = CLEAR / 2,
        .justify = .center,
        .cross = .center,
        .bg = mark,
    }, &.{kit_nodes.icon(fc.arena, .close, .{ .size = 10, .color = fc.theme.background })})});
}

// Empties the field in place: the editor moves to its other id, which re-seeds it from the
// emptied text while it keeps the keyboard.
fn clear(ctx: ?*anyopaque) void {
    const c: *const Clear = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(c.st.k >= 0);
    std.debug.assert(c.text.len <= c.text.buf.len);
    c.text.len = 0;
    c.st.alt = !c.st.alt;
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
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    const tone = if (a.style == .destructive) t.destructive else t.foreground;
    var ink = if (a.preferred) white else tone;
    ink.a *= v * @as(f32, if (a.disabled) 0.35 else 1);
    var bg = if (a.preferred) t.primary else t.foreground;
    bg.a = (if (a.preferred) @as(f32, if (a.disabled) 0.4 else 1) else 0.12) * v;
    var press = if (a.preferred) mix(t.primary, t.foreground, 0.15) else t.foreground;
    press.a = (if (a.preferred) @as(f32, 1) else 0.22) * v;
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .st = o.state, .index = i, .on_pick = o.on_pick, .ctx = o.ctx orelse fc.state };
    return node.col(fc.arena, .{
        .width = width,
        .height = BTN_H,
        .shrink = 0,
        .justify = .center,
        .cross = .center,
        .bg = bg,
        .hover_bg = if (a.disabled) null else press,
        .radius = BTN_H / 2,
        .on_click = if (a.disabled) pd.swallow else pick,
        .click_ctx = if (a.disabled) @as(*anyopaque, o.state) else @as(*anyopaque, p),
        .semantics = &.{
            .key = semantics.key_of(a.label),
            .key_derived = true,
            .flags = .{ .disabled = a.disabled },
        },
    }, &.{node.text(fc.arena, a.label, .{
        .size = TITLE,
        .weight = if (a.preferred) .semi_bold else .normal,
        .color = ink,
        .truncate = true,
    })});
}

fn pick(ctx: ?*anyopaque) void {
    const p: *Pick = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(p.index < MAX_ACTIONS);
    std.debug.assert(p.st.k >= 0);
    act(p.st, p.index, p.on_pick, p.ctx);
}

// An action taken (a tap, or the field's Return or Escape): the alert closes on it.
pub fn act(
    st: *pd.State,
    index: usize,
    on_pick: ?*const fn (ctx: ?*anyopaque, index: usize) void,
    ctx: ?*anyopaque,
) void {
    std.debug.assert(index < MAX_ACTIONS);
    std.debug.assert(st.k >= 0);
    if (st.phase == .closing or st.phase == .closed) return;
    st.picked = index;
    pd.dismiss(st);
    if (on_pick) |run| run(ctx, index);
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
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the fields read only
    pc.kbd_top_y = 1e9; // no keyboard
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
    // CRLF and a trailing break: the same three paragraphs, no "\r" drawn, no empty last line.
    const crlf = message_body("It goes.\r\n\r\nFor good.\r\n").?;
    const crlf_lines = paragraphs(crlf, theme.foreground);
    try std.testing.expect(crlf_lines.children.len == 3);
    const first = crlf_lines.children[0].children[1].children[0];
    try std.testing.expectEqualStrings("It goes.", first.text);
    try std.testing.expect(message_body("\n\n") == null);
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

test "alert: a field sits between text and actions, clear empties it, Return's action closes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the fields read only
    pc.kbd_top_y = 600; // a keyboard up from y 600
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var name = kit_nodes.TextField{};
    name.set("List Posts");
    var st = pd.State{};
    const acts = [_]Action{
        .{ .label = "Cancel", .style = .cancel },
        .{ .label = "Rename", .preferred = true },
    };
    const o = Options{
        .state = &st,
        .title = "Rename",
        .actions = &acts,
        .field = .{ .text = &name, .id = 900, .placeholder = "Name" },
        .on_pick = test_pick,
        .on_close = test_close,
    };
    const f = TestFrame{};
    _ = overlay(f, o);
    // The title alone centers; the field sits between the text and the actions.
    try std.testing.expect(content(f, o, W, 1).children.len == 7);
    var c = Clear{ .st = &st, .text = &name };
    clear(&c);
    try std.testing.expect(name.len == 0);
    try std.testing.expect(st.alt);
    // Return runs the preferred action; a disabled one is ignored; Escape runs Cancel.
    test_pick_at = null;
    const off = [_]Action{ acts[0], .{ .label = "Rename", .preferred = true, .disabled = true } };
    var o_off = o;
    o_off.actions = &off;
    on_key(o_off, .enter);
    try std.testing.expect(test_pick_at == null);
    on_key(o, .escape);
    try std.testing.expect(test_pick_at.? == 0);
    st = .{};
    _ = overlay(f, o);
    on_key(o, .enter);
    try std.testing.expect(test_pick_at.? == 1);
    try std.testing.expect(st.phase == .closing);
}

test "alert: a secure field masks its text, a secret one shows it, a plain one is text" {
    var t = kit_nodes.TextField{};
    const secure = field_editor(.{ .text = &t, .id = 1, .secure = true, .secret = true });
    try std.testing.expect(secure.kind == .password and !secure.reveal);
    const secret = field_editor(.{ .text = &t, .id = 1, .secret = true });
    try std.testing.expect(secret.kind == .password and secret.reveal);
    const plain = field_editor(.{ .text = &t, .id = 1 });
    try std.testing.expect(plain.kind == .text and !plain.reveal);
    // A password manager is let in unless the field says the secret is the app's own.
    try std.testing.expect(secure.password_manager and secret.password_manager);
    try std.testing.expect(plain.password_manager);
    const own = field_editor(.{ .text = &t, .id = 1, .secret = true, .password_manager = false });
    try std.testing.expect(own.kind == .password and own.reveal and !own.password_manager);
    const masked: Field = .{ .text = &t, .id = 1, .secure = true, .password_manager = false };
    try std.testing.expect(!field_editor(masked).password_manager);
    try std.testing.expect(!field_editor(masked).reveal);
}
