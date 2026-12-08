// A hardware keyboard (an iPad's keyboard case, a Bluetooth one): its presses reach the root
// view controller through the responder chain and become the kit's key events, so app shortcuts
// (Cmd+K, Cmd+Return) and arrow keys work as on the desktop, one event per press (no repeat).
// What a text holder already types is left to it (key_filter.zig).
const std = @import("std");
const objc = @import("../macos/objc.zig");
const shell_types = @import("../linux/shell_types.zig");
const shell = @import("custom_shell.zig");
const key_filter = @import("key_filter.zig");

const KeyEvent = shell_types.KeyEvent;

// UIKeyModifierFlags.
const flag_shift: objc.NSInteger = 1 << 17;
const flag_control: objc.NSInteger = 1 << 18;
const flag_alternate: objc.NSInteger = 1 << 19;
const flag_command: objc.NSInteger = 1 << 20;

// A press set holds the keys that went down together; more than this is a rolled-over mash.
const presses_max: usize = 8;

// The key events a press set makes for the kit, and whether that is every press in the set.
const Taken = struct {
    events: [presses_max]KeyEvent = undefined,
    len: usize = 0,
    all: bool = false,
};

fn take(presses: objc.Id) Taken {
    std.debug.assert(@intFromPtr(presses) != 0);
    const all = objc.msg_send(objc.Id, presses, "allObjects", .{});
    const count: usize = objc.msg_send(objc.NSUInteger, all, "count", .{});
    const holder = shell.keyboard_holder();
    var out: Taken = .{};
    for (0..@min(count, presses_max)) |i| {
        const press = objc.msg_send(objc.Id, all, "objectAtIndex:", .{@as(objc.NSUInteger, i)});
        const ev = event_for(press) orelse continue;
        if (!key_filter.forwarded(ev, holder)) continue;
        out.events[out.len] = ev;
        out.len += 1;
    }
    std.debug.assert(out.len <= presses_max);
    out.all = count > 0 and out.len == count;
    return out;
}

// pressesBegan:withEvent:. True when every press became a key event; the caller hands any other
// set to the next responder, so the system keeps its own shortcuts.
pub fn presses_began(presses: objc.Id) bool {
    std.debug.assert(@intFromPtr(presses) != 0);
    const d = shell.mouse_dispatch() orelse return false;
    const taken = take(presses);
    for (taken.events[0..taken.len]) |ev| d.on_key(d.ctx, ev);
    if (taken.len > 0) shell.request_redraw();
    std.debug.assert(taken.len <= presses_max);
    return taken.all;
}

// pressesChanged, pressesEnded and pressesCancelled: the same set the began call kept from the
// next responder stays with it, so no responder sees an end without its begin.
pub fn presses_kept(presses: objc.Id) bool {
    std.debug.assert(@intFromPtr(presses) != 0);
    if (shell.mouse_dispatch() == null) return false;
    const taken = take(presses);
    std.debug.assert(!taken.all or taken.len > 0);
    return taken.all;
}

fn event_for(press: objc.Id) ?KeyEvent {
    std.debug.assert(@intFromPtr(press) != 0);
    const key = objc.msg_send(?objc.Id, press, "key", .{}) orelse return null;
    const flags = objc.msg_send(objc.NSInteger, key, "modifierFlags", .{});
    const mods: shell_types.KeyMods = .{
        .cmd = flags & flag_command != 0,
        .shift = flags & flag_shift != 0,
        .alt = flags & flag_alternate != 0,
        .ctrl = flags & flag_control != 0,
    };
    const usage = objc.msg_send(objc.NSInteger, key, "keyCode", .{});
    if (usage < 0) return null;
    if (key_filter.code_for_usage(usage)) |code| return .{ .code = code, .mods = mods };
    // With a modifier held, the base key names the shortcut (Option+K types a different glyph).
    const chord = mods.cmd or mods.ctrl or mods.alt;
    const sel = if (chord) "charactersIgnoringModifiers" else "characters";
    const text = objc.msg_send(?objc.Id, key, sel, .{}) orelse return null;
    const cstr = objc.msg_send(?[*:0]const u8, text, "UTF8String", .{}) orelse return null;
    const ch = key_filter.single_codepoint(std.mem.span(cstr)) orelse return null;
    std.debug.assert(ch != 0);
    return .{ .code = .char, .ch = ch, .mods = mods };
}
