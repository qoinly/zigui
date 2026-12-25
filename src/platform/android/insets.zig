// The rule for which system-bar insets a surface keeps, kept apart from the JNI so it can be
// tested anywhere.

const std = @import("std");

pub const Insets = struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };

fn none(i: Insets) bool {
    return i.left == 0 and i.top == 0 and i.right == 0 and i.bottom == 0;
}

fn assert_non_negative(i: Insets) void {
    std.debug.assert(i.left >= 0);
    std.debug.assert(i.top >= 0);
    std.debug.assert(i.right >= 0);
    std.debug.assert(i.bottom >= 0);
}

// The insets after a read of the window's own (a new surface, a content rect change). One of
// none, while insets are known, is a window between states (its bars hidden for a moment): the
// known ones stay until the listener reports the new ones.
pub fn after_read(have: Insets, read: Insets) Insets {
    assert_non_negative(have);
    assert_non_negative(read);
    if (none(read) and !none(have)) return have;
    return read;
}

// The insets after the insets listener's report, which is how the bars are now, none included;
// null when nothing changed, so no frame is laid out again for it.
pub fn after_report(have: Insets, report: Insets) ?Insets {
    assert_non_negative(have);
    assert_non_negative(report);
    if (std.meta.eql(have, report)) return null;
    return report;
}

test "a read of no insets keeps the known ones; the listener's word is taken, none included" {
    const bars = Insets{ .top = 63, .bottom = 84 };
    const zero = Insets{};
    // Reads.
    try std.testing.expectEqual(bars, after_read(zero, bars));
    try std.testing.expectEqual(bars, after_read(bars, zero)); // bars hidden for a moment
    try std.testing.expectEqual(Insets{ .bottom = 84 }, after_read(bars, .{ .bottom = 84 }));
    try std.testing.expectEqual(zero, after_read(zero, zero));
    // Reports.
    try std.testing.expectEqual(@as(?Insets, zero), after_report(bars, zero)); // a real none
    try std.testing.expectEqual(@as(?Insets, bars), after_report(zero, bars));
    try std.testing.expectEqual(@as(?Insets, null), after_report(bars, bars)); // no redraw
}
