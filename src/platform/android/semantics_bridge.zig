// The semantics bridge for Android: TalkBack, Switch Access and the other accessibility services
// read the frame's table through an AccessibilityNodeProvider on ZiguiA11y, a View that fills
// the window and draws nothing (NativeActivity owns the surface and takes every input event).
//
// Each element is a virtual view whose id is the element's id. The provider asks for one node at
// a time; native writes it as one packed record into a direct ByteBuffer the view owns (see
// `fill`), and the view builds the AccessibilityNodeInfo from it. Everything runs on the main
// thread, where the frame loop, the input queue and the provider's callbacks all run.

const std = @import("std");
const builtin = @import("builtin");
const semantics = @import("../../semantics.zig");
const jni = @import("jni.zig");
const custom_shell = @import("custom_shell.zig");

const State = semantics.State;
const Element = semantics.Element;
const Snapshot = semantics.Snapshot;
const Role = semantics.Role;

// AccessibilityNodeProvider.HOST_VIEW_ID: the view itself, the root of the virtual tree.
pub const host_id: i32 = -1;
// The announcer: a live region holding the last announcement (element ids start at 1).
pub const announcer_id: i32 = 0;

// One window on Android (one NativeActivity, one surface).
var g_state: ?*State = null;
var g_host: jni.jobject = null; // global ref to the ZiguiA11y view
var g_held: Held = .{};
// Values below API 34's data-sensitive flag are withheld unless touch exploration is on.
var g_sdk: i32 = 0;
var g_touch: bool = false;
// The element a finger exploring the screen is on (0: none).
var g_hovered: u32 = 0;
// The element holding the screen reader's focus (0: none).
var g_focus: u32 = 0;
// The field the activity's real EditText stands in for while it edits (0: none).
var g_field: u32 = 0;

pub fn attach(st: *State) void {
    std.debug.assert(st.paint != null);
    std.debug.assert(g_state == null or g_state == st);
    g_state = st;
    if (g_host != null) return;
    const env = jni.thread_env() orelse return;
    const activity = jni.thread_activity() orelse return;
    const t = env.*;
    const cls = t.GetObjectClass(env, activity) orelse return;
    defer t.DeleteLocalRef(env, cls);
    // Through the activity, by name: the class is in the APK only when semantics is.
    const make = t.GetMethodID(env, cls, "a11yHost", "()Ljava/lang/Object;") orelse {
        t.ExceptionClear(env);
        return;
    };
    const host = t.CallObjectMethodA(env, activity, make, null) orelse return;
    defer t.DeleteLocalRef(env, host);
    g_host = t.NewGlobalRef(env, host);
    std.debug.assert(g_host != null);
}

pub fn detach(st: *State) void {
    std.debug.assert(g_state == st);
    std.debug.assert(st.attached);
    if (g_host) |host| if (jni.thread_env()) |env| {
        call_host(env, "detach", "()V", &.{});
        env.*.DeleteGlobalRef(env, host);
    };
    g_host = null;
    g_state = null;
    g_held.clear();
    g_hovered = 0;
    g_focus = 0;
    g_field = 0;
    g_announce_len = 0;
}

pub fn publish(st: *State, change: *const semantics.Change) void {
    std.debug.assert(g_state == st);
    std.debug.assert(change.any());
    if (g_host == null) return;
    const env = jni.thread_env() orelse return;
    if (change.announce) keep_announcement(st.announcement(), st.announce_live);
    var c = change.*;
    // A new screen starts the reader on its first stop: from the element it names (a sheet's
    // first, which may be its panel), else from the top of a new page.
    if (c.screen) if (st.snapshot()) |s| {
        c.focus = first_stop(s, c.focus);
    };
    stand_in(st, env);
    var buf: [events_max]Event = undefined;
    for (plan(&c, &buf)) |ev| {
        call_host(env, "event", "(II)V", &.{ .{ .i = @backingInt(ev.kind) }, .{ .i = ev.id } });
    }
}

// The first element a screen reader stops on, in reading order, from element `from` (0: the
// top). 0 when there is none.
pub fn first_stop(s: *const Snapshot, from: u32) u32 {
    std.debug.assert(s.count <= semantics.max_elements);
    const top: usize = s.exposed_start();
    var start = top;
    if (from != 0) for (s.exposed(), top..) |*e, i| {
        if (e.id == from) start = i;
    };
    for (s.elements[start..s.count]) |*e| {
        if (readable(e) and e.visible()) return e.id;
    }
    std.debug.assert(start <= s.count);
    return 0;
}

// The keyboard came up or went down. The focused flag may have reached the table a frame before
// it (or comes a frame after, and publish catches it), so check here too.
pub fn sync_field() void {
    if (comptime !(semantics.enabled and builtin.abi.isAndroid())) return;
    const st = g_state orelse return;
    if (g_host == null or !st.collecting) return;
    const env = jni.thread_env() orelse return;
    stand_in(st, env);
}

// Tell the view which field its EditText stands in for, when that changed.
fn stand_in(st: *const State, env: jni.JNIEnv) void {
    std.debug.assert(g_host != null);
    std.debug.assert(st == g_state.?);
    const s = st.snapshot() orelse return;
    const field = edit_field(s, custom_shell.text_line_active());
    if (field == g_field) return;
    g_field = field;
    call_host(env, "field", "(I)V", &.{.{ .i = @intCast(field) }});
}

// The field a single-line edit is in (0: none): the focused text or search field, while the
// activity's EditText holds its text. That EditText then stands in the tree in its place, so a
// screen reader edits a real field, as on iOS. A multi-line editor keeps only a filler there.
pub fn edit_field(s: *const Snapshot, line_editing: bool) u32 {
    std.debug.assert(s.count <= semantics.max_elements);
    std.debug.assert(s.exposed_start() <= s.count);
    if (!line_editing) return 0;
    for (s.exposed()) |*e| {
        const field = e.role == .text_field or e.role == .search_field;
        if (field and e.flags.focused) return e.id;
    }
    return 0;
}

// What the view sends (ZiguiA11y.event): the window's content or screen changed, a node's
// content changed, a live node or the announcer has something to read.
pub const EventKind = enum(i32) { structure, changed, screen, live, announce };
pub const Event = struct { kind: EventKind, id: i32 };
const events_max = 2 + semantics.changed_ids_max + 8 + 1;

// The events for one batch, in order: the tree first (a new screen moves the reader to `focus`,
// else a changed structure has it re-read the window), then the nodes whose content changed
// (a changed structure already covers them), the live ones, and the announcement.
pub fn plan(change: *const semantics.Change, out: *[events_max]Event) []const Event {
    std.debug.assert(change.any());
    std.debug.assert(change.changed_count <= semantics.changed_ids_max);
    var n: usize = 0;
    const whole = change.structure or change.changed_overflow;
    if (change.screen) {
        out[n] = .{ .kind = .screen, .id = @intCast(change.focus) };
        n += 1;
    } else if (whole) {
        out[n] = .{ .kind = .structure, .id = host_id };
        n += 1;
    }
    if (!whole and !change.screen) for (change.changed[0..change.changed_count]) |id| {
        out[n] = .{ .kind = .changed, .id = @intCast(id) };
        n += 1;
    };
    for (change.live[0..change.live_count]) |id| {
        out[n] = .{ .kind = .live, .id = @intCast(id) };
        n += 1;
    }
    if (change.announce) {
        out[n] = .{ .kind = .announce, .id = announcer_id };
        n += 1;
    }
    return out[0..n];
}

// The announcer reads from here until the view lets it go (a few seconds after it spoke).
var g_announce: [256]u8 = undefined;
var g_announce_len: usize = 0;
var g_announce_live: semantics.Live = .polite;

fn keep_announcement(text: []const u8, live: semantics.Live) void {
    std.debug.assert(live != .off or text.len == 0);
    var n = @min(text.len, g_announce.len);
    while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
    @memcpy(g_announce[0..n], text[0..n]);
    g_announce_len = n;
    g_announce_live = if (live == .off) .polite else live;
    std.debug.assert(g_announce_len <= g_announce.len);
}

fn on_announced(_: *anyopaque, _: *anyopaque) callconv(.c) void {
    std.debug.assert(g_announce_len <= g_announce.len);
    g_announce_len = 0;
    std.debug.assert(g_state == null or announcement(g_state.?).len == 0);
}

fn call_host(
    env: jni.JNIEnv,
    name: [*:0]const u8,
    sig: [*:0]const u8,
    args: []const jni.jvalue,
) void {
    std.debug.assert(g_host != null);
    std.debug.assert(name[0] != 0);
    const t = env.*;
    const cls = t.GetObjectClass(env, g_host) orelse return;
    defer t.DeleteLocalRef(env, cls);
    const m = t.GetMethodID(env, cls, name, sig) orelse {
        t.ExceptionClear(env);
        return;
    };
    t.CallVoidMethodA(env, g_host, m, if (args.len == 0) null else args.ptr);
    if (t.ExceptionCheck(env) != 0) t.ExceptionClear(env);
}

// ---- What the view calls ----

var g_any = false; // some accessibility service runs

fn started(was: bool, now: bool) bool {
    return now and !was;
}

test "a service starting builds the tree once, not its stopping or staying on" {
    try std.testing.expect(started(false, true));
    try std.testing.expect(!started(true, true));
    try std.testing.expect(!started(true, false));
    try std.testing.expect(!started(false, false));
}

// The services changed: `on` when touch exploration or Switch Access runs, `any` when any
// service does. One that only reads (a test tool, voice control) asks once and takes what it
// is given, so the tree is built as it starts instead of after its first, empty, answer.
fn on_signal(_: *anyopaque, _: *anyopaque, on: u8, touch: u8, any: u8, sdk: i32) callconv(.c) void {
    g_sdk = @max(sdk, 0);
    g_touch = touch != 0;
    std.debug.assert(g_sdk >= 0);
    const st = g_state orelse return;
    const wake = started(g_any, any != 0) or (on != 0) != st.signal;
    if (started(g_any, any != 0)) semantics.note_query(st);
    g_any = any != 0;
    semantics.set_signal(st, on != 0);
    if (wake) custom_shell.request_redraw(); // an idle loop draws no frame for the tree otherwise
    if (on == 0) semantics.set_ring(st, 0); // the reader stopped: its cursor goes with it
    std.debug.assert(st.signal == (on != 0));
}

// Write node `id` into the view's direct buffer: the record's length, or -1 for no such node.
fn on_fill(env_ptr: *anyopaque, _: *anyopaque, id: i32, buf: jni.jobject) callconv(.c) i32 {
    const env: jni.JNIEnv = @ptrCast(@alignCast(env_ptr));
    const st = g_state orelse return -1;
    const was_collecting = st.collecting;
    semantics.note_query(st);
    if (!was_collecting) custom_shell.request_redraw(); // the first query: a frame fills it
    const t = env.*;
    const base = t.GetDirectBufferAddress(env, buf) orelse return -1;
    const cap = t.GetDirectBufferCapacity(env, buf);
    if (cap < record_min) return -1;
    var rec = Record{ .buf = base[0..@intCast(cap)] };
    std.debug.assert(rec.buf.len >= record_min);
    const ok = fill(st, &g_held, .{
        .scale = custom_shell.surface_scale(),
        .sdk = g_sdk,
        .touch = g_touch,
        .announcement = announcement(st),
        .announce_live = g_announce_live,
    }, id, &rec);
    std.debug.assert(rec.len <= rec.buf.len);
    return if (ok) @intCast(rec.len) else -1;
}

// The view's codes for the actions a service asks for (ZiguiA11y.performAction).
pub const Code = enum(i32) { click, long_click, forward, backward, dismiss, show };

// Run a service's action on node `id` with the identity held when it was read. A slider moves
// by its increment and decrement where a list scrolls.
pub fn action_of(code: Code, role: ?Role) semantics.Action {
    std.debug.assert(@backingInt(code) >= 0);
    const slider = role == .slider;
    const a: semantics.Action = switch (code) {
        .click => .activate,
        .long_click => .long_press,
        .forward => if (slider) .increment else .scroll_forward,
        .backward => if (slider) .decrement else .scroll_backward,
        .dismiss => .dismiss,
        .show => .show,
    };
    std.debug.assert(slider or (a != .increment and a != .decrement));
    return a;
}

fn on_perform(_: *anyopaque, _: *anyopaque, id: i32, code: i32) callconv(.c) u8 {
    const st = g_state orelse return 0;
    std.debug.assert(st.attached);
    const c = std.enums.fromInt(Code, code) orelse return 0;
    const done = run(st, &g_held, id, c);
    if (done) custom_shell.request_redraw(); // the loop may be paused while idle
    std.debug.assert(!done or id > 0);
    return @intFromBool(done);
}

// Never the table's current identity: what the service was told is what it acts on. A node it
// never read here has nothing held, and does not act.
pub fn run(st: *State, held: *const Held, id: i32, code: Code) bool {
    std.debug.assert(held.count <= semantics.max_elements);
    if (id <= 0) return false; // the host or the announcer: no element
    const uid: u32 = @intCast(id);
    const identity = held.get(uid) orelse return false;
    const role = if (st.find(uid)) |e| e.role else null;
    const done = semantics.perform(st, uid, action_of(code, role), identity);
    std.debug.assert(!done or st.find(uid) != null);
    return done;
}

// The screen reader's focus moved (0: left the window). Moving onto an element scrolled out of
// view scrolls it in, as a finger would to read it.
fn on_focus(_: *anyopaque, _: *anyopaque, id: i32) callconv(.c) void {
    g_focus = if (id > 0) @intCast(id) else 0; // the announcer (0) is no element to ring
    const st = g_state orelse return;
    std.debug.assert(st.attached);
    // NativeActivity owns the surface, so the system's own cursor never shows: zigui rings it.
    semantics.set_ring(st, g_focus);
    if (g_focus == 0) return;
    const e = st.find(g_focus) orelse return;
    if (!e.visible()) if (g_held.get(g_focus)) |identity| {
        if (semantics.perform(st, g_focus, .show, identity)) custom_shell.request_redraw();
    };
    std.debug.assert(st.ring == g_focus);
}

// A finger exploring the screen (touch exploration's hover): tell the view which element it
// is on, so TalkBack reads it. False when no screen reader explores (the event is not ours).
pub fn hover(x: f32, y: f32, exit: bool) bool {
    if (comptime !semantics.enabled) return false;
    std.debug.assert(!std.math.isNan(x) and !std.math.isNan(y));
    const st = g_state orelse return false;
    if (!g_touch or !st.collecting or g_host == null) return false;
    const under: u32 = if (exit) 0 else semantics.hit_test(st, x, y) orelse 0;
    if (under == g_hovered) return true;
    g_hovered = under;
    std.debug.assert(under == 0 or st.find(under) != null);
    const env = jni.thread_env() orelse return true;
    call_host(env, "hover", "(I)V", &.{.{ .i = @intCast(under) }});
    return true;
}

fn announcement(st: *const State) []const u8 {
    std.debug.assert(st == g_state.?);
    std.debug.assert(g_announce_len <= g_announce.len);
    return g_announce[0..g_announce_len];
}

comptime {
    if (semantics.enabled and builtin.abi.isAndroid()) {
        @export(&on_signal, .{ .name = "Java_io_qoinly_zigui_ZiguiA11y_nativeSignal" });
        @export(&on_fill, .{ .name = "Java_io_qoinly_zigui_ZiguiA11y_nativeFill" });
        @export(&on_perform, .{ .name = "Java_io_qoinly_zigui_ZiguiA11y_nativePerform" });
        @export(&on_focus, .{ .name = "Java_io_qoinly_zigui_ZiguiA11y_nativeFocus" });
        @export(&on_announced, .{ .name = "Java_io_qoinly_zigui_ZiguiA11y_nativeAnnounced" });
    }
}

// ---- The record ----
//
// i32 slots in native byte order, then the class name, label, value and hint as UTF-8, read by
// ZiguiA11y.node with the same slot numbers.
pub const slot = struct {
    pub const bits = 0;
    pub const actions = 1;
    pub const live = 2;
    pub const parent = 3;
    pub const left = 4; // bounds in the view's pixels
    pub const top = 5;
    pub const right = 6;
    pub const bottom = 7;
    pub const range_min = 8; // f32, when bit.range
    pub const range_max = 9;
    pub const range_now = 10;
    pub const class_len = 11;
    pub const label_len = 12;
    pub const value_len = 13;
    pub const hint_len = 14;
    pub const child_count = 15;
    pub const after = 16; // the sibling read before this node (0: it is the first)
    pub const count = 17; // then child_count ids, then the strings
};

pub const bit = struct {
    pub const enabled: i32 = 1 << 0;
    pub const selected: i32 = 1 << 1;
    pub const checkable: i32 = 1 << 2;
    pub const checked: i32 = 1 << 3;
    pub const focused: i32 = 1 << 4; // holds the keyboard
    pub const heading: i32 = 1 << 5;
    pub const editable: i32 = 1 << 6;
    pub const password: i32 = 1 << 7;
    pub const sensitive: i32 = 1 << 8; // data-sensitive (API 34+)
    pub const visible: i32 = 1 << 9;
    pub const pane: i32 = 1 << 10; // a dialog: its label is the pane title
    pub const focusable: i32 = 1 << 11; // a stop for the screen reader
    pub const range: i32 = 1 << 12;
    pub const text: i32 = 1 << 13; // the label is the node's text, not its description
    pub const withheld: i32 = 1 << 14; // a secret's value this service may not have, nor its edits
    pub const tab: i32 = 1 << 15; // no widget class reads as a tab: the node says so itself
};

pub const action = struct {
    pub const click: i32 = 1 << 0;
    pub const long_click: i32 = 1 << 1;
    pub const scroll_forward: i32 = 1 << 2;
    pub const scroll_backward: i32 = 1 << 3;
    pub const dismiss: i32 = 1 << 4;
    pub const show: i32 = 1 << 5;
};

const record_min = slot.count * 4;

pub const Record = struct {
    buf: []u8,
    len: usize = slot.count * 4,

    fn set(r: *Record, i: usize, v: i32) void {
        std.debug.assert(i < slot.count);
        std.debug.assert(r.buf.len >= record_min);
        std.mem.writeInt(i32, r.buf[i * 4 ..][0..4], v, .native);
    }

    fn set_f(r: *Record, i: usize, v: f32) void {
        std.debug.assert(i >= slot.range_min and i <= slot.range_now);
        std.debug.assert(r.buf.len >= record_min);
        r.set(i, @bitCast(v));
    }

    pub fn get(r: *const Record, i: usize) i32 {
        std.debug.assert(i * 4 + 4 <= r.len);
        std.debug.assert(r.len <= r.buf.len);
        return std.mem.readInt(i32, r.buf[i * 4 ..][0..4], .native);
    }

    fn put(r: *Record, v: i32) bool {
        std.debug.assert(r.len >= record_min);
        if (r.len + 4 > r.buf.len) return false;
        std.mem.writeInt(i32, r.buf[r.len..][0..4], v, .native);
        r.len += 4;
        std.debug.assert(r.len <= r.buf.len);
        return true;
    }

    // A string cut to what fits, at a UTF-8 boundary; returns the bytes written.
    fn put_str(r: *Record, s: []const u8) usize {
        std.debug.assert(r.len <= r.buf.len);
        var n = @min(s.len, r.buf.len - r.len);
        while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(r.buf[r.len..][0..n], s[0..n]);
        r.len += n;
        std.debug.assert(n <= s.len);
        return n;
    }

    // The ids written after the header, for tests.
    pub fn child(r: *const Record, i: usize) i32 {
        std.debug.assert(i < @as(usize, @intCast(r.get(slot.child_count))));
        std.debug.assert((slot.count + i) * 4 + 4 <= r.len);
        return r.get(slot.count + i);
    }

    // The strings after the children, for tests: 0 class, 1 label, 2 value, 3 hint.
    pub fn string(r: *const Record, which: usize) []const u8 {
        std.debug.assert(which < 4);
        const lens = [_]usize{ slot.class_len, slot.label_len, slot.value_len, slot.hint_len };
        var at: usize = (slot.count + @as(usize, @intCast(r.get(slot.child_count)))) * 4;
        for (lens[0..which]) |l| at += @intCast(r.get(l));
        std.debug.assert(at + @as(usize, @intCast(r.get(lens[which]))) <= r.len);
        return r.buf[at..][0..@intCast(r.get(lens[which]))];
    }
};

pub const Env = struct {
    scale: f32, // pixels per point
    sdk: i32,
    touch: bool, // touch exploration runs
    announcement: []const u8,
    announce_live: semantics.Live = .polite,
};

// Writes node `id` (the host, the announcer or an exposed element). False when there is none.
// The element's identity is held here, as it is what the service is told the node is.
pub fn fill(st: *const State, held: *Held, env: Env, id: i32, r: *Record) bool {
    std.debug.assert(r.buf.len >= record_min);
    std.debug.assert(env.scale > 0);
    r.len = record_min;
    @memset(r.buf[0..record_min], 0);
    const s = st.snapshot() orelse return id == host_id and fill_host(null, env, r);
    if (id == host_id) return fill_host(s, env, r);
    if (id == announcer_id) return fill_announcer(env, r);
    if (id < 0) return false;
    const e = st.find(@intCast(id)) orelse return false;
    const i = index_of(s, e);
    if (i < s.exposed_start()) return false; // under an open modal
    held.hold(e.id, e.identity);
    fill_element(s, e, env, r);
    return true;
}

fn index_of(s: *const Snapshot, e: *const Element) u16 {
    const i = (@intFromPtr(e) - @intFromPtr(&s.elements)) / @sizeOf(Element);
    std.debug.assert(i < s.count);
    std.debug.assert(s.elements[i].id == e.id);
    return @intCast(i);
}

fn fill_host(s: ?*const Snapshot, env: Env, r: *Record) bool {
    std.debug.assert(r.len == record_min);
    r.set(slot.parent, host_id);
    var n: i32 = 0;
    if (s) |snap| {
        const start = snap.exposed_start();
        for (snap.elements[start..snap.count]) |*e| {
            if (e.parent >= start and e.parent < snap.count) continue; // below another
            if (!r.put(@intCast(e.id))) break;
            n += 1;
        }
    }
    if (env.announcement.len > 0 and r.put(announcer_id)) n += 1;
    r.set(slot.child_count, n);
    std.debug.assert(n >= 0);
    return true;
}

fn fill_announcer(env: Env, r: *Record) bool {
    std.debug.assert(r.len == record_min);
    if (env.announcement.len == 0) return false;
    r.set(slot.parent, host_id);
    r.set(slot.bits, bit.enabled | bit.visible | bit.text);
    r.set(slot.live, @backingInt(env.announce_live));
    r.set(slot.right, 1);
    r.set(slot.bottom, 1);
    r.set(slot.class_len, @intCast(r.put_str("android.widget.TextView")));
    r.set(slot.label_len, @intCast(r.put_str(env.announcement)));
    std.debug.assert(r.len > record_min);
    return true;
}

fn fill_element(s: *const Snapshot, e: *const Element, env: Env, r: *Record) void {
    std.debug.assert(r.len == record_min);
    std.debug.assert(e.id > 0 and e.id <= std.math.maxInt(i32));
    const start = s.exposed_start();
    const p = e.parent;
    const top_level = p >= s.count or p < start;
    r.set(slot.parent, if (top_level) host_id else @intCast(s.elements[p].id));
    r.set(slot.after, if (previous_sibling(s, e)) |before| @intCast(before.id) else 0);
    r.set(slot.bits, bits(e, env));
    r.set(slot.actions, actions(s, e));
    r.set(slot.live, @backingInt(e.flags.live));
    const box = if (e.visible()) e.clip else e.rect;
    r.set(slot.left, px(box[0], env.scale));
    r.set(slot.top, px(box[1], env.scale));
    r.set(slot.right, px(box[0] + box[2], env.scale));
    r.set(slot.bottom, px(box[1] + box[3], env.scale));
    if (e.finite_range()) {
        r.set_f(slot.range_min, e.range[0]);
        r.set_f(slot.range_max, e.range[1]);
        r.set_f(slot.range_now, e.range[2]);
    }
    var n: i32 = 0;
    var c = e.first_child;
    while (c < s.count) : (c = s.elements[c].next_sibling) {
        if (!r.put(@intCast(s.elements[c].id))) break;
        n += 1;
    }
    r.set(slot.child_count, n);
    r.set(slot.class_len, @intCast(r.put_str(class_name(e.role))));
    const value = if (withhold_value(e.flags.sensitive, env)) "" else s.string(e.value);
    // TalkBack reads a node's state before its name: a tab's count follows the name instead.
    const joined = e.role == .tab and e.label.len > 0 and value.len > 0;
    var label_len = r.put_str(s.string(e.label));
    if (joined) label_len += r.put_str(", ") + r.put_str(value);
    r.set(slot.label_len, @intCast(label_len));
    r.set(slot.value_len, @intCast(if (joined) 0 else r.put_str(value)));
    r.set(slot.hint_len, @intCast(r.put_str(s.string(e.hint))));
}

// TalkBack sorts siblings by where they sit on screen, so a bar drawn over a list's foot was
// read before the list: each node names the sibling it follows, which keeps the tree's order.
fn previous_sibling(s: *const Snapshot, e: *const Element) ?*const Element {
    const start = s.exposed_start();
    const index = index_of(s, e);
    std.debug.assert(index >= start);
    std.debug.assert(index < s.count);
    const top = e.parent >= s.count or e.parent < start;
    var i = index;
    while (i > start) {
        i -= 1;
        const other = &s.elements[i];
        const other_top = other.parent >= s.count or other.parent < start;
        if (other.parent == e.parent or (top and other_top)) {
            std.debug.assert(other.id != e.id);
            return other;
        }
    }
    return null;
}

fn px(points: f32, scale: f32) i32 {
    std.debug.assert(!std.math.isNan(points));
    std.debug.assert(scale > 0);
    const v = @round(points * scale);
    return @intFromFloat(std.math.clamp(v, -1e9, 1e9));
}

// A secret's value goes only to a service the system calls an accessibility tool: on API 34+
// the node says so (data-sensitive); below, only while touch exploration (a screen reader) runs.
pub fn withhold_value(sensitive: bool, env: Env) bool {
    std.debug.assert(env.sdk >= 0);
    if (!sensitive) return false;
    std.debug.assert(sensitive);
    return env.sdk < 34 and !env.touch;
}

fn bits(e: *const Element, env: Env) i32 {
    std.debug.assert(e.id != 0);
    std.debug.assert(env.scale > 0);
    const f = e.flags;
    var b: i32 = 0;
    if (!f.disabled) b |= bit.enabled;
    if (f.selected) b |= bit.selected;
    if (f.checked != .none) b |= bit.checkable;
    if (f.checked == .on) b |= bit.checked;
    if (f.focused) b |= bit.focused;
    if (e.role == .heading) b |= bit.heading;
    const field = e.role == .text_field or e.role == .search_field;
    if (field) b |= bit.editable;
    if (field and f.sensitive) b |= bit.password;
    if (f.sensitive) b |= bit.sensitive;
    if (withhold_value(f.sensitive, env)) b |= bit.withheld;
    if (e.visible()) b |= bit.visible;
    if (e.role == .dialog) b |= bit.pane;
    if (readable(e)) b |= bit.focusable;
    if (e.finite_range()) b |= bit.range;
    if (e.role == .text or e.role == .heading or e.role == .link) b |= bit.text;
    if (e.role == .tab) b |= bit.tab;
    return b;
}

// The actions the node offers; perform still checks each against the frame it runs on.
fn actions(s: *const Snapshot, e: *const Element) i32 {
    std.debug.assert(e.id != 0);
    std.debug.assert(e.action == 0xFFFF or e.action < s.action_count);
    var a: i32 = 0;
    const entry = if (e.action < s.action_count) &s.actions[e.action] else null;
    const inert = e.flags.disabled or e.flags.busy or e.inert;
    if (!inert and clickable(e.role)) a |= action.click;
    if (entry) |en| {
        if (!inert and en.long_press != null) a |= action.long_click;
        if (en.scroll_y != null or (e.role == .slider and en.increment != null)) {
            a |= action.scroll_forward;
        }
        if (en.scroll_y != null or (e.role == .slider and en.decrement != null)) {
            a |= action.scroll_backward;
        }
        if (en.dismiss != null) a |= action.dismiss;
    }
    if (!e.visible()) a |= action.show;
    return a;
}

// Controls a double tap activates.
fn clickable(role: Role) bool {
    std.debug.assert(@backingInt(role) < std.enums.values(Role).len);
    return switch (role) {
        .button, .link, .checkbox, .switch_, .radio, .tab, .text_field, .search_field => true,
        .row, .image, .slider => true,
        .none, .text, .heading, .progress, .list, .scroll_area, .dialog, .tab_bar, .group => false,
    };
}

// Containers with nothing to say are not stops; a titled dialog or group is (as on iOS).
fn readable(e: *const Element) bool {
    std.debug.assert(e.id != 0);
    return switch (e.role) {
        .none, .scroll_area, .list => false,
        .dialog, .group, .row, .tab_bar => e.label.len > 0,
        else => true,
    };
}

// The widget class a node names, which is what TalkBack says it is.
pub fn class_name(role: Role) []const u8 {
    return switch (role) {
        .text, .heading, .link => "android.widget.TextView",
        .button, .tab => "android.widget.Button",
        .image => "android.widget.ImageView",
        .text_field, .search_field => "android.widget.EditText",
        .checkbox => "android.widget.CheckBox",
        .switch_ => "android.widget.Switch",
        .radio => "android.widget.RadioButton",
        .slider => "android.widget.SeekBar",
        .progress => "android.widget.ProgressBar",
        .list => "android.widget.ListView",
        .scroll_area => "android.widget.ScrollView",
        .tab_bar => "android.widget.TabWidget",
        .row => "android.view.View",
        .none, .dialog, .group => "android.view.ViewGroup",
    };
}

// ---- Held identities ----

// What each node was when the service last read it, by id: perform gets the held value, never
// the table's current one, so an id that moved onto another control is refused.
pub const Held = struct {
    const slots = 2 * semantics.max_elements; // power of two: probes stay short
    ids: [slots]u32 = @splat(0),
    identities: [slots]u32 = @splat(0),
    count: u32 = 0,

    pub fn clear(h: *Held) void {
        std.debug.assert(h.count <= semantics.max_elements);
        @memset(&h.ids, 0);
        h.count = 0;
        std.debug.assert(h.get(1) == null);
    }

    pub fn hold(h: *Held, id: u32, identity: u32) void {
        std.debug.assert(id != 0);
        // Ids a service read long ago and never again: start over (a refused action re-reads).
        if (h.count >= semantics.max_elements) h.clear();
        var i = id & (slots - 1);
        while (h.ids[i] != 0 and h.ids[i] != id) i = (i + 1) & (slots - 1);
        if (h.ids[i] == 0) h.count += 1;
        h.ids[i] = id;
        h.identities[i] = identity;
        std.debug.assert(h.count <= semantics.max_elements);
    }

    pub fn get(h: *const Held, id: u32) ?u32 {
        std.debug.assert(id != 0);
        std.debug.assert(h.count < slots);
        var i = id & (slots - 1);
        while (h.ids[i] != 0) : (i = (i + 1) & (slots - 1)) {
            if (h.ids[i] == id) return h.identities[i];
        }
        return null;
    }
};

test "every role names a widget class; containers are views, controls are widgets" {
    try std.testing.expectEqualStrings("android.widget.Button", class_name(.button));
    try std.testing.expectEqualStrings("android.widget.Switch", class_name(.switch_));
    try std.testing.expectEqualStrings("android.widget.EditText", class_name(.search_field));
    try std.testing.expectEqualStrings("android.view.ViewGroup", class_name(.dialog));
    for (std.enums.values(Role)) |r| {
        try std.testing.expect(std.mem.startsWith(u8, class_name(r), "android."));
        _ = clickable(r);
    }
}

test "a held identity is what was read, kept until it is read again" {
    var h: Held = .{};
    try std.testing.expectEqual(@as(?u32, null), h.get(7));
    h.hold(7, 100);
    h.hold(7 + Held.slots, 200); // the same slot: probes past it
    try std.testing.expectEqual(@as(?u32, 100), h.get(7));
    try std.testing.expectEqual(@as(?u32, 200), h.get(7 + Held.slots));
    h.hold(7, 101); // read again: the new reading replaces it
    try std.testing.expectEqual(@as(?u32, 101), h.get(7));
    try std.testing.expectEqual(@as(u32, 2), h.count);
    for (0..semantics.max_elements) |i| h.hold(@intCast(i + 1000), 1);
    try std.testing.expect(h.count <= semantics.max_elements);
}

test "a service's actions map to the element's: a slider steps where a list scrolls" {
    try std.testing.expectEqual(semantics.Action.activate, action_of(.click, .button));
    try std.testing.expectEqual(semantics.Action.increment, action_of(.forward, .slider));
    try std.testing.expectEqual(semantics.Action.decrement, action_of(.backward, .slider));
    try std.testing.expectEqual(semantics.Action.scroll_forward, action_of(.forward, .scroll_area));
    try std.testing.expectEqual(semantics.Action.scroll_backward, action_of(.backward, null));
    try std.testing.expectEqual(semantics.Action.show, action_of(.show, .text));
}

test "a secret's value is withheld from non-tools below API 34 unless a screen reader runs" {
    const base: Env = .{ .scale = 1, .sdk = 33, .touch = false, .announcement = "" };
    try std.testing.expect(withhold_value(true, base));
    try std.testing.expect(!withhold_value(false, base));
    var touch = base;
    touch.touch = true;
    try std.testing.expect(!withhold_value(true, touch));
    var api34 = base;
    api34.sdk = 34;
    try std.testing.expect(!withhold_value(true, api34));
    // The view leaves the text out of a field's edit events by the same rule.
    var e = std.mem.zeroes(Element);
    e.id = 1;
    e.flags.sensitive = true;
    try std.testing.expect(bits(&e, base) & bit.withheld != 0);
    try std.testing.expect(bits(&e, touch) & bit.withheld == 0);
}

const testing_layout = @import("../../testing.zig");
const zigui = @import("../../root.zig");

fn test_env(scale: f32) Env {
    return .{ .scale = scale, .sdk = 36, .touch = true, .announcement = "" };
}

test "a range that is not a number throughout is left out" {
    var e = std.mem.zeroes(Element);
    e.id = 1;
    e.has_range = true;
    e.range = .{ 0, 10, 4 };
    const env = test_env(1);
    try std.testing.expect(bits(&e, env) & bit.range != 0);
    e.range[2] = std.math.nan(f32); // 0/0
    try std.testing.expect(bits(&e, env) & bit.range == 0);
}

test "a node carries its class, label, bounds in pixels and its parent; the host lists the tops" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    const Nop = struct {
        fn hit(_: *@This()) void {}
    };
    var nop: Nop = .{};
    try t.layout(zigui.col(.{}, &.{
        zigui.text("History", .{ .heading = true }),
        zigui.row(.{ .on_click = zigui.on(Nop, Nop.hit), .click_ctx = &nop }, &.{
            zigui.text("GET /users", .{}),
        }),
    }));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const s = st.snapshot().?;
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(fill(st, &held, test_env(2), host_id, &r));
    try std.testing.expectEqual(@as(i32, 2), r.get(slot.child_count));
    try std.testing.expectEqual(@as(i32, @intCast(s.elements[1].id)), r.child(1));

    const row = &s.elements[1];
    try std.testing.expect(fill(st, &held, test_env(2), @intCast(row.id), &r));
    try std.testing.expectEqualStrings("android.widget.Button", r.string(0));
    try std.testing.expectEqualStrings("GET /users", r.string(1));
    try std.testing.expectEqual(host_id, r.get(slot.parent));
    try std.testing.expectEqual(px(row.clip[1], 2), r.get(slot.top));
    try std.testing.expectEqual(px(row.clip[0] + row.clip[2], 2), r.get(slot.right));
    try std.testing.expect(r.get(slot.actions) & action.click != 0);
    try std.testing.expect(r.get(slot.bits) & bit.visible != 0);
    try std.testing.expectEqual(@as(?u32, row.identity), held.get(row.id));

    try std.testing.expect(fill(st, &held, test_env(2), @intCast(s.elements[0].id), &r));
    try std.testing.expect(r.get(slot.bits) & bit.heading != 0);
    try std.testing.expect(r.get(slot.actions) & action.click == 0);
    try std.testing.expect(!fill(st, &held, test_env(2), 0x7fff_fff0, &r)); // no such element
}

test "a tab says it is one and its count follows its name; a button keeps its value apart" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    const Nop = struct {
        fn hit(_: *@This()) void {}
    };
    var nop: Nop = .{};
    const tap = zigui.on(Nop, Nop.hit);
    try t.layout(zigui.col(.{}, &.{
        zigui.row(.{
            .on_click = tap,
            .click_ctx = &nop,
            .semantics = &.{ .role = .tab, .value = "3", .flags = .{ .selected = true } },
        }, &.{zigui.text("Params", .{})}),
        zigui.row(.{ .on_click = tap, .click_ctx = &nop, .semantics = &.{ .role = .tab } }, &.{
            zigui.text("Body", .{}),
        }),
        zigui.row(.{
            .on_click = tap,
            .click_ctx = &nop,
            .semantics = &.{ .value = "Personal" },
        }, &.{zigui.text("Workspace", .{})}),
    }));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const s = st.snapshot().?;
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(fill(st, &held, test_env(2), @intCast(s.elements[0].id), &r));
    try std.testing.expectEqualStrings("Params, 3", r.string(1));
    try std.testing.expectEqualStrings("", r.string(2));
    try std.testing.expect(r.get(slot.bits) & bit.tab != 0);
    try std.testing.expect(r.get(slot.bits) & bit.selected != 0);
    try std.testing.expect(fill(st, &held, test_env(2), @intCast(s.elements[1].id), &r));
    try std.testing.expectEqualStrings("Body", r.string(1));
    try std.testing.expect(r.get(slot.bits) & bit.tab != 0);
    try std.testing.expect(fill(st, &held, test_env(2), @intCast(s.elements[2].id), &r));
    try std.testing.expectEqualStrings("Workspace", r.string(1));
    try std.testing.expectEqualStrings("Personal", r.string(2));
    try std.testing.expect(r.get(slot.bits) & bit.tab == 0);
}

test "each node names the sibling it is read after, so a bar over a list keeps its place" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    var scroll: zigui.ScrollState = .{};
    try t.layout(zigui.layers(&.{
        zigui.col(.{}, &.{
            zigui.text("Settings", .{ .heading = true }),
            zigui.scroll(&scroll, .{ .grow = 1 }, zigui.col(.{}, &.{
                zigui.text("Theme", .{}),
                zigui.text("Network", .{}),
            })),
        }),
        zigui.col(.{ .grow = 1, .justify = .flex_end }, &.{zigui.text("Bar", .{})}),
    }));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const s = st.snapshot().?;
    try std.testing.expectEqual(@as(u16, 5), s.count);
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    const env = test_env(1);
    const after = [_]?u16{ null, 0, null, 2, 1 }; // by element index
    for (after, 0..) |before, i| {
        try std.testing.expect(fill(st, &held, env, @intCast(s.elements[i].id), &r));
        const want: i32 = if (before) |b| @intCast(s.elements[b].id) else 0;
        try std.testing.expectEqual(want, r.get(slot.after));
    }
    try std.testing.expectEqualStrings("Bar", r.string(1));
}

test "a dialog with no name is no stop and no pane, and what it holds is still read" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    const modal: semantics.Semantics = .{
        .role = .dialog,
        .merge = false,
        .flags = .{ .modal = true },
    };
    try t.layout(zigui.layers(&.{
        zigui.text("Behind", .{}),
        zigui.col(.{ .semantics = &modal }, &.{zigui.text("Rename", .{ .heading = true })}),
    }));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const s = st.snapshot().?;
    const shown = s.exposed();
    try std.testing.expectEqual(@as(usize, 2), shown.len);
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(fill(st, &held, test_env(1), @intCast(shown[0].id), &r));
    try std.testing.expectEqualStrings("", r.string(1));
    try std.testing.expect(r.get(slot.bits) & bit.focusable == 0);
    try std.testing.expect(r.get(slot.bits) & bit.pane != 0); // a pane only once it has a title
    try std.testing.expectEqual(@as(i32, 1), r.get(slot.child_count));
    try std.testing.expect(fill(st, &held, test_env(1), @intCast(shown[1].id), &r));
    try std.testing.expect(r.get(slot.bits) & bit.focusable != 0);
    try std.testing.expect(r.get(slot.bits) & bit.heading != 0);
    try std.testing.expect(!fill(st, &held, test_env(1), @intCast(s.elements[0].id), &r));
}

test "a new page starts the reader on its first stop, past containers with nothing to say" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    var scroll_state: zigui.ScrollState = .{};
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{
        zigui.scroll(&scroll_state, .{}, zigui.col(.{}, &.{
            zigui.text("Title", .{ .heading = true }),
            zigui.text("Body", .{}),
        })),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(semantics.Role.scroll_area, s.elements[0].role);
    try std.testing.expectEqual(s.elements[1].id, first_stop(s, 0));
    try std.testing.expectEqual(s.elements[1].id, first_stop(s, s.elements[0].id));
    try std.testing.expectEqual(s.elements[1].id, first_stop(s, s.elements[1].id));
    try std.testing.expectEqual(s.elements[2].id, first_stop(s, s.elements[2].id)); // a sheet's
}

test "the real EditText stands in for the focused field only while it edits one line" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{
        zigui.col(.{ .semantics = &.{ .role = .text_field, .label = "Name" } }, &.{}),
        zigui.col(.{ .semantics = &.{
            .role = .search_field,
            .label = "Search",
            .flags = .{ .focused = true },
        } }, &.{}),
    }));
    _ = try t.collect_semantics();
    const s = t.semantics_state.snapshot().?;
    try std.testing.expectEqual(s.elements[1].id, edit_field(s, true));
    try std.testing.expectEqual(@as(u32, 0), edit_field(s, false)); // a multi-line editor's filler
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{
        zigui.col(.{ .semantics = &.{ .role = .text_field, .label = "Name" } }, &.{}),
        zigui.col(.{ .semantics = &.{
            .role = .button,
            .label = "Go",
            .flags = .{ .focused = true },
        } }, &.{}),
    }));
    _ = try t.collect_semantics();
    try std.testing.expectEqual(@as(u32, 0), edit_field(t.semantics_state.snapshot().?, true));
}

test "under an open modal only the dialog and what it holds are nodes" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    t.begin(null);
    const modal: semantics.Semantics = .{ .flags = .{ .modal = true }, .label = "Filters" };
    try t.layout(zigui.layers(&.{
        zigui.col(.{}, &.{zigui.text("Body", .{})}),
        zigui.col(.{ .semantics = &modal }, &.{zigui.text("Inside", .{})}),
    }));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const s = st.snapshot().?;
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(fill(st, &held, test_env(1), host_id, &r));
    try std.testing.expectEqual(@as(i32, 1), r.get(slot.child_count));
    const dialog = s.elements[s.exposed_start()];
    try std.testing.expectEqual(@as(i32, @intCast(dialog.id)), r.child(0));
    try std.testing.expect(!fill(st, &held, test_env(1), @intCast(s.elements[0].id), &r));
    try std.testing.expectEqual(@as(?u32, null), held.get(s.elements[0].id));
    try std.testing.expect(fill(st, &held, test_env(1), @intCast(dialog.id), &r));
    try std.testing.expect(r.get(slot.bits) & bit.pane != 0);
    try std.testing.expectEqual(@as(i32, 1), r.get(slot.child_count));
}

test "the announcer is a node only while it has something to say, and a full buffer cuts text" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 100, 100);
    defer t.deinit();
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{zigui.text("Hi", .{})}));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(!fill(st, &held, test_env(1), announcer_id, &r));
    var env = test_env(1);
    env.announcement = "Copied";
    try std.testing.expect(fill(st, &held, env, announcer_id, &r));
    try std.testing.expectEqualStrings("Copied", r.string(1));
    try std.testing.expectEqual(@as(i32, 1), r.get(slot.live));
    try std.testing.expect(fill(st, &held, env, host_id, &r));
    try std.testing.expectEqual(announcer_id, r.child(1));

    var small: [record_min + 3]u8 align(4) = undefined;
    var cut = Record{ .buf = &small };
    cut.len = record_min;
    try std.testing.expectEqual(@as(usize, 2), cut.put_str("ab\u{e9}cd")); // never half an é
}

test "an action runs with the identity read, so an id taken by another control is refused" {
    if (comptime !semantics.enabled) return error.SkipZigTest;
    var t = testing_layout.Layout.init(std.testing.allocator, 400, 400);
    defer t.deinit();
    const Count = struct {
        hits: u32 = 0,
        fn hit(c: *@This()) void {
            c.hits += 1;
        }
        fn box(c: *@This(), label: []const u8) *zigui.Node {
            return zigui.col(.{ .on_click = zigui.on(@This(), hit), .click_ctx = c }, &.{
                zigui.text(label, .{}),
            });
        }
    };
    var cancel: Count = .{};
    var delete: Count = .{};
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{cancel.box("Cancel")}));
    _ = try t.collect_semantics();
    const st = &t.semantics_state;
    const id: i32 = @intCast(st.snapshot().?.elements[0].id);
    var buf: [4096]u8 align(4) = undefined;
    var r = Record{ .buf = &buf };
    var held: Held = .{};
    try std.testing.expect(!run(st, &held, id, .click)); // never read: nothing held
    try std.testing.expect(fill(st, &held, test_env(1), id, &r));
    try std.testing.expect(run(st, &held, id, .click));
    try std.testing.expectEqual(@as(u32, 1), cancel.hits);

    // A Delete built before it takes the id the service holds as Cancel.
    t.begin(null);
    try t.layout(zigui.col(.{}, &.{ delete.box("Delete"), cancel.box("Cancel") }));
    _ = try t.collect_semantics();
    try std.testing.expectEqual(@as(u32, @intCast(id)), st.snapshot().?.elements[0].id);
    try std.testing.expect(!run(st, &held, id, .click));
    try std.testing.expectEqual(@as(u32, 0), delete.hits);
}

test "a batch reads the tree first, then changed, live and the announcement" {
    var c: semantics.Change = .{};
    c.changed[0] = 5;
    c.changed_count = 1;
    c.live[0] = 7;
    c.live_count = 1;
    c.announce = true;
    var buf: [events_max]Event = undefined;
    const a = plan(&c, &buf);
    try std.testing.expectEqual(@as(usize, 3), a.len);
    try std.testing.expectEqual(EventKind.changed, a[0].kind);
    try std.testing.expectEqual(@as(i32, 5), a[0].id);
    try std.testing.expectEqual(EventKind.live, a[1].kind);
    try std.testing.expectEqual(EventKind.announce, a[2].kind);

    c.structure = true; // the window is re-read: its changed nodes with it
    const b = plan(&c, &buf);
    try std.testing.expectEqual(EventKind.structure, b[0].kind);
    try std.testing.expectEqual(EventKind.live, b[1].kind);

    c.screen = true; // a new screen moves the reader to its first element
    c.focus = 9;
    const d = plan(&c, &buf);
    try std.testing.expectEqual(EventKind.screen, d[0].kind);
    try std.testing.expectEqual(@as(i32, 9), d[0].id);
    try std.testing.expectEqual(EventKind.live, d[1].kind);

    var full: semantics.Change = .{ .changed_overflow = true };
    for (0..semantics.changed_ids_max) |i| full.changed[i] = @intCast(i + 1);
    full.changed_count = semantics.changed_ids_max;
    try std.testing.expectEqual(@as(usize, 1), plan(&full, &buf).len); // overflow: the window
}
