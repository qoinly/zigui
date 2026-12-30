// What an input method sends over zwp_text_input_v3 between two `done` events.
const std = @import("std");
const custom_shell = @import("../../custom_shell.zig");

// A Wayland message is at most 4 KB, so any commit fits.
const TEXT_MAX = 4096;

const Text = struct {
    bytes: [TEXT_MAX]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Text, sent: ?[*:0]const u8) void {
        const all = if (sent) |s| std.mem.span(s) else "";
        const kept = all[0..custom_shell.whole_chars(all[0..@min(all.len, TEXT_MAX)])];
        std.debug.assert(kept.len <= TEXT_MAX);
        @memcpy(self.bytes[0..kept.len], kept);
        self.len = kept.len;
    }
};

pub const Pending = struct {
    commit: Text = .{},
    preedit: Text = .{},

    pub fn clear(self: *Pending) void {
        self.commit.len = 0;
        self.preedit.len = 0;
    }

    // At `done` the commit goes in first and the new composition after it; a `done` without a
    // composition ends the one on screen. `target` has type_text and set_preedit.
    pub fn apply(self: *Pending, target: anytype) void {
        std.debug.assert(self.commit.len <= TEXT_MAX);
        std.debug.assert(self.preedit.len <= TEXT_MAX);
        target.type_text(self.commit.bytes[0..self.commit.len]);
        target.set_preedit(self.preedit.bytes[0..self.preedit.len]);
        self.clear();
    }
};

const TestTarget = struct {
    log: [64]u8 = undefined,
    len: usize = 0,

    fn add(self: *TestTarget, mark: u8, text: []const u8) void {
        self.log[self.len] = mark;
        @memcpy(self.log[self.len + 1 ..][0..text.len], text);
        self.len += 1 + text.len;
    }

    pub fn type_text(self: *TestTarget, text: []const u8) void {
        self.add('+', text);
    }

    pub fn set_preedit(self: *TestTarget, text: []const u8) void {
        self.add('?', text);
    }
};

test "done commits before it shows the new composition, whichever came first" {
    var pending: Pending = .{};
    var target: TestTarget = .{};
    pending.preedit.set("hao");
    pending.commit.set("\u{4f60}");
    pending.apply(&target);
    try std.testing.expectEqualStrings("+\u{4f60}?hao", target.log[0..target.len]);
    // The next done brings nothing: no second commit, and the composition ends.
    target.len = 0;
    pending.apply(&target);
    try std.testing.expectEqualStrings("+?", target.log[0..target.len]);
}

test "a commit past the buffer is cut at a whole character, and a null one is empty" {
    var pending: Pending = .{};
    var long: [TEXT_MAX + 3:0]u8 = undefined;
    for (0..TEXT_MAX / 3 + 1) |i| long[i * 3 ..][0..3].* = "\u{65e5}".*;
    long[(TEXT_MAX / 3 + 1) * 3] = 0;
    pending.commit.set(&long);
    try std.testing.expectEqual(@as(usize, TEXT_MAX / 3 * 3), pending.commit.len);
    pending.commit.set(null);
    try std.testing.expectEqual(@as(usize, 0), pending.commit.len);
}
