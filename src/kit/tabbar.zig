const std = @import("std");
const types = @import("../window/types.zig");
const color = @import("../color.zig");
const builder = @import("../render/builder.zig");
const RenderError = builder.RenderError;
const label = @import("../render/label.zig");
const icon = @import("../render/icon.zig");
const primitives = @import("../primitives.zig");
const custom_paint = @import("../window/paint.zig");
const tr = @import("theme_resolve.zig");

pub const RenderBuilder = builder.RenderBuilder;
pub const Theme = types.Theme;
pub const Rgba = color.Rgba;
pub const Quad = primitives.Quad;
pub const SizeF = @import("../geometry.zig").SizeF;

// One open page = one closeable tab (browser / API-client strip).
pub const TabItem = struct {
    id: []const u8,
    title: []const u8,
    icon: ?icon.Icon = null,
    icon_color: ?Rgba = null, // null = the active/muted foreground (matches the title)
    // Always shown; only the title ellipsizes when space is tight.
    prefix: []const u8 = "",
    prefix_color: ?Rgba = null, // null = muted_foreground
    dirty: bool = false, // unsaved -> a dot that swaps to the close x on hover
    // A pin glyph replaces the close x so a pinned tab can't be closed by
    // accident; clicking it fires on_pin. Caller keeps pinned tabs at the
    // front and clamps reorder so they stay grouped.
    pinned: bool = false,
};

pub const TabSelectFn = *const fn (ctx: ?*anyopaque, index: usize) void;
pub const TabCloseFn = *const fn (ctx: ?*anyopaque, index: usize) void;
pub const TabNewFn = *const fn (ctx: ?*anyopaque) void;
pub const TabMoveFn = *const fn (ctx: ?*anyopaque, from: usize, to: usize) void;
pub const TabPinFn = *const fn (ctx: ?*anyopaque, index: usize) void;
// Right-click on a tab body, with the pointer position so the caller can
// anchor a context menu at the cursor (close others / close right, etc).
pub const TabContextFn = *const fn (ctx: ?*anyopaque, index: usize, x: f32, y: f32) void;

pub const TabBarOptions = struct {
    tabs: []const TabItem,
    active: usize = 0,
    theme: *const Theme,
    paint: ?*custom_paint.PaintContext = null,
    on_select: ?TabSelectFn = null,
    on_close: ?TabCloseFn = null,
    on_new: ?TabNewFn = null, // null = no trailing + button
    // Set to enable drag-to-reorder. Kit owns the gesture, the lifted tab and the
    // tabs sliding aside, and reports the proposed index move; caller reorders its
    // own list.
    on_move: ?TabMoveFn = null,
    on_pin: ?TabPinFn = null,
    on_context: ?TabContextFn = null,
    ctx: ?*anyopaque = null,
    height: f32 = 36,
    scroll_x: f32 = 0, // caller-owned horizontal pan; clamped on render
    min_tab_w: f32 = 120, // shrink floor; past it the strip scrolls
    max_tab_w: f32 = 220, // grow ceiling so few tabs don't stretch edge-to-edge
    // Title point size; 0 = the theme's font_size. The prefix chip renders 2pt
    // smaller and bold, matching a sidebar's method-label look.
    label_size: f32 = 0,
};

fn title_size(opts: *const TabBarOptions) f32 {
    return if (opts.label_size > 0) opts.label_size else opts.theme.font_size;
}

pub const NEW_BTN_W: f32 = 36;
pub const MAX_TABS = 32;

const PAD_X: f32 = 10; // tab content inset
const ICON_SZ: f32 = 16;
const CLOSE_SZ: f32 = 18; // close hit slot (square)
const GAP: f32 = 6;
const ACTIVE_LINE_H: f32 = 2; // bottom accent under the active tab
const ACTIVE_ELEV: f32 = 0.06; // active-tab surface lift over the strip track
const DOT_SZ: f32 = 7; // dirty indicator
const DRAG_THRESHOLD: f32 = 4;
// Per second: a frame closes 1 - exp(-rate * dt) of the gap, so a slide reads the same at
// 60 and 120 Hz and is most of the way home in about 100 ms.
const SLIDE_RATE: f32 = 28;
const SLIDE_SNAP: f32 = 0.5; // px: closer than this and the tab is home
// The first frame after a rest has no real dt: the time since the last frame is idle time,
// and stepping by it would jump most of the way at once.
const FIRST_STEP_S: f32 = 1.0 / 120.0;
const STEP_MAX_S: f32 = 0.05; // a stalled frame steps as if it were 20 fps
const REST_S: f64 = 0.25; // a longer gap means the strip was not drawn at all
const SHADE_SOFT: f32 = 6;
const SHADE_LIFT: f32 = 2;

// A hitbox's ctx points at a slab Shim that back-points to its owning state,
// and the slabs live inside that state. So the state must never be moved or
// copied after the first render or every back-pointer dangles: keep it in
// stable storage (a fixed var), never returned by value.
const Shim = struct {
    state: *TabBarState,
    index: usize,
    title: []const u8,
    x: f32 = 0,
};
const Slot = struct { x: f32, w: f32 };

// Caller-owned so two tab strips never clobber each other. The slabs, slot
// table, and title buffers are per-frame scratch, but their contents must
// outlive render: a hitbox's ctx and the slots are read on a later input
// event. Drag state persists across frames (one drag at a time). Slabs
// bounded by MAX_TABS (asserted).
pub const TabBarState = struct {
    tab_shims: [MAX_TABS]Shim = undefined,
    close_shims: [MAX_TABS]Shim = undefined,
    shim_len: usize = 0,
    slots: [MAX_TABS]Slot = undefined,
    slot_len: usize = 0,
    title_bufs: [MAX_TABS][96]u8 = undefined,
    on_select: ?TabSelectFn = null,
    on_close: ?TabCloseFn = null,
    on_new: ?TabNewFn = null,
    on_move: ?TabMoveFn = null,
    on_pin: ?TabPinFn = null,
    on_context: ?TabContextFn = null,
    ctx: ?*anyopaque = null,
    drag_pending: bool = false,
    drag_active: bool = false,
    drag_idx: usize = 0,
    // The lifted tab's id hash: a tab closed or added mid-drag shifts indices, and the
    // drag must follow its tab rather than hand on_move a stale or missing index.
    drag_key: u64 = 0,
    press_x: f32 = 0,
    drag_x: f32 = 0,
    // Pointer to the lifted tab's left edge, so the tab stays where it was grabbed.
    grab_dx: f32 = 0,
    drop_to: usize = 0, // where the lifted tab lands, as an index after the move
    has_drop: bool = false,
    // A drag the tabs vanished under: the pointer capture still routes its moves and
    // release here, and they must not start a new drag on whatever tab took its slot.
    drag_cancelled: bool = false,
    closed_under_drag: bool = false,
    // How far each tab is drawn from its own slot.
    slide: [MAX_TABS]f32 = @splat(0),
    // Each tab's id hash and drawn left edge in content space, last render. After a drop
    // every tab glides from there into wherever the caller put it, which may not be the
    // slot asked for (a caller keeps pinned tabs grouped).
    keys: [MAX_TABS]u64 = @splat(0),
    drawn_x: [MAX_TABS]f32 = @splat(0),
    drawn_len: usize = 0,
    drawn_tab_w: f32 = 0,
    glide_pending: bool = false,
    animation_last_s: f64 = 0,
    animation_live: bool = false,
};

pub fn select_click(ctx: ?*anyopaque) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    if (s.state.on_select) |cb| cb(s.state.ctx, s.index);
}

pub fn close_click(ctx: ?*anyopaque) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    close_tab(s.state, s.index);
}

// A close during a drag shifts the indices the drag holds. That drag then moves and selects
// nothing on release, rather than act on a list the user saw change under it.
fn close_tab(st: *TabBarState, index: usize) void {
    std.debug.assert(index < MAX_TABS);
    const live = st.drag_pending or st.drag_active;
    if (live and st.on_close != null) st.closed_under_drag = true;
    if (st.on_close) |cb| cb(st.ctx, index);
    std.debug.assert(!st.closed_under_drag or st.drag_pending or st.drag_active);
}

fn new_click(ctx: ?*anyopaque) void {
    const st: *TabBarState = @ptrCast(@alignCast(ctx orelse return));
    if (st.on_new) |cb| cb(st.ctx);
}

fn pin_click(ctx: ?*anyopaque) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    if (s.state.on_pin) |cb| cb(s.state.ctx, s.index);
}

fn tab_context(ctx: ?*anyopaque, x: f32, y: f32) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    if (s.state.on_context) |cb| cb(s.state.ctx, s.index, x, y);
}

// Middle-click a tab closes it, routed through the same on_close as the X button.
fn tab_middle(ctx: ?*anyopaque) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    close_tab(s.state, s.index);
}

fn tab_point(ctx: ?*anyopaque, x: f32, y: f32) void {
    _ = y;
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    const st = s.state;
    std.debug.assert(s.index < MAX_TABS);
    std.debug.assert(st.drawn_len <= MAX_TABS);
    if (st.drag_cancelled) return;
    if (!st.drag_pending and !st.drag_active) {
        st.drag_pending = true;
        st.drag_active = false;
        st.drag_idx = s.index;
        st.drag_key = if (s.index < st.drawn_len) st.keys[s.index] else 0;
        st.press_x = x;
        st.drag_x = x;
        st.grab_dx = x - s.x;
        return;
    }
    st.drag_x = x;
    if (@abs(x - st.press_x) > DRAG_THRESHOLD) st.drag_active = true;
}

fn tab_drop(ctx: ?*anyopaque) void {
    const s: *const Shim = @ptrCast(@alignCast(ctx orelse return));
    const st = s.state;
    std.debug.assert(st.drawn_len <= MAX_TABS);
    defer st.closed_under_drag = false;
    if (st.drag_cancelled) {
        st.drag_cancelled = false;
        return;
    }
    if (st.drag_active) {
        if (move_asked(st)) |to| if (st.on_move) |cb| cb(st.ctx, st.drag_idx, to);
        st.glide_pending = true;
    } else if (st.drag_pending and !st.closed_under_drag) {
        // Tabs may have closed since the press: select the pressed tab, or nothing.
        if (pressed_index(st)) |i| if (st.on_select) |cb| cb(st.ctx, i);
    }
    st.drag_pending = false;
    st.drag_active = false;
    st.has_drop = false;
}

// The landing index for on_move, or null when the drag asks for no move it can trust.
fn move_asked(st: *const TabBarState) ?usize {
    std.debug.assert(st.drag_active);
    if (!st.has_drop) return null;
    if (st.closed_under_drag) return null;
    if (st.drag_idx >= st.drawn_len) return null;
    if (st.drop_to >= st.drawn_len) return null;
    if (st.drop_to == st.drag_idx) return null;
    std.debug.assert(st.drop_to < MAX_TABS);
    return st.drop_to;
}

fn pressed_index(st: *const TabBarState) ?usize {
    std.debug.assert(st.drawn_len <= MAX_TABS);
    const last = st.keys[0..st.drawn_len];
    if (st.drag_idx < last.len and last[st.drag_idx] == st.drag_key) return st.drag_idx;
    const found = std.mem.indexOfScalar(u64, last, st.drag_key);
    if (found) |f| std.debug.assert(f < last.len);
    return found;
}

fn cancel_drag(st: *TabBarState) void {
    // Sticky until the release: a second empty frame must not re-arm a live capture.
    st.drag_cancelled = st.drag_cancelled or st.drag_active or st.drag_pending;
    st.closed_under_drag = false; // drag_cancelled already holds the release
    st.drag_pending = false;
    st.drag_active = false;
    st.has_drop = false;
    std.debug.assert(!st.drag_active);
    std.debug.assert(!st.has_drop);
}

// A strip with no room is not drawn, and no tab from the last frame may still be read or
// hit through shown_at.
fn hide(state: *TabBarState) SizeF {
    state.shim_len = 0;
    state.slot_len = 0;
    forget_tabs(state);
    std.debug.assert(state.drawn_len == 0);
    return SizeF.init(0, 0);
}

// With no tabs to draw, nothing from the last render may steer a later event or glide.
fn forget_tabs(st: *TabBarState) void {
    cancel_drag(st);
    st.drawn_len = 0;
    st.glide_pending = false;
    st.animation_live = false;
    st.slide = @splat(0);
    std.debug.assert(!st.drag_active);
    std.debug.assert(st.drawn_len == 0);
}

// Hashed so a tab is known across renders without holding the caller's id bytes, which
// may not outlive the frame.
fn id_key(id: []const u8) u64 {
    return std.hash.Wyhash.hash(0, id);
}

// Seconds to step the slides by this frame. Without a paint context there is no clock and
// every slide lands at once.
fn step_time(state: *TabBarState, paint: ?*custom_paint.PaintContext) f32 {
    const p = paint orelse return 1;
    defer state.animation_last_s = p.now_s;
    const gap = p.now_s - state.animation_last_s;
    // The strip was not drawn for that time (another page, a cull), so it is not motion.
    if (!state.animation_live or gap > REST_S) return FIRST_STEP_S;
    const dt: f32 = @floatCast(std.math.clamp(gap, 0, STEP_MAX_S));
    std.debug.assert(dt >= 0);
    std.debug.assert(dt <= STEP_MAX_S);
    return dt;
}

// Taken at the lifted tab's centre, so tabs swap once it is half over a neighbour.
fn drop_slot(centre: f32, x: f32, tab_w: f32, scroll: f32, n: usize) usize {
    std.debug.assert(n > 0);
    std.debug.assert(tab_w > 0);
    const at = (centre - x + scroll) / tab_w;
    if (!(at > 0)) return 0;
    const last: f32 = @floatFromInt(n - 1);
    return @intFromFloat(@min(@floor(at), last));
}

// Where tab i is drawn from its slot while the lifted tab heads for `to`: the tabs
// between the two shift one slot toward the lifted tab's old place.
fn make_room(i: usize, from: usize, to: usize, tab_w: f32) f32 {
    std.debug.assert(from < MAX_TABS);
    std.debug.assert(to < MAX_TABS);
    if (from < to and i > from and i <= to) return -tab_w;
    if (to < from and i >= to and i < from) return tab_w;
    return 0;
}

// Snaps inside SLIDE_SNAP, or an exponential ease never ends and frames never stop.
fn ease(cur: *f32, goal: f32, dt: f32) bool {
    std.debug.assert(dt >= 0);
    std.debug.assert(!std.math.isNan(cur.*));
    const left = goal - cur.*;
    if (@abs(left) < SLIDE_SNAP) {
        cur.* = goal;
        return false;
    }
    cur.* += left * (1 - @exp(-SLIDE_RATE * dt));
    return true;
}

// Start each tab from where it was drawn last frame, found by id. Positions are scaled to a
// new tab width first, so a width change alone moves nothing and tabs never overlap. A tab
// opened before the last one has nowhere to come from and would sit over the tab gliding
// out of its slot, so that change lands at once.
fn glide_from_last(state: *TabBarState, keys: []const u64, tab_w: f32) void {
    std.debug.assert(keys.len <= MAX_TABS);
    std.debug.assert(state.drawn_len <= MAX_TABS);
    state.glide_pending = false;
    const last = state.keys[0..state.drawn_len];
    for (keys, 0..) |k, i| {
        const was = std.mem.indexOfScalar(u64, last, k) orelse {
            // Under a drag the tabs are already off their slots making room; snapping them
            // home only to ease back out reads as a jump.
            if (i + 1 < keys.len and !state.drag_active) {
                state.slide = @splat(0);
                return;
            }
            state.slide[i] = 0;
            continue;
        };
        const scale = if (state.drawn_tab_w > 0) tab_w / state.drawn_tab_w else 1;
        state.slide[i] = state.drawn_x[was] * scale - @as(f32, @floatFromInt(i)) * tab_w;
    }
}

// The lifted tab's left edge this frame, or null with no drag. The tab is found by id, so
// a tab closed under the drag ends it instead of moving a neighbour.
fn drag_frame(
    state: *TabBarState,
    keys: []const u64,
    x: f32,
    band: f32,
    tab_w: f32,
    scroll: f32,
) ?f32 {
    std.debug.assert(keys.len > 0);
    std.debug.assert(tab_w > 0);
    if (!state.drag_active) return null;
    const kept = state.drag_idx < keys.len and keys[state.drag_idx] == state.drag_key;
    if (!kept) {
        state.drag_idx = std.mem.indexOfScalar(u64, keys, state.drag_key) orelse {
            cancel_drag(state);
            return null;
        };
    }
    const free_x = state.drag_x - state.grab_dx;
    // The drawn tab is kept inside the strip, but the drop is read from where the pointer
    // holds it: a tab half scrolled out must not move on a nudge.
    const centre = std.math.clamp(free_x + tab_w / 2, x, @max(x, x + band));
    state.drop_to = drop_slot(centre, x, tab_w, scroll, keys.len);
    state.has_drop = true;
    return std.math.clamp(free_x, x, @max(x, x + band - tab_w));
}

// Longest prefix of title that fits max_w with a trailing ellipsis; returns
// the title untouched when it already fits. Steps back over UTF-8 continuation
// bytes so a multibyte glyph is never split.
fn fit_title(
    b: *RenderBuilder,
    state: *TabBarState,
    idx: usize,
    title: []const u8,
    sty: label.Style,
    max_w: f32,
) []const u8 {
    if (max_w <= 0) return "";
    if (label.measure(b, title, sty).width <= max_w) return title;
    const ell = "\u{2026}";
    const buf = &state.title_bufs[idx];
    const maxn = @min(title.len, buf.len - ell.len);

    // Binary search the longest byte prefix whose prefix+ellipsis still fits, then
    // snap down to a codepoint boundary. O(log n) shapes, not O(n) - a tab title
    // re-fits every frame. lo always fits; the final snap can only narrow it, so
    // the result never overflows even if a probe split a codepoint.
    var lo: usize = 0;
    var hi: usize = maxn;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        @memcpy(buf[0..mid], title[0..mid]);
        @memcpy(buf[mid .. mid + ell.len], ell);
        if (label.measure(b, buf[0 .. mid + ell.len], sty).width <= max_w) {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    var n = lo;
    while (n > 0 and n < title.len and title[n] & 0xC0 == 0x80) n -= 1;
    if (n == 0) return ell;
    @memcpy(buf[0..n], title[0..n]);
    @memcpy(buf[n .. n + ell.len], ell);
    return buf[0 .. n + ell.len];
}

// One value so the drag helpers take the geometry whole, not six floats each.
const Strip = struct { x: f32, y: f32, h: f32, band: f32, tab_w: f32, scroll: f32 };

pub fn render(
    b: *RenderBuilder,
    x: f32,
    y: f32,
    w: f32,
    state: *TabBarState,
    opts: TabBarOptions,
) RenderError!SizeF {
    const theme = opts.theme;
    const h = opts.height;
    std.debug.assert(opts.tabs.len <= MAX_TABS);
    if (!(w > 0) or !(h > 0)) return hide(state);

    bind(state, &opts);

    var track = Quad.init(x, y, w, h);
    _ = track.set_background(theme.card);
    try b.append_quad(track);
    var base = Quad.init(x, y + h - 1, w, 1);
    _ = base.set_background(theme.border);
    try b.append_quad(base);

    const new_w: f32 = if (opts.on_new != null) NEW_BTN_W else 0;
    const band = @max(0, w - new_w);
    const n = opts.tabs.len;
    const nf: f32 = @floatFromInt(@max(n, 1));
    const tab_w = std.math.clamp(band / nf, opts.min_tab_w, opts.max_tab_w);
    if (n == 0 or !(tab_w > 0)) {
        forget_tabs(state);
        try render_new(b, state, &opts, x + band, y, h);
        return SizeF.init(w, h);
    }
    const content_w = tab_w * nf;
    const max_scroll = @max(0, content_w - band);
    const scroll = std.math.clamp(opts.scroll_x, 0, max_scroll);

    const spr0 = b.sprites.items.len;
    const color0 = b.color_sprites.items.len;
    const prim0 = b.prims.items.len;
    const area: [4]f32 = .{ x, y, band, h };
    const strip: Strip = .{
        .x = x,
        .y = y,
        .h = h,
        .band = band,
        .tab_w = tab_w,
        .scroll = scroll,
    };
    var keys: [MAX_TABS]u64 = undefined;
    const lifted = begin_frame(state, &opts, keys[0..n], strip);
    const moving = try paint_tabs(b, state, &opts, strip, lifted, step_time(state, opts.paint));
    end_frame(state, keys[0..n], tab_w, moving);
    if (moving) if (opts.paint) |p| p.move();

    // Clip tab glyphs and quads to the band so a scrolled-out tab can't bleed
    // past the strip edges. Track/base quads and the + button sit before
    // prim0/spr0 so they stay crisp.
    clip_since(b, .{ prim0, spr0, color0 }, area);
    if (lifted) |lift_x| try paint_lifted(b, state, &opts, strip, lift_x, .{ spr0, color0 });

    try render_new(b, state, &opts, x + band, y, h);
    return SizeF.init(w, h);
}

// Ids are hashed before the drag steps, so the drag can find its tab in this frame's list.
fn begin_frame(state: *TabBarState, opts: *const TabBarOptions, keys: []u64, strip: Strip) ?f32 {
    std.debug.assert(keys.len == opts.tabs.len);
    std.debug.assert(keys.len > 0);
    for (opts.tabs, keys) |tab, *k| k.* = id_key(tab.id);
    const n = keys.len;
    const same = n == state.drawn_len and std.mem.eql(u64, keys, state.keys[0..n]);
    // Slides are kept per position: a list that changed would hand them to other tabs. A
    // drop's glide still runs when a new drag started before this frame.
    if (!same or state.glide_pending) {
        glide_from_last(state, keys, strip.tab_w);
    }
    if (opts.on_move == null) return null;
    return drag_frame(state, keys, strip.x, strip.band, strip.tab_w, strip.scroll);
}

fn end_frame(state: *TabBarState, keys: []const u64, tab_w: f32, moving: bool) void {
    std.debug.assert(keys.len <= MAX_TABS);
    std.debug.assert(tab_w > 0);
    const n = keys.len;
    @memcpy(state.keys[0..n], keys);
    state.drawn_len = n;
    state.drawn_tab_w = tab_w;
    @memset(state.slide[n..], 0); // a closed tab's leftover slide must not pass to a new one
    state.animation_live = moving;
}

// Drawn positions are kept so a drop or a list change can start the glide from them.
// Returns true while a tab still slides, so frames keep coming until it is home.
fn paint_tabs(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    strip: Strip,
    lifted: ?f32,
    dt: f32,
) !bool {
    std.debug.assert(strip.tab_w > 0);
    std.debug.assert(opts.tabs.len <= MAX_TABS);
    const area: [4]f32 = .{ strip.x, strip.y, strip.band, strip.h };
    const outer = if (opts.paint) |p| p.push_hit_clip(area) else null;
    defer if (opts.paint) |p| p.pop_hit_clip(outer);
    var moving = false;
    for (opts.tabs, 0..) |tab, i| {
        const is_src = lifted != null and i == state.drag_idx;
        const room = make_room(i, state.drag_idx, state.drop_to, strip.tab_w);
        const goal = if (lifted != null) room else 0;
        moving = ease(&state.slide[i], goal, dt) or moving;
        const slot_x = @as(f32, @floatFromInt(i)) * strip.tab_w;
        const lifted_x = if (lifted) |l| l - strip.x + strip.scroll else 0;
        state.drawn_x[i] = if (is_src) lifted_x else slot_x + state.slide[i];
        // The lifted tab keeps its own slot's hitbox: it holds the drag.
        const tx = strip.x - strip.scroll + (if (is_src) slot_x else state.drawn_x[i]);
        // Judged and reported where it is seen: the lifted tab is over the pointer.
        const seen = if (is_src) lifted.? else tx;
        if (seen + strip.tab_w <= strip.x or seen >= strip.x + strip.band) continue;
        std.debug.assert(state.slot_len < state.slots.len);
        state.slots[state.slot_len] = .{ .x = seen, .w = strip.tab_w };
        state.slot_len += 1;
        try render_tab(b, state, opts, tab, i, tx, strip.y, strip.tab_w, strip.h, is_src);
    }
    return moving;
}

// The lifted tab goes on after the band clip, so its shadow can spill above and below the
// strip; it is still cut at the strip's ends.
fn paint_lifted(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    strip: Strip,
    lift_x: f32,
    from: [2]usize,
) !void {
    std.debug.assert(state.drag_idx < opts.tabs.len);
    std.debug.assert(from[0] <= b.sprites.items.len);
    // Quads all paint before any text, so the tabs' glyphs under the lifted one go.
    const ends: [2]usize = .{ b.sprites.items.len, b.color_sprites.items.len };
    b.mask_under(from, ends, .{ lift_x, strip.y, strip.tab_w, strip.h });
    const prim0 = b.prims.items.len;
    const tab = opts.tabs[state.drag_idx];
    try draw_lifted(b, state, opts, tab, lift_x, strip.y, strip.tab_w, strip.h);
    const spill = SHADE_SOFT * 2 + SHADE_LIFT;
    const room: [4]f32 = .{ strip.x, strip.y - spill, strip.band, strip.h + spill * 2 };
    clip_since(b, .{ prim0, ends[0], ends[1] }, room);
}

// Intersects, not replaces, so a per-tab title clip survives.
fn clip_since(b: *RenderBuilder, from: [3]usize, rect: [4]f32) void {
    std.debug.assert(from[0] <= b.prims.items.len);
    std.debug.assert(from[1] <= b.sprites.items.len);
    std.debug.assert(from[2] <= b.color_sprites.items.len);
    inline for (.{ b.sprites.items[from[1]..], b.color_sprites.items[from[2]..] }) |run| {
        for (run) |*sp| sp.clip_bounds = tr.clip_intersect(sp.clip_bounds, rect);
    }
    for (b.prims.items[from[0]..]) |*p| switch (p.*) {
        .quad => |*q| q.clip_bounds = tr.clip_intersect(q.clip_bounds, rect),
        else => {},
    };
}

// Callbacks fire from input events after render returns, so they live in the state.
fn bind(state: *TabBarState, opts: *const TabBarOptions) void {
    std.debug.assert(opts.tabs.len <= MAX_TABS);
    state.shim_len = 0;
    state.slot_len = 0;
    state.on_select = opts.on_select;
    state.on_close = opts.on_close;
    state.on_new = opts.on_new;
    state.on_move = opts.on_move;
    state.on_pin = opts.on_pin;
    state.on_context = opts.on_context;
    state.ctx = opts.ctx;
    std.debug.assert(opts.height > 0);
}

fn render_tab(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    tab: TabItem,
    i: usize,
    tx: f32,
    y: f32,
    tab_w: f32,
    h: f32,
    is_src: bool,
) !void {
    if (is_src) {
        // Its slot stays empty: the tabs around it slide over to show where it lands.
        try push_tab_hit(state, opts, tab, i, tx, y, tab_w, h);
        if (opts.paint != null) state.shim_len += 1;
        return;
    }
    const theme = opts.theme;
    const active = i == opts.active;
    const p = opts.paint;
    const dragging = opts.on_move != null and state.drag_active;
    const hovered = if (p) |pp| !dragging and pp.is_hovered(tx, y, tab_w, h) else false;

    try paint_cell(b, theme, .{ tx, y, tab_w, h }, active, hovered);

    try draw_face(b, state, opts, tab, i, tx, y, tab_w, h, active);
    const close_x = tx + tab_w - PAD_X - CLOSE_SZ;

    // Tab-body hitbox first so the close hitbox added below wins in its
    // sub-rect (hit-test walks newest-first). Both share one slab slot,
    // incremented once at the end.
    try push_tab_hit(state, opts, tab, i, tx, y, tab_w, h);

    const cy = y + (h - CLOSE_SZ) / 2;
    const fg = if (active) theme.foreground else theme.muted_foreground;
    if (tab.pinned) {
        try trailing_button(b, state, opts, tab, i, .{ close_x, cy }, .pin, 11, fg, pin_click);
    } else if (tab.dirty and !hovered) {
        // An unsaved tab shows a dirty dot whether or not it is active; hovering it
        // (the branch below) swaps the dot for the close x so it can still be closed.
        const dx = close_x + (CLOSE_SZ - DOT_SZ) / 2;
        const dy = y + (h - DOT_SZ) / 2;
        var dot = Quad.init(dx, dy, DOT_SZ, DOT_SZ);
        _ = dot.set_background(theme.primary).set_corner_radius(DOT_SZ / 2);
        try b.append_quad(dot);
    } else if (active or hovered) {
        const at: [2]f32 = .{ close_x, cy };
        try trailing_button(b, state, opts, tab, i, at, .close, 10, theme.foreground, close_click);
    }
    if (p != null) state.shim_len += 1;
}

fn paint_cell(
    b: *RenderBuilder,
    theme: *const Theme,
    r: [4]f32,
    active: bool,
    hovered: bool,
) !void {
    std.debug.assert(r[2] > 0);
    std.debug.assert(r[3] > 0);
    if (active) {
        // Elevated surface (the track shares the background colour in dark, so a
        // bare fill would be invisible and the underline would look detached).
        var fill = Quad.init(r[0], r[1], r[2], r[3]);
        _ = fill.set_background(tr.elevate(theme, ACTIVE_ELEV));
        try b.append_quad(fill);
        var line = Quad.init(r[0], r[1] + r[3] - ACTIVE_LINE_H, r[2], ACTIVE_LINE_H);
        _ = line.set_background(theme.primary);
        try b.append_quad(line);
    } else if (hovered) {
        var hl = Quad.init(r[0], r[1], r[2], r[3]);
        _ = hl.set_background(theme.muted);
        try b.append_quad(hl);
    }
    if (!active) {
        // Full-height divider on the tab's right edge (flush with the strip's top
        // and bottom borders), so tabs read as adjacent cells rather than floating.
        var sep = Quad.init(r[0] + r[2] - 1, r[1], 1, r[3]);
        _ = sep.set_background(theme.border);
        try b.append_quad(sep);
    }
}

// The pin and close buttons share one look and one slab slot; only the glyph and what a
// click does differ.
fn trailing_button(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    tab: TabItem,
    i: usize,
    at: [2]f32,
    glyph: icon.Icon,
    point_size: f32,
    fg: Rgba,
    on_click: *const fn (?*anyopaque) void,
) !void {
    std.debug.assert(i < MAX_TABS);
    std.debug.assert(point_size > 0);
    const theme = opts.theme;
    if (opts.paint) |pp| {
        if (pp.is_hovered(at[0], at[1], CLOSE_SZ, CLOSE_SZ)) {
            var bubble = Quad.init(at[0], at[1], CLOSE_SZ, CLOSE_SZ);
            _ = bubble.set_background(theme.muted).set_corner_radius(CLOSE_SZ / 2);
            try b.append_quad(bubble);
        }
    }
    _ = try icon.render_icon_centered_xy(
        b,
        at[0],
        at[1],
        CLOSE_SZ,
        CLOSE_SZ,
        glyph,
        .{ .point_size = point_size, .color = fg },
    );
    const pp = opts.paint orelse return;
    std.debug.assert(state.shim_len < state.close_shims.len);
    state.close_shims[state.shim_len] = .{ .state = state, .index = i, .title = tab.title };
    try pp.add_hitbox(.{
        .x = at[0],
        .y = at[1],
        .w = CLOSE_SZ,
        .h = CLOSE_SZ,
        .on_click = on_click,
        .ctx = @ptrCast(&state.close_shims[state.shim_len]),
    });
}

// Shared so the lifted tab reads as the same tab it was in its slot.
fn draw_face(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    tab: TabItem,
    i: usize,
    tx: f32,
    y: f32,
    tab_w: f32,
    h: f32,
    active: bool,
) !void {
    std.debug.assert(tab_w > 0);
    std.debug.assert(i < MAX_TABS);
    const theme = opts.theme;
    var content_x = tx + PAD_X;
    if (tab.icon) |ic| {
        const iy = y + (h - ICON_SZ) / 2;
        const fg = if (active) theme.foreground else theme.muted_foreground;
        _ = try icon.render_icon_centered_xy(
            b,
            content_x,
            iy,
            ICON_SZ,
            ICON_SZ,
            ic,
            .{ .point_size = ICON_SZ, .color = tab.icon_color orelse fg },
        );
        content_x += ICON_SZ + GAP;
    }

    const close_x = tx + tab_w - PAD_X - CLOSE_SZ;
    const text_x0 = content_x;
    const text_right = close_x - GAP;
    const t0 = b.sprites.items.len;
    const color0 = b.color_sprites.items.len;

    if (tab.prefix.len > 0) {
        const psty = label.Style{
            .font_size = title_size(opts) - 2,
            .weight = .bold,
            .color = tab.prefix_color orelse theme.muted_foreground,
        };
        const pm = label.measure(b, tab.prefix, psty);
        _ = try label.render(b, content_x, label.centered_top(y, h, pm), tab.prefix, psty);
        content_x += pm.width + GAP;
    }

    const sty = label.Style{
        .font_size = title_size(opts),
        .weight = if (active) .semi_bold else .medium,
        .color = if (active) theme.foreground else theme.muted_foreground,
    };
    // Reserve the close/dot slot, then ellipsize the title to what's left so a
    // long name never runs under it.
    const text_w = @max(0, text_right - content_x);
    const shown = fit_title(b, state, i, tab.title, sty, text_w);
    const m = label.measure(b, shown, sty);
    _ = try label.render(b, content_x, label.centered_top(y, h, m), shown, sty);
    // Clip prefix + title to the whole text column as a backstop against rounding.
    const tclip: [4]f32 = .{ text_x0, y, @max(0, text_right - text_x0), h };
    inline for (.{ b.sprites.items[t0..], b.color_sprites.items[color0..] }) |run| {
        for (run) |*sp| sp.clip_bounds = tclip;
    }
}

// Drag-capturing when reorder is on (click vs drag decided on release), plain
// click otherwise. Writes its slab slot but does not advance shim_len; the
// caller shares the slot with the close hitbox and bumps once.
fn push_tab_hit(
    state: *TabBarState,
    opts: *const TabBarOptions,
    tab: TabItem,
    i: usize,
    tx: f32,
    y: f32,
    tab_w: f32,
    h: f32,
) !void {
    const p = opts.paint orelse return;
    std.debug.assert(state.shim_len < state.tab_shims.len);
    state.tab_shims[state.shim_len] = .{
        .state = state,
        .index = i,
        .title = tab.title,
        .x = tx,
    };
    const ctx: ?*anyopaque = @ptrCast(&state.tab_shims[state.shim_len]);
    if (opts.on_move != null) {
        try p.add_hitbox(.{
            .x = tx,
            .y = y,
            .w = tab_w,
            .h = h,
            .on_point = tab_point,
            .on_drag_end = tab_drop,
            .on_context = tab_context,
            .on_middle = tab_middle,
            .ctx = ctx,
        });
    } else {
        try p.add_hitbox(.{
            .x = tx,
            .y = y,
            .w = tab_w,
            .h = h,
            .on_click = select_click,
            .on_context = tab_context,
            .on_middle = tab_middle,
            .ctx = ctx,
        });
    }
}

fn render_new(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    nx: f32,
    y: f32,
    h: f32,
) !void {
    if (opts.on_new == null) return;
    const theme = opts.theme;
    const p = opts.paint;
    if (p) |pp| {
        if (pp.is_hovered(nx, y, NEW_BTN_W, h)) {
            const s = CLOSE_SZ + 4;
            var hl = Quad.init(nx + (NEW_BTN_W - s) / 2, y + (h - s) / 2, s, s);
            _ = hl.set_background(theme.muted).set_corner_radius(s / 2);
            try b.append_quad(hl);
        }
    }
    _ = try icon.render_icon_centered_xy(
        b,
        nx,
        y,
        NEW_BTN_W,
        h,
        .plus,
        .{ .point_size = 12, .color = theme.muted_foreground },
    );
    if (p) |pp| try pp.add_hitbox(.{
        .x = nx,
        .y = y,
        .w = NEW_BTN_W,
        .h = h,
        .on_click = new_click,
        .ctx = @ptrCast(state),
    });
}

// The lifted tab: drawn as an active tab, opaque, with a soft shadow so it reads as
// held above the strip. No hitbox; its slot's hitbox still holds the drag.
fn draw_lifted(
    b: *RenderBuilder,
    state: *TabBarState,
    opts: *const TabBarOptions,
    tab: TabItem,
    lift_x: f32,
    y: f32,
    tab_w: f32,
    h: f32,
) !void {
    std.debug.assert(tab_w > 0);
    std.debug.assert(h > 0);
    const theme = opts.theme;
    const soft = SHADE_SOFT;
    const lift = SHADE_LIFT;
    const r = @max(0, theme.radius - 2);
    var shade = Quad.init(lift_x - soft, y + lift - soft, tab_w + 2 * soft, h + 2 * soft);
    _ = shade.set_background(.{ .r = 0, .g = 0, .b = 0, .a = 0.22 })
        .set_shadow(soft, lift)
        .set_corner_radius(r);
    try b.append_quad(shade);
    var body = Quad.init(lift_x, y, tab_w, h);
    _ = body.set_background(tr.elevate(theme, ACTIVE_ELEV))
        .set_corner_radius(r)
        .set_border_color(theme.border)
        .set_border_width(1);
    try b.append_quad(body);
    try draw_face(b, state, opts, tab, state.drag_idx, lift_x, y, tab_w, h, true);
}

// A tab drawn by the last render, for what reads the strip without seeing it: its index, its
// span, and where its close button sits. `select` and `close` are the contexts select_click
// and close_click take.
pub const Shown = struct {
    index: usize,
    x: f32,
    w: f32,
    close_x: f32,
    select: *anyopaque,
    close: *anyopaque,
};
pub const CLOSE_SIZE = CLOSE_SZ;

pub fn shown_at(state: *TabBarState, k: usize) ?Shown {
    std.debug.assert(state.shim_len <= state.slot_len);
    if (k >= state.shim_len) return null;
    const i = state.tab_shims[k].index;
    const slot = state.slots[k];
    std.debug.assert(slot.w > 0);
    // A dirty tab's close shim is written only under the pointer: it is made whole here.
    state.close_shims[k] = .{ .state = state, .index = i, .title = state.tab_shims[k].title };
    return .{
        .index = i,
        .x = slot.x,
        .w = slot.w,
        .close_x = slot.x + slot.w - PAD_X - CLOSE_SZ,
        .select = @ptrCast(&state.tab_shims[k]),
        .close = @ptrCast(&state.close_shims[k]),
    };
}

// Caller clamps its own scroll_x pan to this.
pub fn max_scroll_x(opts: TabBarOptions, w: f32) f32 {
    const new_w: f32 = if (opts.on_new != null) NEW_BTN_W else 0;
    const band = @max(0, w - new_w);
    const n = opts.tabs.len;
    if (n == 0) return 0;
    const nf: f32 = @floatFromInt(n);
    const tab_w = std.math.clamp(band / nf, opts.min_tab_w, opts.max_tab_w);
    return @max(0, tab_w * nf - band);
}

test "a drawn tab is read back with its index, its span and where its close button sits" {
    var st: TabBarState = .{};
    st.tab_shims[0] = .{ .state = &st, .index = 3, .title = "List Posts" };
    st.slots[0] = .{ .x = 100, .w = 180 };
    st.shim_len = 1;
    st.slot_len = 1;
    const sh = shown_at(&st, 0).?;
    try std.testing.expectEqual(@as(usize, 3), sh.index);
    try std.testing.expectEqual(@as(f32, 100), sh.x);
    try std.testing.expectEqual(@as(f32, 100 + 180 - PAD_X - CLOSE_SZ), sh.close_x);
    // made whole for a dirty tab
    try std.testing.expectEqual(@as(usize, 3), st.close_shims[0].index);
    try std.testing.expect(shown_at(&st, 1) == null);
}

test "a tab scrolled out of the strip takes no press past its edges" {
    const gpa = std.testing.allocator;
    var prims: std.ArrayListUnmanaged(primitives.Primitive) = .empty;
    defer prims.deinit(gpa);
    var sprites: std.ArrayListUnmanaged(primitives.MonochromeSprite) = .empty;
    var colors: std.ArrayListUnmanaged(primitives.PolychromeSprite) = .empty;
    var b: RenderBuilder = .{
        .prims = &prims,
        .sprites = &sprites,
        .color_sprites = &colors,
        .color_atlas = undefined, // no text is shaped or drawn
        .text_system = undefined,
        .allocator = gpa,
        .scale_factor = 2,
    };
    var pc: custom_paint.PaintContext = undefined;
    pc.allocator = gpa;
    pc.hitboxes = .empty;
    defer pc.hitboxes.deinit(gpa);
    pc.hit_clip = null;
    pc.mouse_inside = false;
    pc.hover_suppressed = false;
    pc.block_hover = false;
    const theme = Theme.default_light();
    var state: TabBarState = .{};
    const tabs: [8]TabItem = @splat(.{ .id = "a", .title = "", .dirty = true });
    _ = try render(&b, 100, 0, 300, &state, .{
        .tabs = &tabs,
        .theme = &theme,
        .paint = &pc,
        .active = 7,
        .scroll_x = 50,
    });
    try std.testing.expectEqual(3, pc.hitboxes.items.len);
    for (pc.hitboxes.items) |h| try std.testing.expect(h.x >= 100 and h.x + h.w <= 400);
    try std.testing.expectEqual(null, pc.hit_clip);
}

test "a lifted tab lands on the slot under its centre, inside the strip" {
    try std.testing.expectEqual(@as(usize, 0), drop_slot(0, 0, 100, 0, 4));
    try std.testing.expectEqual(@as(usize, 0), drop_slot(90, 0, 100, 0, 4));
    try std.testing.expectEqual(@as(usize, 1), drop_slot(110, 0, 100, 0, 4));
    try std.testing.expectEqual(@as(usize, 3), drop_slot(950, 0, 100, 0, 4));
    // A scrolled strip counts slots from its content's start.
    try std.testing.expectEqual(@as(usize, 2), drop_slot(110, 0, 100, 100, 4));
}

test "only the tabs between the lifted tab and its landing slot make room" {
    // Tab 1 heads for slot 3: tabs 2 and 3 step left, the rest stay.
    try std.testing.expectEqual(@as(f32, 0), make_room(0, 1, 3, 100));
    try std.testing.expectEqual(@as(f32, -100), make_room(2, 1, 3, 100));
    try std.testing.expectEqual(@as(f32, -100), make_room(3, 1, 3, 100));
    // Tab 3 heads for slot 1: tabs 1 and 2 step right.
    try std.testing.expectEqual(@as(f32, 100), make_room(1, 3, 1, 100));
    try std.testing.expectEqual(@as(f32, 100), make_room(2, 3, 1, 100));
    try std.testing.expectEqual(@as(f32, 0), make_room(0, 3, 1, 100));
    try std.testing.expectEqual(@as(f32, 0), make_room(2, 2, 2, 100));
}

test "a slide comes home and stops asking for frames" {
    var cur: f32 = 100;
    var frames: usize = 0;
    while (ease(&cur, 0, 1.0 / 60.0)) frames += 1;
    try std.testing.expectEqual(@as(f32, 0), cur);
    try std.testing.expect(frames > 3 and frames < 20);
}

test "after a drop each tab glides from where it was drawn, wherever the caller put it" {
    var st: TabBarState = .{};
    const a = id_key("a");
    const b = id_key("b");
    const c = id_key("c");
    // Last frame: b lifted and drawn at 150, a and c in their slots.
    st.keys[0..3].* = .{ a, b, c };
    st.drawn_x[0..3].* = .{ 0, 150, 200 };
    st.drawn_len = 3;
    st.drawn_tab_w = 100;
    st.glide_pending = true;
    // The caller refused the move asked for and put b first.
    glide_from_last(&st, &.{ b, a, c }, 100);
    try std.testing.expect(!st.glide_pending);
    try std.testing.expectEqual(@as(f32, 150), st.slide[0]);
    try std.testing.expectEqual(@as(f32, -100), st.slide[1]);
    try std.testing.expectEqual(@as(f32, 0), st.slide[2]);
    // A new width scales where each tab was drawn before it glides.
    glide_from_last(&st, &.{ b, a, c }, 90);
    try std.testing.expectEqual(@as(f32, 135), st.slide[0]);
    try std.testing.expectEqual(@as(f32, -90), st.slide[1]);
    // A tab opened in the middle lands everything at once.
    glide_from_last(&st, &.{ b, id_key("new"), a, c }, 90);
    try std.testing.expectEqual(@as(f32, 0), st.slide[0]);
    try std.testing.expectEqual(@as(f32, 0), st.slide[2]);
}

test "a drag follows its tab by id and ends when the tab is closed under it" {
    var st: TabBarState = .{};
    const a = id_key("a");
    const b = id_key("b");
    const c = id_key("c");
    st.drag_active = true;
    st.drag_idx = 2;
    st.drag_key = c;
    st.drag_x = 250;
    st.grab_dx = 50;
    // Tab a closed mid-drag: c is now at index 1.
    try std.testing.expect(drag_frame(&st, &.{ b, c }, 0, 300, 100, 0) != null);
    try std.testing.expectEqual(@as(usize, 1), st.drag_idx);
    try std.testing.expect(st.drop_to < 2);
    // c closed too: the drag ends, so a release moves nothing.
    try std.testing.expect(drag_frame(&st, &.{ a, b }, 0, 300, 100, 0) == null);
    try std.testing.expect(!st.drag_active);
    try std.testing.expect(!st.has_drop);
}

test "the first step after a rest is one short frame, not the idle time" {
    var st: TabBarState = .{};
    try std.testing.expectEqual(@as(f32, 1), step_time(&st, null));
    var cur: f32 = 100;
    _ = ease(&cur, 0, FIRST_STEP_S);
    try std.testing.expect(cur > 75);
}

test "a drag cancelled under the pointer starts nothing new until the release" {
    var st: TabBarState = .{};
    st.keys[0..2].* = .{ id_key("a"), id_key("c") };
    st.drawn_len = 2;
    st.drag_active = true;
    st.drag_key = id_key("b");
    try std.testing.expect(drag_frame(&st, st.keys[0..2], 0, 300, 100, 0) == null);
    // The capture still holds slot 1's shim, now tab c.
    var shim: Shim = .{ .state = &st, .index = 1, .title = "c" };
    tab_point(@ptrCast(&shim), 40, 0);
    tab_point(@ptrCast(&shim), 90, 0);
    try std.testing.expect(!st.drag_active and !st.drag_pending);
    tab_drop(@ptrCast(&shim));
    try std.testing.expect(!st.drag_cancelled);
    // A press after the release works again.
    tab_point(@ptrCast(&shim), 40, 0);
    try std.testing.expect(st.drag_pending);
}

test "a drag cancelled under the pointer stays cancelled across empty frames" {
    var st: TabBarState = .{};
    st.drag_pending = true;
    forget_tabs(&st);
    forget_tabs(&st);
    try std.testing.expect(st.drag_cancelled);
}

test "a tab half scrolled out does not move on a nudge" {
    var st: TabBarState = .{};
    const keys = [_]u64{ id_key("a"), id_key("b"), id_key("c"), id_key("d") };
    st.drag_active = true;
    st.drag_idx = 1;
    st.drag_key = keys[1];
    // Strip at x 0, scrolled 150: tab 1 is drawn from -50 and grabbed 60 px in.
    st.grab_dx = 60;
    st.drag_x = 15;
    try std.testing.expect(drag_frame(&st, &keys, 0, 250, 100, 150) != null);
    try std.testing.expectEqual(@as(usize, 1), st.drop_to);
}

test "a release after a close under the drag moves nothing" {
    var st: TabBarState = .{};
    st.on_close = struct {
        fn f(_: ?*anyopaque, _: usize) void {}
    }.f;
    st.drag_active = true;
    st.has_drop = true;
    st.drawn_len = 3;
    st.drag_idx = 2;
    st.drop_to = 0;
    try std.testing.expectEqual(@as(?usize, 0), move_asked(&st));
    close_tab(&st, 0);
    try std.testing.expectEqual(@as(?usize, null), move_asked(&st));
}

test "a second close after the dragged tab closed does not trip the drag" {
    var st: TabBarState = .{};
    st.on_close = struct {
        fn f(_: ?*anyopaque, _: usize) void {}
    }.f;
    st.drag_active = true;
    st.drag_pending = true;
    close_tab(&st, 0);
    try std.testing.expect(st.closed_under_drag);
    // The next render finds the tab gone and cancels the drag.
    cancel_drag(&st);
    close_tab(&st, 1);
    try std.testing.expect(!st.closed_under_drag);
    try std.testing.expect(st.drag_cancelled);
}

test "a width change alone moves no tab, and a drop glides even under a new drag" {
    var st: TabBarState = .{};
    const a = id_key("a");
    const b = id_key("b");
    st.keys[0..2].* = .{ a, b };
    st.drawn_x[0..2].* = .{ 0, 200 };
    st.drawn_len = 2;
    st.drawn_tab_w = 200;
    glide_from_last(&st, &.{ a, b, id_key("c") }, 180);
    try std.testing.expectEqual(@as(f32, 0), st.slide[0]);
    try std.testing.expectEqual(@as(f32, 0), st.slide[1]);
    try std.testing.expectEqual(@as(f32, 0), st.slide[2]);
    // A drop's glide still starts when a new drag is already live by the next render.
    st.keys[0..3].* = .{ a, b, id_key("c") };
    st.drawn_x[0..3].* = .{ 0, 300, 360 };
    st.drawn_len = 3;
    st.drawn_tab_w = 180;
    st.glide_pending = true;
    st.drag_active = true;
    st.drag_key = a;
    var keys: [3]u64 = undefined;
    const tabs = [_]TabItem{
        .{ .id = "a", .title = "a" },
        .{ .id = "b", .title = "b" },
        .{ .id = "c", .title = "c" },
    };
    var theme: Theme = undefined;
    const opts: TabBarOptions = .{ .tabs = &tabs, .theme = &theme, .on_move = struct {
        fn f(_: ?*anyopaque, _: usize, _: usize) void {}
    }.f };
    const strip: Strip = .{ .x = 0, .y = 0, .h = 36, .band = 540, .tab_w = 180, .scroll = 0 };
    _ = begin_frame(&st, &opts, &keys, strip);
    try std.testing.expect(!st.glide_pending);
    try std.testing.expectEqual(@as(f32, 120), st.slide[1]);
}

test "a strip not drawn for a while starts its slide with one short step" {
    var st: TabBarState = .{};
    st.animation_live = true;
    st.animation_last_s = 1.0;
    var pc: custom_paint.PaintContext = undefined;
    pc.now_s = 1.2; // a slow frame still counts as motion, capped
    try std.testing.expectEqual(STEP_MAX_S, step_time(&st, &pc));
    pc.now_s = 2.0; // not drawn for most of a second
    try std.testing.expectEqual(FIRST_STEP_S, step_time(&st, &pc));
}

test "a tab opened mid-strip under a drag keeps the other tabs gliding" {
    var st: TabBarState = .{};
    const a = id_key("a");
    const b = id_key("b");
    st.keys[0..2].* = .{ a, b };
    st.drawn_x[0..2].* = .{ 0, 300 };
    st.drawn_len = 2;
    st.drawn_tab_w = 100;
    st.drag_active = true;
    glide_from_last(&st, &.{ a, id_key("new"), b }, 100);
    try std.testing.expectEqual(@as(f32, 0), st.slide[1]);
    try std.testing.expectEqual(@as(f32, 100), st.slide[2]);
}

test "a strip rendered at zero height or width keeps no tab from the last frame" {
    var st: TabBarState = .{};
    var theme: Theme = undefined;
    var b: RenderBuilder = undefined;
    inline for (.{ .{ 300, 0 }, .{ 0, 36 } }) |wh| {
        st.shim_len = 3;
        st.slot_len = 3;
        st.drawn_len = 3;
        st.drag_pending = true;
        st.drag_cancelled = false;
        const opts: TabBarOptions = .{ .tabs = &.{}, .theme = &theme, .height = wh[1] };
        const size = try render(&b, 0, 0, wh[0], &st, opts);
        try std.testing.expectEqual(@as(f32, 0), size.height);
        try std.testing.expect(shown_at(&st, 0) == null);
        try std.testing.expectEqual(@as(usize, 0), st.drawn_len);
        try std.testing.expect(st.drag_cancelled);
    }
}
