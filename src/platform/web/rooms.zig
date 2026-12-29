const std = @import("std");

// Where the last frame could still scroll, so that the page gets a wheel the app has no use for.
const ROOMS_MAX: usize = 64;
// Less than this is rounding, not something left to see.
const REST_PT: f32 = 0.5;

const Room = struct {
    view: [4]f32,
    axis: u2,
    before: f32,
    after: f32,
};

var g_rooms: [ROOMS_MAX]Room = undefined;
var g_rooms_len: usize = 0;
var g_is_full: bool = false;

pub fn clear() void {
    g_rooms_len = 0;
    g_is_full = false;
}

// `axis` is 0 across, 1 down, and 2 for what goes across as a wheel turns down: a finger that
// goes down does not move it.
pub fn add(view: [4]f32, axis: u2, pos: f32, max: f32) void {
    std.debug.assert(axis <= 2);
    std.debug.assert(max >= 0);
    std.debug.assert(!std.math.isNan(pos));
    if (max <= REST_PT) return;
    if (g_rooms_len == ROOMS_MAX) {
        g_is_full = true;
        return;
    }
    g_rooms[g_rooms_len] = .{ .view = view, .axis = axis, .before = pos, .after = max - pos };
    g_rooms_len += 1;
}

// Whether a wheel, or a finger, scrolls something under the point along the axis by `delta`,
// positive towards the end; 0 asks for either way. With more scrolls than there is room for,
// the app keeps every wheel.
pub fn has(by: enum { wheel, finger }, axis: u1, x: f32, y: f32, delta: f32) bool {
    std.debug.assert(g_rooms_len <= ROOMS_MAX);
    if (g_is_full) return true;
    for (g_rooms[0..g_rooms_len]) |room| {
        const is_turned = by == .wheel and axis == 1 and room.axis == 2;
        if (room.axis != axis and !is_turned) continue;
        const v = room.view;
        if (x < v[0] or x >= v[0] + v[2] or y < v[1] or y >= v[1] + v[3]) continue;
        if (delta <= 0 and room.before > REST_PT) return true;
        if (delta >= 0 and room.after > REST_PT) return true;
    }
    return false;
}

test "a wheel is taken only where something can still scroll that way" {
    defer clear();
    clear();
    try std.testing.expect(!has(.wheel, 1, 10, 10, 5));
    add(.{ 0, 0, 100, 100 }, 1, 0, 50);
    try std.testing.expect(has(.wheel, 1, 10, 10, 5));
    try std.testing.expect(!has(.wheel, 1, 10, 10, -5)); // at its top
    try std.testing.expect(has(.wheel, 1, 10, 10, 0));
    try std.testing.expect(!has(.wheel, 0, 10, 10, 0)); // across
    try std.testing.expect(!has(.wheel, 1, 100, 10, 5)); // beside it
    add(.{ 0, 0, 200, 200 }, 1, 20, 50);
    try std.testing.expect(has(.wheel, 1, 10, 10, -5)); // the scroll around it
    add(.{ 300, 0, 100, 40 }, 2, 0, 50);
    try std.testing.expect(has(.wheel, 1, 310, 10, 5)); // a tab bar
    try std.testing.expect(!has(.finger, 1, 310, 10, 5));
    for (0..ROOMS_MAX) |_| add(.{ 0, 0, 1, 1 }, 0, 0, 5);
    try std.testing.expect(has(.wheel, 1, 900, 900, 5));
}
