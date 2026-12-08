const std = @import("std");
const paint = @import("window/paint.zig");
const types = @import("window/types.zig");

// Per-frame context the free builders read so the caller does not thread an
// allocator/theme/paint into every `col`/`button`. `run` sets it for the
// duration of one synchronous `render` call (which never suspends), then clears
// it. The UI is single-threaded - one display link on the main thread - so a
// module-level pointer is the mechanically-sympathetic choice; the negative
// space is asserted on every transition.
pub const FrameCtx = struct {
    arena: std.mem.Allocator, // reset each frame by run
    theme: *const types.Theme,
    paint: *paint.PaintContext,
    state: ?*anyopaque = null, // the caller's run state; handed back to callbacks
    window_id: u32 = 1, // which window is rendering; the first window is 1
    window_title: []const u8 = "", // its title, so a shared view can label itself
    // The window collects semantics this frame: builders attach theirs (semantics.building).
    semantics: bool = false,
    // A tree to lay out and record once this frame's own are done, then throw away (warm).
    warm: ?*@import("node.zig").Node = null,
    warm_size: @import("geometry.zig").SizeF = .{ .width = 0, .height = 0 },
};

var current: ?*FrameCtx = null;

pub fn enter(fc: *FrameCtx) void {
    std.debug.assert(current == null);
    current = fc;
}

pub fn leave() void {
    std.debug.assert(current != null);
    current = null;
}

// The frame being built, or null between frames (an input callback runs there).
pub fn active() ?*FrameCtx {
    return current;
}

pub fn get() *FrameCtx {
    return current orelse @panic("zigui: a builder was called outside render()");
}
