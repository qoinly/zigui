// Where glyph and icon tiles sit in an atlas texture, and what happens when one no longer fits.
// No GPU here: each backend keeps its texture and upload and asks this for the room.
//
// Tiles are never moved or freed one by one. A tile that finds no room marks the pack starved;
// at the next frame boundary the pack rebuilds: every tile is dropped and the atlas doubles, up
// to its limit, after which it is only cleared. The frames after it rasterise what they draw
// again, as the first frame of a run does. Sprites hold coordinates into the atlas, so a rebuild
// may only happen between frames, and the frame that starved must not be shown: its caller
// drops it and draws again.
//
// At the limit a clear only helps when the pack holds tiles the starved frame did not ask for,
// so each tile remembers the boundary it was last asked for. A frame that asked for every tile
// held needs more than a whole atlas: it is shown with tiles missing and nothing is dropped,
// which is also why a rebuild is never followed by another for the same picture.
//
// Two limits of that, both bounded and both far from what an app's screens ask for: inside the
// hold a picture that changed but still asks for half the tiles held is shown with its new
// tiles missing until the hold ends, and two pictures shown in turn, each over half an atlas
// and sharing under half their tiles, clear the atlas at every switch.
const std = @import("std");
const geometry = @import("geometry.zig");
const AtlasTile = @import("text_system.zig").AtlasTile;

pub const Limits = struct {
    initial: u32, // the first size, and the largest tile side a backend's upload takes
    max: u32, // never larger than the device's largest 2D texture
};

// After a rebuild, clears wait this many frame boundaries while frames still starve: a picture
// that needs more than the atlas holds, scrolled, would otherwise be cleared and rasterised
// whole for every step. A frame that fits ends the wait at once.
pub const CLEAR_HOLD: u32 = 120;

// The wait is skipped when the starved frame asked for less than one tile in this many of those
// held: the picture is another one (a font scale change, another screen) and waiting would show
// it nearly blank. At a half, every such clear needs more than half an atlas of tiles gone
// unused since the last, so clears stay rare however the picture moves.
pub const FRESH_DIV: u32 = 2;

pub const Rebuild = union(enum) {
    none, // show the frame
    grow: u32, // the new size: the backend makes its texture that large
    clear, // same size, tiles placed from the top again: the backend empties its texture
};

const Slot = struct {
    tile: AtlasTile,
    asked: u32, // Pack.frames when a frame last asked for this tile
};

pub const Pack = struct {
    size: u32,
    max: u32,
    tile_max: u32,
    colored: bool,
    cur_x: u32 = 0,
    cur_y: u32 = 0,
    row_height: u32 = 0,
    tiles: std.AutoHashMapUnmanaged(u64, Slot) = .empty,
    // Counts rebuilds: whatever remembers a tile or its pixels past a frame compares this.
    generation: u32 = 0,
    starved: bool = false,
    // The frame at the last boundary was shown with tiles missing.
    short: bool = false,
    // It was, and a clear would make room once the hold ends: the caller keeps drawing frames
    // until then, since the hold is counted in boundaries and a still picture brings none.
    waiting: bool = false,
    frames: u32 = 0,
    // Tiles asked for since the last boundary, each counted once.
    used: u32 = 0,
    rebuilt_at: ?u32 = null,
    // The last tile placed and where the shelf stood before it, so that forgetting it at once
    // gives its room back.
    last: ?Last = null,
    // Keys refused for want of room since the shelves last gave room back (a rebuild, or a
    // forgotten tile). Room only shrinks in between, so they would be refused again: a caller
    // asks refused() before it pays for a tile's pixels, and a frame that goes out short costs
    // a lookup per missing tile instead of rasterising each of them again.
    refusals: std.AutoHashMapUnmanaged(u64, void) = .empty,

    const Last = struct { key: u64, x: u32, y: u32, row: u32 };
    // Past this many, a refused key is not remembered and costs what it did before.
    pub const REFUSALS_MAX: u32 = 4096;

    const PADDING: u32 = 1;

    pub fn init(limits: Limits, colored: bool) Pack {
        std.debug.assert(limits.initial >= 64);
        std.debug.assert(limits.initial <= limits.max);
        std.debug.assert(std.math.isPowerOfTwo(limits.initial));
        std.debug.assert(std.math.isPowerOfTwo(limits.max));
        return .{
            .size = limits.initial,
            .max = limits.max,
            .tile_max = limits.initial - PADDING,
            .colored = colored,
        };
    }

    pub fn deinit(self: *Pack, allocator: std.mem.Allocator) void {
        self.tiles.deinit(allocator);
        self.refusals.deinit(allocator);
    }

    // Whether place() refused `key` for want of room and would again. The pack is starved by
    // the question as it would be by the refusal.
    pub fn refused(self: *Pack, key: u64) bool {
        if (!self.refusals.contains(key)) return false;
        std.debug.assert(!self.tiles.contains(key));
        self.starved = true;
        return true;
    }

    pub fn count(self: *const Pack) u32 {
        std.debug.assert(self.used <= self.tiles.count());
        return self.tiles.count();
    }

    // The tile under `key`, marked as asked for by the frame being recorded.
    pub fn get(self: *Pack, key: u64) ?AtlasTile {
        const slot = self.tiles.getPtr(key) orelse return null;
        if (slot.asked != self.frames) {
            slot.asked = self.frames;
            self.used += 1;
        }
        std.debug.assert(self.used <= self.tiles.count());
        return slot.tile;
    }

    // Room for a w x h tile under `key`. Null when there is none: the pack is starved until the
    // next boundary. A tile too large for any atlas is refused without starving it.
    pub fn place(
        self: *Pack,
        allocator: std.mem.Allocator,
        key: u64,
        w: u32,
        h: u32,
        raster_origin: geometry.Point(i32),
    ) ?AtlasTile {
        std.debug.assert(w > 0);
        std.debug.assert(h > 0);
        std.debug.assert(self.cur_x <= self.size);
        std.debug.assert(self.cur_y <= self.size);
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
            // Not remembered when there is no memory or the set is full: it is asked again.
            if (self.refusals.count() < REFUSALS_MAX)
                self.refusals.put(allocator, key, {}) catch {};
            std.debug.assert(self.refusals.count() <= REFUSALS_MAX);
            return null;
        }
        const tile: AtlasTile = .{
            .texture_id = 0,
            .bounds = geometry.Bounds(u32).init(x, y, w, h),
            .raster_origin = raster_origin,
            .is_colored = self.colored,
        };
        const entry = self.tiles.getOrPut(allocator, key) catch return null;
        // A key is placed once: its callers look it up first.
        std.debug.assert(!entry.found_existing);
        entry.value_ptr.* = .{ .tile = tile, .asked = self.frames };
        self.used += 1;
        // The map is never shrunk, only emptied: it is bounded by the atlas, where the
        // smallest tile takes two texels a side with its padding.
        std.debug.assert(self.tiles.count() <= (self.size / 2) * (self.size / 2));
        self.last = .{ .key = key, .x = self.cur_x, .y = self.cur_y, .row = self.row_height };
        self.cur_x = x + pw;
        self.cur_y = y;
        self.row_height = @max(row, ph);
        return tile;
    }

    // The backend could not write the pixels of the tile placed under `key`: the key is
    // dropped so the tile is asked for again. When it was the last tile placed, as it is when
    // the backend forgets a tile straight after placing it, its room is free again; else the
    // room stays taken until a rebuild.
    pub fn forget(self: *Pack, key: u64) void {
        const slot = self.tiles.fetchRemove(key) orelse return;
        std.debug.assert(slot.value.asked == self.frames);
        std.debug.assert(self.used > 0);
        self.used -= 1;
        const last = self.last orelse return;
        if (last.key != key) return;
        self.cur_x = last.x;
        self.cur_y = last.y;
        self.row_height = last.row;
        self.last = null;
        // There is room again that a refused tile may fit.
        self.refusals.clearRetainingCapacity();
    }

    // Once per frame, after the frame is recorded and before it is shown. Anything but .none
    // means the pack has dropped its tiles: the frame must not be shown.
    pub fn boundary(self: *Pack) Rebuild {
        const held = self.tiles.count();
        const used = self.used;
        std.debug.assert(used <= held);
        self.used = 0;
        self.frames +%= 1;
        self.short = false;
        self.waiting = false;
        if (!self.starved) {
            self.rebuilt_at = null;
            return .none;
        }
        self.starved = false;
        if (self.size < self.max) {
            self.size *= 2;
            std.debug.assert(self.size <= self.max); // both are powers of two
            self.reset();
            return .{ .grow = self.size };
        }
        // Dropping tiles this frame asked for makes it no room.
        self.short = used == held;
        if (self.short) return .none;
        const in_hold = if (self.rebuilt_at) |at| self.frames -% at <= CLEAR_HOLD else false;
        if (in_hold and used * FRESH_DIV >= held) {
            std.debug.assert(self.frames -% self.rebuilt_at.? <= CLEAR_HOLD);
            self.short = true;
            self.waiting = true;
            return .none;
        }
        self.reset();
        return .clear;
    }

    // The backend could not make the texture a grow asked for and keeps the one it had, emptied:
    // `size` is its side, and the pack never asks to grow again.
    pub fn refuse_grow(self: *Pack, size: u32) void {
        std.debug.assert(self.tiles.count() == 0);
        std.debug.assert(self.cur_y == 0);
        std.debug.assert(size < self.size);
        std.debug.assert(size > self.tile_max);
        // The rebuild that asked to grow forgot every refusal, and a smaller atlas has no
        // more room than the one they were refused by.
        std.debug.assert(self.refusals.count() == 0);
        std.debug.assert(std.math.isPowerOfTwo(size));
        self.size = size;
        self.max = size;
    }

    fn reset(self: *Pack) void {
        self.tiles.clearRetainingCapacity();
        self.cur_x = 0;
        self.cur_y = 0;
        self.row_height = 0;
        self.generation +%= 1;
        self.rebuilt_at = self.frames;
        self.last = null;
        self.refusals.clearRetainingCapacity();
        std.debug.assert(self.tiles.count() == 0);
        std.debug.assert(self.used == 0);
    }
};

const testing = std.testing;
const ORIGIN: geometry.Point(i32) = .{ .x = 0, .y = 0 };

// One frame's worth of asking: `n` 15 px tiles from key `from`, looked up first as a caller
// does. Returns how many found no room.
fn ask(p: *Pack, a: std.mem.Allocator, from: u64, n: u64) u32 {
    var missing: u32 = 0;
    var key = from;
    while (key < from + n) : (key += 1) {
        if (p.get(key) != null) continue;
        if (p.place(a, key, 15, 15, ORIGIN) == null) missing += 1;
    }
    return missing;
}

test "tiles fill shelves to the brim without overlap, and one more starves the pack" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    // 15 px tiles pad to 16: four to a shelf, four shelves.
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 16));
    try testing.expect(!p.starved);
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 16, 1));
    try testing.expect(p.starved);
    try testing.expectEqual(@as(u32, 16), p.count());
    var it = p.tiles.valueIterator();
    while (it.next()) |s| {
        const t = s.tile.bounds;
        try testing.expect(t.origin.x + t.size.width <= 64);
        try testing.expect(t.origin.y + t.size.height <= 64);
        var others = p.tiles.valueIterator();
        while (others.next()) |other| {
            if (other == s) continue;
            const o = other.tile.bounds;
            const apart = t.origin.x + 16 <= o.origin.x or o.origin.x + 16 <= t.origin.x or
                t.origin.y + 16 <= o.origin.y or o.origin.y + 16 <= t.origin.y;
            try testing.expect(apart);
        }
    }
    // A known key is still found; the refused one is not, and nothing moved to make room.
    try testing.expect(p.get(3) != null);
    try testing.expect(p.get(16) == null);
    try testing.expectEqual(@as(u32, 0), p.generation);
    // A tile larger than any atlas is refused without starving it: no rebuild would make room.
    p.starved = false;
    try testing.expect(p.place(a, 99, 64, 8, ORIGIN) == null);
    try testing.expect(!p.starved);
}

test "a tile counts once a frame however often it is asked for, and the count starts over" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = ask(&p, a, 0, 4);
    _ = ask(&p, a, 0, 4);
    try testing.expect(p.get(2) != null);
    try testing.expectEqual(@as(u32, 4), p.used);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 0), p.used);
    _ = ask(&p, a, 1, 2);
    _ = ask(&p, a, 1, 2);
    try testing.expectEqual(@as(u32, 2), p.used);
    try testing.expectEqual(@as(u32, 4), p.count());
}

test "a starved pack doubles at each boundary up to its limit, dropping every tile" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 256 }, true);
    defer p.deinit(a);
    try testing.expectEqual(Rebuild.none, p.boundary()); // nothing refused: nothing to do
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 0, 17));
    try testing.expectEqual(Rebuild{ .grow = 128 }, p.boundary());
    try testing.expectEqual(@as(u32, 1), p.generation);
    try testing.expectEqual(@as(u32, 0), p.count());
    try testing.expect(p.get(0) == null and !p.starved);
    // The same keys land again, from the top, with room to spare; tiles say they are colored.
    const t = p.place(a, 0, 15, 15, .{ .x = 2, .y = -3 }).?;
    try testing.expectEqual(@as(u32, 0), t.bounds.origin.y);
    try testing.expect(t.is_colored and t.raster_origin.y == -3);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 1, 16));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 17, 48)); // 8 x 8 at 128
    try testing.expectEqual(Rebuild{ .grow = 256 }, p.boundary());
    try testing.expectEqual(@as(u32, 256), p.size);
    try testing.expectEqual(@as(u32, 2), p.generation);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 256));
    try testing.expectEqual(Rebuild.none, p.boundary());
}

test "from its first size a pack drops at most two frames in a row, and shows the third" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 256 }, false);
    defer p.deinit(a);
    // One picture that needs more than the largest atlas holds (256 tiles at 256).
    try testing.expectEqual(@as(u32, 284), ask(&p, a, 0, 300));
    try testing.expectEqual(Rebuild{ .grow = 128 }, p.boundary());
    try testing.expectEqual(@as(u32, 236), ask(&p, a, 0, 300));
    try testing.expectEqual(Rebuild{ .grow = 256 }, p.boundary());
    try testing.expectEqual(@as(u32, 44), ask(&p, a, 0, 300));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short and !p.waiting);
    // And it stays shown, short, with what fit: drawn again it is never cleared for nothing.
    var n: u32 = 0;
    while (n < 3 * CLEAR_HOLD) : (n += 1) {
        try testing.expectEqual(@as(u32, 44), ask(&p, a, 0, 300));
        try testing.expectEqual(Rebuild.none, p.boundary());
        try testing.expect(p.short and !p.waiting);
    }
    try testing.expectEqual(@as(u32, 2), p.generation);
    try testing.expectEqual(@as(u32, 256), p.count());
}

test "at its limit a pack crowded by tiles nothing asks for is cleared, and the frame fits" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 12));
    try testing.expectEqual(Rebuild.none, p.boundary());
    // Another screen: four of its tiles find room among the old ones, eight do not.
    try testing.expectEqual(@as(u32, 8), ask(&p, a, 100, 12));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expectEqual(@as(u32, 64), p.size);
    try testing.expectEqual(@as(u32, 1), p.generation);
    try testing.expect(p.get(100) == null and p.count() == 0);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 100, 12));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(!p.short and p.rebuilt_at == null);
}

// A picture of 18 tiles in a 16 tile atlas, 12 of them the same every frame and 6 new ones
// each frame (`turn` picks them).
fn ask_moving(p: *Pack, a: std.mem.Allocator, turn: u64) u32 {
    return ask(p, a, 0, 12) + ask(p, a, 1000 * (turn + 1), 6);
}

test "while frames keep starving after a rebuild, the next clear waits out the hold" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 2), ask_moving(&p, a, 0));
    try testing.expectEqual(Rebuild.none, p.boundary()); // every tile asked for: shown short
    try testing.expect(p.short and !p.waiting);
    try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, 1));
    try testing.expectEqual(Rebuild.clear, p.boundary()); // four stale tiles, no hold yet
    try testing.expectEqual(@as(u32, 2), ask_moving(&p, a, 1));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short and !p.waiting);
    // The picture moves every frame: four tiles go stale each time, and nothing is cleared.
    var turn: u64 = 2;
    while (turn < 1 + CLEAR_HOLD) : (turn += 1) {
        try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, turn));
        try testing.expectEqual(Rebuild.none, p.boundary());
        try testing.expect(p.short and p.waiting);
        try testing.expectEqual(@as(u32, 16), p.count()); // what fit stays: it is drawn
    }
    try testing.expectEqual(@as(u32, 1), p.generation);
    // Past the hold the starved frame clears again, and the hold starts over.
    try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, turn));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expect(!p.short and !p.waiting);
    try testing.expectEqual(@as(u32, 2), p.generation);
    try testing.expectEqual(@as(u32, 2), ask_moving(&p, a, turn));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, turn + 1));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.waiting);
}

test "a still picture waiting for a clear gets it within the hold, then asks for no more" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = ask_moving(&p, a, 0);
    _ = p.boundary();
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.none, p.boundary());
    // The picture changes once and then stands still: its caller draws while the pack waits.
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        try testing.expect(waited <= CLEAR_HOLD);
        try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, 2));
        const r = p.boundary();
        if (!p.waiting) {
            try testing.expectEqual(Rebuild.clear, r);
            break;
        }
        try testing.expectEqual(Rebuild.none, r);
    }
    try testing.expect(waited >= CLEAR_HOLD - 2);
    // Drawn again it shows what fits and wants nothing more: no frame is asked for.
    var n: u32 = 0;
    while (n < 3 * CLEAR_HOLD) : (n += 1) {
        try testing.expectEqual(@as(u32, 2), ask_moving(&p, a, 2));
        try testing.expectEqual(Rebuild.none, p.boundary());
        try testing.expect(p.short and !p.waiting);
    }
    try testing.expectEqual(@as(u32, 2), p.generation);
}

test "in the hold, a frame that asks for under half the tiles held is another picture: cleared" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = ask_moving(&p, a, 0);
    _ = p.boundary();
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.none, p.boundary()); // short: the hold is on
    // Seven of the sixteen tiles held are asked for (under half), with nine new ones: at once.
    try testing.expectEqual(@as(u32, 9), ask(&p, a, 0, 7) + ask(&p, a, 5000, 9));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 7) + ask(&p, a, 5000, 9));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(!p.short);
    // Eight of sixteen is not under half: that frame waits.
    _ = ask_moving(&p, a, 3);
    _ = p.boundary();
    _ = ask_moving(&p, a, 3);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 10), ask(&p, a, 0, 8) + ask(&p, a, 7000, 10));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short and p.waiting);
}

test "a frame that fits ends the hold, so the next starved frame clears at once" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    _ = ask_moving(&p, a, 0);
    _ = p.boundary();
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.clear, p.boundary());
    _ = ask_moving(&p, a, 1);
    try testing.expectEqual(Rebuild.none, p.boundary()); // shown short: the hold is on
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 12)); // known tiles only: it fits
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(!p.short and p.rebuilt_at == null);
    // The moving part comes back: twelve of sixteen asked for, and no hold to wait out.
    try testing.expectEqual(@as(u32, 6), ask_moving(&p, a, 2));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expectEqual(@as(u32, 2), p.generation);
}

test "a tile forgotten straight after it was placed gives its room back, a later one does not" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 3));
    const third = p.get(2).?.bounds.origin;
    p.forget(2);
    try testing.expect(p.get(2) == null);
    try testing.expectEqual(@as(u32, 2), p.used);
    try testing.expectEqual(@as(u32, 2), p.count());
    p.forget(2); // not held: nothing to do
    try testing.expectEqual(@as(u32, 2), p.used);
    // The next tile lands where the forgotten one was: with uploads that keep failing the
    // atlas does not fill up.
    const again = p.place(a, 9, 15, 15, ORIGIN).?.bounds.origin;
    try testing.expect(again.x == third.x and again.y == third.y);
    // A tile forgotten once another was placed after it keeps its room until a rebuild.
    const first = p.get(0).?.bounds.origin;
    p.forget(0);
    const later = p.place(a, 0, 15, 15, ORIGIN).?.bounds.origin;
    try testing.expect(later.x != first.x or later.y != first.y);
    // Nor does it land on a tile that is held.
    const nine = p.get(9).?.bounds.origin;
    try testing.expect(later.x != nine.x or later.y != nine.y);
    try testing.expectEqual(@as(u32, 3), p.used);
    try testing.expectEqual(Rebuild.none, p.boundary());
}

test "a forgotten tile that had made its shelf taller leaves the shelf as low as it was" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expect(p.place(a, 0, 15, 7, ORIGIN) != null);
    try testing.expect(p.place(a, 1, 15, 30, ORIGIN) != null);
    p.forget(1);
    // Three more low tiles end the shelf; the next one starts a shelf 8 down, not 31.
    try testing.expect(p.place(a, 2, 15, 7, ORIGIN) != null);
    try testing.expect(p.place(a, 3, 15, 7, ORIGIN) != null);
    try testing.expect(p.place(a, 4, 15, 7, ORIGIN) != null);
    const next = p.place(a, 5, 15, 7, ORIGIN).?.bounds.origin;
    try testing.expectEqual(@as(u32, 0), next.x);
    try testing.expectEqual(@as(u32, 8), next.y);
}

test "a tile forgotten at the start of a shelf gives the whole step back" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 4)); // one full shelf
    const wrapped = p.place(a, 4, 15, 15, ORIGIN).?.bounds.origin;
    try testing.expectEqual(@as(u32, 0), wrapped.x);
    try testing.expectEqual(@as(u32, 16), wrapped.y);
    p.forget(4);
    try testing.expectEqual(@as(u32, 0), p.cur_y);
    // All sixteen places are still there to be had.
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 4, 12));
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 16, 1));
}

test "a refused key is remembered until there is room again, and asking for it starves the pack" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 64 }, false);
    defer p.deinit(a);
    try testing.expect(!p.refused(16));
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 0, 17));
    try testing.expect(p.refused(16));
    try testing.expect(!p.refused(3)); // held: never refused
    try testing.expect(!p.refused(17)); // never asked for
    // Shown short. In the next frame the question alone starves the pack, as placing would.
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short and !p.starved);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 16));
    try testing.expect(p.refused(16));
    try testing.expect(p.starved);
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short);
    // A tile too large for any atlas is refused each time without being remembered.
    try testing.expect(p.place(a, 99, 64, 8, ORIGIN) == null);
    try testing.expect(!p.refused(99));
    // A forgotten tile gives room back: what was refused is asked for again, and fits.
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 16));
    p.starved = false;
    p.forget(15);
    try testing.expect(!p.refused(16));
    try testing.expect(!p.starved);
    try testing.expect(p.place(a, 16, 15, 15, ORIGIN) != null);
}

test "a rebuild forgets every refusal, and the set of them is bounded" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 128 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 4), ask(&p, a, 0, 20));
    try testing.expect(p.refused(16) and p.refused(19));
    try testing.expectEqual(Rebuild{ .grow = 128 }, p.boundary());
    try testing.expect(!p.refused(16) and !p.refused(19));
    try testing.expect(!p.starved);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 64));
    try testing.expectEqual(Rebuild.none, p.boundary());
    // Far more keys than the set keeps are refused: the first REFUSALS_MAX are remembered.
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 64));
    try testing.expectEqual(Pack.REFUSALS_MAX + 50, ask(&p, a, 1000, Pack.REFUSALS_MAX + 50));
    try testing.expectEqual(Pack.REFUSALS_MAX, p.refusals.count());
    try testing.expect(p.refused(1000));
    try testing.expect(!p.refused(1000 + Pack.REFUSALS_MAX + 49));
    // At the limit and all used: shown short, the refusals stand.
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.refused(1000));
    // Another picture: cleared in place, which forgets them like a grow does.
    p.starved = false;
    try testing.expectEqual(@as(u32, 3), ask(&p, a, 0, 3) + ask(&p, a, 1000, 3));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expectEqual(@as(u32, 0), p.refusals.count());
    try testing.expect(!p.refused(1000) and !p.starved);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 1000, 3));
}

test "a refused grow caps the pack at the size it keeps, which is then only cleared" {
    const a = testing.allocator;
    var p = Pack.init(.{ .initial = 64, .max = 256 }, false);
    defer p.deinit(a);
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 0, 17));
    try testing.expectEqual(Rebuild{ .grow = 128 }, p.boundary());
    p.refuse_grow(64);
    try testing.expectEqual(@as(u32, 64), p.size);
    try testing.expectEqual(@as(u32, 1), p.generation);
    // The frame is recorded again into the emptied atlas it had; it never grows again.
    try testing.expectEqual(@as(u32, 1), ask(&p, a, 0, 17));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expect(p.short and p.size == 64);
    try testing.expectEqual(@as(u32, 0), ask(&p, a, 0, 4));
    try testing.expectEqual(Rebuild.none, p.boundary());
    try testing.expectEqual(@as(u32, 12), ask(&p, a, 0, 4) + ask(&p, a, 200, 12));
    try testing.expectEqual(Rebuild.clear, p.boundary());
    try testing.expectEqual(@as(u32, 64), p.size);
}
