// The soft keyboard for a multi-line editor (custom_shell.show_text_delta). Such an editor
// keeps its own text, caret, selection and undo, and can hold far more than a native field
// should copy every frame, so the keyboard talks to an empty view that conforms to UIKeyInput:
// each insert and delete becomes a key event for the focused editor, the way Android's delta
// mode reports them. No text is mirrored, and nothing runs while no editor is focused.
const std = @import("std");
const objc = @import("../macos/objc.zig");
const shell_types = @import("../linux/shell_types.zig");
const shell = @import("custom_shell.zig");

var g_view: ?objc.Id = null;

// UITextAutocorrectionTypeNo and its kin; UITextAutocapitalizationTypeNone.
const type_no: objc.NSInteger = 1;
const capitalize_none: objc.NSInteger = 0;

// Makes the view first responder under `parent`, raising the keyboard.
pub fn show(parent: objc.Id) bool {
    std.debug.assert(@intFromPtr(parent) != 0);
    const v = ensure_view(parent) orelse return false;
    std.debug.assert(@intFromPtr(v) != 0);
    return objc.msg_send(bool, v, "becomeFirstResponder", .{});
}

// Becomes first responder again if it was resigned (the keyboard dismissed by the user).
pub fn retake() void {
    const v = g_view orelse return;
    std.debug.assert(@intFromPtr(v) != 0);
    std.debug.assert(objc.msg_send(?objc.Id, v, "superview", .{}) != null);
    if (objc.msg_send(bool, v, "isFirstResponder", .{})) return;
    _ = objc.msg_send(bool, v, "becomeFirstResponder", .{});
}

// The view while it holds the keyboard, for dev tools to type through the calls it receives.
pub fn responder() ?objc.Id {
    const v = g_view orelse return null;
    std.debug.assert(@intFromPtr(v) != 0);
    if (!objc.msg_send(bool, v, "isFirstResponder", .{})) return null;
    std.debug.assert(g_view != null);
    return v;
}

pub fn hide() void {
    const v = g_view orelse return;
    std.debug.assert(@intFromPtr(v) != 0);
    const parent = objc.msg_send(?objc.Id, v, "superview", .{});
    std.debug.assert(parent != null); // added once, never removed
    _ = objc.msg_send(bool, v, "resignFirstResponder", .{});
}

fn ensure_view(parent: objc.Id) ?objc.Id {
    std.debug.assert(@intFromPtr(parent) != 0);
    if (g_view) |v| return v;
    const cls = view_class() orelse return null;
    const v = objc.msg_send(objc.Id, objc.alloc(cls), "init", .{});
    std.debug.assert(@intFromPtr(v) != 0);
    // Set before UIKit can ask it anything (adding it may), and kept for the app's life.
    g_view = v;
    objc.msg_send(void, parent, "addSubview:", .{v}); // zero-sized: it only takes keys
    return v;
}

fn view_class() ?objc.Class {
    std.debug.assert(g_view == null); // the class is built once, with the view
    std.debug.assert(objc.get_class("ZiguiKeyInput") == null);
    const UIView = objc.get_class("UIView") orelse return null;
    const cls = objc.objc_allocateClassPair(UIView, "ZiguiKeyInput", 0) orelse return null;
    const key_input = objc.objc_getProtocol("UIKeyInput") orelse return null;
    _ = objc.class_addProtocol(cls, key_input);
    add(cls, "canBecomeFirstResponder", &yes, "B@:");
    add(cls, "hasText", &yes, "B@:"); // so Delete still reports with nothing typed here
    add(cls, "insertText:", &insert_text, "v@:@");
    add(cls, "deleteBackward", &delete_backward, "v@:");
    // Code is typed here: iOS's typing aids would rewrite it ("--" to a dash, quotes curled).
    add(cls, "autocorrectionType", &trait_no, "q@:");
    add(cls, "spellCheckingType", &trait_no, "q@:");
    add(cls, "smartQuotesType", &trait_no, "q@:");
    add(cls, "smartDashesType", &trait_no, "q@:");
    add(cls, "smartInsertDeleteType", &trait_no, "q@:");
    add(cls, "autocapitalizationType", &trait_capitalize_none, "q@:");
    objc.objc_registerClassPair(cls);
    return cls;
}

fn add(cls: objc.Class, name: [:0]const u8, imp: *const anyopaque, types: [*:0]const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(types[0] != 0);
    _ = objc.class_addMethod(cls, objc.sel(name), @ptrCast(imp), types);
}

fn yes(self: objc.Id, _: objc.Sel) callconv(.c) bool {
    std.debug.assert(@intFromPtr(self) != 0);
    std.debug.assert(g_view != null);
    return true;
}

fn trait_no(self: objc.Id, _: objc.Sel) callconv(.c) objc.NSInteger {
    std.debug.assert(@intFromPtr(self) != 0);
    comptime std.debug.assert(type_no == 1);
    return type_no;
}

fn trait_capitalize_none(self: objc.Id, _: objc.Sel) callconv(.c) objc.NSInteger {
    std.debug.assert(@intFromPtr(self) != 0);
    comptime std.debug.assert(capitalize_none == 0);
    return capitalize_none;
}

// The paint loop's key handler queues each event; the redraw wakes the idle loop to apply them.
fn insert_text(self: objc.Id, _: objc.Sel, text: objc.Id) callconv(.c) void {
    std.debug.assert(@intFromPtr(self) != 0);
    std.debug.assert(g_view != null);
    const d = shell.mouse_dispatch() orelse return;
    if (@intFromPtr(text) == 0) return;
    const cstr = objc.msg_send(?[*:0]const u8, text, "UTF8String", .{}) orelse return;
    const view = std.unicode.Utf8View.init(std.mem.span(cstr)) catch return;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| d.on_key(d.ctx, key_for(cp));
    shell.request_redraw();
}

fn delete_backward(self: objc.Id, _: objc.Sel) callconv(.c) void {
    std.debug.assert(@intFromPtr(self) != 0);
    std.debug.assert(g_view != null);
    const d = shell.mouse_dispatch() orelse return;
    d.on_key(d.ctx, .{ .code = .backspace });
    shell.request_redraw();
}

fn key_for(cp: u21) shell_types.KeyEvent {
    std.debug.assert(cp <= 0x10FFFF);
    std.debug.assert(cp < 0xD800 or cp > 0xDFFF); // decoded UTF-8 holds no surrogates
    return switch (cp) {
        '\n', '\r' => .{ .code = .enter },
        '\t' => .{ .code = .tab },
        else => .{ .code = .char, .ch = cp },
    };
}
