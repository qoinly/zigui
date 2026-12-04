// Finds a QR symbol in a grayscale camera frame and samples its modules. The steps follow
// the usual detector: a local threshold per 8x8 block, finder patterns found as 1:1:3:1:1
// runs and confirmed across both axes, the three best ordered into a right angle, the
// bottom-right alignment pattern searched for, then a perspective map from module space
// to the image, sampled at each module's center.
const std = @import("std");
const spec = @import("spec.zig");

pub const Gray = struct {
    px: []const u8,
    w: usize,
    h: usize,
    stride: usize,
};

// Binarized pixels, one bool per pixel, true when dark.
pub const Bitmap = struct {
    dark: []bool,
    w: usize,
    h: usize,

    pub fn get(self: *const Bitmap, x: usize, y: usize) bool {
        std.debug.assert(x < self.w);
        std.debug.assert(y < self.h);
        return self.dark[y * self.w + x];
    }
};

const BLOCK = 8;
// A block this flat is all one shade; it takes its cut from the edged blocks around it.
const MIN_RANGE = 24;

// A cut per 8x8 block, the mean of the blocks around it (5x5) that hold an edge. A flat block
// has no cut of its own: inside a module it goes with the edges nearby, and an area with no
// edge in reach at all is background, read light. `dark` holds w*h.
pub fn binarize(g: Gray, dark: []bool, scratch: []u8) Bitmap {
    std.debug.assert(g.w >= 5 * BLOCK);
    std.debug.assert(g.h >= 5 * BLOCK);
    std.debug.assert(dark.len >= g.w * g.h);
    const bw = (g.w + BLOCK - 1) / BLOCK;
    const bh = (g.h + BLOCK - 1) / BLOCK;
    std.debug.assert(scratch.len >= bw * bh);
    for (0..bh) |by| for (0..bw) |bx| {
        scratch[by * bw + bx] = block_mean(g, bx, by);
    };
    for (0..bh) |by| for (0..bw) |bx| {
        const t = block_cut(scratch, bw, bh, bx, by);
        const x0 = @min(bx * BLOCK, g.w - BLOCK);
        const y0 = @min(by * BLOCK, g.h - BLOCK);
        for (y0..y0 + BLOCK) |y| for (x0..x0 + BLOCK) |x| {
            dark[y * g.w + x] = g.px[y * g.stride + x] < t;
        };
    };
    return .{ .dark = dark[0 .. g.w * g.h], .w = g.w, .h = g.h };
}

// The mean of the edged blocks within 2 of (bx, by), reaching further (up to 5) while none
// is in reach: a big module's middle is flat for a few blocks. 0 when there is no edge at all.
fn block_cut(means: []const u8, bw: usize, bh: usize, bx: usize, by: usize) usize {
    std.debug.assert(bx < bw);
    std.debug.assert(by < bh);
    std.debug.assert(means.len >= bw * bh);
    var reach: usize = 2;
    while (reach <= 5) : (reach += 1) {
        var sum: usize = 0;
        var n: usize = 0;
        const x1 = @min(bw, bx + reach + 1);
        for (by -| reach..@min(bh, by + reach + 1)) |yy| for (bx -| reach..x1) |xx| {
            const v = means[yy * bw + xx];
            sum += v;
            n += @intFromBool(v != 0);
        };
        if (n > 0) return sum / n;
    }
    return 0;
}

// A block's mean if it holds an edge, else 0 (no mean is 0: it is raised to 1).
fn block_mean(g: Gray, bx: usize, by: usize) u8 {
    const x0 = @min(bx * BLOCK, g.w - BLOCK);
    const y0 = @min(by * BLOCK, g.h - BLOCK);
    std.debug.assert(x0 + BLOCK <= g.w);
    std.debug.assert(y0 + BLOCK <= g.h);
    var sum: usize = 0;
    var lo: u8 = 255;
    var hi: u8 = 0;
    for (y0..y0 + BLOCK) |y| for (x0..x0 + BLOCK) |x| {
        const p = g.px[y * g.stride + x];
        sum += p;
        lo = @min(lo, p);
        hi = @max(hi, p);
    };
    if (hi - lo <= MIN_RANGE) return 0;
    const mean = sum / (BLOCK * BLOCK);
    std.debug.assert(mean >= lo);
    std.debug.assert(mean <= hi);
    return @intCast(@max(mean, 1));
}

pub const Point = struct { x: f32, y: f32 };

const Finder = struct {
    x: f32,
    y: f32,
    module: f32,
    hits: u32,
};

const MAX_FINDERS = 64;

const Finders = struct {
    list: [MAX_FINDERS]Finder = undefined,
    len: usize = 0,

    fn add(self: *Finders, x: f32, y: f32, module: f32) void {
        std.debug.assert(module > 0);
        for (self.list[0..self.len]) |*f| {
            if (@abs(f.x - x) <= f.module and @abs(f.y - y) <= f.module and
                @abs(f.module - module) <= @max(1.0, f.module * 0.5))
            {
                const n: f32 = @floatFromInt(f.hits);
                f.x = (f.x * n + x) / (n + 1);
                f.y = (f.y * n + y) / (n + 1);
                f.module = (f.module * n + module) / (n + 1);
                f.hits += 1;
                return;
            }
        }
        if (self.len == MAX_FINDERS) return; // a frame this busy is not a QR code
        self.list[self.len] = .{ .x = x, .y = y, .module = module, .hits = 1 };
        self.len += 1;
        std.debug.assert(self.len <= MAX_FINDERS);
    }
};

// 1:1:3:1:1, each run within half a module of its share.
fn ratio_ok(c: [5]usize) bool {
    var total: usize = 0;
    for (c) |v| {
        if (v == 0) return false;
        total += v;
    }
    if (total < 7) return false;
    const m = @as(f32, @floatFromInt(total)) / 7.0;
    std.debug.assert(m >= 1); // a module is a pixel at least
    const v = m / 2.0;
    const f = [5]f32{ 1, 1, 3, 1, 1 };
    for (c, f) |n, share| {
        if (@abs(m * share - @as(f32, @floatFromInt(n))) >= v * share) return false;
    }
    std.debug.assert(total >= 7);
    return true;
}

fn scan_finders(bm: *const Bitmap, out: *Finders) void {
    std.debug.assert(bm.w > 0);
    std.debug.assert(bm.h > 0);
    var y: usize = 0;
    while (y < bm.h) : (y += 2) {
        var c: [5]usize = @splat(0);
        var state: usize = 0;
        for (0..bm.w + 1) |x| {
            const d = x < bm.w and bm.get(x, y);
            if (d) {
                if (state % 2 == 1) state += 1;
                c[state] += 1;
                continue;
            }
            if (state % 2 == 1) {
                c[state] += 1;
                continue;
            }
            if (state == 0 and c[0] == 0) continue; // light before the first dark run
            if (state < 4) {
                state += 1;
                c[state] += 1;
                continue;
            }
            if (ratio_ok(c)) confirm(bm, c, x, y, out);
            c = .{ c[2], c[3], c[4], 1, 0 };
            state = 3;
        }
    }
    std.debug.assert(out.len <= MAX_FINDERS);
}

// A row hit is a finder only if the column through its middle shows the same pattern, and
// the row through that column's middle again.
fn confirm(bm: *const Bitmap, c: [5]usize, end_x: usize, y: usize, out: *Finders) void {
    const total = c[0] + c[1] + c[2] + c[3] + c[4];
    std.debug.assert(end_x >= total);
    std.debug.assert(y < bm.h);
    const cx = @as(f32, @floatFromInt(end_x - c[4] - c[3])) - @as(f32, @floatFromInt(c[2])) / 2.0;
    const cy = cross(bm, @intFromFloat(cx), y, c[2], total, false) orelse return;
    const cx2 = cross(bm, @intFromFloat(cy), @intFromFloat(cx), c[2], total, true) orelse return;
    out.add(cx2, cy, @as(f32, @floatFromInt(total)) / 7.0);
}

// Walks out from (fixed, at) along the other axis, counting the five runs, and returns the
// center of the middle one if the runs keep the ratio and the original total within 40%.
// `along_x` false walks a column (fixed = x), true walks a row (fixed = y).
fn cross(
    bm: *const Bitmap,
    fixed: usize,
    at: usize,
    max: usize,
    total0: usize,
    along_x: bool,
) ?f32 {
    std.debug.assert(max > 0);
    std.debug.assert(total0 >= 7);
    const len = if (along_x) bm.w else bm.h;
    if (fixed >= (if (along_x) bm.h else bm.w) or at >= len) return null;
    const S = struct {
        fn dark(b: *const Bitmap, f: usize, i: usize, ax: bool) bool {
            return if (ax) b.get(i, f) else b.get(f, i);
        }
    };
    var c: [5]usize = @splat(0);
    var i: usize = at;
    while (S.dark(bm, fixed, i, along_x)) : (i -= 1) {
        c[2] += 1;
        if (i == 0) return null;
    }
    const Run = struct { k: usize, dark: bool };
    const runs = [2]Run{ .{ .k = 1, .dark = false }, .{ .k = 0, .dark = true } };
    for (runs) |r| {
        while (S.dark(bm, fixed, i, along_x) == r.dark and c[r.k] <= max) : (i -= 1) {
            c[r.k] += 1;
            if (i == 0) return null;
        }
        if (c[r.k] == 0 or c[r.k] > max) return null;
    }
    i = at + 1;
    while (i < len and S.dark(bm, fixed, i, along_x)) : (i += 1) c[2] += 1;
    const ups = [2]Run{ .{ .k = 3, .dark = false }, .{ .k = 4, .dark = true } };
    for (ups) |r| {
        while (i < len and S.dark(bm, fixed, i, along_x) == r.dark and c[r.k] <= max) : (i += 1) {
            c[r.k] += 1;
        }
        if (i == len or c[r.k] == 0 or c[r.k] > max) return null;
    }
    const total = c[0] + c[1] + c[2] + c[3] + c[4];
    if (5 * @max(total, total0) - 5 * @min(total, total0) >= 2 * total0) return null;
    if (!ratio_ok(c)) return null;
    return @as(f32, @floatFromInt(i - c[4] - c[3])) - @as(f32, @floatFromInt(c[2])) / 2.0;
}

pub const Corners = struct { tl: Point, tr: Point, bl: Point, module: f32 };

fn dist(a: Point, b: Point) f32 {
    return @sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));
}

// The three finders that best form a symbol's corners: like sizes and a right angle.
fn pick_three(fs: *const Finders) ?Corners {
    std.debug.assert(fs.len <= MAX_FINDERS);
    var best: f32 = 1e9;
    var out: ?Corners = null;
    const list = fs.list[0..fs.len];
    // Seen on two rows or more is a real pattern; a one-row hit is likely a run in the data.
    var seen: usize = 0;
    for (list) |f| seen += @intFromBool(f.hits >= 2);
    const min_hits: u32 = if (seen >= 3) 2 else 1;
    for (list, 0..) |a, i| for (list[i + 1 ..], i + 1..) |b, j| for (list[j + 1 ..]) |c| {
        if (@min(a.hits, @min(b.hits, c.hits)) < min_hits) continue;
        const s = score(a, b, c) orelse continue;
        if (s.cost < best) {
            best = s.cost;
            out = s.corners;
        }
    };
    std.debug.assert(out == null or out.?.module > 0);
    return out;
}

fn score(a: Finder, b: Finder, c: Finder) ?struct { cost: f32, corners: Corners } {
    const mods = [3]f32{ a.module, b.module, c.module };
    const lo = @min(mods[0], @min(mods[1], mods[2]));
    const hi = @max(mods[0], @max(mods[1], mods[2]));
    std.debug.assert(lo > 0);
    std.debug.assert(lo <= hi);
    if (hi > lo * 1.6) return null;
    const p = [3]Point{ .{ .x = a.x, .y = a.y }, .{ .x = b.x, .y = b.y }, .{ .x = c.x, .y = c.y } };
    // The corner opposite the longest side is the top-left.
    const d = [3]f32{ dist(p[1], p[2]), dist(p[0], p[2]), dist(p[0], p[1]) };
    const k: usize = if (d[0] >= d[1] and d[0] >= d[2]) 0 else if (d[1] >= d[2]) 1 else 2;
    const tl = p[k];
    var bl = p[(k + 1) % 3];
    var tr = p[(k + 2) % 3];
    // In image space (y down) the top-right turns clockwise from the bottom-left.
    const turn = (bl.x - tl.x) * (tr.y - tl.y) - (bl.y - tl.y) * (tr.x - tl.x);
    if (turn > 0) std.mem.swap(Point, &bl, &tr);
    const l1 = dist(tl, tr);
    const l2 = dist(tl, bl);
    const module = (mods[0] + mods[1] + mods[2]) / 3.0;
    if (l1 < 8 * module or l2 < 8 * module) return null;
    const hyp = d[k];
    const right = @abs(hyp * hyp - l1 * l1 - l2 * l2) / (hyp * hyp);
    const cost = @abs(l1 - l2) / @max(l1, l2) + right + (hi - lo) / hi;
    if (cost > 0.8) return null;
    std.debug.assert(module > 0);
    return .{ .cost = cost, .corners = .{ .tl = tl, .tr = tr, .bl = bl, .module = module } };
}

// A projective map, row-major 3x3: (x, y) -> ((m0 x + m1 y + m2) / w, (m3 x + m4 y + m5) / w)
// with w = m6 x + m7 y + m8.
pub const Transform = struct {
    m: [9]f32,

    // A point the map sends to infinity comes back as inf or NaN, which dark_at refuses.
    pub fn apply(self: Transform, x: f32, y: f32) Point {
        std.debug.assert(!std.math.isNan(x));
        std.debug.assert(!std.math.isNan(y));
        // Built from finite points; a NaN here would mean a bad corner got through.
        std.debug.assert(!std.math.isNan(self.m[0] + self.m[4] + self.m[8]));
        const w = self.m[6] * x + self.m[7] * y + self.m[8];
        return .{
            .x = (self.m[0] * x + self.m[1] * y + self.m[2]) / w,
            .y = (self.m[3] * x + self.m[4] * y + self.m[5]) / w,
        };
    }

    // The unit square's corners (0,0) (1,0) (1,1) (0,1) onto q[0..4].
    fn from_square(q: [4]Point) Transform {
        for (q) |p| {
            std.debug.assert(!std.math.isNan(p.x));
            std.debug.assert(!std.math.isNan(p.y));
        }
        const dx3 = q[0].x - q[1].x + q[2].x - q[3].x;
        const dy3 = q[0].y - q[1].y + q[2].y - q[3].y;
        const dx1 = q[1].x - q[2].x;
        const dx2 = q[3].x - q[2].x;
        const dy1 = q[1].y - q[2].y;
        const dy2 = q[3].y - q[2].y;
        const den = dx1 * dy2 - dx2 * dy1;
        const g = if (den == 0) 0 else (dx3 * dy2 - dx2 * dy3) / den;
        const h = if (den == 0) 0 else (dx1 * dy3 - dx3 * dy1) / den;
        // A parallelogram needs no perspective terms.
        std.debug.assert(dx3 != 0 or dy3 != 0 or (g == 0 and h == 0));
        return .{ .m = .{
            q[1].x - q[0].x + g * q[1].x, q[3].x - q[0].x + h * q[3].x, q[0].x,
            q[1].y - q[0].y + g * q[1].y, q[3].y - q[0].y + h * q[3].y, q[0].y,
            g,                            h,                            1,
        } };
    }

    // The adjugate, which inverts a projective map up to scale.
    fn adjugate(t: Transform) Transform {
        const a = t.m;
        std.debug.assert(!std.math.isNan(a[0]));
        std.debug.assert(!std.math.isNan(a[4]));
        std.debug.assert(!std.math.isNan(a[8]));
        return .{ .m = .{
            a[4] * a[8] - a[5] * a[7], a[2] * a[7] - a[1] * a[8], a[1] * a[5] - a[2] * a[4],
            a[5] * a[6] - a[3] * a[8], a[0] * a[8] - a[2] * a[6], a[2] * a[3] - a[0] * a[5],
            a[3] * a[7] - a[4] * a[6], a[1] * a[6] - a[0] * a[7], a[0] * a[4] - a[1] * a[3],
        } };
    }

    fn times(a: Transform, b: Transform) Transform {
        std.debug.assert(!std.math.isNan(a.m[0]));
        std.debug.assert(!std.math.isNan(b.m[0]));
        std.debug.assert(!std.math.isNan(a.m[8]));
        std.debug.assert(!std.math.isNan(b.m[8]));
        var r: [9]f32 = undefined;
        for (0..3) |i| for (0..3) |j| {
            const row = a.m[i * 3 .. i * 3 + 3];
            r[i * 3 + j] = row[0] * b.m[j] + row[1] * b.m[3 + j] + row[2] * b.m[6 + j];
        };
        return .{ .m = r };
    }

    // src[i] onto dst[i], for four points each.
    pub fn between(src: [4]Point, dst: [4]Point) Transform {
        return from_square(dst).times(from_square(src).adjugate());
    }
};

pub const MAX_ALIGN = 4;

const Candidate = struct { p: Point, hits: usize, d: f32 };

fn better(a: Candidate, b: Candidate) bool {
    return a.hits > b.hits or (a.hits == b.hits and a.d < b.d);
}

// Places the bottom-right alignment pattern may be centered, best first: a dark center in a
// light ring in a dark ring, as near as can be to where the finders put it. Strong
// perspective moves it several modules from that guess, where a blob of data can look the
// same, so the caller tries each. `out` gets at most MAX_ALIGN; returns how many.
pub fn alignments(bm: *const Bitmap, c: Corners, n: u8, out: *[MAX_ALIGN]Point) usize {
    std.debug.assert(n > 21);
    std.debug.assert(n <= spec.MAX_SIZE);
    const between: f32 = @as(f32, @floatFromInt(n)) - 7;
    const k = 1 - 3 / between;
    const br = Point{ .x = c.tr.x - c.tl.x + c.bl.x, .y = c.tr.y - c.tl.y + c.bl.y };
    const guess = Point{ .x = c.tl.x + k * (br.x - c.tl.x), .y = c.tl.y + k * (br.y - c.tl.y) };
    // One module along the symbol's rows and columns: a turned pattern is sampled on its axes.
    const u = Point{ .x = (c.tr.x - c.tl.x) / between, .y = (c.tr.y - c.tl.y) / between };
    const v = Point{ .x = (c.bl.x - c.tl.x) / between, .y = (c.bl.y - c.tl.y) / between };
    const module = (@sqrt(u.x * u.x + u.y * u.y) + @sqrt(v.x * v.x + v.y * v.y)) / 2.0;
    if (!(module >= 1)) return 0;
    var list: [MAX_ALIGN]Candidate = undefined;
    var len: usize = 0;
    const r = 8 * module;
    const step = @max(1.0, module / 3.0);
    var y = guess.y - r;
    while (y <= guess.y + r) : (y += step) {
        var x = guess.x - r;
        while (x <= guess.x + r) : (x += step) {
            const hits = ring_hits(bm, x, y, u, v);
            if (hits < 15) continue; // of 17
            const p = Point{ .x = x, .y = y };
            const cand = Candidate{ .p = p, .hits = hits, .d = dist(p, guess) };
            len = keep(&list, len, cand, 2 * module);
        }
    }
    for (list[0..len], 0..) |cand, i| out[i] = cand.p;
    std.debug.assert(len <= MAX_ALIGN);
    return len;
}

// Adds `cand` to the best-first list unless a better one sits within `near` of it (the same
// pattern seen from a pixel over); a worse one that near is replaced.
fn keep(list: *[MAX_ALIGN]Candidate, len0: usize, cand: Candidate, near: f32) usize {
    std.debug.assert(len0 <= MAX_ALIGN);
    std.debug.assert(near > 0);
    var len = len0;
    var slot: ?usize = null;
    for (list[0..len], 0..) |o, i| if (dist(o.p, cand.p) < near) {
        if (!better(cand, o)) return len;
        slot = i;
        break;
    };
    if (slot == null) {
        if (len < MAX_ALIGN) {
            slot = len;
            len += 1;
        } else if (better(cand, list[len - 1])) slot = len - 1 else return len;
    }
    list[slot.?] = cand;
    var i = slot.?;
    while (i > 0 and better(list[i], list[i - 1])) : (i -= 1) {
        std.mem.swap(Candidate, &list[i], &list[i - 1]);
    }
    return len;
}

// Of 17 samples (the center, 8 on the light ring one module out, 8 on the dark ring two out),
// how many show the shade an alignment pattern centered at (x, y) would.
fn ring_hits(bm: *const Bitmap, x: f32, y: f32, u: Point, v: Point) usize {
    std.debug.assert(!std.math.isNan(u.x));
    std.debug.assert(!std.math.isNan(v.y));
    var hits: usize = @intFromBool(dark_at(bm, x, y) orelse return 0);
    const dirs = [8][2]f32{
        .{ 1, 0 },  .{ 1, 1 },   .{ 0, 1 },  .{ -1, 1 },
        .{ -1, 0 }, .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 },
    };
    for (dirs) |d| {
        const ox = d[0] * u.x + d[1] * v.x;
        const oy = d[0] * u.y + d[1] * v.y;
        const light = dark_at(bm, x + ox, y + oy) orelse return 0;
        const outer = dark_at(bm, x + 2 * ox, y + 2 * oy) orelse return 0;
        hits += @as(usize, @intFromBool(!light)) + @intFromBool(outer);
    }
    std.debug.assert(hits <= 17);
    return hits;
}

fn dark_at(bm: *const Bitmap, x: f32, y: f32) ?bool {
    const w: f32 = @floatFromInt(bm.w);
    const h: f32 = @floatFromInt(bm.h);
    // Compared as floats first: NaN fails every test, and inf never reaches @intFromFloat.
    if (!(x >= 0 and y >= 0 and x < w and y < h)) return null;
    const ix: usize = @intFromFloat(x);
    const iy: usize = @intFromFloat(y);
    std.debug.assert(ix < bm.w);
    std.debug.assert(iy < bm.h);
    std.debug.assert(bm.dark.len == bm.w * bm.h);
    return bm.get(ix, iy);
}

// The symbol's side in modules from the finders' spacing, snapped to 17 + 4v.
fn dimension(bm: *const Bitmap, c: *Corners) ?u8 {
    std.debug.assert(c.module > 0);
    // A row's run through a turned finder is longer than its side; along the line between two
    // finders the rings measure true, whatever the angle.
    const mh = module_along(bm, c.tl, c.tr) orelse c.module;
    const mv = module_along(bm, c.tl, c.bl) orelse c.module;
    c.module = (mh + mv) / 2.0;
    const across = (dist(c.tl, c.tr) / mh + dist(c.tl, c.bl) / mv) / 2.0;
    if (!(across > 0 and across < 200)) return null;
    var d: i32 = @as(i32, @intFromFloat(@round(across))) + 7;
    switch (@mod(d, 4)) {
        0 => d += 1,
        2 => d -= 1,
        3 => d -= 2,
        else => {},
    }
    if (d < 21 or d > spec.MAX_SIZE) return null;
    std.debug.assert(@mod(d - 17, 4) == 0);
    return @intCast(d);
}

// One module along the line from finder a to finder b: each finder's rings end 3.5 modules
// from its center in any direction, so the four radii (toward and away from the other
// finder, at both ends) average out a slightly off center and perspective.
fn module_along(bm: *const Bitmap, a: Point, b: Point) ?f32 {
    std.debug.assert(!std.math.isNan(a.x));
    std.debug.assert(!std.math.isNan(b.x));
    const away_a = Point{ .x = 2 * a.x - b.x, .y = 2 * a.y - b.y };
    const away_b = Point{ .x = 2 * b.x - a.x, .y = 2 * b.y - a.y };
    const radii = [4]?f32{
        ring_edge(bm, a, b), ring_edge(bm, a, away_a),
        ring_edge(bm, b, a), ring_edge(bm, b, away_b),
    };
    var sum: f32 = 0;
    var n: f32 = 0;
    for (radii) |r| if (r) |v| {
        sum += v;
        n += 1;
    };
    if (n < 2) return null;
    std.debug.assert(sum > 0);
    return sum / n / 3.5;
}

// How far from a finder's center, heading for `to`, its dark-light-dark rings end.
fn ring_edge(bm: *const Bitmap, from: Point, to: Point) ?f32 {
    std.debug.assert(bm.w > 0);
    const len = dist(from, to);
    if (!(len >= 7)) return null;
    const ux = (to.x - from.x) / len;
    const uy = (to.y - from.y) / len;
    var state: u8 = 0; // in the center, the light ring, the dark ring
    var t: f32 = 0;
    while (t < len) : (t += 0.5) {
        const d = dark_at(bm, from.x + ux * t, from.y + uy * t) orelse return null;
        if (state == 2 and !d) return t;
        if (state == 0 and !d) state = 1 else if (state == 1 and d) state = 2;
    }
    std.debug.assert(state <= 2);
    return null;
}

// Samples the module centers of an n-module symbol with these corners into `out`. With an
// alignment center it pins the fourth corner where the paper bends away; without, the fourth
// corner completes a parallelogram. False when a module center falls off the frame.
pub fn sample(bm: *const Bitmap, c: Corners, n: u8, alignment: ?Point, out: *spec.Matrix) bool {
    std.debug.assert(n % 4 == 1); // 17 + 4v
    std.debug.assert(n >= 21);
    std.debug.assert(n <= spec.MAX_SIZE);
    const nf: f32 = @floatFromInt(n);
    const br_img = Point{ .x = c.tr.x - c.tl.x + c.bl.x, .y = c.tr.y - c.tl.y + c.bl.y };
    const far = nf - 3.5;
    var src = [4]Point{
        .{ .x = 3.5, .y = 3.5 }, .{ .x = far, .y = 3.5 },
        .{ .x = far, .y = far }, .{ .x = 3.5, .y = far },
    };
    var dst = [4]Point{ c.tl, c.tr, br_img, c.bl };
    if (alignment) |a| {
        src[2] = .{ .x = nf - 6.5, .y = nf - 6.5 };
        dst[2] = a;
    }
    const t = Transform.between(src, dst);
    out.* = .{ .size = n };
    for (0..n) |y| for (0..n) |x| {
        const p = t.apply(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
        out.set(x, y, dark_at(bm, p.x, p.y) orelse return false);
    };
    return true;
}

// The symbol's corners in the frame, or null when no three finders line up.
pub fn locate(bm: *const Bitmap) ?struct { corners: Corners, size: u8 } {
    std.debug.assert(bm.w >= 40);
    std.debug.assert(bm.h >= 40);
    var fs: Finders = .{};
    scan_finders(bm, &fs);
    std.debug.assert(fs.len <= MAX_FINDERS);
    var corners = pick_three(&fs) orelse return null;
    const n = dimension(bm, &corners) orelse return null;
    return .{ .corners = corners, .size = n };
}
