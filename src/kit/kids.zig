// A child list built on the stack. node.row and node.col copy their children into the arena,
// so this avoids a growing arena list, its abandoned buffers and a second copy.

const std = @import("std");
const Node = @import("../node.zig").Node;

pub fn Kids(comptime cap: usize) type {
    return struct {
        buf: [cap]*Node = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn add(k: *Self, n: *Node) void {
            std.debug.assert(k.len <= cap);
            std.debug.assert(@intFromPtr(n) != 0);
            // A child that does not fit is a caller bug; dropping it would misdraw silently.
            if (k.len == cap) @panic("kids overflow");
            k.buf[k.len] = n;
            k.len += 1;
        }

        pub fn slice(k: *const Self) []const *Node {
            std.debug.assert(k.len <= cap);
            std.debug.assert(cap > 0);
            return k.buf[0..k.len];
        }
    };
}

test "kids: adds in order up to its capacity" {
    var n: Node = undefined;
    var k: Kids(2) = .{};
    k.add(&n);
    k.add(&n);
    try std.testing.expect(k.slice().len == 2);
    try std.testing.expect(k.slice()[1] == &n);
}
