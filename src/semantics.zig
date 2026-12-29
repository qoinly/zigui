// The screen-reader tree lives in a per-window side table, not on Node, and is built only while
// an assistive technology reads it: a frame that nobody reads pays nothing for it.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("semantics_options");
const layout = @import("layout.zig");
const geometry = @import("geometry.zig");
const callbacks = @import("callbacks.zig");
const node = @import("node.zig");
const paint = @import("window/paint.zig");
const frame_ctx = @import("frame_ctx.zig");
const debug = @import("debug.zig");
const custom_shell = @import("custom_shell.zig");
const dev_type = @import("dev_type.zig");
const primitives = @import("primitives.zig");
const label_render = @import("render/label.zig");
const builder = @import("render/builder.zig");
const color = @import("color.zig");

const Node = node.Node;
const LayoutEngine = layout.LayoutEngine;
const BoundsF = geometry.BoundsF;
const ClickFn = callbacks.ClickFn;
const log = std.log.scoped(.zigui_semantics);

// False with `-Dsemantics=false`: every entry point below folds to nothing.
pub const enabled = options.enabled;

// Elements one window exposes per frame. A phone screen holds a few hundred; content scrolled
// further than a viewport away is left out, so long lists stay under it.
pub const max_elements = 1024;
// Label, value and hint bytes per frame, copied out of the frame arena.
pub const string_bytes = 32 * 1024;
// One label, merged from a row's texts, is cut here.
pub const label_bytes_max = 400;
// Between two event batches to the platform (Android throttles its own Views the same way).
pub const publish_interval_s: f64 = 0.1;
// Collection stops this long after the last signal or query from an assistive technology.
pub const idle_off_s: f64 = 30;
// Elements this many viewports beyond a scroll's edge are still exposed, so a screen reader can
// move onto them and scroll them in.
const offscreen_viewports: f32 = 1;
// Changed ids one batch carries before it falls back to "the structure changed".
pub const changed_ids_max = 32;

const none: u16 = 0xFFFF;
const max_depth = layout.MAX_LAYOUT_DEPTH;
const map_slots = 2048; // power of two, twice max_elements: probes stay short

comptime {
    std.debug.assert(map_slots >= 2 * max_elements);
    std.debug.assert(map_slots & (map_slots - 1) == 0);
    std.debug.assert(string_bytes <= std.math.maxInt(u16) + 1);
    std.debug.assert(max_elements < none);
}

pub const Role = enum(u8) {
    none,
    text,
    heading,
    button,
    link,
    image,
    text_field,
    search_field,
    checkbox,
    switch_,
    radio,
    tab,
    slider,
    progress,
    list,
    row,
    scroll_area,
    dialog,
    tab_bar,
    group,
};

const role_count = @typeInfo(Role).@"enum".field_names.len;

pub const Tristate = enum(u2) { none, off, on, mixed };
pub const Live = enum(u2) { off, polite, assertive };

pub const Flags = packed struct(u16) {
    selected: bool = false,
    disabled: bool = false,
    busy: bool = false,
    // While present, only this element's subtree (and what is drawn after it) is exposed.
    modal: bool = false,
    // A secret: bridges never hand its value to a service that is not an assistive tool.
    sensitive: bool = false,
    // A secret drawn as dots: nothing of it is on screen, and it has no value in the tree.
    // A sensitive element that is not masked is a secret shown in the clear.
    masked: bool = false,
    // Holds the keyboard focus: a text field being edited.
    focused: bool = false,
    checked: Tristate = .none,
    expanded: Tristate = .none,
    live: Live = .off,
    _pad: u3 = 0,
};

pub const Actions = struct {
    activate: ?ClickFn = null, // null: the node's on_click, else a tap at the element's center
    increment: ?ClickFn = null,
    decrement: ?ClickFn = null,
    dismiss: ?ClickFn = null, // escape / back on a dialog or sheet
    long_press: ?ClickFn = null, // null: the node's on_long_press
    ctx: ?*anyopaque = null, // null: the node's click_ctx
};

pub const Range = struct { min: f32, max: f32, now: f32 };

// A leaf that scrolls what it draws itself (a text area): where its own offset lives and how
// far it goes. Scroll actions, and a screen reader moving onto a row outside the view, move
// that offset as they move a scroll box's. The offset is state the leaf keeps across frames.
pub const Scroll = struct { y: *f32, max: f32 };

// Writes the elements a leaf draws inside itself (several targets in one immediate-mode leaf),
// from the same geometry its draw uses. ctx is the leaf's own ctx.
pub const EmitFn = *const fn (ctx: *anyopaque, rect: BoundsF, sink: *Sink) void;

pub const Semantics = struct {
    role: ?Role = null, // null: inferred (a clickable box is a button, a text node text)
    label: []const u8 = "", // empty: merged from the descendants of a clickable box
    value: []const u8 = "",
    hint: []const u8 = "", // the app's words only; zigui ships no English
    flags: Flags = .{},
    range: ?Range = null, // slider and progress
    // Identity scope for everything below: an app data id for a row, so its element keeps its
    // id when rows above it come and go. 0: positional.
    key: u64 = 0,
    // The key is derived from a position (a list's row index) or from what the element shows (a
    // button's label), not an item id: it scopes ids but says nothing about which item the row
    // is, so it stays out of the identity and the duplicate-key lint.
    key_derived: bool = false,
    hidden: bool = false, // drop this subtree: decorative marks, scrims, tap swallowers
    merge: ?bool = null, // null: a clickable box merges its descendants' text into its label
    order_first: bool = false, // read before the siblings built ahead of it (a floating bar)
    screen: bool = false, // a navigation page: a new one tells the screen reader the screen changed
    // Read only when the element ends up with no label at all (an icon's name); the lint
    // reports every element that needed it.
    fallback: []const u8 = "",
    actions: Actions = .{},
    scroll: ?Scroll = null,
    emit: ?EmitFn = null,
};

pub const Str = struct { offset: u16 = 0, len: u16 = 0 };

pub const Element = struct {
    rect: [4]f32, // window points, unclipped
    clip: [4]f32, // the visible part; zero size when scrolled off screen
    range: [3]f32 = .{ 0, 0, 0 }, // min, max, now when has_range
    radius: f32 = 0, // the box's largest corner radius: a focus ring follows its shape
    id: u32,
    hash: u32, // role, flags, range and strings: what a content change compares
    // Role and label: what the user was told this element is. A bridge records it when it reads
    // the element and hands it back to perform, which refuses if the id now names something else.
    identity: u32,
    parent: u16,
    first_child: u16 = none,
    next_sibling: u16 = none,
    action: u16 = none, // index into Snapshot.actions
    label: Str = .{},
    value: Str = .{},
    hint: Str = .{},
    role: Role,
    depth: u8,
    flags: Flags,
    has_range: bool = false,
    // On a page mid-transition: readable, but it takes no action, as it takes no input.
    inert: bool = false,
    fallback_label: bool = false, // the label came from `fallback`

    // The range is set and a number throughout: an app's 0/0 is left out, never read as "nan".
    pub fn finite_range(e: *const Element) bool {
        std.debug.assert(e.range.len == 3);
        if (!e.has_range) return false;
        for (e.range) |v| if (!std.math.isFinite(v)) return false;
        return true;
    }

    pub fn visible(e: *const Element) bool {
        return e.clip[2] > 0 and e.clip[3] > 0;
    }
};

const ActionEntry = struct {
    activate: ?ClickFn = null,
    increment: ?ClickFn = null,
    decrement: ?ClickFn = null,
    dismiss: ?ClickFn = null,
    long_press: ?ClickFn = null,
    ctx: ?*anyopaque = null,
    scroll_y: ?*f32 = null, // a scroll box's offset, or the one a leaf scrolls itself by
    scroll_vel: ?*f32 = null, // a scroll box's coast, stopped when an action moves it
    scroll_max: f32 = 0,
    scroll_across: bool = false, // scroll_y is a horizontal scroll's x: pages and shows go across
};

const IdMap = struct {
    keys: [map_slots]u32,
    values: [map_slots]u16,

    fn clear(m: *IdMap) void {
        @memset(&m.keys, 0);
    }

    fn get(m: *const IdMap, id: u32) ?u16 {
        std.debug.assert(id != 0);
        var i: u32 = id & (map_slots - 1);
        for (0..map_slots) |_| {
            const k = m.keys[i];
            if (k == 0) return null;
            if (k == id) return m.values[i];
            i = (i + 1) & (map_slots - 1);
        }
        return null;
    }

    // False when the id is already taken.
    fn put(m: *IdMap, id: u32, value: u16) bool {
        std.debug.assert(id != 0);
        std.debug.assert(value != none);
        var i: u32 = id & (map_slots - 1);
        for (0..map_slots) |_| {
            const k = m.keys[i];
            if (k == id) return false;
            if (k == 0) {
                m.keys[i] = id;
                m.values[i] = value;
                return true;
            }
            i = (i + 1) & (map_slots - 1);
        }
        unreachable; // map_slots >= 2 * max_elements: a free slot always exists
    }
};

pub const Snapshot = struct {
    elements: [max_elements]Element,
    actions: [max_elements]ActionEntry,
    strings: [string_bytes]u8,
    count: u16 = 0,
    action_count: u16 = 0,
    string_len: u32 = 0,
    modal: u16 = none, // the last modal element: bridges expose from it on
    screen_id: u32 = 0,
    frame_seq: u64 = 0,
    // A navigation transition is mid-way: structure changes wait until it settles.
    transient: bool = false,
    structure_hash: u64 = 0,
    // Lint counters, reported by the dump.
    dropped: u16 = 0, // past max_elements or string_bytes
    duplicates: u16 = 0, // ids that collided and were moved
    unlabeled: u16 = 0, // actionable elements with no label of their own
    duplicate_keys: u16 = 0, // Debug: one item key used twice in one scope

    pub fn string(s: *const Snapshot, ref: Str) []const u8 {
        std.debug.assert(@as(u32, ref.offset) + ref.len <= s.string_len);
        return s.strings[ref.offset..][0..ref.len];
    }

    // What a bridge exposes: everything, or from the last modal on.
    pub fn exposed_start(s: *const Snapshot) u16 {
        return if (s.modal != none) s.modal else 0;
    }

    pub fn exposed(s: *const Snapshot) []const Element {
        return s.elements[s.exposed_start()..s.count];
    }

    pub const Offset = struct { at: f32, max: f32, across: bool };

    // Null for an element that does not scroll what it holds.
    pub fn scroll_of(s: *const Snapshot, e: *const Element) ?Offset {
        if (e.action == none) return null;
        std.debug.assert(e.action < s.action_count);
        const a = &s.actions[e.action];
        const at = a.scroll_y orelse return null;
        return .{ .at = at.*, .max = a.scroll_max, .across = a.scroll_across };
    }

    pub fn has_action(s: *const Snapshot, e: *const Element, comptime field: ActionField) bool {
        if (e.action == none) return false;
        std.debug.assert(e.action < s.action_count);
        return @field(s.actions[e.action], @tagName(field)) != null;
    }
};

const Tables = struct {
    snapshot: Snapshot,
    maps: [2]IdMap, // this frame's and the last frame's id to index
    current_map: u1 = 0,
    prev_hashes: [max_elements]u32,
    prev_count: u16 = 0,
    last_child: [max_elements]u16, // scratch for the sibling links
};

pub const Change = struct {
    structure: bool = false, // elements came, went or moved in the order
    screen: bool = false, // a modal opened or closed, or the navigation page changed
    changed: [changed_ids_max]u32 = undefined, // ids whose label, value or state changed
    changed_count: u8 = 0,
    changed_overflow: bool = false, // more than changed_ids_max: treat as structure
    live: [8]u32 = undefined, // live elements that appeared or changed: read them out
    live_count: u8 = 0,
    // An announcement from `announce`, in the State's buffer.
    announce: bool = false,
    focus: u32 = 0, // after a screen change: the element to move to (the modal's first)

    pub fn any(c: *const Change) bool {
        return c.structure or c.screen or c.changed_count > 0 or c.changed_overflow or
            c.live_count > 0 or c.announce;
    }

    fn add_changed(c: *Change, id: u32) void {
        std.debug.assert(id != 0);
        for (c.changed[0..c.changed_count]) |have| if (have == id) return;
        if (c.changed_count == changed_ids_max) {
            c.changed_overflow = true;
            return;
        }
        c.changed[c.changed_count] = id;
        c.changed_count += 1;
    }

    fn add_live(c: *Change, id: u32) void {
        std.debug.assert(id != 0);
        for (c.live[0..c.live_count]) |have| if (have == id) return;
        if (c.live_count == c.live.len) return;
        c.live[c.live_count] = id;
        c.live_count += 1;
    }
};

// Per window, in PaintContext. Small; the tables are allocated on the first activation.
pub const State = struct {
    tables: ?*Tables = null,
    paint: ?*paint.PaintContext = null,
    collecting: bool = false, // this frame builds the table
    // Set by the bridge: VoiceOver / TalkBack / Switch Control is running.
    signal: bool = false,
    last_query_s: f64 = -1e9, // the bridge's last read of the tree (lazy activation)
    // A read since the last frame. `now_s` is that frame's clock, long past on an idle window,
    // so the read is timed by the frame it wakes, not when it came.
    query_pending: bool = false,
    now_s: f64 = 0,
    frame_seq: u64 = 0,
    attached: bool = false,
    last_publish_s: f64 = -1e9,
    published_structure: u64 = 0,
    published_screen: u64 = 0,
    pending: Change = .{},
    root_counts: [role_count]u16 = @splat(0), // ordinals of the root scope, across regions
    announce_text: [announce_bytes]u8 = undefined,
    announce_len: u16 = 0,
    announce_live: Live = .polite,
    // The element a screen reader's cursor is on, ringed by zigui (0: none). Set by a bridge
    // whose platform draws no cursor over the app's own surface (Android's NativeActivity).
    ring: u32 = 0,
    // A per-window object the bridge may keep, typed by the bridge.
    bridge_ctx: ?*anyopaque = null,
    oom_logged: bool = false,

    pub fn snapshot(st: *const State) ?*const Snapshot {
        const t = st.tables orelse return null;
        return &t.snapshot;
    }

    pub fn find(st: *const State, id: u32) ?*const Element {
        const t = st.tables orelse return null;
        if (id == 0) return null;
        const i = t.maps[t.current_map].get(id) orelse return null;
        std.debug.assert(i < t.snapshot.count);
        return &t.snapshot.elements[i];
    }

    pub fn announcement(st: *const State) []const u8 {
        return st.announce_text[0..st.announce_len];
    }

    // The latest frame built this table: actions may run (their ctx pointers are live).
    pub fn fresh(st: *const State) bool {
        const t = st.tables orelse return false;
        return t.snapshot.frame_seq == st.frame_seq and st.frame_seq != 0;
    }
};

const announce_bytes = 256;

// The platform side: attach(st), publish(st, change), detach(st). A platform without one yet
// collects nothing unless the debug overlay asks (no signal, no query).
const bridge = if (!enabled) no_bridge else switch (builtin.os.tag) {
    .ios => @import("platform/ios/semantics_bridge.zig"),
    .linux => if (builtin.abi.isAndroid())
        @import("platform/android/semantics_bridge.zig")
    else
        no_bridge,
    .freestanding => if (builtin.cpu.arch.isWasm())
        @import("platform/web/semantics_bridge.zig")
    else
        no_bridge,
    else => no_bridge,
};

const no_bridge = struct {
    fn attach(st: *State) void {
        std.debug.assert(st.paint != null);
    }
    fn publish(st: *State, change: *const Change) void {
        std.debug.assert(st.tables != null);
        std.debug.assert(change.any());
    }
    fn detach(st: *State) void {
        std.debug.assert(st.paint != null);
    }
};

// A bridge calls this when it reads the tree: collection turns on (or stays on) for idle_off_s.
pub fn note_query(st: *State) void {
    if (comptime !enabled) return;
    std.debug.assert(st.attached);
    const was_on = st.collecting;
    st.query_pending = true;
    if (!was_on) if (st.paint) |p| p.request_redraw();
}

// A bridge reports whether a screen reader or switch access runs.
pub fn set_signal(st: *State, on: bool) void {
    if (comptime !enabled) return;
    std.debug.assert(st.attached);
    if (st.signal == on) return;
    st.signal = on;
    if (st.paint) |p| p.request_redraw();
}

pub const Action = enum {
    activate,
    increment,
    decrement,
    dismiss,
    long_press,
    scroll_forward,
    scroll_backward,
    show, // scroll the element into view (a screen reader moved onto it)
};

// Runs an action on an element of the latest frame. False when the element is gone, stale, inert,
// disabled, busy, hidden behind a modal, no longer what `identity` says the user was told (a
// positional id that moved onto another control), or has no such action. A true marks the window
// dirty; a bridge whose loop pauses when idle still wakes it.
pub fn perform(st: *State, id: u32, action: Action, identity: u32) bool {
    if (comptime !enabled) return false;
    if (!st.fresh()) return false;
    const t = st.tables.?;
    const s = &t.snapshot;
    const i = t.maps[t.current_map].get(id) orelse return false;
    const e = &s.elements[i];
    std.debug.assert(e.id == id);
    if (e.inert) return false;
    if (i < s.exposed_start()) return false; // under an open modal, as it is to a finger
    if (e.identity != identity) return false;
    // Two elements the user cannot tell apart (identical unkeyed rows): refuse rather than guess.
    if (!unique_identity(s, identity)) return false;
    const done = switch (action) {
        .activate => activate(st, s, e),
        .increment => call(s, e, .increment),
        .decrement => call(s, e, .decrement),
        .long_press => call(s, e, .long_press),
        .dismiss => dismiss(s, i),
        .scroll_forward => scroll_by(s, i, 1),
        .scroll_backward => scroll_by(s, i, -1),
        .show => show(s, i),
    };
    // A scroll moved what the table describes: nothing acts on it until the next frame.
    const moved = action == .scroll_forward or action == .scroll_backward or action == .show;
    if (done and moved) t.snapshot.frame_seq = 0;
    if (done) if (st.paint) |p| p.request_redraw();
    std.debug.assert(!(done and moved) or !st.fresh());
    return done;
}

// O(elements) per action, not per frame: actions are rare and the table is at most 1024 long.
// Among what can be reached: an element behind an open modal takes no action and is read by
// no one, so it is no twin to confuse with the one the modal shows.
fn unique_identity(s: *const Snapshot, identity: u32) bool {
    std.debug.assert(s.count <= max_elements);
    var seen: u32 = 0;
    for (s.exposed()) |*e| {
        if (e.identity != identity) continue;
        seen += 1;
        if (seen > 1) return false;
    }
    std.debug.assert(seen == 1); // perform found the element carrying it
    return true;
}

fn activate(st: *State, s: *const Snapshot, e: *const Element) bool {
    std.debug.assert(e.id != 0);
    // A busy control is inert to a finger too (a button while it loads).
    if (e.flags.disabled or e.flags.busy) return false;
    if (!activatable(e.role)) return false;
    if (call(s, e, .activate)) return true;
    if (!tappable(e.role)) return false;
    if (!e.visible() or st.paint == null) return false;
    const x = e.clip[0] + e.clip[2] / 2;
    const y = e.clip[1] + e.clip[3] / 2;
    // Something else on top at its center would take the tap instead.
    if (hit_test(st, x, y) != e.id) return false;
    st.paint.?.tap_at(x, y);
    return true;
}

const ActionField = std.meta.FieldEnum(ActionEntry);

// Containers take taps only to keep them from what is behind (a sheet's panel, a tab bar's
// capsule); activating one would close a sheet or do nothing.
fn activatable(role: Role) bool {
    return switch (role) {
        .none, .text, .heading, .dialog, .scroll_area, .group, .list, .tab_bar => false,
        else => true,
    };
}

// Controls whose activation a tap at their center can stand in for.
fn tappable(role: Role) bool {
    return switch (role) {
        .button, .link, .checkbox, .switch_, .radio, .tab, .text_field, .search_field, .row => true,
        else => false,
    };
}

fn call(s: *const Snapshot, e: *const Element, comptime field: ActionField) bool {
    if (e.action == none) return false;
    std.debug.assert(e.action < s.action_count);
    const a = &s.actions[e.action];
    const f: ?ClickFn = @field(a, @tagName(field));
    const cb = f orelse return false;
    cb(a.ctx);
    return true;
}

// The element's own dismiss, else the nearest ancestor's (a button inside a sheet).
fn dismiss(s: *const Snapshot, index: u16) bool {
    std.debug.assert(index < s.count);
    var i = index;
    for (0..max_depth + 1) |_| {
        if (i == none) return false;
        if (call(s, &s.elements[i], .dismiss)) return true;
        i = s.elements[i].parent;
    }
    return false;
}

fn scroll_owner(s: *const Snapshot, index: u16) ?u16 {
    std.debug.assert(index == none or index < s.count);
    var i = index;
    for (0..max_depth + 1) |_| {
        if (i == none) return null;
        const e = &s.elements[i];
        if (e.action != none and s.actions[e.action].scroll_y != null) return i;
        i = e.parent;
    }
    return null;
}

fn scroll_by(s: *const Snapshot, index: u16, direction: f32) bool {
    std.debug.assert(index < s.count);
    std.debug.assert(direction == 1 or direction == -1);
    const owner = scroll_owner(s, index) orelse return false;
    const e = &s.elements[owner];
    const a = &s.actions[e.action];
    const y = a.scroll_y.?;
    const page = @max(1, (if (a.scroll_across) e.rect[2] else e.rect[3]) * 0.8);
    const target = std.math.clamp(y.* + direction * page, 0, a.scroll_max);
    if (target == y.*) return false;
    y.* = target;
    if (a.scroll_vel) |vel| vel.* = 0;
    std.debug.assert(y.* >= 0 and y.* <= a.scroll_max);
    return true;
}

fn show(s: *const Snapshot, index: u16) bool {
    std.debug.assert(index < s.count);
    const e = &s.elements[index];
    const owner = scroll_owner(s, e.parent) orelse return false;
    const view = s.elements[owner].rect;
    const a = &s.actions[s.elements[owner].action];
    const y = a.scroll_y.?;
    const k: usize = if (a.scroll_across) 0 else 1; // the axis: x across, y down
    var delta: f32 = 0;
    if (e.rect[k] < view[k]) delta = e.rect[k] - view[k];
    if (e.rect[k] + e.rect[k + 2] > view[k] + view[k + 2]) {
        delta = @min(e.rect[k] - view[k], e.rect[k] + e.rect[k + 2] - (view[k] + view[k + 2]));
    }
    if (delta == 0) return false;
    std.debug.assert(!std.math.isNan(delta));
    y.* = std.math.clamp(y.* + delta, 0, a.scroll_max);
    if (a.scroll_vel) |vel| vel.* = 0;
    return true;
}

// Scrolls an element to an offset that the platform's own scrolling came to. Nothing acts on the
// table until the next frame, as after a scroll that `perform` runs.
pub fn scroll_to(st: *State, id: u32, offset: f32) void {
    if (comptime !enabled) return;
    std.debug.assert(std.math.isFinite(offset));
    if (!st.fresh()) return;
    const s = &st.tables.?.snapshot;
    const e = st.find(id) orelse return;
    if (e.inert or e.action == none) return;
    const a = &s.actions[e.action];
    const y = a.scroll_y orelse return;
    const target = std.math.clamp(offset, 0, a.scroll_max);
    if (target == y.*) return;
    y.* = target;
    if (a.scroll_vel) |vel| vel.* = 0;
    s.frame_seq = 0;
    if (st.paint) |p| p.request_redraw();
}

// The topmost exposed element under a point (window points), for touch exploration.
pub fn hit_test(st: *const State, x: f32, y: f32) ?u32 {
    std.debug.assert(!std.math.isNan(x));
    std.debug.assert(!std.math.isNan(y));
    const s = st.snapshot() orelse return null;
    const list = s.exposed();
    var i: usize = list.len;
    while (i > 0) {
        i -= 1;
        const e = &list[i];
        if (e.role == .none or e.role == .scroll_area or e.role == .dialog) continue;
        const c = e.clip;
        if (x >= c[0] and x < c[0] + c[2] and y >= c[1] and y < c[1] + c[3]) return e.id;
    }
    return null;
}

// A bridge whose platform draws no screen reader cursor names the element to ring (0: none).
pub fn set_ring(st: *State, id: u32) void {
    if (comptime !enabled) return;
    std.debug.assert(st.attached);
    if (st.ring == id) return;
    st.ring = id;
    if (st.paint) |p| p.request_redraw();
    std.debug.assert(st.ring == id);
}

// The ring's stroke, in points: thick enough to find at a glance, as the system's own cursors.
pub const ring_width: f32 = 3;
// The least corner the ring rounds, in points, so a square element's ring still reads as one.
pub const ring_min_radius: f32 = 4;

// The ring around an element: centered on its visible edge and following its corners, kept
// inside `bounds` (the region) so an element flush with the screen edge still shows all of it.
// x, y, w, h, radius; null when the element is scrolled off.
pub fn ring_rect(e: *const Element, bounds: [4]f32) ?[5]f32 {
    std.debug.assert(bounds[2] >= 0 and bounds[3] >= 0);
    const half = ring_width / 2;
    const x0 = @max(e.clip[0] - half, bounds[0]);
    const y0 = @max(e.clip[1] - half, bounds[1]);
    const x1 = @min(e.clip[0] + e.clip[2] + half, bounds[0] + bounds[2]);
    const y1 = @min(e.clip[1] + e.clip[3] + half, bounds[1] + bounds[3]);
    // Scrolled off (a zero-size clip) or too thin to show a ring: none.
    if (x1 - x0 < ring_width * 2 or y1 - y0 < ring_width * 2) return null;
    const r = @min(@max(e.radius, ring_min_radius) + half, (y1 - y0) / 2, (x1 - x0) / 2);
    std.debug.assert(r >= 0);
    return .{ x0, y0, x1 - x0, y1 - y0, r };
}

// Rings the screen reader's element if this region added it (drawn over the region it is in).
pub fn draw_ring(
    st: *const State,
    b: *builder.RenderBuilder,
    from: u16,
    color_: color.Rgba,
    bounds: [4]f32,
) builder.RenderError!void {
    if (comptime !enabled) return;
    if (st.ring == 0) return;
    const s = st.snapshot() orelse return;
    std.debug.assert(from <= s.count);
    std.debug.assert(bounds[2] >= 0 and bounds[3] >= 0);
    for (s.elements[from..s.count]) |*e| {
        if (e.id != st.ring) continue;
        const r = ring_rect(e, bounds) orelse return;
        var q = primitives.Quad.init(r[0], r[1], r[2], r[3]);
        _ = q.set_border_color(color_).set_border_width(ring_width).set_corner_radius(r[4]);
        try b.append_quad(q);
        return;
    }
}

fn corner_radius(n: *const Node) f32 {
    std.debug.assert(!std.math.isNan(n.radius));
    const cr = n.ext().corner_radii orelse return @max(n.radius, 0);
    const r = @max(@max(cr[0], cr[1]), @max(cr[2], cr[3]));
    std.debug.assert(!std.math.isNan(r));
    return @max(r, 0);
}

// Speak `text` once, without an element (a toast, "Copied"). App-wide: there is one voice.
pub fn announce(text: []const u8, live: Live) void {
    if (comptime !enabled) return;
    std.debug.assert(live != .off);
    const take = utf8_prefix(text, announce_bytes);
    std.debug.assert(take.len <= announce_bytes);
    @memcpy(g_announce[0..take.len], take);
    g_announce_len = @intCast(take.len);
    g_announce_live = live;
    if (frame_ctx.active()) |fc| fc.paint.request_redraw();
}

// The UI is single-threaded; an announcement waits here for the next frame of any window.
var g_announce: [announce_bytes]u8 = undefined;
var g_announce_len: u16 = 0;
var g_announce_live: Live = .polite;

// Whether a bridge read the tree within idle_off_s of this frame, taking a read that came since
// the last frame as now.
fn queried_lately(st: *State) bool {
    if (st.query_pending) st.last_query_s = st.now_s;
    st.query_pending = false;
    std.debug.assert(st.last_query_s <= st.now_s);
    return st.now_s - st.last_query_s < idle_off_s;
}

test "a read after a long idle turns collection on in the frame it wakes" {
    var st: State = .{};
    st.now_s = 3; // the last frame drawn before the window went idle
    st.query_pending = true; // note_query, 40 seconds later by the wall clock
    st.now_s = 43; // the frame that read wakes
    try std.testing.expect(queried_lately(&st));
    try std.testing.expect(!st.query_pending);
    st.now_s = 43 + idle_off_s - 1;
    try std.testing.expect(queried_lately(&st));
    st.now_s = 43 + idle_off_s + 1;
    try std.testing.expect(!queried_lately(&st));
}

// Start of a window's frame. Returns whether this frame collects (builders attach semantics).
pub fn begin_frame(st: *State, pc: *paint.PaintContext) bool {
    if (comptime !enabled) return false;
    st.paint = pc;
    st.now_s = pc.now_s;
    st.frame_seq += 1;
    if (!st.attached) {
        st.attached = true;
        bridge.attach(st);
    }
    debug.poll(pc.now_s); // the debug toggle can turn collection on for this very frame
    const queried = queried_lately(st);
    const active = st.signal or queried or debug.semantics_on() or press_wants_tree(st.now_s);
    if (active and st.tables == null) {
        st.tables = pc.allocator.create(Tables) catch blk: {
            if (!st.oom_logged) log.err("no memory for the semantics table", .{});
            st.oom_logged = true;
            break :blk null;
        };
        if (st.tables) |t| init_tables(t);
    }
    st.collecting = active and st.tables != null;
    // Nobody heard it: a message spoken minutes later, when a reader starts, would be wrong.
    if (!st.collecting) g_announce_len = 0;
    if (st.collecting) reset_snapshot(st);
    std.debug.assert(!st.collecting or st.tables != null);
    return st.collecting;
}

fn init_tables(t: *Tables) void {
    t.snapshot.count = 0;
    t.snapshot.frame_seq = 0;
    t.maps[0].clear();
    t.maps[1].clear();
    t.current_map = 0;
    t.prev_count = 0;
}

fn reset_snapshot(st: *State) void {
    const t = st.tables.?;
    const s = &t.snapshot;
    s.count = 0;
    s.action_count = 0;
    s.string_len = 0;
    s.modal = none;
    s.screen_id = 0;
    s.frame_seq = st.frame_seq;
    s.transient = false;
    s.structure_hash = 0;
    s.dropped = 0;
    s.duplicates = 0;
    s.unlabeled = 0;
    s.duplicate_keys = 0;
    w_keys_len = 0;
    t.current_map ^= 1;
    t.maps[t.current_map].clear();
    st.root_counts = @splat(0);
}

pub fn deinit(st: *State, allocator: std.mem.Allocator) void {
    if (comptime !enabled) return;
    if (st.attached and st.paint != null) bridge.detach(st);
    if (st.tables) |t| allocator.destroy(t);
    st.tables = null;
    st.attached = false;
}

// One collecting frame over a tree already laid out in `eng`, with no window and no bridge:
// what testing.Layout runs. Returns what changed since the previous call.
pub fn collect_frame(
    st: *State,
    allocator: std.mem.Allocator,
    eng: *LayoutEngine,
    root: *Node,
) error{OutOfMemory}!Change {
    std.debug.assert(st.paint == null);
    if (st.tables == null) {
        st.tables = try allocator.create(Tables);
        init_tables(st.tables.?);
    }
    st.frame_seq += 1;
    st.collecting = true;
    reset_snapshot(st);
    collect(st, eng, root, .{ 0, 0 });
    const t = st.tables.?;
    link(t);
    const c = diff(st, t);
    st.published_structure = t.snapshot.structure_hash;
    const s = &t.snapshot;
    st.published_screen = mix(if (s.modal == none) 0 else s.elements[s.modal].id, s.screen_id);
    remember(t);
    std.debug.assert(st.fresh());
    return c;
}

// The elements written so far this frame (a region's overlay draws the ones it added).
pub fn count(st: *const State) u16 {
    const t = st.tables orelse return 0;
    return t.snapshot.count;
}

// End of a window's frame: link siblings, diff against the last frame, publish to the bridge.
pub fn end_frame(st: *State) void {
    if (comptime !enabled) return;
    if (!st.collecting) return;
    const t = st.tables.?;
    link(t);
    const change = diff(st, t);
    merge_pending(st, &change);
    if (comptime debug.tools) if (debug.semantics_dump_due()) dump(st);
    flush(st);
    if (comptime @hasDecl(bridge, "drawn")) bridge.drawn(st);
    remember(t);
    if (comptime debug.tools) press_step(st);
}

// Dev tools: a press script drives the app through its semantics tree, the way a screen reader
// would, with no touch injection (the iOS simulator offers none). One step a second,
// each by exact label among the exposed elements; a step not found within press_wait_s is
// skipped. Its globals are dev-tools state, one app-wide script.
const press_interval_s: f64 = 1.5;
const press_wait_s: f64 = 4;
var press_buf: [debug.SCRIPT_MAX]u8 = undefined;
var press_text: []const u8 = "";
var press_loaded = false;
var press_pos: usize = 0;
var press_next_s: f64 = 0;
var press_since_s: f64 = -1;
// After a step, the tree is dumped once the screen has settled (a push slides for ~0.4 s).
const press_settle_s: f64 = 1;
var press_dump_s: f64 = -1;

// Whether a press script is still running (the type script waits for it). False when there is
// none.
pub fn press_pending() bool {
    if (comptime !debug.tools) return false;
    std.debug.assert(press_pos <= press_text.len);
    std.debug.assert(press_loaded or press_pos == 0);
    return press_loaded and press_pos < press_text.len and !is_type_step(press_text, press_pos);
}

// Where in the press script its current {type} step is, or null when it is not at one. Each
// step has its own place, so the type script can tell a new step from the one it last typed for.
pub fn press_type_at() ?usize {
    if (comptime !debug.tools) return null;
    if (!press_loaded or press_pos >= press_text.len) return null;
    return if (is_type_step(press_text, press_pos)) press_pos else null;
}

// Whether the press script has made its last step (or has none, or never starts).
pub fn press_finished() bool {
    // Without the semantics layer a press script never runs.
    if (comptime !debug.tools or !enabled) return true;
    std.debug.assert(press_pos <= press_text.len);
    return press_loaded and press_pos >= press_text.len;
}

// The step that hands over to the type script: the presses after it run once the typing is done.
const type_step = "{type}";
// The step that hides the app (macOS), to see what a hidden window still draws.
const hide_step = "{hide}";
// The steps that turn the interface (iOS), to check a layout across a rotation mid-run.
const portrait_step = "{portrait}";
const landscape_step = "{landscape}";

fn is_type_step(text: []const u8, pos: usize) bool {
    std.debug.assert(pos <= text.len);
    const rest = text[pos..];
    const end = std.mem.indexOfScalar(u8, rest, '|') orelse rest.len;
    std.debug.assert(end <= rest.len);
    return std.mem.eql(u8, rest[0..end], type_step);
}

fn press_load(now_s: f64) void {
    if (press_loaded) return;
    press_loaded = true;
    press_text = debug.press_script(&press_buf);
    press_next_s = now_s + press_interval_s;
    std.debug.assert(press_pos == 0);
    std.debug.assert(press_text.len <= press_buf.len);
}

// A press script collects the tree only while it has a press to make, so the frames around it
// (the typing a {type} step hands over to, everything after the last press) cost what they cost
// without it. The semantics toggle keeps collecting regardless.
fn press_wants_tree(now_s: f64) bool {
    if (comptime !debug.tools) return false;
    press_load(now_s);
    if (press_pos >= press_text.len) return false;
    return !is_type_step(press_text, press_pos) or dev_type.done();
}

fn press_step(st: *State) void {
    std.debug.assert(st.collecting);
    press_load(st.now_s);
    const pc = st.paint orelse return;
    if (press_dump_s >= 0) {
        const settled = !st.tables.?.snapshot.transient or st.now_s >= press_dump_s + press_wait_s;
        if (st.now_s >= press_dump_s and settled) {
            press_dump_s = -1;
            debug.arm_semantics_dump();
            pc.request_redraw();
        } else pc.request_redraw_after(@max(press_dump_s - st.now_s, 0.2));
    }
    if (press_pos >= press_text.len) return;
    if (st.now_s < press_next_s) return pc.request_redraw_after(press_next_s - st.now_s);
    const end = std.mem.indexOfScalarPos(u8, press_text, press_pos, '|') orelse press_text.len;
    const want = press_text[press_pos..end];
    std.debug.assert(end >= press_pos);
    if (std.mem.eql(u8, want, hide_step)) {
        const hidden = custom_shell.dev_hide_app();
        log.info("press \"{s}\": {s}", .{ want, if (hidden) "done" else "no hook here" });
        press_pos = @min(end + 1, press_text.len);
        press_next_s = st.now_s + press_interval_s;
        return pc.request_redraw_after(press_interval_s);
    }
    const portrait = std.mem.eql(u8, want, portrait_step);
    if (portrait or std.mem.eql(u8, want, landscape_step)) {
        const turned = custom_shell.dev_rotate(!portrait);
        log.info("press \"{s}\": {s}", .{ want, if (turned) "done" else "no hook here" });
        press_pos = @min(end + 1, press_text.len);
        press_next_s = st.now_s + press_interval_s;
        return pc.request_redraw_after(press_interval_s);
    }
    if (std.mem.eql(u8, want, type_step)) {
        if (!dev_type.done()) return pc.request_redraw_after(0.25);
        press_pos = @min(end + 1, press_text.len);
        press_next_s = st.now_s + press_interval_s;
        return pc.request_redraw_after(press_interval_s);
    }
    if (press_since_s < 0) press_since_s = st.now_s;
    const s = &st.tables.?.snapshot;
    const found = for (s.exposed()) |*e| {
        if (activatable(e.role) and std.mem.eql(u8, s.string(e.label), want)) break e;
    } else null;
    if (found == null and st.now_s - press_since_s < press_wait_s) {
        return pc.request_redraw_after(0.25);
    }
    const done = if (found) |e| perform(st, e.id, .activate, e.identity) else false;
    // perform's redraw lands inside this frame, which clears it once drawn: ask for the next.
    if (done) pc.request_redraw_after(0);
    const outcome = if (found == null) "not found" else if (done) "done" else "refused";
    log.info("press \"{s}\": {s}", .{ want, outcome });
    press_pos = @min(end + 1, press_text.len);
    press_since_s = -1;
    press_next_s = st.now_s + press_interval_s;
    press_dump_s = st.now_s + press_settle_s;
    pc.request_redraw_after(press_settle_s);
}

fn link(t: *Tables) void {
    const s = &t.snapshot;
    std.debug.assert(s.count <= max_elements);
    @memset(t.last_child[0..s.count], none);
    var h: u64 = 0x5e3a;
    for (s.elements[0..s.count], 0..) |*e, i| {
        const p = e.parent;
        const pid: u32 = if (p == none) 0 else s.elements[p].id;
        h = mix(h, (@as(u64, e.id) << 32) | pid);
        if (p == none) continue;
        std.debug.assert(p < i);
        if (s.elements[p].first_child == none) {
            s.elements[p].first_child = @intCast(i);
        } else {
            s.elements[t.last_child[p]].next_sibling = @intCast(i);
        }
        t.last_child[p] = @intCast(i);
    }
    s.structure_hash = h;
}

fn diff(st: *const State, t: *const Tables) Change {
    const s = &t.snapshot;
    std.debug.assert(s.count <= max_elements);
    std.debug.assert(t.prev_count <= max_elements);
    const prev = &t.maps[t.current_map ^ 1];
    var c: Change = .{};
    c.structure = !s.transient and s.structure_hash != st.published_structure;
    const screen = mix(if (s.modal == none) 0 else s.elements[s.modal].id, s.screen_id);
    c.screen = !s.transient and screen != st.published_screen and st.published_screen != 0;
    if (c.screen and s.modal != none) c.focus = first_readable(s, s.modal);
    for (s.elements[0..s.count]) |*e| {
        const was = prev.get(e.id);
        const changed = if (was) |w| t.prev_hashes[w] != e.hash else false;
        if (changed) c.add_changed(e.id);
        const appeared = was == null and t.prev_count > 0;
        if (e.flags.live != .off and (changed or appeared)) c.add_live(e.id);
    }
    return c;
}

fn first_readable(s: *const Snapshot, from: u16) u32 {
    for (s.elements[from..s.count]) |*e| {
        if (e.role != .none and e.role != .dialog and e.role != .scroll_area) return e.id;
    }
    return s.elements[from].id;
}

fn merge_pending(st: *State, c: *const Change) void {
    std.debug.assert(st.collecting);
    std.debug.assert(g_announce_len <= announce_bytes);
    const p = &st.pending;
    p.structure = p.structure or c.structure;
    p.screen = p.screen or c.screen;
    if (c.focus != 0) p.focus = c.focus;
    for (c.changed[0..c.changed_count]) |id| p.add_changed(id);
    p.changed_overflow = p.changed_overflow or c.changed_overflow;
    for (c.live[0..c.live_count]) |id| p.add_live(id);
    if (g_announce_len > 0) {
        @memcpy(st.announce_text[0..g_announce_len], g_announce[0..g_announce_len]);
        st.announce_len = g_announce_len;
        st.announce_live = g_announce_live;
        g_announce_len = 0;
        p.announce = true;
    }
}

fn flush(st: *State) void {
    std.debug.assert(st.collecting);
    std.debug.assert(st.tables != null);
    if (!st.pending.any()) return;
    const since = st.now_s - st.last_publish_s;
    if (since < publish_interval_s) {
        if (st.paint) |pc| pc.request_redraw_after(publish_interval_s - since);
        return;
    }
    const s = &st.tables.?.snapshot;
    bridge.publish(st, &st.pending);
    if (!s.transient) {
        st.published_structure = s.structure_hash;
        st.published_screen = mix(if (s.modal == none) 0 else s.elements[s.modal].id, s.screen_id);
    }
    st.pending = .{};
    st.announce_len = 0;
    st.last_publish_s = st.now_s;
}

// The current map stays current until the next collecting frame starts (bridges look ids up
// between frames); reset_snapshot then flips, so it becomes that frame's previous map.
fn remember(t: *Tables) void {
    const s = &t.snapshot;
    std.debug.assert(s.count <= max_elements);
    std.debug.assert(s.modal == none or s.modal < s.count);
    for (s.elements[0..s.count], 0..) |*e, i| t.prev_hashes[i] = e.hash;
    t.prev_count = s.count;
}

const Scope = struct {
    hash: u64,
    counts: *[role_count]u16,
};

const ClipKind = enum { scroll, scroll_across, hard };
// `rect` is what shows of the clipping box, `box` all of it.
const Clip = struct { rect: [4]f32, box: [4]f32, kind: ClipKind };

// Debug only: the (scope, key) pairs seen this frame, to find a key used twice in one scope.
var w_keys: [max_elements]u64 = undefined;
var w_keys_len: u16 = 0;

fn note_key(w: *Walk, scope: u64, key: u64) void {
    std.debug.assert(key != 0);
    std.debug.assert(w_keys_len <= w_keys.len);
    const pair = mix(scope, key);
    for (w_keys[0..w_keys_len]) |seen| if (seen == pair) {
        w.s.duplicate_keys +|= 1;
        return;
    };
    if (w_keys_len == w_keys.len) return;
    w_keys[w_keys_len] = pair;
    w_keys_len += 1;
}

const Walk = struct {
    st: *State,
    t: *Tables,
    s: *Snapshot,
    eng: *LayoutEngine,
    clips: [max_depth + 2]Clip = undefined,
    clip_len: u8 = 0,
    // The nodes from the root down to the one being walked (slot = depth): what a control's
    // identity reads its row's text from.
    ancestors: [max_depth + 2]*const Node = undefined,

    fn clip(w: *const Walk) ?Clip {
        if (w.clip_len == 0) return null;
        return w.clips[w.clip_len - 1];
    }

    fn push_clip(w: *Walk, rect: [4]f32, kind: ClipKind) void {
        std.debug.assert(w.clip_len < w.clips.len);
        const r = if (w.clip()) |c| isect(c.rect, rect) else rect;
        w.clips[w.clip_len] = .{ .rect = r, .box = rect, .kind = kind };
        w.clip_len += 1;
    }

    fn pop_clip(w: *Walk) void {
        std.debug.assert(w.clip_len > 0);
        w.clip_len -= 1;
    }
};

const Context = struct {
    parent: u16,
    scope: Scope,
    merged: bool, // inside a clickable element whose label took this text
    inert: bool,
    depth: u32,
    origin: [2]f32,
    // Inside a scroll, ids follow the tree path (each node a scope by its child index), so the
    // rows left out far from the viewport do not shift the ids of the rows that are in.
    positional: bool = false,
    slot: u32 = 0, // this node's index among its parent's children
    item_key: u64 = 0, // the nearest explicit Semantics.key above: the item a row stands for
};

// Walk a region's laid-out tree (after draw, so scroll offsets are this frame's) and append its
// elements. Runs once per render_at while collecting.
pub fn collect(st: *State, eng: *LayoutEngine, root: *Node, origin: [2]f32) void {
    if (comptime !enabled) return;
    std.debug.assert(st.collecting);
    const t = st.tables.?;
    var w = Walk{ .st = st, .t = t, .s = &t.snapshot, .eng = eng };
    const ctx = Context{
        .parent = none,
        .scope = .{ .hash = 0x2b, .counts = &st.root_counts },
        .merged = false,
        .inert = false,
        .depth = 0,
        .origin = origin,
    };
    walk(&w, root, ctx);
    std.debug.assert(w.clip_len == 0);
}

fn walk(w: *Walk, n: *Node, ctx: Context) void {
    std.debug.assert(ctx.depth <= max_depth);
    std.debug.assert(ctx.parent == none or ctx.parent < w.s.count);
    if (ctx.depth > max_depth) return;
    const e = n.ext();
    const sem = e.semantics;
    if (sem) |s| if (s.hidden) return;
    w.ancestors[ctx.depth] = n;
    const b = w.eng.get_bounds(n.id);
    const x = b.origin.x + ctx.origin[0];
    const y = b.origin.y + ctx.origin[1];
    const rect = [4]f32{ x, y, b.size.width, b.size.height };
    const vis = if (w.clip()) |c| isect(c.rect, rect) else rect;
    if (rect[2] > 0 and rect[3] > 0 and (vis[2] <= 0 or vis[3] <= 0)) {
        if (!near_scroll(w, rect)) return;
    }
    var counts: [role_count]u16 = @splat(0);
    var scope = ctx.scope;
    const key: u64 = if (sem != null and sem.?.key != 0)
        sem.?.key
    else if (e.scroll) |sp| @intFromPtr(sp) else if (ctx.positional)
        @as(u64, ctx.slot) | (1 << 40)
    else
        0;
    if (key != 0) scope = .{ .hash = mix(ctx.scope.hash, key), .counts = &counts };
    std.debug.assert(key == 0 or scope.counts == &counts);
    // A page marks the screen whether or not it is an element of its own: its scope (its key)
    // names it, so a push or a pop reads as a new screen.
    if (sem) |own| if (own.screen) {
        w.s.screen_id = to_id(mix(scope.hash, 0x5c));
    };

    const clickable = acts(n);
    // A clickable box holding other controls catches taps around them (a page that drops the
    // keyboard on a tap outside a field): it is no control itself, and its texts read alone.
    const unroled = sem == null or sem.?.role == null;
    const catcher = clickable and unroled and holds_control(n, ctx.depth);
    const actionable = clickable and !catcher;
    const role = if (catcher) Role.none else resolve_role(n, sem, actionable);
    var index: u16 = none;
    if (role != .none and (!ctx.merged or actionable)) {
        index = add_element(w, n, sem, role, actionable, rect, vis, ctx, scope);
    }
    var kids = ctx;
    kids.depth = ctx.depth + 1;
    kids.scope = scope;
    if (sem) |own| if (own.key != 0 and !own.key_derived) {
        kids.item_key = own.key;
        if (comptime debug.tools) note_key(w, ctx.scope.hash, own.key);
    };
    if (index != none) {
        kids.parent = index;
        kids.merged = merges(sem, actionable);
    }
    descend(w, n, rect, kids);
    std.debug.assert(w.s.count <= max_elements);
    if (n.kind == .leaf) if (sem) |s| if (s.emit) |emit| {
        var sink = Sink{ .w = w, .ctx = kids };
        emit(n.leaf_ctx, .{ .origin = .{ .x = rect[0], .y = rect[1] }, .size = b.size }, &sink);
    };
}

fn acts(n: *const Node) bool {
    const sem = n.ext().semantics;
    return n.on_click != null or n.ext().on_long_press != null or
        (sem != null and sem.?.actions.activate != null);
}

// A node that is its own element and takes input: a clickable box, or a field or slider.
fn is_control(n: *const Node) bool {
    const sem = n.ext().semantics;
    if (sem) |s| if (s.hidden) return false;
    if (acts(n)) return true;
    const s = sem orelse return false;
    const r = s.role orelse return false;
    return switch (r) {
        .text_field, .search_field, .slider, .button, .link => true,
        else => false,
    };
}

fn holds_control(n: *const Node, depth: u32) bool {
    std.debug.assert(depth <= max_depth + 1);
    if (depth > max_depth) return false;
    for (n.children) |child| {
        if (is_control(child) or holds_control(child, depth + 1)) return true;
    }
    return false;
}

fn merges(sem: ?*const Semantics, actionable: bool) bool {
    if (sem) |s| if (s.merge) |m| return m;
    return actionable;
}

// A rect scrolled out of view, still within a viewport of its scroll's edge.
fn near_scroll(w: *const Walk, rect: [4]f32) bool {
    std.debug.assert(rect[2] > 0);
    std.debug.assert(rect[3] > 0);
    if (w.clip_len == 0) return true;
    // A box that clips its own content (a row of a virtual_list) may itself be scrolled out:
    // what shows in the box counts as the box does.
    var n = w.clip_len;
    var shown = rect;
    while (w.clips[n - 1].kind == .hard) {
        shown = isect(w.clips[n - 1].box, shown);
        n -= 1;
        if (n == 0 or shown[2] <= 0 or shown[3] <= 0) return false;
    }
    const c = w.clips[n - 1];
    // Along the scroll's axis a viewport's worth either side is kept; across it, only what
    // overlaps.
    const k: usize = if (c.kind == .scroll_across) 0 else 1;
    const o = 1 - k;
    const reach = c.rect[k + 2] * offscreen_viewports;
    const along = shown[k] + shown[k + 2] >= c.rect[k] - reach and
        shown[k] <= c.rect[k] + c.rect[k + 2] + reach;
    const overlaps = shown[o] + shown[o + 2] > c.rect[o] and
        shown[o] < c.rect[o] + c.rect[o + 2];
    return along and overlaps;
}

fn resolve_role(n: *const Node, sem: ?*const Semantics, actionable: bool) Role {
    std.debug.assert(n.kind != .text or n.children.len == 0);
    if (sem) |s| if (s.role) |r| return r;
    if (actionable) return .button;
    if (n.kind == .text) {
        if (std.mem.trim(u8, n.text, " \t\r\n").len == 0) return .none;
        return .text;
    }
    if (n.ext().scroll != null) return .scroll_area;
    const s = sem orelse return .none;
    std.debug.assert(s.role == null);
    if (s.flags.modal) return .dialog;
    if (s.label.len > 0 or s.merge == true) return .group;
    return .none;
}

fn descend(w: *Walk, n: *Node, rect: [4]f32, kids: Context) void {
    std.debug.assert(kids.depth <= max_depth + 1);
    std.debug.assert(w.clip_len <= kids.depth);
    const e = n.ext();
    var c = kids;
    if (e.scroll) |sp| {
        w.push_clip(rect, if (e.scroll_across) .scroll_across else .scroll);
        defer w.pop_clip();
        if (e.scroll_across) c.origin[0] -= sp.x else c.origin[1] -= sp.y;
        c.positional = true;
        return each_child(w, n, c);
    }
    if (e.slide_px) |dx| {
        w.push_clip(rect, .hard);
        defer w.pop_clip();
        const pages = if (rect[2] > 0) dx / rect[2] else 0;
        c.inert = c.inert or @abs(pages - @round(pages)) > 0.01;
        if (c.inert) w.s.transient = true;
        c.origin[0] += dx;
        return each_child(w, n, c);
    }
    if (e.parallax_t) |t| {
        std.debug.assert(n.children.len == 2);
        w.push_clip(rect, .hard);
        defer w.pop_clip();
        const moving = t > 0.001 and t < 0.999;
        c.inert = c.inert or moving;
        if (moving) w.s.transient = true;
        const pushed = t >= 0.5;
        c.origin[0] -= if (pushed) t * rect[2] else 0.3 * t * rect[2];
        c.slot = @intFromBool(pushed);
        return walk(w, n.children[c.slot], c);
    }
    if (n.clip) {
        w.push_clip(rect, .hard);
        defer w.pop_clip();
        return each_child(w, n, c);
    }
    each_child(w, n, c);
}

// Children in reading order: the ones marked order_first, then the rest.
fn each_child(w: *Walk, n: *Node, c: Context) void {
    std.debug.assert(c.depth <= max_depth + 1);
    std.debug.assert(n.children.len <= std.math.maxInt(u32));
    var k = c;
    for (n.children, 0..) |child, i| if (reads_first(child)) {
        k.slot = @intCast(i);
        walk(w, child, k);
    };
    for (n.children, 0..) |child, i| if (!reads_first(child)) {
        k.slot = @intCast(i);
        walk(w, child, k);
    };
}

fn reads_first(n: *const Node) bool {
    const s = n.ext().semantics orelse return false;
    return s.order_first;
}

fn add_element(
    w: *Walk,
    n: *Node,
    sem: ?*const Semantics,
    role: Role,
    actionable: bool,
    rect: [4]f32,
    vis: [4]f32,
    ctx: Context,
    scope: Scope,
) u16 {
    const s = w.s;
    if (s.count == max_elements) {
        s.dropped +|= 1;
        return none;
    }
    const index = s.count;
    // First: a failed id leaves no strings, action or modal mark behind. The role is the one
    // inferred before merging, so a mark below that changes later does not move the id.
    const id = make_id(s, w.t, scope, role);
    if (id == 0) return none;
    var flags: Flags = if (sem) |x| x.flags else .{};
    var final_role = role;
    var el = Element{
        .rect = rect,
        .clip = if (vis[2] > 0 and vis[3] > 0) vis else .{ vis[0], vis[1], 0, 0 },
        .id = id,
        .hash = 0,
        .identity = 0,
        .parent = ctx.parent,
        .role = role,
        .depth = @intCast(@min(ctx.depth, 255)),
        .flags = .{},
        .inert = ctx.inert,
        .radius = corner_radius(n),
    };
    const explicit = if (sem) |x| x.label else "";
    if (explicit.len > 0) {
        el.label = put_string(s, explicit);
    } else if (merges(sem, actionable)) {
        var g = Gather{ .start = s.string_len };
        gather(w, n, &g, ctx.depth);
        el.label = .{ .offset = @intCast(g.start), .len = @intCast(s.string_len - g.start) };
        if (sem == null or sem.?.role == null) if (g.role) |r| {
            final_role = r;
        };
        flags.selected = flags.selected or g.flags.selected;
        flags.disabled = flags.disabled or g.flags.disabled;
        if (flags.checked == .none) flags.checked = g.flags.checked;
        if (el.label.len == 0 and g.fallback.len > 0) {
            el.label = put_string(s, g.fallback);
            el.fallback_label = true;
        }
    } else if (n.kind == .text) {
        el.label = put_string(s, std.mem.trim(u8, n.text, " \t\r\n"));
    }
    if (el.label.len == 0) if (sem) |x| if (x.fallback.len > 0) {
        el.label = put_string(s, x.fallback);
        el.fallback_label = true;
    };
    if (sem) |x| {
        el.value = put_string(s, x.value);
        el.hint = put_string(s, x.hint);
        if (x.range) |r| {
            el.range = .{ r.min, r.max, r.now };
            el.has_range = true;
        }
        if (x.flags.modal) s.modal = index;
    }
    el.role = final_role;
    el.flags = flags;
    if (actionable and (el.label.len == 0 or el.fallback_label)) s.unlabeled +|= 1;
    el.action = add_action(w, n, sem, rect);
    el.hash = content_hash(s, &el);
    const own_key = if (sem) |x| (if (x.key_derived) 0 else x.key) else 0;
    const item = if (own_key != 0) own_key else ctx.item_key;
    const around = if (actionable or is_control(n)) row_text(w, ctx.depth) else 0;
    el.identity = identity_hash(final_role, s.string(el.label), around, item);
    s.elements[index] = el;
    s.count += 1;
    std.debug.assert(s.count <= max_elements);
    return index;
}

fn add_action(w: *Walk, n: *Node, sem: ?*const Semantics, rect: [4]f32) u16 {
    const s = w.s;
    const e = n.ext();
    const a: Actions = if (sem) |x| x.actions else .{};
    var entry = ActionEntry{
        .activate = a.activate orelse n.on_click,
        .increment = a.increment,
        .decrement = a.decrement,
        .dismiss = a.dismiss,
        .long_press = a.long_press orelse e.on_long_press,
        .ctx = a.ctx orelse n.click_ctx,
    };
    if (e.scroll) |box| {
        std.debug.assert(n.children.len == 1);
        const size = w.eng.get_bounds(n.children[0].id).size;
        if (e.scroll_across) {
            entry.scroll_y = &box.x;
            entry.scroll_max = @max(0, size.width - rect[2]);
            entry.scroll_across = true;
            entry.scroll_vel = &box.vel; // shared with y: a page across stops an iOS coast too
        } else {
            entry.scroll_y = &box.y;
            entry.scroll_vel = &box.vel;
            entry.scroll_max = @max(0, size.height - rect[3]);
        }
    } else if (sem) |x| if (x.scroll) |own| {
        std.debug.assert(std.math.isFinite(own.max));
        std.debug.assert(own.max >= 0);
        entry.scroll_y = own.y;
        entry.scroll_max = own.max;
    };
    const any = entry.activate != null or entry.increment != null or entry.decrement != null or
        entry.dismiss != null or entry.long_press != null or entry.scroll_y != null;
    if (!any) return none;
    std.debug.assert(s.action_count < max_elements);
    s.actions[s.action_count] = entry;
    s.action_count += 1;
    return s.action_count - 1;
}

fn make_id(s: *Snapshot, t: *Tables, scope: Scope, role: Role) u32 {
    std.debug.assert(role != .none);
    std.debug.assert(s.count < max_elements);
    const r = @backingInt(role);
    const ordinal = scope.counts[r];
    scope.counts[r] +|= 1;
    var h = mix(scope.hash, (@as(u64, r) << 32) | ordinal);
    const map = &t.maps[t.current_map];
    for (0..8) |_| {
        const id = to_id(h);
        if (map.put(id, s.count)) return id;
        s.duplicates +|= 1;
        h = mix(h, 0xd1b5);
    }
    s.dropped +|= 1;
    return 0;
}

const Gather = struct {
    start: u32,
    role: ?Role = null,
    flags: Flags = .{},
    fallback: []const u8 = "",
};

// A clickable element's label: the text below it in reading order, without what a nested
// clickable or a hidden subtree holds. A check, switch or choice mark below lends its role and
// state, so a card with a choice mark reads as a selected radio.
fn gather(w: *Walk, n: *const Node, g: *Gather, depth: u32) void {
    std.debug.assert(g.start <= w.s.string_len);
    std.debug.assert(depth <= max_depth + 1);
    if (depth > max_depth) return;
    for (n.children) |child| {
        const e = child.ext();
        const sem = e.semantics;
        if (sem) |s| if (s.hidden) continue;
        if (is_control(child)) continue;
        if (child.kind == .text) append_part(w.s, g, std.mem.trim(u8, child.text, " \t\r\n"));
        if (sem) |s| {
            if (contributes(s)) {
                g.role = s.role;
                g.flags.selected = g.flags.selected or s.flags.selected;
                g.flags.disabled = g.flags.disabled or s.flags.disabled;
                if (s.flags.checked != .none) g.flags.checked = s.flags.checked;
            }
            if (g.fallback.len == 0) g.fallback = s.fallback;
            // Its own label speaks for everything below it.
            if (s.label.len > 0) {
                append_part(w.s, g, s.label);
                continue;
            }
        }
        gather(w, child, g, depth + 1);
    }
}

fn contributes(s: *const Semantics) bool {
    const r = s.role orelse return false;
    return switch (r) {
        .checkbox, .switch_, .radio, .tab => s.actions.activate == null,
        else => false,
    };
}

fn append_part(s: *Snapshot, g: *Gather, part: []const u8) void {
    std.debug.assert(g.start <= s.string_len);
    if (part.len == 0) return;
    const used = s.string_len - g.start;
    std.debug.assert(used <= label_bytes_max);
    const sep: []const u8 = if (used > 0) ", " else "";
    if (used + sep.len >= label_bytes_max) return;
    const room = label_bytes_max - used - sep.len;
    const take = utf8_prefix(part, room);
    if (s.string_len + sep.len + take.len > string_bytes) {
        s.dropped +|= 1;
        return;
    }
    @memcpy(s.strings[s.string_len..][0..sep.len], sep);
    s.string_len += @intCast(sep.len);
    @memcpy(s.strings[s.string_len..][0..take.len], take);
    s.string_len += @intCast(take.len);
}

fn put_string(s: *Snapshot, text: []const u8) Str {
    std.debug.assert(s.string_len <= string_bytes);
    if (text.len == 0) return .{};
    const take = utf8_prefix(text, label_bytes_max);
    std.debug.assert(take.len <= label_bytes_max);
    if (s.string_len + take.len > string_bytes) {
        s.dropped +|= 1;
        return .{};
    }
    const at = s.string_len;
    @memcpy(s.strings[at..][0..take.len], take);
    s.string_len += @intCast(take.len);
    return .{ .offset = @intCast(at), .len = @intCast(take.len) };
}

// The longest prefix of `text` within `max` bytes that does not split a UTF-8 sequence.
fn utf8_prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// Role and label alone match every "Delete" in a list: the row's own text (and the item key)
// tell "Delete" in "Invoice 42" from "Delete" in "Invoice 43".
fn identity_hash(role: Role, label: []const u8, around: u64, item: u64) u32 {
    std.debug.assert(role != .none);
    std.debug.assert(label.len <= label_bytes_max);
    var h = std.hash.Wyhash.init(@backingInt(role));
    h.update(label);
    h.update(std.mem.asBytes(&around));
    h.update(std.mem.asBytes(&item));
    return @truncate(h.final());
}

// Ancestors a control climbs for the text around it: its row, a card, rarely more.
const row_climb_max = 4;
// Nodes one ancestor's text hash may visit: a row, not a page.
const row_nodes_max = 64;
// An ancestor with more children is a list or a page, not the row: the climb stops there.
const row_children_max = 8;

// The text of the nearest ancestor holding any besides controls (a row's title beside its
// Delete button); 0 when none within row_climb_max levels or below a list.
fn row_text(w: *const Walk, depth: u32) u64 {
    std.debug.assert(depth <= max_depth + 1);
    var level: u32 = 0;
    var d = depth;
    while (d > 0 and level < row_climb_max) : (level += 1) {
        d -= 1;
        if (w.ancestors[d].children.len > row_children_max) break;
        var h = std.hash.Wyhash.init(0x726f77);
        var budget: u32 = row_nodes_max;
        if (text_of(w.ancestors[d], &h, &budget, 0)) return h.final() | 1;
    }
    std.debug.assert(level <= row_climb_max);
    return 0;
}

// Hashes the texts and labels below n, skipping controls and hidden subtrees. True if any.
fn text_of(n: *const Node, h: *std.hash.Wyhash, budget: *u32, depth: u32) bool {
    std.debug.assert(depth <= max_depth + 1);
    var any = false;
    for (n.children) |child| {
        if (budget.* == 0 or depth >= max_depth) return any;
        budget.* -= 1;
        const sem = child.ext().semantics;
        if (sem) |x| if (x.hidden) continue;
        if (is_control(child)) continue;
        if (child.kind == .text and child.text.len > 0) {
            h.update(child.text);
            any = true;
        }
        if (sem) |x| if (x.label.len > 0) {
            h.update(x.label);
            any = true;
        };
        if (text_of(child, h, budget, depth + 1)) any = true;
    }
    return any;
}

fn content_hash(s: *const Snapshot, e: *const Element) u32 {
    var h = std.hash.Wyhash.init(@backingInt(e.role));
    h.update(std.mem.asBytes(&@as(u16, @bitCast(e.flags))));
    h.update(std.mem.asBytes(&e.range));
    h.update(s.strings[e.label.offset..][0..e.label.len]);
    h.update(&.{0});
    h.update(s.strings[e.value.offset..][0..e.value.len]);
    h.update(&.{0});
    h.update(s.strings[e.hint.offset..][0..e.hint.len]);
    return @truncate(h.final());
}

// Elements an immediate-mode leaf writes for the targets inside it.
pub const Sink = struct {
    w: *Walk,
    ctx: Context,

    pub fn add(sink: *Sink, sem: *const Semantics, rect: BoundsF) void {
        std.debug.assert(sem.emit == null);
        std.debug.assert(rect.size.width >= 0 and rect.size.height >= 0);
        const r = [4]f32{ rect.origin.x, rect.origin.y, rect.size.width, rect.size.height };
        const vis = if (sink.w.clip()) |c| isect(c.rect, r) else r;
        const role = sem.role orelse if (sem.actions.activate != null) Role.button else Role.group;
        var stub = Node{ .kind = .leaf };
        var own = sem.*;
        own.actions = with_default_ctx(sem.actions, null);
        const actionable = own.actions.activate != null;
        const ctx = sink.ctx;
        _ = add_element(sink.w, &stub, &own, role, actionable, r, vis, ctx, ctx.scope);
    }

    // A row of a list the leaf scrolls itself. Its key (the row's own, never zero) scopes its
    // id, so the row keeps it while the list moves under it, and only what lies inside `view`,
    // the part of the leaf that shows rows, counts as visible.
    pub fn add_row(sink: *Sink, sem: *const Semantics, rect: BoundsF, view: BoundsF) void {
        std.debug.assert(sem.key != 0);
        std.debug.assert(sem.emit == null and sem.actions.activate == null);
        const r = [4]f32{ rect.origin.x, rect.origin.y, rect.size.width, rect.size.height };
        const shown = [4]f32{ view.origin.x, view.origin.y, view.size.width, view.size.height };
        const inside = isect(shown, r);
        const vis = if (sink.w.clip()) |c| isect(c.rect, inside) else inside;
        var counts: [role_count]u16 = @splat(0);
        const ctx = sink.ctx;
        const scope = Scope{ .hash = mix(ctx.scope.hash, sem.key), .counts = &counts };
        var stub = Node{ .kind = .leaf };
        _ = add_element(sink.w, &stub, sem, sem.role orelse .text, false, r, vis, ctx, scope);
    }
};

fn isect(a: [4]f32, c: [4]f32) [4]f32 {
    std.debug.assert(!std.math.isNan(a[0]) and !std.math.isNan(a[1]));
    std.debug.assert(c[2] >= 0 and c[3] >= 0);
    const x0 = @max(a[0], c[0]);
    const y0 = @max(a[1], c[1]);
    const x1 = @min(a[0] + a[2], c[0] + c[2]);
    const y1 = @min(a[1] + a[3], c[1] + c[3]);
    return .{ x0, y0, @max(0, x1 - x0), @max(0, y1 - y0) };
}

fn mix(a: u64, b: u64) u64 {
    var x = a ^ (b +% 0x9e3779b97f4a7c15 +% (a << 6) +% (a >> 2));
    x ^= x >> 33;
    x *%= 0xff51afd7ed558ccd;
    x ^= x >> 33;
    x *%= 0xc4ceb9fe1a85ec53;
    x ^= x >> 33;
    return x;
}

// Positive and non-zero: Android reserves -1 for the host view, the map 0 for an empty slot.
fn to_id(h: u64) u32 {
    const v: u32 = @truncate(h ^ (h >> 32));
    const id = v & 0x7fff_ffff;
    return if (id == 0) 1 else id;
}

// An action set with no ctx gets the box's click_ctx, else the run state, as a box's on_click
// does: zigui.on handlers expect one.
pub fn with_default_ctx(a: Actions, click_ctx: ?*anyopaque) Actions {
    var out = a;
    const any = a.activate != null or a.increment != null or a.decrement != null or
        a.dismiss != null or a.long_press != null;
    if (any and out.ctx == null) out.ctx = click_ctx;
    if (any and out.ctx == null) if (frame_ctx.active()) |fc| {
        out.ctx = fc.state;
    };
    std.debug.assert(out.activate == a.activate);
    std.debug.assert(!any or a.ctx == null or out.ctx == a.ctx);
    return out;
}

// A key from a control's own words (a button's label, a row's title), so its id stays its own
// when controls are inserted before it. Two controls with the same words in one scope still get
// distinct ids, in order.
pub fn key_of(text: []const u8) u64 {
    if (text.len == 0) return 0;
    const k = std.hash.Wyhash.hash(0x6b65, text) | 1;
    std.debug.assert(k != 0);
    return k;
}

// Whether builders attach semantics now: a frame of a collecting window is being built.
pub fn building() bool {
    if (comptime !enabled) return false;
    const fc = frame_ctx.active() orelse return false;
    return fc.semantics;
}

pub fn role_name(r: Role) []const u8 {
    return if (r == .switch_) "switch" else @tagName(r);
}

fn dump(st: *const State) void {
    const s = st.snapshot() orelse return;
    log.info("semantics dump begin: {d} elements, modal {d}, transient {}", .{
        s.count, if (s.modal == none) -1 else @as(i32, s.modal), s.transient,
    });
    for (s.elements[0..s.count], 0..) |*e, i| {
        var line: [DUMP_LINE_MAX]u8 = undefined;
        log.info("{s}", .{dump_line(&line, s, e, i)});
    }
    lint(st, s);
    log.info("semantics dump end", .{});
}

const DUMP_LINE_MAX = 512;
const DUMP_SECRET = "(secret)";

// One element as the dump writes it. A secret's value is never written, shown on screen or
// not: the log outlives the screen.
fn dump_line(buf: *[DUMP_LINE_MAX]u8, s: *const Snapshot, e: *const Element, i: usize) []const u8 {
    std.debug.assert(i < s.count);
    var lb: [96]u8 = undefined;
    var vb: [48]u8 = undefined;
    const held = s.string(e.value);
    const value = if (e.flags.sensitive and held.len > 0) DUMP_SECRET else held;
    const line = std.fmt.bufPrint(buf, "{{\"i\":{d},\"id\":{d},\"p\":{d},\"role\":\"{s}\"," ++
        "\"label\":\"{s}\",\"value\":\"{s}\",\"sel\":{},\"chk\":\"{s}\",\"dis\":{}," ++
        "\"x\":{d:.1},\"y\":{d:.1},\"w\":{d:.1},\"h\":{d:.1}," ++
        "\"vis\":{},\"act\":{},\"inert\":{},\"sens\":{},\"mask\":{}}}", .{
        i,                                                e.id,
        if (e.parent == none) -1 else @as(i32, e.parent), role_name(e.role),
        json(&lb, s.string(e.label)),                     json(&vb, value),
        e.flags.selected,                                 @tagName(e.flags.checked),
        e.flags.disabled,                                 e.rect[0],
        e.rect[1],                                        e.rect[2],
        e.rect[3],                                        e.visible(),
        e.action != none,                                 e.inert,
        e.flags.sensitive,                                e.flags.masked,
    }) catch "{}";
    std.debug.assert(line.len >= 2);
    return line;
}

// What a screen reader user would trip on: controls with no name, taps no element covers, ids
// that collided, elements past the caps.
fn lint(st: *const State, s: *const Snapshot) void {
    for (s.elements[0..s.count]) |*e| {
        if (e.action == none or s.actions[e.action].activate == null) continue;
        if (!activatable(e.role)) continue;
        if (e.label.len > 0 and !e.fallback_label) continue;
        const reads = if (e.fallback_label) " reads as " else "";
        log.warn("semantics lint: unlabeled {s} at {d:.0},{d:.0} {d:.0}x{d:.0}{s}{s}", .{
            role_name(e.role), e.rect[0], e.rect[1], e.rect[2], e.rect[3], reads, s.string(e.label),
        });
    }
    // Mid-transition a page's hit boxes and elements are not where they rest: no verdict.
    if (s.transient) return;
    if (st.paint) |pc| for (pc.hitboxes.items) |hb| {
        if (hb.on_click == null and hb.on_point == null) continue;
        if (covered(s, hb.x + hb.w / 2, hb.y + hb.h / 2)) continue;
        if (wraps_element(s, .{ hb.x, hb.y, hb.w, hb.h })) continue; // a container's swallow
        log.warn("semantics lint: tap target with no element at {d:.0},{d:.0} {d:.0}x{d:.0}", .{
            hb.x, hb.y, hb.w, hb.h,
        });
    };
    if (s.duplicates > 0) log.warn("semantics lint: {d} id collisions", .{s.duplicates});
    if (s.duplicate_keys > 0) {
        log.warn("semantics lint: {d} item keys used twice in one scope", .{s.duplicate_keys});
    }
    if (s.dropped > 0) log.warn("semantics lint: {d} over the caps", .{s.dropped});
}

// A control a screen reader can activate lies under the point: a scroll area's or a dialog's
// own actions do not count, they cover the whole screen.
fn covered(s: *const Snapshot, x: f32, y: f32) bool {
    std.debug.assert(!std.math.isNan(x) and !std.math.isNan(y));
    for (s.elements[0..s.count]) |*e| {
        if (!activatable(e.role)) continue;
        if (e.action == none and !tappable(e.role)) continue;
        const c = e.clip;
        if (x >= c[0] and x < c[0] + c[2] and y >= c[1] and y < c[1] + c[3]) return true;
    }
    return false;
}

fn wraps_element(s: *const Snapshot, r: [4]f32) bool {
    for (s.elements[0..s.count]) |*e| {
        const c = e.clip;
        if (c[2] <= 0 or c[3] <= 0) continue;
        if (c[0] >= r[0] and c[1] >= r[1] and c[0] + c[2] <= r[0] + r[2] and
            c[1] + c[3] <= r[1] + r[3]) return true;
    }
    return false;
}

fn json(buf: []u8, s: []const u8) []const u8 {
    std.debug.assert(buf.len > 0);
    const take = utf8_prefix(s, buf.len);
    const n = take.len;
    for (take, 0..) |c, i| buf[i] = switch (c) {
        '"', '\\' => '\'',
        '\n', '\r', '\t' => ' ',
        else => c,
    };
    return buf[0..n];
}

// Development overlay: outlines each element a region added and prints its role and label.
pub fn draw_overlay(
    st: *const State,
    b: *builder.RenderBuilder,
    from: u16,
) builder.RenderError!void {
    if (comptime !debug.tools) return;
    const s = st.snapshot() orelse return;
    const tint = color.Rgba.from_hex(0x30d158);
    const white = color.Rgba.from_hex(0xffffff);
    const sty = label_render.Style{ .font_size = 9, .weight = .medium, .color = white };
    for (s.elements[from..s.count]) |*e| {
        if (!e.visible()) continue;
        var q = primitives.Quad.init(e.clip[0], e.clip[1], e.clip[2], e.clip[3]);
        _ = q.set_border_color(tint).set_border_width(1);
        try b.append_quad(q);
        if (e.clip[2] < 30 or e.clip[3] < 11) continue;
        var buf: [72]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s} {s}", .{
            role_name(e.role), utf8_prefix(s.string(e.label), 48),
        }) catch continue;
        const m = label_render.measure(b, text, sty);
        var bg = primitives.Quad.init(e.clip[0], e.clip[1], @min(m.width + 4, e.clip[2]), 13);
        _ = bg.set_background(.{ .r = 0, .g = 0.35, .b = 0.12, .a = 0.85 });
        try b.append_quad(bg);
        _ = try label_render.render(b, e.clip[0] + 2, e.clip[1] + 1, text, sty);
    }
}

test "ids hash to positive non-zero values" {
    try std.testing.expect(to_id(0) != 0);
    try std.testing.expect(to_id(0xFFFF_FFFF_FFFF_FFFF) <= 0x7fff_ffff);
    try std.testing.expect(mix(1, 2) != mix(2, 1));
}

test "a utf-8 prefix never splits a sequence" {
    const s = "ab\xc3\xa9cd"; // e-acute
    try std.testing.expectEqualStrings("ab", utf8_prefix(s, 3));
    try std.testing.expectEqualStrings("ab\xc3\xa9", utf8_prefix(s, 4));
    try std.testing.expectEqualStrings(s, utf8_prefix(s, 10));
}

test "the id map finds what it holds and refuses a taken id" {
    const m = try std.testing.allocator.create(IdMap);
    defer std.testing.allocator.destroy(m);
    m.clear();
    try std.testing.expect(m.put(7, 1));
    try std.testing.expect(m.put(7 + map_slots, 2)); // same slot, probes on
    try std.testing.expect(!m.put(7, 3));
    try std.testing.expectEqual(@as(?u16, 1), m.get(7));
    try std.testing.expectEqual(@as(?u16, 2), m.get(7 + map_slots));
    try std.testing.expectEqual(@as(?u16, null), m.get(8));
}

const testing_layout = @import("testing.zig");

test {
    _ = @import("platform/ios/semantics_bridge.zig"); // its role table is pure: test it anywhere
    _ = @import("platform/android/semantics_bridge.zig"); // so are its records
}

const zigui = @import("root.zig");

const Tap = struct {
    hits: u32 = 0,
    fn hit(t: *Tap) void {
        t.hits += 1;
    }
    fn hit_ctx(ctx: ?*anyopaque) void {
        const t: *Tap = @ptrCast(@alignCast(ctx.?));
        t.hits += 1;
    }
};

// What a bridge does: hand back the identity it read with the id.
fn act(st: *State, id: u32, action: Action) bool {
    const e = st.find(id) orelse return false;
    return perform(st, id, action, e.identity);
}

fn id_index(s: *const Snapshot, label: []const u8) ?usize {
    for (s.elements[0..s.count], 0..) |*e, i| {
        if (std.mem.eql(u8, s.string(e.label), label)) return i;
    }
    return null;
}

fn id_of(s: *const Snapshot, label: []const u8) ?u32 {
    for (s.elements[0..s.count]) |*e| {
        if (std.mem.eql(u8, s.string(e.label), label)) return e.id;
    }
    return null;
}

fn expect_element(s: *const Snapshot, i: usize, role: Role, text: []const u8) !void {
    try std.testing.expect(i < s.count);
    const e = &s.elements[i];
    try std.testing.expectEqualStrings(role_name(role), role_name(e.role));
    try std.testing.expectEqualStrings(text, s.string(e.label));
}

test "a clickable row is one button labeled by its texts; loose text and headings stand alone" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const root = zigui.col(.{}, &.{
        zigui.text("History", .{ .heading = true }),
        zigui.row(.{ .on_click = zigui.on(Tap, Tap.hit), .click_ctx = &tap }, &.{
            zigui.icon(.trash, .{}),
            zigui.col(.{}, &.{ zigui.text("GET /users", .{}), zigui.text("200 OK", .{}) }),
        }),
        zigui.text("  ", .{}),
        zigui.text("3 requests", .{}),
    });
    try t.layout(root);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 3), s.count);
    try expect_element(s, 0, .heading, "History");
    try expect_element(s, 1, .button, "GET /users, 200 OK");
    try expect_element(s, 2, .text, "3 requests");
    try std.testing.expect(act(&t.semantics_state, s.elements[1].id, .activate));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
    try std.testing.expect(!act(&t.semantics_state, s.elements[0].id, .activate));
}

test "an icon-only button reads the icon's name and counts as unlabeled; a label wins" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const click = zigui.on(Tap, Tap.hit);
    const root = zigui.row(.{}, &.{
        zigui.col(.{ .on_click = click, .click_ctx = &tap }, &.{
            zigui.icon(.trash, .{ .size = 20 }),
        }),
        zigui.col(.{ .on_click = click, .click_ctx = &tap }, &.{
            zigui.icon(.trash, .{ .size = 20, .label = "Clear history" }),
        }),
    });
    try t.layout(root);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 2), s.count);
    try expect_element(s, 0, .button, "trash");
    try std.testing.expect(s.elements[0].fallback_label);
    try expect_element(s, 1, .button, "Clear history");
    try std.testing.expectEqual(@as(u16, 1), s.unlabeled);
}

test "a choice mark makes its card a selected radio; hidden drops a subtree; merge off splits" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const click = zigui.on(Tap, Tap.hit);
    const root = zigui.col(.{}, &.{
        zigui.row(.{ .on_click = click, .click_ctx = &tap }, &.{
            zigui.col(.{
                .width = 20,
                .height = 20,
                .semantics = &.{ .role = .radio, .flags = .{ .selected = true } },
            }, &.{}),
            zigui.text("Monthly", .{}),
            zigui.text("$9", .{}),
        }),
        zigui.col(.{ .semantics = &.{ .hidden = true } }, &.{zigui.text("decoration", .{})}),
        zigui.row(.{ .on_click = click, .click_ctx = &tap, .semantics = &.{ .merge = false } }, &.{
            zigui.text("Left", .{}),
            zigui.text("Right", .{}),
        }),
    });
    try t.layout(root);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try expect_element(s, 0, .radio, "Monthly, $9");
    try std.testing.expect(s.elements[0].flags.selected);
    try expect_element(s, 1, .button, "");
    try expect_element(s, 2, .text, "Left");
    try expect_element(s, 3, .text, "Right");
    try std.testing.expectEqual(@as(u16, 1), s.elements[2].parent);
    try std.testing.expectEqual(@as(u16, 4), s.count);
}

fn keyed_row(tap: *Tap, key: u64, label: []const u8) *Node {
    const click = zigui.on(Tap, Tap.hit);
    const cfg = node.Cfg{ .on_click = click, .click_ctx = tap, .semantics = &.{ .key = key } };
    return zigui.row(cfg, &.{zigui.text(label, .{})});
}

fn rows_view(tap: *Tap, first_label: []const u8, extra_row: bool) *Node {
    var kids: [4]*Node = undefined;
    var n: usize = 0;
    if (extra_row) {
        kids[n] = keyed_row(tap, 99, "New");
        n += 1;
    }
    kids[n] = keyed_row(tap, 1, first_label);
    kids[n + 1] = keyed_row(tap, 2, "Second");
    kids[n + 2] = zigui.text("footer", .{});
    return zigui.col(.{}, kids[0 .. n + 3]);
}

test "ids survive a rebuild, a label change, and a keyed row inserted above" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    try t.layout(rows_view(&tap, "First", false));
    _ = try t.collect_semantics();
    const a = t.semantics_state.snapshot().?;
    const first = a.elements[0].id;
    const second = a.elements[1].id;
    const footer = a.elements[2].id;

    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(&tap);
    try t.layout(rows_view(&tap, "First (edited)", false));
    const relabeled = try t.collect_semantics();
    const b = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(first, b.elements[0].id);
    try std.testing.expect(!relabeled.structure);
    try std.testing.expectEqual(@as(u8, 1), relabeled.changed_count);
    try std.testing.expectEqual(first, relabeled.changed[0]);

    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(&tap);
    try t.layout(rows_view(&tap, "First (edited)", true));
    const inserted = try t.collect_semantics();
    const c = t.semantics_state.snapshot().?;
    try std.testing.expect(inserted.structure);
    try std.testing.expectEqual(first, c.elements[1].id);
    try std.testing.expectEqual(second, c.elements[2].id);
    try std.testing.expectEqual(footer, c.elements[3].id); // unkeyed, but its ordinal held
    try std.testing.expect(c.elements[0].id != first);
}

test "a modal limits what is exposed; order_first reads a floating bar before the body" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    const body = zigui.col(.{}, &.{zigui.text("Body", .{})});
    const bar = zigui.col(.{ .semantics = &.{ .order_first = true } }, &.{
        zigui.text("Title", .{}),
    });
    const modal: Semantics = .{ .flags = .{ .modal = true }, .label = "Filters" };
    const sheet = zigui.col(.{ .semantics = &modal }, &.{
        zigui.text("Inside", .{}),
    });
    try t.layout(zigui.layers(&.{ body, bar, sheet }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try expect_element(s, 0, .text, "Title");
    try expect_element(s, 1, .text, "Body");
    try expect_element(s, 2, .dialog, "Filters");
    try std.testing.expectEqual(@as(u16, 2), s.exposed_start());
    try std.testing.expectEqual(@as(usize, 2), s.exposed().len);
}

test "a scroll exposes what is in view and a viewport beyond, and scrolls by page" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 300, 200);
    defer t.deinit();
    t.begin(null);
    var rows: [60]*Node = undefined;
    var names: [60][8]u8 = undefined;
    for (&rows, 0..) |*r, i| {
        const name = std.fmt.bufPrint(&names[i], "row {d}", .{i}) catch unreachable;
        r.* = zigui.col(.{ .height = 20 }, &.{zigui.text(name, .{})});
    }
    var st: node.ScrollState = .{ .y = 400 };
    try t.layout(zigui.scroll(&st, .{ .height = 200, .width = 300 }, zigui.col(.{}, &rows)));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try expect_element(s, 0, .scroll_area, "");
    // Rows 20..29 are in view at y 400..600; about one viewport (10 rows) each side is kept.
    try std.testing.expect(s.count >= 1 + 30 and s.count <= 1 + 32);
    var visible: u32 = 0;
    for (s.elements[1..s.count]) |*e| visible += @intFromBool(e.visible());
    try std.testing.expect(visible >= 10 and visible <= 11);
    const row_id = id_of(s, "row 25").?;
    try std.testing.expect(act(&t.semantics_state, row_id, .scroll_forward));
    try std.testing.expectEqual(@as(f32, 560), st.y);
    // The table describes the old offset now: nothing acts on it until the next frame.
    try std.testing.expect(!act(&t.semantics_state, row_id, .show));
    _ = try t.collect_semantics();
    // Rows left out above and below moved, row 25 kept its id; showing it scrolls back.
    try std.testing.expectEqual(row_id, id_of(t.semantics_state.snapshot().?, "row 25").?);
    try std.testing.expect(act(&t.semantics_state, row_id, .show));
    try std.testing.expectEqual(@as(f32, 500), st.y);
}

test "a row that clips its content is exposed out of view, what it cuts off is not" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 300, 200);
    defer t.deinit();
    t.begin(null);
    var rows: [60]*Node = undefined;
    var names: [60][2][8]u8 = undefined;
    for (&rows, &names, 0..) |*r, *name, i| {
        const in = std.fmt.bufPrint(&name[0], "in {d}", .{i}) catch unreachable;
        const cut = std.fmt.bufPrint(&name[1], "cut {d}", .{i}) catch unreachable;
        r.* = zigui.col(.{ .height = 20, .shrink = 0, .clip = true }, &.{
            zigui.col(.{ .height = 20, .shrink = 0 }, &.{zigui.text(in, .{})}),
            zigui.col(.{ .height = 20, .shrink = 0 }, &.{zigui.text(cut, .{})}),
        });
    }
    var st: node.ScrollState = .{ .y = 400 };
    try t.layout(zigui.scroll(&st, .{ .height = 200, .width = 300 }, zigui.col(.{}, &rows)));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    // Rows 20..29 are in view, and a viewport (10 rows) either side is kept.
    for ([_][]const u8{ "in 12", "in 25", "in 37" }) |name| {
        try std.testing.expect(id_of(s, name) != null);
    }
    for ([_][]const u8{ "in 5", "in 45", "cut 12", "cut 25", "cut 37" }) |name| {
        try std.testing.expectEqual(null, id_of(s, name));
    }
    try std.testing.expect(act(&t.semantics_state, id_of(s, "in 35").?, .show));
    // Row 35 ends at 720, and its text a little before.
    try std.testing.expect(st.y > 510 and st.y <= 520);
}

test "a scroll goes to an offset the platform came to, within its ends and once a frame" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 300, 200);
    defer t.deinit();
    t.begin(null);
    var st: node.ScrollState = .{ .y = 100, .vel = 30 };
    const tall = zigui.col(.{ .height = 1000 }, &.{zigui.text("a", .{})});
    try t.layout(zigui.scroll(&st, .{ .height = 200, .width = 300 }, tall));
    _ = try t.collect_semantics();
    const state = &t.semantics_state;
    const s = state.snapshot().?;
    const at = s.scroll_of(&s.elements[0]).?;
    try std.testing.expectEqual(Snapshot.Offset{ .at = 100, .max = 800, .across = false }, at);
    try std.testing.expect(s.scroll_of(&s.elements[1]) == null);
    scroll_to(state, s.elements[1].id, 50); // a text scrolls nothing
    try std.testing.expectEqual(@as(f32, 100), st.y);
    scroll_to(state, s.elements[0].id, 5000);
    try std.testing.expectEqual(@as(f32, 800), st.y);
    try std.testing.expectEqual(@as(f32, 0), st.vel);
    // The table describes the old offset until the next frame.
    scroll_to(state, s.elements[0].id, 0);
    try std.testing.expectEqual(@as(f32, 800), st.y);
}

test "a horizontal scroll pages across and shows a column left out of view" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 300, 200);
    defer t.deinit();
    t.begin(null);
    var cols: [30]*Node = undefined;
    var names: [30][8]u8 = undefined;
    for (&cols, 0..) |*c, i| {
        const name = std.fmt.bufPrint(&names[i], "col {d}", .{i}) catch unreachable;
        c.* = zigui.col(.{ .width = 50, .height = 40 }, &.{zigui.text(name, .{})});
    }
    var st: node.ScrollState = .{ .x = 0 };
    const opts: zigui.ScrollOpts = .{ .width = 300, .height = 40, .axis = .horizontal };
    try t.layout(zigui.scroll(&st, opts, zigui.row(.{}, &cols)));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try expect_element(s, 0, .scroll_area, "");
    const first = id_of(s, "col 1").?;
    try std.testing.expect(act(&t.semantics_state, first, .scroll_forward));
    try std.testing.expectEqual(@as(f32, 240), st.x); // 80% of the 300 wide viewport
    try std.testing.expectEqual(@as(f32, 0), st.y);
    _ = try t.collect_semantics();
    const col1 = id_of(t.semantics_state.snapshot().?, "col 1").?;
    try std.testing.expect(act(&t.semantics_state, col1, .show));
    try std.testing.expectEqual(@as(f32, 50), st.x); // col 1 at the viewport's left edge
}

test "builders attach nothing while the window is not collecting" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    t.fc.semantics = false;
    const plain = zigui.col(.{ .semantics = &.{ .label = "x" } }, &.{});
    const heading = zigui.text("H", .{ .heading = true });
    const glyph = zigui.icon(.trash, .{ .label = "Delete" });
    try std.testing.expect(plain.extra == null);
    try std.testing.expect(heading.extra == null or heading.ext().semantics == null);
    try std.testing.expect(glyph.extra == null);
    t.fc.semantics = true;
    const read = zigui.col(.{ .semantics = &.{ .label = "x" } }, &.{});
    try std.testing.expect(read.ext().semantics != null);
    try t.layout(zigui.col(.{}, &.{ plain, heading, glyph, read }));
}

test "the node stays the size the frame writes" {
    if (comptime !enabled) return error.SkipZigTest;
    comptime std.debug.assert(@sizeOf(Node) <= 336);
    comptime std.debug.assert(@sizeOf(Element) <= 96);
}

test "merge on a plain box makes a group; a labeled box below reads once; actions get the state" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const price: Semantics = .{ .label = "Price 9 dollars" };
    const up: Actions = .{ .increment = zigui.on(Tap, Tap.hit) };
    const step: Semantics = .{ .role = .slider, .actions = up };
    const root = zigui.col(.{}, &.{
        zigui.col(.{ .semantics = &.{ .merge = true } }, &.{
            zigui.text("Total", .{}),
            zigui.col(.{ .semantics = &price }, &.{zigui.text("$9", .{})}),
        }),
        zigui.col(.{ .width = 40, .height = 20, .semantics = &step }, &.{}),
    });
    try t.layout(root);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 2), s.count);
    try expect_element(s, 0, .group, "Total, Price 9 dollars");
    try std.testing.expect(act(&t.semantics_state, s.elements[1].id, .increment));
    try std.testing.expectEqual(@as(u32, 1), tap.hits); // ctx came from the run state
}

test "a clickable page holding controls is a tap catcher, not one button over everything" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const click = zigui.on(Tap, Tap.hit);
    const root = zigui.col(.{ .on_click = click, .click_ctx = &tap }, &.{
        zigui.text("Settings", .{}),
        zigui.row(.{ .on_click = click, .click_ctx = &tap }, &.{zigui.text("Wi-Fi", .{})}),
    });
    try t.layout(root);
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 2), s.count);
    try expect_element(s, 0, .text, "Settings");
    try expect_element(s, 1, .button, "Wi-Fi");
}

test "an element under an open modal does not act, as it takes no finger" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    const click = zigui.on(Tap, Tap.hit);
    const modal: Semantics = .{ .flags = .{ .modal = true }, .label = "Sheet" };
    try t.layout(zigui.layers(&.{
        zigui.row(.{ .on_click = click, .click_ctx = &tap }, &.{zigui.text("Behind", .{})}),
        zigui.col(.{ .semantics = &modal }, &.{
            zigui.row(.{ .on_click = click, .click_ctx = &tap }, &.{zigui.text("Inside", .{})}),
        }),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expect(!act(&t.semantics_state, id_of(s, "Behind").?, .activate));
    try std.testing.expectEqual(@as(u32, 0), tap.hits);
    try std.testing.expect(act(&t.semantics_state, id_of(s, "Inside").?, .activate));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
}

test "a button in a modal acts even when one with the same name sits behind the modal" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var behind: Tap = .{};
    var inside: Tap = .{};
    t.begin(&behind);
    const click = zigui.on(Tap, Tap.hit);
    const modal: Semantics = .{ .flags = .{ .modal = true }, .label = "Settings" };
    try t.layout(zigui.layers(&.{
        zigui.row(.{ .on_click = click, .click_ctx = &behind }, &.{zigui.text("Search", .{})}),
        zigui.col(.{ .semantics = &modal }, &.{
            zigui.row(.{ .on_click = click, .click_ctx = &inside }, &.{zigui.text("Search", .{})}),
        }),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    const shown = for (s.exposed()) |*e| {
        if (e.role == .button and std.mem.eql(u8, s.string(e.label), "Search")) break e;
    } else return error.TestUnexpectedResult;
    // The one behind can't be reached, so it is no twin to be confused with.
    try std.testing.expect(perform(&t.semantics_state, shown.id, .activate, shown.identity));
    try std.testing.expectEqual(@as(u32, 1), inside.hits);
    try std.testing.expectEqual(@as(u32, 0), behind.hits);
}

fn two_buttons(tap: *Tap, with_delete: bool) *Node {
    const click = zigui.on(Tap, Tap.hit);
    const cfg = node.Cfg{ .on_click = click, .click_ctx = tap };
    const cancel = zigui.row(cfg, &.{zigui.text("Cancel", .{})});
    if (!with_delete) return zigui.col(.{}, &.{cancel});
    const delete = zigui.row(cfg, &.{zigui.text("Delete", .{})});
    return zigui.col(.{}, &.{ delete, cancel });
}

test "a held id that moved onto another control is refused" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    try t.layout(two_buttons(&tap, false));
    _ = try t.collect_semantics();
    const cancel = t.semantics_state.snapshot().?.elements[0];
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(&tap);
    try t.layout(two_buttons(&tap, true));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    // Unkeyed: "Delete" took the id "Cancel" had. The identity the reader holds says Cancel.
    try std.testing.expectEqual(cancel.id, id_of(s, "Delete").?);
    try std.testing.expect(!perform(&t.semantics_state, cancel.id, .activate, cancel.identity));
    try std.testing.expectEqual(@as(u32, 0), tap.hits);
}

const Invoice = struct {
    number: u64,
    deleted: u32 = 0,
    fn delete(ctx: ?*anyopaque) void {
        const inv: *Invoice = @ptrCast(@alignCast(ctx.?));
        inv.deleted += 1;
    }
};

fn invoice_row(inv: *Invoice, title: []const u8, keyed: bool) *Node {
    const row_key: Semantics = .{ .key = inv.number };
    const delete_cfg = node.Cfg{ .on_click = Invoice.delete, .click_ctx = inv };
    return zigui.row(.{ .semantics = if (keyed) &row_key else null }, &.{
        zigui.text(title, .{}),
        zigui.col(delete_cfg, &.{zigui.text("Delete", .{})}),
    });
}

fn invoices(list: []Invoice, titles: []const []const u8, keyed: bool) *Node {
    var rows: [4]*Node = undefined;
    for (list, titles, 0..) |*inv, title, i| rows[i] = invoice_row(inv, title, keyed);
    return zigui.col(.{}, rows[0..list.len]);
}

fn held_delete_after_insert(keyed: bool) !struct { acted: bool, a: u32, n: u32 } {
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var all = [_]Invoice{ .{ .number = 41 }, .{ .number = 42 }, .{ .number = 43 } };
    const titles = [_][]const u8{ "Invoice 41", "Invoice 42", "Invoice 43" };
    t.begin(null);
    try t.layout(invoices(all[1..3], titles[1..3], keyed)); // A = 42, B = 43
    _ = try t.collect_semantics();
    // A's Delete (the first one), as a reader holds it: id and identity.
    const first = t.semantics_state.snapshot().?;
    const held = first.elements[id_index(first, "Delete").?];
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(null);
    try t.layout(invoices(all[0..3], titles[0..3], keyed)); // N = 41 inserted on top
    _ = try t.collect_semantics();
    const acted = perform(&t.semantics_state, held.id, .activate, held.identity);
    return .{ .acted = acted, .a = all[1].deleted, .n = all[0].deleted };
}

test "a held Delete is refused after a row with its own Delete is inserted above" {
    if (comptime !enabled) return error.SkipZigTest;
    const r = try held_delete_after_insert(false);
    try std.testing.expect(!r.acted); // the id moved to N's Delete; its row text differs
    try std.testing.expectEqual(@as(u32, 0), r.n);
    try std.testing.expectEqual(@as(u32, 0), r.a);
}

test "a held Delete in a row keyed by its item still deletes that item after an insert" {
    if (comptime !enabled) return error.SkipZigTest;
    const r = try held_delete_after_insert(true);
    try std.testing.expect(r.acted);
    try std.testing.expectEqual(@as(u32, 1), r.a);
    try std.testing.expectEqual(@as(u32, 0), r.n);
}

const Request = struct {
    id: u64,
    opened: u32 = 0,
    fn open(ctx: ?*anyopaque) void {
        const r: *Request = @ptrCast(@alignCast(ctx.?));
        r.opened += 1;
    }
};

const RowKeys = enum { position, item };

// Rows all titled "New Request", keyed as a virtual_list keys them by default (position) or by
// the request's id; `wide` puts each row's Open among more than eight children.
fn requests(list: []Request, keys: RowKeys, wide: bool) *Node {
    var rows: [4]*Node = undefined;
    var keyed: [4]Semantics = undefined;
    for (list, 0..) |*req, i| {
        keyed[i] = switch (keys) {
            .position => .{ .key = @as(u64, i) + 1, .key_derived = true },
            .item => .{ .key = req.id },
        };
        const sem = &keyed[i]; // copied into the arena by the row builder
        const open = node.Cfg{ .on_click = Request.open, .click_ctx = req };
        if (wide) {
            var kids: [10]*Node = undefined;
            kids[0] = zigui.text("New Request", .{});
            for (kids[1..9]) |*k| k.* = zigui.col(.{ .width = 1 }, &.{});
            kids[9] = zigui.col(open, &.{zigui.text("Open", .{})});
            rows[i] = zigui.row(.{ .semantics = sem }, &kids);
        } else {
            var cfg = open;
            cfg.semantics = sem;
            rows[i] = zigui.row(cfg, &.{zigui.text("New Request", .{})});
        }
    }
    return zigui.col(.{}, rows[0..list.len]);
}

// Holds the action of the first row's control, inserts a row above, acts on what it holds.
const Outcome = struct { acted: bool, held_row: u32, new_row: u32 };

fn held_after_insert(keys: RowKeys, wide: bool) !Outcome {
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var all = [_]Request{ .{ .id = 6 }, .{ .id = 7 }, .{ .id = 8 } };
    t.begin(null);
    try t.layout(requests(all[1..3], keys, wide));
    _ = try t.collect_semantics();
    const first = t.semantics_state.snapshot().?;
    const label = if (wide) "Open" else "New Request";
    const held = first.elements[id_index(first, label).?];
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(null);
    try t.layout(requests(all[0..3], keys, wide));
    _ = try t.collect_semantics();
    const acted = perform(&t.semantics_state, held.id, .activate, held.identity);
    return .{ .acted = acted, .held_row = all[1].opened, .new_row = all[0].opened };
}

test "identical rows keyed by position: a held action after an insert is refused" {
    if (comptime !enabled) return error.SkipZigTest;
    const r = try held_after_insert(.position, false);
    try std.testing.expect(!r.acted);
    try std.testing.expectEqual(@as(u32, 0), r.new_row);
    try std.testing.expectEqual(@as(u32, 0), r.held_row);
}

test "a control in a row of more than eight children: a held action after an insert is refused" {
    if (comptime !enabled) return error.SkipZigTest;
    const r = try held_after_insert(.position, true);
    try std.testing.expect(!r.acted);
    try std.testing.expectEqual(@as(u32, 0), r.new_row);
    try std.testing.expectEqual(@as(u32, 0), r.held_row);
}

test "identical rows keyed by their item: a held action still opens that item" {
    if (comptime !enabled) return error.SkipZigTest;
    const narrow = try held_after_insert(.item, false);
    try std.testing.expect(narrow.acted);
    try std.testing.expectEqual(@as(u32, 1), narrow.held_row);
    try std.testing.expectEqual(@as(u32, 0), narrow.new_row);
    const wide = try held_after_insert(.item, true);
    try std.testing.expect(wide.acted);
    try std.testing.expectEqual(@as(u32, 1), wide.held_row);
    try std.testing.expectEqual(@as(u32, 0), wide.new_row);
}

test "an item key used twice in one scope is counted for the lint" {
    if (comptime !enabled or builtin.mode != .debug) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var same = [_]Request{ .{ .id = 9 }, .{ .id = 9 } };
    t.begin(null);
    try t.layout(requests(&same, .item, false));
    _ = try t.collect_semantics();
    try std.testing.expectEqual(@as(u16, 1), t.semantics_state.snapshot().?.duplicate_keys);
}

fn kit_buttons(with_delete: bool) *Node {
    const cancel = zigui.button("Cancel", .{});
    if (!with_delete) return zigui.row(.{}, &.{cancel});
    return zigui.row(.{}, &.{ zigui.button("Delete", .{}), cancel });
}

test "a kit button keyed by its label keeps its id when another is inserted before it" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    try t.layout(kit_buttons(false));
    _ = try t.collect_semantics();
    const cancel = id_of(t.semantics_state.snapshot().?, "Cancel").?;
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(null);
    try t.layout(kit_buttons(true));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(cancel, id_of(s, "Cancel").?);
    try std.testing.expect(id_of(s, "Delete").? != cancel);
}

fn tiles(with_new: bool) *Node {
    const ad = zigui.adaptive;
    const click = zigui.on(Tap, Tap.hit);
    var kids: [3]*Node = undefined;
    var n: usize = 0;
    if (with_new) {
        kids[n] = ad.list_tile(.{ .title = "Invoice", .key = 41, .on_click = click });
        n += 1;
    }
    kids[n] = ad.list_tile(.{ .title = "Invoice", .key = 42, .on_click = click });
    kids[n + 1] = ad.list_tile(.{ .title = "Invoice", .key = 43, .on_click = click });
    return zigui.col(.{}, kids[0 .. n + 2]);
}

test "list tiles with one title, keyed by their record, keep their ids across an insert" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    try t.layout(tiles(false));
    _ = try t.collect_semantics();
    const before = t.semantics_state.snapshot().?.elements[0];
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(&tap);
    try t.layout(tiles(true));
    _ = try t.collect_semantics();
    const after = t.semantics_state.find(before.id).?;
    try std.testing.expectEqual(before.identity, after.identity);
    try std.testing.expect(perform(&t.semantics_state, before.id, .activate, before.identity));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
    try std.testing.expect(t.semantics_state.snapshot().?.elements[0].id != before.id);
}

test "a focus ring follows the element's corners and stays inside the region" {
    var e = Element{
        .rect = .{ 10, 20, 100, 40 },
        .clip = .{ 10, 20, 100, 40 },
        .id = 1,
        .hash = 0,
        .identity = 0,
        .parent = none,
        .role = .button,
        .depth = 0,
        .flags = .{},
        .radius = 8,
    };
    const r = ring_rect(&e, .{ 0, 0, 400, 400 }).?;
    try std.testing.expectEqual(@as(f32, 8.5), r[0]);
    try std.testing.expectEqual(@as(f32, 103), r[2]);
    try std.testing.expectEqual(@as(f32, 9.5), r[4]);
    e.clip = .{ 0, 0, 400, 50 }; // flush with the region's edges
    const edge = ring_rect(&e, .{ 0, 0, 400, 400 }).?;
    try std.testing.expectEqual(@as(f32, 0), edge[0]);
    try std.testing.expectEqual(@as(f32, 400), edge[2]);
    e.radius = 0; // a square element: the ring still rounds a little
    try std.testing.expectEqual(@as(f32, 5.5), ring_rect(&e, .{ 0, 0, 400, 400 }).?[4]);
    e.radius = 100; // a pill: the radius stops at half the height
    try std.testing.expectEqual(@as(f32, 25.75), ring_rect(&e, .{ 0, 0, 400, 400 }).?[4]);
    e.clip = .{ 10, 20, 0, 0 }; // scrolled off
    try std.testing.expectEqual(@as(?[5]f32, null), ring_rect(&e, .{ 0, 0, 400, 400 }));
}

test "a material app bar tells screen readers its back arrow, title and actions" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    const Hit = struct {
        var hits: u32 = 0;
        fn hit(_: ?*anyopaque) void {
            hits += 1;
        }
    };
    var tap: Tap = .{};
    t.begin(&tap);
    try t.layout(zigui.col(.{}, &.{zigui.material.app_bar("Inbox", .{
        .show_back = true, // no back_label: the platform's word
        .subtitle = "3 new",
        .actions = &.{.{ .icon = .trash, .on_click = Hit.hit, .label = "Delete" }},
    })}));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 4), s.count);
    try expect_element(s, 0, .button, "Back");
    try std.testing.expect(!s.elements[0].fallback_label);
    try expect_element(s, 1, .heading, "Inbox");
    try expect_element(s, 2, .text, "3 new");
    try expect_element(s, 3, .button, "Delete");
    try std.testing.expect(s.elements[3].rect[0] > s.elements[1].rect[0]);
    try std.testing.expect(act(&t.semantics_state, s.elements[3].id, .activate));
    try std.testing.expectEqual(@as(u32, 1), Hit.hits);
}

fn screen_page(key: u64, title: []const u8) *Node {
    const sem: Semantics = .{ .screen = true, .key = key, .key_derived = true };
    return zigui.col(.{ .semantics = &sem }, &.{zigui.text(title, .{})});
}

test "a page marked as a screen tells a push from a change on the same screen" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    try t.layout(screen_page(1, "Collections"));
    _ = try t.collect_semantics();
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(null);
    try t.layout(screen_page(1, "Collections (2)"));
    try std.testing.expect(!(try t.collect_semantics()).screen);
    _ = t.arena.reset(.retain_capacity);
    t.rects = .empty;
    t.eng.clear();
    t.begin(null);
    try t.layout(screen_page(2, "Request"));
    try std.testing.expect((try t.collect_semantics()).screen);
}

test "a range that is not a number throughout is not finite" {
    var e = std.mem.zeroes(Element);
    e.id = 1;
    e.has_range = true;
    e.range = .{ 0, 1, 0.4 };
    try std.testing.expect(e.finite_range());
    e.range[2] = std.math.nan(f32);
    try std.testing.expect(!e.finite_range());
    e.has_range = false;
    try std.testing.expect(!e.finite_range());
}

const nav_bar_kit = @import("cupertino/nav_bar.zig");
const types_for_tests = @import("window/types.zig");
const test_theme = types_for_tests.Theme.default_dark();

fn nav_options(back: []const u8, scroll: ?*node.ScrollState) nav_bar_kit.Options {
    const actions = [_]nav_bar_kit.Action{
        .{ .icon = .search, .label = "Search", .on_click = Tap.hit_ctx },
        .{ .icon = .plus, .on_click = Tap.hit_ctx },
    };
    return .{
        .title = "Requests",
        .style = .large,
        .scroll = scroll,
        .on_back = Tap.hit_ctx,
        .back_label = back,
        .actions = &actions,
        .theme = &test_theme,
    };
}

test "the cupertino bar's geometry: back at the edge, actions sharing a capsule, the title row" {
    const g = nav_bar_kit.geometry(0, 402, 62, nav_options("", null));
    try std.testing.expectEqualSlices(f32, &.{ 16, 62, 44, 44 }, &g.back.?);
    // Two actions: a 100 pt capsule (23 + 54 + 23) ending 16 pt from the edge, a slot each.
    try std.testing.expectEqual(@as(u8, 2), g.slot_count);
    try std.testing.expectEqualSlices(f32, &.{ 286, 62, 50, 44 }, &g.slots[0]);
    try std.testing.expectEqualSlices(f32, &.{ 336, 62, 50, 44 }, &g.slots[1]);
    try std.testing.expectEqualSlices(f32, &.{ 16, 106, 370, 52 }, &g.title.?);
    // Scrolled past its row, the title is the inline one, between the back and the capsule.
    var sc: node.ScrollState = .{ .y = 100 };
    const inline_g = nav_bar_kit.geometry(0, 402, 62, nav_options("", &sc));
    try std.testing.expectEqualSlices(f32, &.{ 72, 62, 202, 44 }, &inline_g.title.?);
}

const BarProbe = struct {
    opts: nav_bar_kit.Options,
    fn measure(b: *builder.RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        _ = ctx;
        return geometry.SizeF.init(0, 0);
    }
    fn draw(b: *builder.RenderBuilder, ctx: *anyopaque, r: BoundsF) builder.RenderError!void {
        _ = b;
        _ = ctx;
        _ = r;
    }
    fn emit(ctx: *anyopaque, r: BoundsF, sink: *Sink) void {
        const self: *BarProbe = @ptrCast(@alignCast(ctx));
        _ = r;
        nav_bar_kit.emit_at(sink, nav_bar_kit.geometry(0, 402, 62, self.opts), self.opts, null);
    }
};

// A leaf that draws and scrolls four rows of 50 itself, all with the same words, leaving out
// the first once it is a view away.
const RowsProbe = struct {
    y: f32 = 0,
    fn measure(b: *builder.RenderBuilder, ctx: *anyopaque) geometry.SizeF {
        _ = b;
        _ = ctx;
        return geometry.SizeF.init(200, 100);
    }
    fn draw(b: *builder.RenderBuilder, ctx: *anyopaque, r: BoundsF) builder.RenderError!void {
        _ = b;
        _ = ctx;
        _ = r;
    }
    fn emit(ctx: *anyopaque, r: BoundsF, sink: *Sink) void {
        const self: *RowsProbe = @ptrCast(@alignCast(ctx));
        const first: usize = if (self.y >= 100) 1 else 0;
        for (first..4) |i| {
            const top = r.origin.y + @as(f32, @floatFromInt(i)) * 50 - self.y;
            const row = BoundsF.init(r.origin.x, top, r.size.width, 50);
            sink.add_row(&.{ .role = .text, .label = "}", .key = i + 1 }, row, r);
        }
    }
    fn page(self: *RowsProbe) *Node {
        const fc = frame_ctx.active().?;
        const leaf = node.leaf(fc.arena, measure, draw, self);
        return node.with_semantics(fc.arena, leaf, &.{
            .role = .scroll_area,
            .scroll = .{ .y = &self.y, .max = 100 },
            .emit = emit,
        });
    }
};

test "a leaf scrolls its own rows: each keeps its id, one outside the view is scrolled in" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 200, 100);
    defer t.deinit();
    var probe: RowsProbe = .{};
    t.begin(null);
    try t.layout(probe.page());
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    var s = st.snapshot().?;
    try std.testing.expectEqual(@as(u16, 5), s.count);
    try std.testing.expect(s.elements[0].role == .scroll_area);
    var ids: [4]u32 = undefined;
    for (s.elements[1..5], 0..) |e, i| {
        ids[i] = e.id;
        try std.testing.expectEqual(@as(u16, 0), e.parent);
        try std.testing.expectEqual(i < 2, e.visible());
        for (s.elements[1 .. 1 + i]) |before| {
            try std.testing.expect(before.id != e.id);
            try std.testing.expect(before.identity != e.identity);
        }
    }
    try std.testing.expect(perform(st, ids[3], .show, s.elements[4].identity));
    try std.testing.expectEqual(@as(f32, 100), probe.y);
    t.begin(null);
    try t.layout(probe.page());
    _ = try t.collect_semantics();
    s = st.snapshot().?;
    try std.testing.expectEqual(@as(u16, 4), s.count);
    try std.testing.expectEqual(ids[3], s.elements[3].id);
    try std.testing.expect(s.elements[3].visible());
    try std.testing.expect(!s.elements[1].visible());
    try std.testing.expect(perform(st, s.elements[0].id, .scroll_backward, s.elements[0].identity));
    try std.testing.expectEqual(@as(f32, 20), probe.y);
}

fn bar_page(probe: *BarProbe) *Node {
    const fc = frame_ctx.active().?;
    const leaf = node.leaf(fc.arena, BarProbe.measure, BarProbe.draw, probe);
    const bar = node.with_semantics(fc.arena, leaf, &.{ .emit = BarProbe.emit, .order_first = true });
    return zigui.layers(&.{ zigui.col(.{}, &.{zigui.text("Body", .{})}), bar });
}

test "the cupertino bar reads back, title, actions, before the page, at its geometry" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 402, 874);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    var probe = BarProbe{ .opts = nav_options("", null) };
    probe.opts.ctx = &tap;
    try t.layout(bar_page(&probe));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try expect_element(s, 0, .button, "Back"); // unnamed: "Back"
    try std.testing.expectEqualSlices(f32, &.{ 16, 62, 44, 44 }, &s.elements[0].rect);
    try expect_element(s, 1, .heading, "Requests");
    try expect_element(s, 2, .button, "Search");
    try expect_element(s, 3, .button, "plus"); // an unlabeled action reads its icon
    try std.testing.expect(s.elements[3].fallback_label);
    try std.testing.expectEqualSlices(f32, &.{ 336, 62, 50, 44 }, &s.elements[3].rect);
    try expect_element(s, 4, .text, "Body"); // the page after its bar
    try std.testing.expect(act(&t.semantics_state, s.elements[0].id, .activate));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
}

test "a named back button reads its name; the real bar is read first and emits" {
    if (comptime !enabled) return error.SkipZigTest;
    try std.testing.expectEqualStrings("Close", nav_bar_kit.back_words(nav_options("Close", null)));
    try std.testing.expectEqualStrings("Back", nav_bar_kit.back_words(nav_options("", null)));
    var t = testing_layout.Layout.init(std.testing.allocator, 402, 874);
    defer t.deinit();
    t.begin(null);
    const bar = zigui.cupertino.nav_bar("Requests", .{ .show_back = true });
    const sem = bar.ext().semantics.?;
    try std.testing.expect(sem.order_first);
    try std.testing.expect(sem.emit != null);
    try t.layout(bar);
}

const StepCount = struct {
    up: u32 = 0,
    down: u32 = 0,
    ends: u32 = 0,
    fn inc(s: *StepCount) void {
        s.up += 1;
    }
    fn dec(s: *StepCount) void {
        s.down += 1;
    }
    fn end(s: *StepCount) void {
        s.ends += 1;
    }
};

test "a stepper is one adjustable value: a swipe steps once and ends the press" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var steps: StepCount = .{};
    t.begin(&steps);
    var st: zigui.cupertino.StepperState = .{};
    const frame = struct { time: f64 = 0 }{};
    try t.layout(zigui.cupertino.stepper(frame, .{
        .state = &st,
        .can_dec = false,
        .on_dec = zigui.on(StepCount, StepCount.dec),
        .on_inc = zigui.on(StepCount, StepCount.inc),
        .on_end = zigui.on(StepCount, StepCount.end),
        .label = "Request timeout",
        .value = "30s",
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 1), s.count);
    try expect_element(s, 0, .slider, "Request timeout");
    try std.testing.expectEqualStrings("30s", s.string(s.elements[0].value));
    try std.testing.expect(act(&t.semantics_state, s.elements[0].id, .increment));
    try std.testing.expectEqual(@as(u32, 1), steps.up);
    try std.testing.expectEqual(@as(u32, 1), steps.ends);
    // At its limit a side does nothing, as a finger's press there.
    _ = act(&t.semantics_state, s.elements[0].id, .decrement);
    try std.testing.expectEqual(@as(u32, 0), steps.down);
}

test "a cupertino switch row is one switch named by its title, flipped by activation" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    var pc: paint.PaintContext = undefined; // the switch reads the clock and sets animating
    pc.now_s = 0;
    pc.animating = false;
    t.fc.paint = &pc;
    var sw: zigui.cupertino.SwitchState = .{};
    try t.layout(zigui.cupertino.list_tile(.{
        .title = "Wi-Fi",
        .switch_state = &sw,
        .switch_on = true,
        .on_click = zigui.on(Tap, Tap.hit),
        .ctx = &tap,
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 1), s.count);
    try expect_element(s, 0, .switch_, "Wi-Fi");
    try std.testing.expect(s.elements[0].flags.checked == .on);
    try std.testing.expect(act(&t.semantics_state, s.elements[0].id, .activate));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
}

const Moved = struct {
    to: f32 = -1,
    fn change(ctx: ?*anyopaque, index: usize, value: f32) void {
        const m: *Moved = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(index == 0);
        m.to = value;
    }
};

test "kit leaves: a slider's range and label, marks' state, progress, badge and avatar" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 600);
    defer t.deinit();
    var tap: Tap = .{};
    var moved: Moved = .{};
    t.begin(&tap);
    var ss: @import("kit/slider.zig").SliderState = .{};
    const hit = zigui.on(Tap, Tap.hit);
    try t.layout(zigui.col(.{}, &.{
        zigui.slider(&.{0.4}, &ss, .{ .label = "Volume", .on_change = Moved.change, .ctx = &moved }),
        zigui.checkbox(true, "Subscribe", .{ .on_change = hit, .ctx = &tap }),
        zigui.radio(false, "Monthly", .{ .on_change = hit, .ctx = &tap }),
        zigui.toggle(false, "Wi-Fi", .{ .on_change = hit, .ctx = &tap }),
        zigui.progress(0.6, 8),
        zigui.progress_indeterminate(8),
        zigui.badge("Beta", .default),
        zigui.avatar("RZ", 32),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 8), s.count);
    try expect_element(s, 0, .slider, "Volume");
    try std.testing.expect(s.elements[0].finite_range());
    try std.testing.expectEqual(@as(f32, 0.4), s.elements[0].range[2]);
    try std.testing.expect(act(&t.semantics_state, s.elements[0].id, .increment));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), moved.to, 1e-6);
    try expect_element(s, 1, .checkbox, "Subscribe");
    try std.testing.expect(s.elements[1].flags.checked == .on);
    try expect_element(s, 2, .radio, "Monthly");
    try std.testing.expect(s.elements[2].flags.checked == .off and !s.elements[2].flags.selected);
    try expect_element(s, 3, .switch_, "Wi-Fi");
    try std.testing.expect(act(&t.semantics_state, s.elements[3].id, .activate));
    try std.testing.expectEqual(@as(u32, 1), tap.hits);
    try expect_element(s, 4, .progress, "");
    try std.testing.expectEqual(@as(f32, 0.6), s.elements[4].range[2]);
    try std.testing.expect(!s.elements[4].flags.busy);
    try std.testing.expect(s.elements[5].flags.busy);
    try expect_element(s, 6, .text, "Beta");
    try expect_element(s, 7, .image, "RZ");
}

test "the dump never writes a secret's value, shown on screen or not, and still writes others" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 600);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    var shown: zigui.TextField = .{};
    var plain: zigui.TextField = .{};
    const typed = "QEDJ S5W9 SSER";
    @memcpy(shown.buf[0..typed.len], typed);
    shown.len = typed.len;
    @memcpy(plain.buf[0..typed.len], typed);
    plain.len = typed.len;
    var empty: zigui.TextField = .{};
    try t.layout(zigui.col(.{}, &.{
        zigui.text_input(&shown, .{ .placeholder = "Phrase", .kind = .password, .reveal = true }),
        zigui.text_input(&empty, .{ .placeholder = "Phrase", .kind = .password, .reveal = true }),
        zigui.text_input(&plain, .{ .placeholder = "Name" }),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 3), s.count);
    try std.testing.expectEqualStrings(typed, s.string(s.elements[0].value));
    var buf: [DUMP_LINE_MAX]u8 = undefined;
    const secret = dump_line(&buf, s, &s.elements[0], 0);
    try std.testing.expect(std.mem.indexOf(u8, secret, "QEDJ") == null);
    try std.testing.expect(std.mem.indexOf(u8, secret, "\"value\":\"(secret)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, secret, "\"label\":\"Phrase\"") != null);
    const none_typed = dump_line(&buf, s, &s.elements[1], 1);
    try std.testing.expect(std.mem.indexOf(u8, none_typed, "\"value\":\"\"") != null);
    const open = dump_line(&buf, s, &s.elements[2], 2);
    try std.testing.expect(std.mem.indexOf(u8, open, "\"value\":\"QEDJ S5W9 SSER\"") != null);
}

test "a password field is sensitive, masked while its dots are drawn, and the dump says both" {
    if (comptime !enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 600);
    defer t.deinit();
    var tap: Tap = .{};
    t.begin(&tap);
    var hidden: zigui.TextField = .{};
    var shown: zigui.TextField = .{};
    var plain: zigui.TextField = .{};
    const typed = "QEDJ S5W9";
    for ([_]*zigui.TextField{ &hidden, &shown, &plain }) |field| {
        @memcpy(field.buf[0..typed.len], typed);
        field.len = typed.len;
    }
    try t.layout(zigui.col(.{}, &.{
        zigui.text_input(&hidden, .{ .placeholder = "Password", .kind = .password }),
        zigui.text_input(&shown, .{ .placeholder = "Phrase", .kind = .password, .reveal = true }),
        zigui.text_input(&plain, .{ .placeholder = "Name" }),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(@as(u16, 3), s.count);
    const want = [3][2]bool{ .{ true, true }, .{ true, false }, .{ false, false } };
    var buf: [DUMP_LINE_MAX]u8 = undefined;
    for (want, 0..) |w, i| {
        const e = &s.elements[i];
        try std.testing.expectEqual(w[0], e.flags.sensitive);
        try std.testing.expectEqual(w[1], e.flags.masked);
        const line = dump_line(&buf, s, e, i);
        const sens = if (w[0]) "\"sens\":true" else "\"sens\":false";
        const mask = if (w[1]) "\"mask\":true" else "\"mask\":false";
        try std.testing.expect(std.mem.indexOf(u8, line, sens) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, mask) != null);
    }
    // Masked, nothing of it is in the tree; shown, its value is there for a screen reader.
    try std.testing.expectEqualStrings("", s.string(s.elements[0].value));
    try std.testing.expectEqualStrings(typed, s.string(s.elements[1].value));
}

test "a press script's {type} step is found at its position only" {
    const script = "Orders|{type}|Send";
    try std.testing.expect(!is_type_step(script, 0));
    try std.testing.expect(is_type_step(script, 7));
    try std.testing.expect(!is_type_step(script, 14));
    try std.testing.expect(is_type_step("{type}", 0));
    try std.testing.expect(!is_type_step("{type}x|Send", 0));
}
