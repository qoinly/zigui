const std = @import("std");

// What napi.device.secure_screen remembers of the state it handed the activity, apart from JNI
// so a host test can reach it. A state is only remembered once the call went through: one that
// threw (or reached no activity) is asked again with the next frame.
pub fn needed(last: ?bool, on: bool) bool {
    const was = last orelse return true;
    return was != on;
}

pub fn remembered(last: ?bool, on: bool, threw: bool) ?bool {
    if (threw) return last;
    return on;
}

test "a state is handed over until one call went through, then only when it changes" {
    try std.testing.expect(needed(null, false));
    try std.testing.expect(needed(null, true));
    try std.testing.expect(!needed(true, true));
    try std.testing.expect(!needed(false, false));
    try std.testing.expect(needed(true, false));
    try std.testing.expect(needed(false, true));
}

test "a call that threw leaves what was remembered as it was" {
    try std.testing.expectEqual(@as(?bool, null), remembered(null, true, true));
    try std.testing.expectEqual(@as(?bool, false), remembered(false, true, true));
    try std.testing.expectEqual(@as(?bool, true), remembered(true, false, true));
    try std.testing.expectEqual(@as(?bool, true), remembered(null, true, false));
    try std.testing.expectEqual(@as(?bool, false), remembered(true, false, false));
}

test "a throw on the first call is asked again, on the call after it" {
    var last: ?bool = null;
    last = remembered(last, true, true);
    try std.testing.expect(needed(last, true));
    last = remembered(last, true, false);
    try std.testing.expect(!needed(last, true));
}
