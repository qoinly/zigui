// The screen reader's side of an app in a page. The host shows the tree as elements over the
// canvas, once the user asks for it: a page is not told whether a screen reader runs.

const std = @import("std");
const semantics = @import("../../semantics.zig");
const host = @import("host.zig");

const State = semantics.State;
const Snapshot = semantics.Snapshot;
const Element = semantics.Element;
const Action = semantics.Action;

const none = std.math.maxInt(u16);

// There is one window.
var g_state: ?*State = null;
var g_is_on = false;
var g_shown_hash: u64 = 0;
var g_shown_s: f64 = 0;
var g_is_due = false;
var g_screen: host.Screen = .same;
var g_focus: u32 = 0;

pub fn attach(st: *State) void {
    std.debug.assert(st.paint != null);
    std.debug.assert(g_state == null);
    g_state = st;
    g_is_due = true;
    semantics.set_signal(st, g_is_on);
}

pub fn detach(st: *State) void {
    std.debug.assert(g_state == st);
    g_state = null;
    g_is_on = false;
}

pub fn publish(st: *State, change: *const semantics.Change) void {
    std.debug.assert(g_state == st);
    std.debug.assert(change.any());
    g_is_due = true;
    if (change.screen) {
        g_screen = .changed;
        g_focus = change.focus;
    }
    const s = st.snapshot().?;
    for (change.live[0..change.live_count]) |id| {
        const e = st.find(id) orelse continue;
        const is_value = e.value.len > 0 and !e.flags.sensitive;
        say(s.string(if (is_value) e.value else e.label), e.flags.live);
    }
    if (change.announce) say(st.announcement(), st.announce_live);
}

fn say(text: []const u8, live: semantics.Live) void {
    if (text.len > 0) host.say(text.ptr, text.len, live == .assertive);
}

// Nothing is published for what only moved, and a page does not ask where an element is.
pub fn drawn(st: *State) void {
    std.debug.assert(g_state == st);
    const s = st.snapshot().?;
    if (!g_is_on or s.transient) return;
    const hash = hash_of(s);
    if (!g_is_due and hash == g_shown_hash) return;
    const since = st.now_s - g_shown_s;
    if (!g_is_due and since < semantics.publish_interval_s) {
        st.paint.?.request_redraw_after(semantics.publish_interval_s - since);
        return;
    }
    show(s);
    g_shown_hash = hash;
    g_shown_s = st.now_s;
    g_is_due = false;
}

fn hash_of(s: *const Snapshot) u64 {
    var h = std.hash.Wyhash.init(s.count);
    for (s.exposed()) |*e| {
        h.update(std.mem.asBytes(&[_]u32{ e.id, e.hash, e.identity, @intFromBool(e.inert) }));
        h.update(std.mem.asBytes(&e.rect));
        if (s.scroll_of(e)) |scroll| h.update(std.mem.asBytes(&[_]f32{ scroll.at, scroll.max }));
    }
    return h.final();
}

fn show(s: *const Snapshot) void {
    const start = s.exposed_start();
    std.debug.assert(start <= s.count);
    std.debug.assert(!s.transient);
    for (s.elements[start..s.count]) |*e| {
        const item = item_of(s, e, container_of(s, e, start));
        host.show_element(&item);
    }
    host.end_elements(g_screen, g_focus);
    g_screen = .same;
    g_focus = 0;
}

// A control's children are not read, so what sits in one comes after it instead.
fn container_of(s: *const Snapshot, e: *const Element, start: u16) u32 {
    std.debug.assert(start <= s.count);
    std.debug.assert(e.id != 0);
    var at = e.parent;
    while (at != none and at >= start) : (at = s.elements[at].parent) {
        const parent = &s.elements[at];
        if (is_container(s, parent)) return parent.id;
    }
    // A dialog drawn by one leaf has its parts beside it.
    if (s.modal == none or e == &s.elements[s.modal]) return 0;
    const modal = &s.elements[s.modal];
    return if (modal.first_child == none and is_container(s, modal)) modal.id else 0;
}

fn is_container(s: *const Snapshot, e: *const Element) bool {
    return switch (e.role) {
        .none, .list, .scroll_area, .dialog, .tab_bar, .group => true,
        .row => !s.has_action(e, .activate),
        else => false,
    };
}

fn item_of(s: *const Snapshot, e: *const Element, container: u32) host.Item {
    const scroll = s.scroll_of(e);
    const label = s.string(e.label);
    const value = if (e.flags.masked) "" else s.string(e.value);
    const hint = s.string(e.hint);
    std.debug.assert(e.id != container);
    std.debug.assert(!e.flags.masked or value.len == 0);
    return .{
        .id = e.id,
        .container = container,
        .identity = e.identity,
        .hash = e.hash,
        .role = @backingInt(if (e.role == .row and is_container(s, e)) .group else e.role),
        .state = .{
            .selected = e.flags.selected,
            .disabled = e.flags.disabled or e.inert,
            .busy = e.flags.busy,
            .focused = e.flags.focused,
            .has_range = e.finite_range(),
            .scrolls = scroll != null and is_container(s, e),
            .across = if (scroll) |sc| sc.across else false,
            .acts = s.has_action(e, .activate),
            .checked = e.flags.checked,
            .expanded = e.flags.expanded,
        },
        .label = label.ptr,
        .label_len = label.len,
        .value = value.ptr,
        .value_len = value.len,
        .hint = hint.ptr,
        .hint_len = hint.len,
        .rect = e.rect,
        .range = e.range,
        // Past its ends it springs back by itself.
        .scroll = if (scroll) |sc| std.math.clamp(sc.at, 0, sc.max) else 0,
        .scroll_max = if (scroll) |sc| sc.max else 0,
    };
}

test "what stands in a control or beside a dialog of one leaf is held by a container" {
    const s = try std.testing.allocator.create(Snapshot);
    defer std.testing.allocator.destroy(s);
    s.* = .{ .elements = undefined, .actions = undefined, .strings = undefined, .count = 4 };
    const blank: Element = .{
        .rect = @splat(0),
        .clip = @splat(0),
        .id = 1,
        .hash = 0,
        .identity = 0,
        .parent = none,
        .role = .group,
        .depth = 0,
        .flags = .{},
    };
    for (s.elements[0..4], 0..) |*e, i| {
        e.* = blank;
        e.id = @intCast(i + 1);
    }
    s.elements[1].role = .button;
    s.elements[1].parent = 0;
    s.elements[2].parent = 1;
    try std.testing.expectEqual(0, container_of(s, &s.elements[0], 0));
    try std.testing.expectEqual(1, container_of(s, &s.elements[1], 0));
    try std.testing.expectEqual(1, container_of(s, &s.elements[2], 0));

    s.modal = 2;
    s.elements[2].role = .dialog;
    s.elements[3].role = .heading;
    try std.testing.expectEqual(0, container_of(s, &s.elements[2], 2));
    try std.testing.expectEqual(3, container_of(s, &s.elements[3], 2));
}

fn assert_order(names: []const []const u8, wanted: []const []const u8) void {
    std.debug.assert(names.len == wanted.len);
    for (names, wanted) |name, want| std.debug.assert(std.mem.eql(u8, name, want));
}

// The host names the roles, actions and words of an item by their order.
comptime {
    @setEvalBranchQuota(4000);
    assert_order(@typeInfo(semantics.Role).@"enum".field_names, &.{
        "none",  "text",        "heading",      "button",   "link",
        "image", "text_field",  "search_field", "checkbox", "switch_",
        "radio", "tab",         "slider",       "progress", "list",
        "row",   "scroll_area", "dialog",       "tab_bar",  "group",
    });
    assert_order(@typeInfo(Action).@"enum".field_names, &.{
        "activate",   "increment",      "decrement",       "dismiss",
        "long_press", "scroll_forward", "scroll_backward", "show",
    });
    assert_order(@typeInfo(host.ItemState).@"struct".field_names, &.{
        "selected", "disabled", "busy",    "focused",  "has_range", "scrolls",
        "across",   "acts",     "checked", "expanded", "_pad",
    });
    std.debug.assert(@sizeOf(usize) != 4 or @sizeOf(host.Item) == 21 * 4);
}

export fn zigui_read_out() void {
    g_is_on = true;
    if (g_state) |st| semantics.set_signal(st, true);
}

export fn zigui_perform(id: u32, action: u32, identity: u32) bool {
    const st = g_state orelse return false;
    if (action > @backingInt(Action.show)) return false;
    const wanted: Action = @fromBackingInt(@intCast(action));
    if (id != 0 and semantics.perform(st, id, wanted, identity)) return true;
    if (wanted != .dismiss) return false;
    // Escape is for the whole dialog, whatever in it has the keyboard.
    const s = st.snapshot() orelse return false;
    if (s.modal == none) return false;
    const modal = &s.elements[s.modal];
    return semantics.perform(st, modal.id, .dismiss, modal.identity);
}

export fn zigui_scroll_to(id: u32, offset: f32) void {
    const st = g_state orelse return;
    if (std.math.isFinite(offset)) semantics.scroll_to(st, id, offset);
}

// The page's own focus ring would not follow an element's corners.
export fn zigui_ring(id: u32) void {
    if (g_state) |st| semantics.set_ring(st, id);
}
