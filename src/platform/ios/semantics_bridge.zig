// The semantics bridge for UIKit: VoiceOver, Switch Control and Voice Control read the frame's
// semantics table through UIAccessibilityElement objects held by the Metal view.
//
// The view answers accessibilityElements with a flat array in reading order (the table's modal
// cut keeps a sheet's background out). Each element is a thin ZiguiSemanticsElement holding only
// its id; label, value, traits and frame are read from the current table on every query, so a
// frame that only moves things costs UIKit nothing. The array is rebuilt when the table's
// structure changes. A focused text field is the real UITextField in its slot, so VoiceOver
// edits a UIKit field.

const std = @import("std");
const objc = @import("../macos/objc.zig");
const semantics = @import("../../semantics.zig");
const display_link = @import("display_link.zig");
const custom_shell = @import("custom_shell.zig");

const Id = objc.Id;
const Sel = objc.Sel;
const State = semantics.State;
const Element = semantics.Element;
const Role = semantics.Role;

extern "c" fn UIAccessibilityIsVoiceOverRunning() bool;
extern "c" fn UIAccessibilityIsSwitchControlRunning() bool;
extern "c" fn UIAccessibilityPostNotification(notification: u32, argument: ?Id) void;
extern "c" fn UIAccessibilityConvertFrameToScreenCoordinates(
    rect: objc.NSRect,
    view: Id,
) objc.NSRect;
extern "c" var UIAccessibilityLayoutChangedNotification: u32;
extern "c" var UIAccessibilityScreenChangedNotification: u32;
extern "c" var UIAccessibilityAnnouncementNotification: u32;
extern "c" var UIAccessibilityPageScrolledNotification: u32;
extern "c" const UIAccessibilityVoiceOverStatusDidChangeNotification: Id;
extern "c" const UIAccessibilitySwitchControlStatusDidChangeNotification: Id;
extern "c" const UIAccessibilitySpeechAttributeQueueAnnouncement: Id;
extern "c" var UIAccessibilityTraitButton: u64;
extern "c" var UIAccessibilityTraitLink: u64;
extern "c" var UIAccessibilityTraitHeader: u64;
extern "c" var UIAccessibilityTraitImage: u64;
extern "c" var UIAccessibilityTraitStaticText: u64;
extern "c" var UIAccessibilityTraitSelected: u64;
extern "c" var UIAccessibilityTraitNotEnabled: u64;
extern "c" var UIAccessibilityTraitAdjustable: u64;
extern "c" var UIAccessibilityTraitUpdatesFrequently: u64;
extern "c" var UIAccessibilityTraitSearchField: u64;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

// UIKit has no public trait for a text field that is not a UITextField. This bit is UIKit's own
// text-entry trait (WebKit sets it on its fields); VoiceOver then says "text field" (verified:
// the simulator's accessibility tree reports AXTextField for it).
const trait_text_entry: u64 = 1 << 18;

// RTLD_DEFAULT on Darwin.
const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
const utf8_encoding: objc.NSUInteger = 4; // NSUTF8StringEncoding
// UIAccessibilityScrollDirection: right 1, left 2, up 3, down 4, next 5, previous 6.
const scroll_up: isize = 3;
const scroll_next: isize = 5;
const scroll_down: isize = 4;
const scroll_previous: isize = 6;
const id_ivar = "zigui_id";
// What the element was when VoiceOver last read it (semantics Element.identity): handed back to
// perform, which refuses if the id has since moved onto another control.
const identity_ivar = "zigui_identity";

// One window on iOS: the state of the window whose view this is.
var g_state: ?*State = null;
var g_element_class: ?objc.Class = null;
var g_observer: ?Id = null;
// UIAccessibilityTraitToggleButton is iOS 17+; a strong reference would not load on 15-16.
var g_toggle_trait: u64 = 0;

// The array the view hands out, kept until the structure changes. Its elements are held in
// the pool by id so focus survives a rebuild.
var g_array: ?Id = null;
var g_array_structure: u64 = 0;
var g_array_start: u16 = 0;
// The text field whose real UITextField stands in the array (0: none), and the one VoiceOver
// was last told about.
var g_array_field: u32 = 0;
var g_published_field: u32 = 0;
// The Metal view, from its first query; it fills the window for the app's life.
var g_view: ?Id = null;
var g_pool_ids: [semantics.max_elements]u32 = undefined;
var g_pool_objects: [semantics.max_elements]Id = undefined;
var g_pool_len: u16 = 0;

// ---- the contract semantics.zig calls ----------------------------------------------------

pub fn attach(st: *State) void {
    std.debug.assert(st.paint != null);
    std.debug.assert(g_state == null or g_state == st);
    g_state = st;
    if (dlsym(rtld_default, "UIAccessibilityTraitToggleButton")) |p| {
        g_toggle_trait = @as(*const u64, @ptrCast(@alignCast(p))).*;
    }
    observe_status();
    semantics.set_signal(st, assistive_running());
}

pub fn detach(st: *State) void {
    std.debug.assert(g_state == st);
    g_state = null;
    release_pool();
    if (g_array) |old| objc.msg_send(void, old, "release", .{});
    g_array = null;
    g_array_structure = 0;
    g_array_field = 0;
    g_published_field = 0;
    g_view = null;
    std.debug.assert(g_pool_len == 0);
}

pub fn publish(st: *State, change: *const semantics.Change) void {
    std.debug.assert(g_state == st);
    std.debug.assert(change.any());
    // Rebuilt first, so a sheet that just opened has objects for the notifications to name.
    _ = current_array(st);
    if (change.screen) {
        const focus = if (change.focus != 0) element_object(change.focus) else null;
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, focus);
    } else if (change.structure or change.changed_overflow) {
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, null);
    }
    for (change.live[0..change.live_count]) |id| {
        const e = st.find(id) orelse continue;
        const s = st.snapshot().?;
        const spoken = e.value.len > 0 and !e.flags.sensitive;
        const text = if (spoken) s.string(e.value) else s.string(e.label);
        announce(text, e.flags.live == .polite);
    }
    if (change.announce) announce(st.announcement(), st.announce_live == .polite);
    publish_field();
}

// The focused field changed: VoiceOver moves to the real UITextField now in its slot, or back
// to the field's element once it no longer edits.
fn publish_field() void {
    if (g_array_field == g_published_field) return;
    const target: ?Id = if (g_array_field != 0)
        custom_shell.native_field()
    else
        element_object(g_published_field);
    g_published_field = g_array_field;
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, target);
}

// ---- installed on the Metal view ---------------------------------------------------------

pub fn add_view_methods(cls: objc.Class) void {
    const elements = objc.sel("accessibilityElements");
    _ = objc.class_addMethod(cls, elements, @ptrCast(&view_elements), "@@:");
    _ = objc.class_addMethod(cls, objc.sel("isAccessibilityElement"), @ptrCast(&returns_no), "B@:");
}

fn returns_no(_: Id, _: Sel) callconv(.c) objc.BOOL {
    return objc.NO;
}

fn view_elements(view: Id, _: Sel) callconv(.c) ?Id {
    std.debug.assert(@intFromPtr(view) != 0);
    std.debug.assert(g_view == null or g_view == view);
    g_view = view;
    const st = g_state orelse return null;
    const was_collecting = st.collecting;
    semantics.note_query(st);
    if (!was_collecting) wake(); // the first query: a frame fills the table
    return current_array(st) orelse empty_array();
}

// The array for the current table, rebuilt when its structure, modal cut or edited field changed.
fn current_array(st: *const State) ?Id {
    std.debug.assert(g_pool_len <= semantics.max_elements);
    const view = g_view orelse return null;
    const s = st.snapshot() orelse return null;
    const field = custom_shell.native_field();
    const field_id = if (field != null) focused_field(s) else 0;
    const same = g_array != null and g_array_structure == s.structure_hash and
        g_array_start == s.exposed_start() and g_array_field == field_id;
    if (!same) rebuild(view, s, if (field_id != 0) field else null);
    g_array_field = field_id;
    return g_array;
}

fn focused_field(s: *const semantics.Snapshot) u32 {
    for (s.exposed()) |*e| {
        if (e.role == .text_field and e.flags.focused) return e.id;
    }
    return 0;
}

fn empty_array() ?Id {
    const NSArray = objc.get_class("NSArray") orelse return null;
    return objc.msg_send(Id, NSArray, "array", .{});
}

fn rebuild(view: Id, s: *const semantics.Snapshot, field: ?Id) void {
    std.debug.assert(s.count <= semantics.max_elements);
    std.debug.assert(@intFromPtr(view) != 0);
    const NSMutableArray = objc.get_class("NSMutableArray") orelse return;
    const list = objc.msg_send(Id, objc.msg_send(Id, NSMutableArray, "alloc", .{}), "init", .{});
    var ids: [semantics.max_elements]u32 = undefined;
    var objects: [semantics.max_elements]Id = undefined;
    var n: u16 = 0;
    for (s.exposed()) |*e| {
        if (!readable(e)) continue;
        std.debug.assert(n < semantics.max_elements);
        if (e.role == .text_field and e.flags.focused) if (field) |f| {
            // One UITextField serves every field: it reads as the one it now edits.
            objc.msg_send(void, f, "setAccessibilityLabel:", .{ns_string(s.string(e.label))});
            objc.msg_send(void, list, "addObject:", .{f});
            continue;
        };
        const obj = take_pooled(e.id) orelse make_element(view, e) orelse continue;
        ids[n] = e.id;
        objects[n] = obj;
        n += 1;
        objc.msg_send(void, list, "addObject:", .{obj});
    }
    release_pool();
    @memcpy(g_pool_ids[0..n], ids[0..n]);
    @memcpy(g_pool_objects[0..n], objects[0..n]);
    g_pool_len = n;
    if (g_array) |old| objc.msg_send(void, old, "release", .{});
    g_array = list;
    g_array_structure = s.structure_hash;
    g_array_start = s.exposed_start();
    std.debug.assert(g_pool_len == n);
}

// Containers with nothing to say are not stops on a flat list; a titled dialog or group is.
fn readable(e: *const Element) bool {
    return switch (e.role) {
        .none, .scroll_area, .list => false,
        .dialog, .group, .row, .tab_bar => e.label.len > 0,
        else => true,
    };
}

// Moves an element out of the pool (it is reused); null when the id is new.
fn take_pooled(id: u32) ?Id {
    std.debug.assert(id != 0);
    std.debug.assert(g_pool_len <= semantics.max_elements);
    for (g_pool_ids[0..g_pool_len], 0..) |pid, i| {
        if (pid != id) continue;
        const obj = g_pool_objects[i];
        g_pool_ids[i] = 0;
        return obj;
    }
    return null;
}

// Releases what the rebuild did not take: elements that left the screen.
fn release_pool() void {
    std.debug.assert(g_pool_len <= semantics.max_elements);
    defer std.debug.assert(g_pool_len == 0);
    for (g_pool_ids[0..g_pool_len], g_pool_objects[0..g_pool_len]) |pid, obj| {
        if (pid != 0) objc.msg_send(void, obj, "release", .{});
    }
    g_pool_len = 0;
}

fn element_object(id: u32) ?Id {
    std.debug.assert(id != 0);
    for (g_pool_ids[0..g_pool_len], g_pool_objects[0..g_pool_len]) |pid, obj| {
        if (pid == id) return obj;
    }
    return null;
}

// ---- ZiguiSemanticsElement ---------------------------------------------------------------

fn make_element(view: Id, e: *const Element) ?Id {
    std.debug.assert(e.id != 0);
    const cls = element_class() orelse return null;
    const obj = objc.msg_send(Id, objc.alloc(cls), "initWithAccessibilityContainer:", .{view});
    objc.set_ivar(obj, id_ivar, @as(?*anyopaque, @ptrFromInt(e.id)));
    remember_identity(obj, e);
    objc.msg_send(void, obj, "setIsAccessibilityElement:", .{objc.YES});
    return obj;
}

fn element_class() ?objc.Class {
    if (g_element_class) |c| return c;
    const Base = objc.get_class("UIAccessibilityElement") orelse return null;
    const cls = objc.objc_allocateClassPair(Base, "ZiguiSemanticsElement", 0) orelse return null;
    const word_align = @ctz(@as(usize, @alignOf(usize)));
    _ = objc.class_addIvar(cls, id_ivar, @sizeOf(usize), word_align, "^v");
    _ = objc.class_addIvar(cls, identity_ivar, @sizeOf(usize), word_align, "^v");
    add(cls, "accessibilityLabel", &get_label, "@@:");
    add(cls, "accessibilityValue", &get_value, "@@:");
    add(cls, "accessibilityHint", &get_hint, "@@:");
    add(cls, "accessibilityTraits", &get_traits, "Q@:");
    add(cls, "accessibilityFrame", &get_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
    add(cls, "accessibilityActivate", &do_activate, "B@:");
    add(cls, "accessibilityIncrement", &do_increment, "v@:");
    add(cls, "accessibilityDecrement", &do_decrement, "v@:");
    add(cls, "accessibilityPerformEscape", &do_escape, "B@:");
    add(cls, "accessibilityScroll:", &do_scroll, "B@:q");
    add(cls, "accessibilityElementDidBecomeFocused", &did_focus, "v@:");
    objc.objc_registerClassPair(cls);
    g_element_class = cls;
    return cls;
}

fn add(cls: objc.Class, name: [:0]const u8, imp: *const anyopaque, types: [:0]const u8) void {
    _ = objc.class_addMethod(cls, objc.sel(name), imp, types.ptr);
}

fn element_id(self: Id) u32 {
    var value: ?*anyopaque = null;
    _ = objc.object_getInstanceVariable(self, id_ivar, &value);
    const id: u32 = @truncate(@intFromPtr(value));
    std.debug.assert(id != 0); // make_element stored it
    std.debug.assert(id <= 0x7fff_ffff);
    return id;
}

// The element behind an object, in the current table; null once it left the screen.
fn lookup(self: Id) ?*const Element {
    const st = g_state orelse return null;
    semantics.note_query(st);
    return st.find(element_id(self));
}

fn remember_identity(self: Id, e: *const Element) void {
    std.debug.assert(e.id != 0);
    objc.set_ivar(self, identity_ivar, @as(?*anyopaque, @ptrFromInt(@as(usize, e.identity) + 1)));
}

fn recalled_identity(self: Id) u32 {
    var value: ?*anyopaque = null;
    _ = objc.object_getInstanceVariable(self, identity_ivar, &value);
    const stored = @intFromPtr(value);
    std.debug.assert(stored != 0); // make_element stored one
    return @truncate(stored - 1);
}

fn get_label(self: Id, _: Sel) callconv(.c) ?Id {
    const e = lookup(self) orelse return null;
    remember_identity(self, e);
    return ns_string(g_state.?.snapshot().?.string(e.label));
}

fn get_value(self: Id, _: Sel) callconv(.c) ?Id {
    const e = lookup(self) orelse return null;
    const s = g_state.?.snapshot().?;
    // A secret behind its dots has no value in the tree. One shown on screen is read out like
    // the text it is: UIKit hands a value to assistive technologies only.
    if (e.flags.masked) return null;
    if (e.value.len > 0) return ns_string(s.string(e.value));
    // A switch's value, as UISwitch reports it; a toggle trait alone only says "selected".
    if (e.role == .switch_ or e.role == .checkbox) return switch (e.flags.checked) {
        .on => ns_string("1"),
        .off => ns_string("0"),
        .none, .mixed => null,
    };
    if (e.finite_range() and e.range[1] > e.range[0]) {
        var buf: [16]u8 = undefined;
        const pct = (e.range[2] - e.range[0]) / (e.range[1] - e.range[0]) * 100;
        const shown = std.math.clamp(pct, 0, 100);
        const text = std.fmt.bufPrint(&buf, "{d:.0}%", .{shown}) catch return null;
        return ns_string(text);
    }
    return null;
}

fn get_hint(self: Id, _: Sel) callconv(.c) ?Id {
    const e = lookup(self) orelse return null;
    if (e.hint.len == 0) return null;
    return ns_string(g_state.?.snapshot().?.string(e.hint));
}

fn get_traits(self: Id, _: Sel) callconv(.c) u64 {
    const e = lookup(self) orelse return 0;
    remember_identity(self, e);
    return traits(e);
}

// What UIKit trait a role carries, without UIKit: a pure table the host tests check.
pub const TraitKind = enum {
    none,
    button,
    link,
    header,
    image,
    static_text,
    search_field,
    adjustable,
    toggle,
    text_entry,
};

pub fn trait_kind(role: Role) TraitKind {
    return switch (role) {
        .button, .radio, .tab => .button,
        .link => .link,
        .heading => .header,
        .image => .image,
        .text, .progress => .static_text,
        .search_field => .search_field,
        .slider => .adjustable,
        .checkbox, .switch_ => .toggle,
        .text_field => .text_entry,
        .none, .list, .row, .scroll_area, .dialog, .tab_bar, .group => .none,
    };
}

fn traits(e: *const Element) u64 {
    var t: u64 = switch (trait_kind(e.role)) {
        .none => 0,
        .button => UIAccessibilityTraitButton,
        .link => UIAccessibilityTraitLink,
        .header => UIAccessibilityTraitHeader,
        .image => UIAccessibilityTraitImage,
        .static_text => UIAccessibilityTraitStaticText,
        .search_field => UIAccessibilityTraitSearchField,
        .adjustable => UIAccessibilityTraitAdjustable,
        .toggle => if (g_toggle_trait != 0) g_toggle_trait else UIAccessibilityTraitButton,
        .text_entry => trait_text_entry,
    };
    const on = e.flags.selected or e.flags.checked == .on;
    if (on) t |= UIAccessibilityTraitSelected;
    if (e.flags.disabled) t |= UIAccessibilityTraitNotEnabled;
    if (e.flags.busy) t |= UIAccessibilityTraitUpdatesFrequently;
    std.debug.assert(e.role != .none or t & UIAccessibilityTraitButton == 0);
    return t;
}

test "every role maps to a UIKit trait kind; controls read as buttons or adjustable" {
    try std.testing.expectEqual(TraitKind.button, trait_kind(.radio));
    try std.testing.expectEqual(TraitKind.button, trait_kind(.tab));
    try std.testing.expectEqual(TraitKind.header, trait_kind(.heading));
    try std.testing.expectEqual(TraitKind.adjustable, trait_kind(.slider));
    try std.testing.expectEqual(TraitKind.toggle, trait_kind(.switch_));
    try std.testing.expectEqual(TraitKind.none, trait_kind(.dialog));
    try std.testing.expectEqual(TraitKind.text_entry, trait_kind(.text_field));
    for (std.enums.values(Role)) |r| _ = trait_kind(r);
}

fn get_frame(self: Id, _: Sel) callconv(.c) objc.NSRect {
    const zero = objc.NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } };
    const e = lookup(self) orelse return zero;
    const view = objc.msg_send(?Id, self, "accessibilityContainer", .{}) orelse return zero;
    const window = objc.msg_send(?Id, view, "window", .{}) orelse return zero;
    const r = if (e.visible()) e.clip else e.rect;
    // zigui lays out in the Metal view's own points; the view need not sit at the window origin.
    const local = objc.NSRect{
        .origin = .{ .x = r[0], .y = r[1] },
        .size = .{ .width = r[2], .height = r[3] },
    };
    const nothing: ?Id = null;
    const in_window = objc.msg_send(objc.NSRect, view, "convertRect:toView:", .{ local, nothing });
    return UIAccessibilityConvertFrameToScreenCoordinates(in_window, window);
}

fn act(self: Id, action: semantics.Action) bool {
    std.debug.assert(@intFromPtr(self) != 0);
    const st = g_state orelse return false;
    const done = semantics.perform(st, element_id(self), action, recalled_identity(self));
    if (done) wake();
    return done;
}

fn do_activate(self: Id, _: Sel) callconv(.c) objc.BOOL {
    return if (act(self, .activate)) objc.YES else objc.NO;
}

fn do_increment(self: Id, _: Sel) callconv(.c) void {
    _ = act(self, .increment);
}

fn do_decrement(self: Id, _: Sel) callconv(.c) void {
    _ = act(self, .decrement);
}

fn do_escape(self: Id, _: Sel) callconv(.c) objc.BOOL {
    return if (act(self, .dismiss)) objc.YES else objc.NO;
}

fn do_scroll(self: Id, _: Sel, direction: isize) callconv(.c) objc.BOOL {
    const forward = direction == scroll_up or direction == scroll_next;
    const backward = direction == scroll_down or direction == scroll_previous;
    if (!forward and !backward) return objc.NO;
    if (!act(self, if (forward) .scroll_forward else .scroll_backward)) return objc.NO;
    UIAccessibilityPostNotification(UIAccessibilityPageScrolledNotification, null);
    return objc.YES;
}

// VoiceOver moved onto an element scrolled out of view: bring it in.
fn did_focus(self: Id, _: Sel) callconv(.c) void {
    const e = lookup(self) orelse return;
    if (!e.visible()) _ = act(self, .show);
}

// ---- status and helpers ------------------------------------------------------------------

fn assistive_running() bool {
    return UIAccessibilityIsVoiceOverRunning() or UIAccessibilityIsSwitchControlRunning();
}

fn observe_status() void {
    if (g_observer != null) return;
    const NSObject = objc.get_class("NSObject") orelse return;
    const Center = objc.get_class("NSNotificationCenter") orelse return;
    const cls = objc.objc_allocateClassPair(NSObject, "ZiguiSemanticsObserver", 0) orelse return;
    _ = objc.class_addMethod(cls, objc.sel("statusChanged:"), @ptrCast(&status_changed), "v@:@");
    objc.objc_registerClassPair(cls);
    const obs = objc.msg_send(Id, objc.msg_send(Id, cls, "alloc", .{}), "init", .{});
    const center = objc.msg_send(Id, Center, "defaultCenter", .{});
    const sel = "addObserver:selector:name:object:";
    const nothing: ?Id = null;
    const on_change = objc.sel("statusChanged:");
    const voice_over = UIAccessibilityVoiceOverStatusDidChangeNotification;
    const switch_control = UIAccessibilitySwitchControlStatusDidChangeNotification;
    objc.msg_send(void, center, sel, .{ obs, on_change, voice_over, nothing });
    objc.msg_send(void, center, sel, .{ obs, on_change, switch_control, nothing });
    g_observer = obs;
}

fn status_changed(_: Id, _: Sel, _: Id) callconv(.c) void {
    const st = g_state orelse return;
    semantics.set_signal(st, assistive_running());
    wake();
}

fn wake() void {
    custom_shell.request_redraw();
    display_link.wake_any();
}

fn announce(text: []const u8, polite: bool) void {
    if (text.len == 0) return;
    const str = ns_string(text) orelse return;
    const note = UIAccessibilityAnnouncementNotification;
    if (!polite) return UIAccessibilityPostNotification(note, str);
    const NSNumber = objc.get_class("NSNumber") orelse return;
    const NSDictionary = objc.get_class("NSDictionary") orelse return;
    const NSAttributedString = objc.get_class("NSAttributedString") orelse return;
    const yes = objc.msg_send(Id, NSNumber, "numberWithBool:", .{objc.YES});
    const attrs = objc.msg_send(Id, NSDictionary, "dictionaryWithObject:forKey:", .{
        yes, UIAccessibilitySpeechAttributeQueueAnnouncement,
    });
    const init = "initWithString:attributes:";
    const queued = objc.msg_send(Id, objc.alloc(NSAttributedString), init, .{ str, attrs });
    UIAccessibilityPostNotification(note, queued);
    objc.msg_send(void, queued, "release", .{});
}

// Autoreleased: UIKit's run loop drains it after the query that asked.
fn ns_string(text: []const u8) ?Id {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    const NSString = objc.get_class("NSString") orelse return null;
    const obj = objc.msg_send(?Id, objc.alloc(NSString), "initWithBytes:length:encoding:", .{
        text.ptr, text.len, utf8_encoding,
    }) orelse return null;
    return objc.msg_send(Id, obj, "autorelease", .{});
}
