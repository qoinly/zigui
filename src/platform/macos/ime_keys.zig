// Which key-downs the input method sees, and which still reach the app after it.
const std = @import("std");

pub const Key = struct {
    types: bool, // a character key, not Enter, an arrow or the like
    cmd: bool = false,
    ctrl: bool = false,
    repeat: bool = false,
};

// Mid-composition every key but a Cmd shortcut is the input method's first: Enter confirms,
// arrows pick a candidate, Escape cancels. Otherwise only typing is, and not a held key: AppKit
// would open its accent menu and stop the repeat.
pub fn offered(key: Key, composing: bool) bool {
    if (key.cmd) return false;
    if (composing) return true;
    return key.types and !key.ctrl and !key.repeat;
}

// What the text client was asked for while the input method had the key.
pub const Answer = struct {
    typed: bool = false, // text was inserted or composed
    command: bool = false, // the key was handed back as an editing command
};

// A key nothing came of still goes to the app, unless a composition kept it: moving through
// candidates calls nothing.
pub fn passed_on(answer: Answer, composing: bool) bool {
    return answer.command or !(answer.typed or composing);
}

const letter: Key = .{ .types = true };
const enter: Key = .{ .types = false };
const ctrl_letter: Key = .{ .types = true, .ctrl = true };
const cmd_letter: Key = .{ .types = true, .cmd = true };
const held_letter: Key = .{ .types = true, .repeat = true };

test "outside a composition only typing goes to the input method" {
    try std.testing.expect(offered(letter, false));
    try std.testing.expect(!offered(enter, false));
    try std.testing.expect(!offered(ctrl_letter, false));
    try std.testing.expect(!offered(cmd_letter, false));
    try std.testing.expect(!offered(held_letter, false));
}

test "a composition gets every key first, but not Cmd shortcuts" {
    for ([_]Key{ letter, enter, ctrl_letter, held_letter }) |key| {
        try std.testing.expect(offered(key, true));
    }
    try std.testing.expect(!offered(cmd_letter, true));
}

test "a key reaches the app only when the input method hands it back or ignores it" {
    try std.testing.expect(!passed_on(.{ .typed = true }, false));
    try std.testing.expect(!passed_on(.{ .typed = true }, true)); // confirmed
    try std.testing.expect(!passed_on(.{}, true)); // picked a candidate
    try std.testing.expect(passed_on(.{ .typed = true, .command = true }, true));
    try std.testing.expect(passed_on(.{}, false));
}
