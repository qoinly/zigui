// The iOS banner: in-app feedback shown the way iOS shows a notification while the app is
// open. A glass card drops from behind the top of the screen to just under the status bar,
// holds, and goes back up; a swipe up sends it away at once. One shows at a time: a newer
// message takes the place of an older one. Measured on iOS 27's notification banner: 6pt in
// from the screen's sides, 24pt corners, 15pt text; the icon is a 30pt tinted circle 14pt in.

const std = @import("std");
const node = @import("../node.zig");
const frame_ctx = @import("../frame_ctx.zig");
const kit_nodes = @import("../kit_nodes.zig");
const mix = @import("../kit/theme_resolve.zig").mix;
const Rgba = @import("../color.zig").Rgba;
const Icon = @import("../icon.zig").Icon;
const Kids = @import("../kit/kids.zig").Kids;
const semantics = @import("../semantics.zig");
const ToastVariant = @import("../kit/toast.zig").ToastVariant;

const Node = node.Node;
const Slot = kit_nodes.ToastSlot;
pub const MAX_SLOTS = 16;
const EDGE: f32 = 6;
const H: f32 = 66;
const RADIUS: f32 = 24;
const PAD: f32 = 14;
const TILE: f32 = 30; // the round tint behind the kind's glyph
const TEXT: f32 = 15;
const SWIPE: f32 = 24; // an upward pull this far sends the banner away
const ENTER_S: f64 = 0.35;
const HOLD_S: f64 = 2.6;
const EXIT_S: f64 = 0.28;

// Lives as long as the banners are on screen: a swipe reaches it after its frame is gone.
pub const State = struct {
    down: bool = false,
    y0: f32 = 0, // where the finger went down
    pull: f32 = 0, // how far it has pulled the banner up (never down)
    away: bool = false, // a swipe sent the newest banner away; the next frame starts its exit
    shown: ?*Slot = null, // the banner on screen
    rect: [4]f32 = .{ 0, 0, 0, 0 }, // the card as last laid out: a long message wraps taller
};

pub const Options = struct {
    state: *State,
    slots: []Slot, // caller-owned, cross-frame (the same slots `toasts` takes)
    top: f32, // where the card rests: just under the status bar, the safe area's top
};

// A full-size layer for the hud: the newest active message as a banner, or nothing.
pub fn view(f: anytype, o: Options) ?*Node {
    const fc = frame_ctx.get();
    std.debug.assert(o.slots.len <= MAX_SLOTS);
    std.debug.assert(o.top >= 0);
    const slot = newest(o.slots) orelse {
        o.state.shown = null;
        return null;
    };
    if (o.state.shown != slot) o.state.* = .{ .shown = slot };
    const y = place(o.state, slot, f.time) orelse return null;
    const top = o.top + y;
    const h = @max(o.state.rect[3], H);
    // The hud starts at the screen's top, so a card placed above it slides in from behind
    // the edge; no clip, which would cut its shadow.
    const room = @max(top + h, 0);
    return node.col(fc.arena, .{ .grow = 1, .layer = true }, &.{
        node.col(fc.arena, .{ .height = room, .shrink = 0, .justify = .flex_end }, &.{
            node.row(fc.arena, .{ .shrink = 0 }, &.{
                node.col(fc.arena, .{ .width = EDGE, .shrink = 0 }, &.{}),
                card(o.state, slot),
                node.col(fc.arena, .{ .width = EDGE, .shrink = 0 }, &.{}),
            }),
        }),
    });
}

// The newest active message; older ones are let go, as a new banner replaces the last.
fn newest(slots: []Slot) ?*Slot {
    std.debug.assert(slots.len <= MAX_SLOTS);
    std.debug.assert(slots.len > 0);
    var best: ?*Slot = null;
    for (slots) |*s| {
        if (!s.active) continue;
        if (best) |b| {
            if (later(s, b)) best = s;
        } else best = s;
    }
    const keep = best orelse return null;
    for (slots) |*s| if (s != keep) {
        s.active = false;
    };
    return keep;
}

// Whether `s` was posted after `b`: by the post order when the poster keeps one, else a
// slot not yet started is the later (it came after every started one), else by start.
fn later(s: *const Slot, b: *const Slot) bool {
    std.debug.assert(s.active);
    std.debug.assert(b.active);
    if (s.seq != b.seq) return s.seq > b.seq;
    if (!b.started) return false;
    return !s.started or s.start_s > b.start_s;
}

// The card's offset from its resting place this frame (negative: above it), or null once
// it has left.
fn place(st: *State, s: *Slot, now: f64) ?f32 {
    std.debug.assert(now >= 0);
    std.debug.assert(s.active);
    if (!s.started) {
        s.started = true;
        s.start_s = now;
    }
    const hold = kit_nodes.toast_visible_s(s); // the toast stack's rule: longer text holds longer
    if (st.away) {
        st.away = false;
        // Jump to the exit, from where the finger left it; one already leaving goes on.
        if (now - s.start_s < ENTER_S + hold) s.start_s = now - ENTER_S - hold;
    }
    // A finger on the card keeps it up, as iOS keeps a touched banner; it checks back soon.
    const end = ENTER_S + hold;
    const at = now - s.start_s;
    // A late frame may land past the hold's end: up to the exit's end it still pins, and a
    // card already on its way out comes back to rest, as iOS does under a finger.
    if (st.down and at >= end - 0.05 and at < end + EXIT_S) {
        s.start_s = now - end + 0.1;
    }
    const el = now - s.start_s;
    const gone = -(@max(st.rect[3], H) + 60); // well above the screen's top and the status bar
    const pc = frame_ctx.get().paint;
    if (el < ENTER_S) {
        pc.animating = true;
        const k: f32 = @floatCast(el / ENTER_S);
        const u = 1 - k;
        return gone * u * u * u - st.pull;
    }
    if (el < ENTER_S + hold) {
        // Held still it needs no frames but the one that starts its exit; a finger on it
        // moves it, and each move draws a frame of its own.
        pc.request_redraw_after(ENTER_S + hold - el);
        return -st.pull;
    }
    if (el < ENTER_S + hold + EXIT_S) {
        pc.animating = true;
        const k: f32 = @floatCast((el - ENTER_S - hold) / EXIT_S);
        return -st.pull + (gone + st.pull) * k * k;
    }
    s.active = false;
    st.* = .{};
    return null;
}

fn card(st: *State, s: *Slot) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(s.text.len > 0);
    std.debug.assert(st.pull >= 0);
    const light = t.background.is_light();
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    var fill = if (light) white else mix(t.background, t.foreground, 0.2);
    fill.a = 0.78;
    var rim = t.foreground;
    rim.a = if (light) 0.12 else 0.16;
    const shade = Rgba{ .r = 0, .g = 0, .b = 0, .a = if (light) 0.12 else 0.3 };
    var kids: Kids(6) = .{};
    // At least the native card's height; a longer message wraps and the card grows.
    kids.add(node.col(fc.arena, .{ .height = H - 2 * PAD, .shrink = 0 }, &.{}));
    kids.add(tile(s.variant));
    kids.add(node.col(fc.arena, .{ .width = 12, .shrink = 0 }, &.{}));
    // Read out when it drops in, as VoiceOver reads a notification banner: a destructive one
    // interrupts, the others wait their turn. Keyed by its post, so a new message is new.
    const said: semantics.Semantics = .{
        .role = .text,
        .label = s.text,
        .key = post_key(s),
        .flags = .{ .live = if (s.variant == .destructive) .assertive else .polite },
        .merge = true,
    };
    kids.add(node.col(fc.arena, .{ .grow = 1, .min_width = 0, .semantics = &said }, &.{node.text(fc.arena, s.text, .{
        .size = TEXT,
        .weight = .semi_bold,
        .color = t.foreground,
    })}));
    if (s.on_action != null and s.action.len > 0) kids.add(action(s));
    return node.row(fc.arena, .{
        .grow = 1,
        .cross = .center,
        .pad = .{ .px = PAD },
        .bg = fill,
        .border = rim,
        .border_width = 0.5,
        .radius = RADIUS,
        .shadow = .{ .color = shade, .blur = 20, .y = 6 },
        .frost = true,
        .rect_out = &st.rect,
        .on_drag = press,
        .on_drag_end = release,
        .on_drag_cancel = cancel,
        .click_ctx = st,
        .name = "banner",
    }, kids.slice());
}

// The leading mark, where a notification shows its app icon: the message's kind as a
// filled circle in its tint, the way iOS draws its .circle.fill symbols.
fn tile(v: ToastVariant) *Node {
    const fc = frame_ctx.get();
    const t = fc.theme;
    std.debug.assert(t.success.a > 0);
    std.debug.assert(t.destructive.a > 0);
    const c = switch (v) {
        .success => t.success,
        .destructive => t.destructive,
        .default => t.primary,
    };
    const glyph: Icon = switch (v) {
        .success => .check,
        .destructive => .close,
        .default => .bell,
    };
    const white = Rgba{ .r = 1, .g = 1, .b = 1, .a = 1 };
    return node.col(fc.arena, .{
        .width = TILE,
        .height = TILE,
        .shrink = 0,
        .radius = TILE / 2,
        .bg = c,
        .justify = .center,
        .cross = .center,
    }, &.{kit_nodes.icon(fc.arena, glyph, .{ .size = 17, .color = white })});
}

// One message's post: its slot and when it started, so the same words posted again are new.
fn post_key(s: *const Slot) u64 {
    std.debug.assert(s.started);
    std.debug.assert(s.text.len > 0);
    var h = std.hash.Wyhash.init(0xba);
    h.update(std.mem.asBytes(&@intFromPtr(s)));
    h.update(std.mem.asBytes(&s.start_s));
    return h.final() | 1;
}

fn action(s: *Slot) *Node {
    const fc = frame_ctx.get();
    std.debug.assert(s.action.len > 0);
    std.debug.assert(s.on_action != null);
    // The tap names the message it was drawn for: the slot may hold another by then.
    const p = fc.arena.create(Pick) catch @panic("node arena oom");
    p.* = .{ .slot = s, .seq = s.seq };
    return node.col(fc.arena, .{
        .shrink = 0,
        .justify = .center,
        .pad = .{ .px = 4 },
        .on_click = fire,
        .click_ctx = p,
    }, &.{node.text(fc.arena, s.action, .{
        .size = TEXT,
        .weight = .semi_bold,
        .color = fc.theme.primary,
    })});
}

const Pick = struct { slot: *Slot, seq: u32 };

// The tap lands on the last frame's card: the message may have gone, or another may sit in
// its slot, since. Only the one it was drawn for acts.
fn fire(ctx: ?*anyopaque) void {
    const p: *const Pick = @ptrCast(@alignCast(ctx orelse return));
    const s = p.slot;
    if (!s.active or s.seq != p.seq) return;
    const run = s.on_action orelse return;
    std.debug.assert(s.action.len > 0);
    std.debug.assert(s.text.len > 0);
    s.active = false;
    run(s.action_ctx);
}

// The finger's press and moves: the banner follows it up, never down.
fn press(ctx: ?*anyopaque, x: f32, y: f32) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(!std.math.isNan(x));
    std.debug.assert(!std.math.isNan(y));
    if (!st.down) {
        st.down = true;
        st.y0 = y;
        return;
    }
    st.pull = @max(st.y0 - y, 0);
}

// A pull past SWIPE sends it away; a shorter one lets it settle back.
fn release(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.pull >= 0);
    std.debug.assert(!std.math.isNan(st.y0));
    st.away = st.pull > SWIPE;
    if (!st.away) st.pull = 0;
    st.down = false;
}

// The system took the touch: the card settles back, still up.
fn cancel(ctx: ?*anyopaque) void {
    const st: *State = @ptrCast(@alignCast(ctx orelse return));
    std.debug.assert(st.pull >= 0);
    std.debug.assert(!std.math.isNan(st.y0));
    st.pull = 0;
    st.down = false;
}

const TestFrame = struct { time: f64 = 0 };

var test_undone: u32 = 0;
fn test_undo(ctx: ?*anyopaque) void {
    _ = ctx;
    test_undone += 1;
}

test "banner: the newest message shows, holds, a swipe up sends it away, the action fires" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const theme = @import("../window/types.zig").Theme.default_dark();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the redraw fields only
    pc.now_s = 0;
    pc.redraw_at = null;
    pc.animating = false;
    var fc = frame_ctx.FrameCtx{ .arena = arena_state.allocator(), .theme = &theme, .paint = &pc };
    frame_ctx.enter(&fc);
    defer frame_ctx.leave();
    var slots = [_]Slot{ .{ .active = true, .text = "Saved" }, .{} };
    var st = State{};
    const o = Options{ .state = &st, .slots = &slots, .top = 62 };
    try std.testing.expect(view(TestFrame{}, o) != null);
    slots[1] = .{ .active = true, .text = "Deleted", .action = "Undo", .on_action = test_undo };
    _ = view(TestFrame{ .time = 1 }, o); // the newer one takes the place
    try std.testing.expect(!slots[0].active);
    try std.testing.expect(st.shown == &slots[1]);
    press(&st, 100, 90);
    press(&st, 100, 50); // pulled up 40
    release(&st);
    try std.testing.expect(st.away);
    _ = view(TestFrame{ .time = 1.5 }, o); // its exit starts
    try std.testing.expect(view(TestFrame{ .time = 3 }, o) == null);
    try std.testing.expect(!slots[1].active);
    slots[0] = .{ .active = true, .text = "Deleted", .action = "Undo", .on_action = test_undo };
    _ = view(TestFrame{ .time = 4 }, o);
    var pick = Pick{ .slot = &slots[0], .seq = 0 };
    fire(&pick);
    try std.testing.expect(test_undone == 1);
    try std.testing.expect(!slots[0].active);
    // The slot reused by another message with an action: only its own tap may run it.
    slots[0] = .{
        .active = true,
        .text = "Again",
        .action = "Undo",
        .on_action = test_undo,
        .seq = 9,
    };
    fire(&pick); // a second tap on the gone card does nothing
    try std.testing.expect(test_undone == 1);
    // Two posted in one frame: the later post shows, whatever its slot.
    slots[0] = .{ .active = true, .text = "B", .seq = 2 };
    slots[1] = .{ .active = true, .text = "A", .seq = 1 };
    _ = view(TestFrame{ .time = 10 }, o);
    try std.testing.expect(st.shown == &slots[0]);
    try std.testing.expect(!slots[1].active);
    // A finger on it keeps it up past its hold; a cancelled touch leaves it there.
    press(&st, 100, 90);
    _ = view(TestFrame{ .time = 10 + ENTER_S + HOLD_S + 0.08 }, o); // a late frame still pins
    var k: f64 = 1;
    while (k < 10) : (k += 1) { // then a frame every 0.1s, as the hold asks for while touched
        _ = view(TestFrame{ .time = 10 + ENTER_S + HOLD_S + 0.08 + k * 0.1 }, o);
    }
    try std.testing.expect(slots[0].active);
    cancel(&st);
    try std.testing.expect(!st.away);
}

test "banner: VoiceOver hears each message as it drops in, and its action is a button" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    const testing_layout = @import("../testing.zig");
    var t = testing_layout.Layout.init(std.testing.allocator, 402, 874);
    defer t.deinit();
    var pc: @import("../window/paint.zig").PaintContext = undefined; // the redraw fields only
    pc.now_s = 0;
    pc.redraw_at = null;
    pc.animating = false;
    var slots = [_]Slot{.{ .active = true, .text = "Deleted", .variant = .destructive, .action = "Undo", .on_action = test_undo }};
    var st = State{};
    const o = Options{ .state = &st, .slots = &slots, .top = 62 };
    t.begin(null); // the screen before any message
    try t.layout(node.text(t.fc.arena, "Requests", .{}));
    _ = try t.collect_semantics();
    const times = [_]f64{ 0, 1, 10 };
    var heard: [times.len]u8 = undefined;
    for (times, 0..) |now, i| {
        if (i == 2) slots[0] = .{ .active = true, .text = "Deleted", .variant = .destructive }; // the same words again
        t.begin(null);
        t.fc.paint = &pc;
        try t.layout(view(TestFrame{ .time = now }, o).?);
        heard[i] = (try t.collect_semantics()).live_count;
        const s = t.semantics_state.snapshot().?;
        try std.testing.expectEqualStrings("Deleted", s.string(s.elements[0].label));
        try std.testing.expect(s.elements[0].flags.live == .assertive);
        if (i < 2) {
            try std.testing.expect(s.elements[1].role == .button);
            try std.testing.expectEqualStrings("Undo", s.string(s.elements[1].label));
        }
    }
    // Heard as it drops in, not again while it holds, and again when posted anew.
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 1 }, &heard);
}
