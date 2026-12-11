// Where glyph and icon tiles sit in an atlas texture, and what happens when one no longer fits.
// No GPU here: each backend keeps its texture and upload and asks this for the room.
//
// Tiles are never moved or freed one by one. A tile that finds no room marks the pack starved;
// at the next frame boundary the pack rebuilds: every tile is dropped and the atlas doubles, up
// to its limit, after which it is only cleared. The frames after it rasterise what they draw
// again, as the first frame of a run does. Sprites hold coordinates into the atlas, so a rebuild
// may only happen between frames, and the frame that starved must not be shown: its caller
// drops it and draws again.
const std = @import("std");
const geometry = @import("geometry.zig");
const AtlasTile = @import("text_system.zig").AtlasTile;

pub const Limits = struct {
    initial: u32, // the first size, and the largest tile side a backend's upload takes
    max: u32, // never larger than the device's largest 2D texture
};

// A frame that starves straight after a clear at the limit needs more than a whole atlas. It is
// shown with its missing tiles, and so are the starved frames after it, for this many frame
// boundaries: clearing again for the same picture would drop every other frame. A frame that
// fits ends the wait at once.
pub const CLEAR_HOLD: u32 = 120;

pub const Rebuild = union(enum) {
    none, // show the frame
    grow: u32, // the new size: the backend makes its texture that large
    clear, // same texture, tiles placed from the top again
};

pub const Pack = struct {
    size: u32,
    max: u32,
    tile_max: u32,
    colored: bool,
    cur_x: u32 = 0,
    cur_y: u32 = 0,
    row_height: u32 = 0,
    tiles: std.AutoHashMapUnmanaged(u64, AtlasTile) = .empty,
    // Counts rebuilds: whatever remembers a tile or its pixels past a frame compares this.
    generation: u32 = 0,
    starved: bool = false,
    // The frame at the last boundary was shown with tiles missing.
    short: bool = false,
    frames: u32 = 0,
    cleared_at: ?u32 = null,

    const PADDING: u32 = 1;

    pub fn init(limits: Limits, colored: bool) Pack {
        std.debug.assert(limits.initial >= 64 and limits.initial <= limits.max);
        std.debug.assert(std.math.isPowerOfTwo(limits.initial) and std.math.isPowerOfTwo(limits.max));
        return .{ .size = limits.initial, .max = limits.max, .tile_max = limits.initial - PADDING, .colored = colored };
    }

    pub fn deinit(self: *Pack, allocator: std.mem.Allocator) void {
        self.tiles.deinit(allocator);
    }

    pub fn get(self: *const Pack, key: u64) ?AtlasTile {
        return self.tiles.get(key);
    }

    // Room for a w x h tile under `key`. Null when there is none: the pack is starved until the
    // next boundary. A tile too large for any atlas is refused without starving it.
    pub fn place(self: *Pack, allocator: std.mem.Allocator, key: u64, w: u32, h: u32, raster_origin: geometry.Point(i32)) ?AtlasTile {
        std.debug.assert(w > 0 and h > 0);
        std.debug.assert(self.cur_x <= self.size and self.cur_y <= self.size);
        if (w > self.tile_max or h > self.tile_max) return null;
        const pw = w + PADDING;
        const ph = h + PADDING;
        var x = self.cur_x;
        var y = self.cur_y;
        var row = self.row_height;
        if (x + pw > self.size) {
            x = 0;
            y += row;
            row = 0;
        }
        if (y + ph > self.size) {
            self.starved = true;
            return null;
        }
        const tile: AtlasTile = .{
            .texture_id = 0,
            .bounds = geometry.Bounds(u32).init(x, y, w, h),
            .raster_origin = raster_origin,
            .is_colored = self.colored,
        };
        self.tiles.put(allocator, key, tile) catch return null;
        self.cur_x = x + pw;
        self.cur_y = y;
        self.row_height = @max(row, ph);
        return tile;
    }

    // Once per frame, after the frame is recorded and before it is shown. Anything but .none
    // means the pack has dropped its tiles: the frame must not be shown.
    pub fn boundary(self: *Pack) Rebuild {
        self.frames +%= 1;
        self.short = false;
        if (!self.starved) {
            self.cleared_at = null;
            return .none;
        }
        self.starved = false;
        if (self.size < self.max) {
            self.size = @min(self.size * 2, self.max);
            self.reset();
            return .{ .grow = self.size };
        }
        if (self.cleared_at) |at| if (self.frames -% at <= CLEAR_HOLD) {
            self.short = true;
            return .none;
        };
        self.cleared_at = self.frames;
        self.reset();
        return .clear;
    }

    fn reset(self: *Pack) void {
        self.tiles.clearRetainingCapacity();
        self.cur_x = 0;
        self.cur_y = 0;
        self.row_height = 0;
        self.generation +%= 1;
        std.debug.assert(self.tiles.count() == 0);
    }
};

const testing = std.testing;

fn fill(p: *Pack, a: std.mem.Allocator, side: u32, from: u64) u64 {
    var key = from;
    while (p.place(a, key, side, side, .{ .x = 0, .y = 0 })) |_| key += 1;
    return key - from;
}

test "tiles fill shelves without overlap, and a tile that finds no room starves the pack instead of landing anywhere" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    // 15 px tiles pad to 16: four to a shelf, four shelves.
    try testing.expectEqual(@as(u64, 16), fill(&p, a, 15, 0));
    try testing.expect(p.starved);
    try testing.expectEqual(@as(u32, 16), p.tiles.count());
    var it = p.tiles.valueIterator();
    while (it.next()) |t| {
        try testing.expect(t.bounds.origin.x + t.bounds.size.width <= 64);
        try testing.expect(t.bounds.origin.y + t.bounds.size.height <= 64);
        var other = p.tiles.valueIterator();
        while (other.next()) |o| {
            if (o == t) continue;
            const apart = t.bounds.origin.x + 16 <= o.bounds.origin.x or o.bounds.origin.x + 16 <= t.bounds.origin.x or
                t.bounds.origin.y + 16 <= o.bounds.origin.y or o.bounds.origin.y + 16 <= t.bounds.origin.y;
            try testing.expect(apart);
        }
    }
    // A known key is still found; a refused one is not, and nothing moved to make room.
    try testing.expect(p.get(3) != null);
    try testing.expect(p.get(16) == null);
    try testing.expectEqual(@as(u32, 0), p.generation);
    // A tile larger than any atlas is refused without starving it: no rebuild would make room.
    p.starved = false;
    try testing.expect(p.place(a, 99, 64, 8, .{ .x = 0, .y = 0 }) == null);
    try testing.expect(!p.starved);
}

test "a starved pack doubles at the next boundary up to its limit, dropping every tile, and only then clears" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 256 }, true);
    defer p.deinit(a);
    try testing.expectEqual(Rebuild.none, p.boundary()); // nothing refused: nothing to do
    _ = fill(&p, a, 15, 0);
    try testing.expectEqual(Rebuild{ .grow = 128 }, p.boundary());
    try testing.expectEqual(@as(u32, 1), p.generation);
    try testing.expectEqual(@as(u32, 0), p.tiles.count());
    try testing.expect(p.get(0) == null and !p.starved);
    // The same keys land again, from the top, with room to spare; tiles say they are colored.
    const t = p.place(a, 0, 15, 15, .{ .x = 2, .y = -3 }).?;
    try testing.expectEqual(@as(u32, 0), t.bounds.origin.y);
    try testing.expect(t.is_colored and t.raster_origin.y == -3);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u64, 63), fill(&p, a, 15, 1)); // 8 x 8 at 128
    try testing.expectEqual(Rebuild{ .grow = 256 }, p.boundary());
    try testing.expectEqual(@as(u64, 256), fill(&p, a, 15, 0));
    try testing.expectEqual(Rebuild.clear, p.boundary()); // at the limit: same size, emptied
    try testing.expectEqual(@as(u32, 256), p.size);
    try testing.expectEqual(@as(u32, 3), p.generation);
    try testing.expectEqual(@as(u32, 0), p.tiles.count());
}

test "a frame that starves straight after a clear at the limit is shown, and the next clear waits out the hold" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = fill(&p, a, 15, 0);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    // The frame drawn after the clear needs more than the atlas holds.
    _ = fill(&p, a, 15, 0);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short);
    try testing.expectEqual(@as(u32, 16), p.tiles.count()); // what fit stays: it is drawn
    var n: u32 = 1;
    while (n < CLEAR_HOLD) : (n += 1) {
        _ = fill(&p, a, 15, 1000 * @as(u64, n));
        try testing.expectEqual(Rebuild.none, p.boundary());
    }
    try testing.expectEqual(@as(u32, 1), p.generation);
    // Past the hold a starved frame clears again, and a frame that fits needs nothing.
    _ = fill(&p, a, 15, 900_000);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expect(!p.short);
    try testing.expect(p.place(a, 1, 15, 15, .{ .x = 0, .y = 0 }) != null);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 2), p.generation);
}

test "a frame that fits ends the hold, so the next starved frame clears at once" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = fill(&p, a, 15, 0);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    _ = fill(&p, a, 15, 0);
    try testing.expectEqual(Rebuild.none, p.boundary()); // shown short: the hold begins
    try testing.expectEqual(Rebuild.none, p.boundary()); // a frame of known tiles only: it fits
    try testing.expect(!p.short);
    // Other text comes (a font scale change): no room among the old tiles, cleared at once.
    try testing.expect(p.place(a, 5000, 15, 15, .{ .x = 0, .y = 0 }) == null);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expect(p.place(a, 5000, 15, 15, .{ .x = 0, .y = 0 }) != null);
}
