// Haptic feedback. `feedback` plays the system pattern for its meaning through the
// UIKit feedback generators; iOS has no duration-based vibration, so `vibrate` is one
// medium impact. Both are no-ops without a Taptic Engine (the simulator, older devices).
const std = @import("std");
const objc = @import("../../macos/objc.zig");
const Feedback = @import("../../../napi/haptics.zig").Feedback;
const Id = objc.Id;

// One generator per pattern, made on first use and kept: a fresh one per tap would be an
// allocation and a Taptic Engine spin-up each time. UIKit calls run on the main thread,
// as the paint loop does, so these need no lock.
var selection_gen: ?Id = null;
var impact_gens: [3]?Id = .{ null, null, null }; // light, medium, heavy
var notice_gen: ?Id = null;

pub fn feedback(kind: Feedback) void {
    std.debug.assert(@intFromEnum(kind) <= @intFromEnum(Feedback.failure));
    std.debug.assert(impact_gens.len == 3);
    switch (kind) {
        .selection => {
            const gen = cached(&selection_gen, "UISelectionFeedbackGenerator", null) orelse return;
            objc.msg_send(void, gen, "selectionChanged", .{});
        },
        .light, .medium, .heavy => {
            const i: usize = @intFromEnum(kind) - @intFromEnum(Feedback.light);
            const style: objc.NSInteger = @intCast(i); // UIImpactFeedbackStyleLight = 0
            const gen = cached(&impact_gens[i], "UIImpactFeedbackGenerator", style) orelse return;
            objc.msg_send(void, gen, "impactOccurred", .{});
        },
        .success, .warning, .failure => {
            const gen = cached(&notice_gen, "UINotificationFeedbackGenerator", null) orelse return;
            // UINotificationFeedbackTypeSuccess = 0, Warning = 1, Error = 2.
            const t: objc.NSInteger = @intCast(@intFromEnum(kind) - @intFromEnum(Feedback.success));
            objc.msg_send(void, gen, "notificationOccurred:", .{t});
        },
    }
}

// The generator in `slot`, made and retained on first use (alloc/init hands back +1).
fn cached(slot: *?Id, class: [:0]const u8, style: ?objc.NSInteger) ?Id {
    std.debug.assert(class.len > 0);
    std.debug.assert(style == null or style.? >= 0);
    if (slot.*) |gen| return gen;
    const cls = objc.get_class(class) orelse return null;
    const gen = if (style) |s|
        objc.msg_send(Id, objc.alloc(cls), "initWithStyle:", .{s})
    else
        objc.msg_send(Id, objc.alloc(cls), "init", .{});
    objc.msg_send(void, gen, "prepare", .{});
    slot.* = gen;
    return gen;
}

pub fn vibrate(ms: i64) void {
    std.debug.assert(ms > 0); // a zero-length buzz is a caller bug, not a request
    std.debug.assert(ms < std.time.ms_per_min);
    feedback(.medium);
}
