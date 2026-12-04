// QR codes in pure Zig, versions 1 to 10: make one from text (encode, drawn by the qr_code
// node), and read one from a grayscale camera frame (decode). Nothing here touches a
// platform; the Android scanner feeds decode its camera frames.
const std = @import("std");
const spec = @import("spec.zig");
const detect = @import("detect.zig");
const read_mod = @import("read.zig");
const encode_mod = @import("encode.zig");

pub const Matrix = spec.Matrix;
pub const Ecl = spec.Ecl;
pub const Gray = detect.Gray;
pub const EncodeOptions = encode_mod.Options;
pub const encode = encode_mod.encode;
pub const capacity = encode_mod.capacity;
pub const read = read_mod.read;
pub const max_size = spec.MAX_SIZE;
pub const max_text = read_mod.MAX_TEXT;

// The scratch decode needs for a w x h frame: a byte per pixel and one per 8x8 block.
pub fn work_size(w: usize, h: usize) usize {
    return w * h + ((w + 7) / 8) * ((h + 7) / 8);
}

// The text of the QR code in `g`, written into `out`; null when the frame holds none that
// reads (no symbol, too blurred, too damaged, or longer than `out`). `work` must hold
// work_size(g.w, g.h) bytes. A frame smaller than 40x40 holds nothing.
pub fn decode(g: Gray, work: []u8, out: []u8) ?[]u8 {
    if (g.w < 40 or g.h < 40 or g.stride < g.w) return null;
    if (g.px.len < (g.h - 1) * g.stride + g.w) return null;
    std.debug.assert(work.len >= work_size(g.w, g.h));
    const dark: []bool = @ptrCast(work[0 .. g.w * g.h]);
    const bm = detect.binarize(g, dark, work[g.w * g.h ..]);
    const found = detect.locate(&bm) orelse return null;
    // The finders' spacing can land a version off; the format and RS checks reject a
    // wrong guess, so the neighbors are worth a try.
    const sizes = [3]i32{ found.size, @as(i32, found.size) - 4, @as(i32, found.size) + 4 };
    for (sizes) |n| {
        if (n < 21 or n > spec.MAX_SIZE) continue;
        var aligns: [detect.MAX_ALIGN]detect.Point = undefined;
        const na = if (n > 21) detect.alignments(&bm, found.corners, @intCast(n), &aligns) else 0;
        for (0..na + 1) |i| {
            const alignment: ?detect.Point = if (i < na) aligns[i] else null;
            var m: Matrix = .{};
            if (!detect.sample(&bm, found.corners, @intCast(n), alignment, &m)) continue;
            if (read(&m, out)) |text| return text else |_| {}
            // A mirrored code (seen through the back of a sheet, or a front camera) reads
            // transposed.
            transpose(&m);
            if (read(&m, out)) |text| return text else |_| {}
        }
    }
    std.debug.assert(found.size >= 21);
    return null;
}

fn transpose(m: *Matrix) void {
    std.debug.assert(m.size <= spec.MAX_SIZE);
    for (0..m.size) |y| for (y + 1..m.size) |x| {
        const a = m.get(x, y);
        m.set(x, y, m.get(y, x));
        m.set(y, x, a);
    };
    std.debug.assert(m.size >= 21);
}

// --- tests: symbols drawn into synthetic frames -------------------------------------

const testing = std.testing;
const W = 640;
const H = 480;

const Scene = struct {
    // Where the symbol's outer corners land (TL, TR, BR, BL), quiet zone excluded.
    quad: [4]detect.Point,
    light: u8 = 210,
    dark: u8 = 40,
    noise: u8 = 0,
    blur: bool = false,
};

var test_frame: [W * H]u8 = undefined;
var test_work: [W * H + (W / 8) * (H / 8)]u8 = undefined;
const test_gray = Gray{ .px = &test_frame, .w = W, .h = H, .stride = W };

// Draws `m` into the test frame: each pixel maps back into module space through the scene's
// quad and takes that module's shade (light outside the symbol).
fn render(m: *const Matrix, s: Scene, seed: u64) void {
    std.debug.assert(m.size >= 21);
    std.debug.assert(s.light > s.dark);
    const n: f32 = @floatFromInt(m.size);
    const sq = [4]detect.Point{
        .{ .x = 0, .y = 0 }, .{ .x = n, .y = 0 },
        .{ .x = n, .y = n }, .{ .x = 0, .y = n },
    };
    const back = detect.Transform.between(s.quad, sq);
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const noise: i32 = s.noise;
    for (0..H) |y| for (0..W) |x| {
        const p = back.apply(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
        const inside = p.x >= 0 and p.y >= 0 and p.x < n and p.y < n;
        const d = inside and m.get(@intFromFloat(p.x), @intFromFloat(p.y));
        var v: i32 = if (d) s.dark else s.light;
        if (noise > 0) v += r.intRangeAtMost(i32, -noise, noise);
        test_frame[y * W + x] = @intCast(std.math.clamp(v, 0, 255));
    };
    if (s.blur) box_blur();
}

fn box_blur() void {
    var copy: [W * H]u8 = undefined;
    @memcpy(&copy, &test_frame);
    std.debug.assert(W > 2);
    std.debug.assert(H > 2);
    for (1..H - 1) |y| for (1..W - 1) |x| {
        var sum: u32 = 0;
        for (y - 1..y + 2) |yy| for (x - 1..x + 2) |xx| {
            sum += copy[yy * W + xx];
        };
        test_frame[y * W + x] = @intCast(sum / 9);
    };
    std.debug.assert(test_frame.len == copy.len);
}

fn square(cx: f32, cy: f32, half: f32, angle_deg: f32) [4]detect.Point {
    std.debug.assert(half > 0);
    std.debug.assert(!std.math.isNan(angle_deg));
    const a = angle_deg * std.math.pi / 180.0;
    const c = @cos(a);
    const s = @sin(a);
    const corners = [4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    var q: [4]detect.Point = undefined;
    for (corners, 0..) |k, i| q[i] = .{
        .x = cx + half * (k[0] * c - k[1] * s),
        .y = cy + half * (k[0] * s + k[1] * c),
    };
    return q;
}

fn reads(text: []const u8, s: Scene, seed: u64) !void {
    std.debug.assert(text.len <= capacity(.m));
    var m: Matrix = .{};
    try encode(text, .{}, &m);
    render(&m, s, seed);
    var out: [300]u8 = undefined;
    const got = decode(test_gray, &test_work, &out) orelse return error.NoRead;
    try testing.expectEqualStrings(text, got);
    std.debug.assert(got.len == text.len);
}

const payload = "dover:join:v1:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygp" ++
    "KissLS4vMDEyMzQ1Njc4OTo7PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2Rl";

test "decode: upright symbols of every size read" {
    const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    var text: [300]u8 = undefined;
    for (0..text.len) |i| text[i] = chars[(i * 7) % 64];
    var len: usize = 1;
    while (len <= capacity(.m)) : (len += 17) {
        try reads(text[0..len], .{ .quad = square(320, 240, 170, 0) }, len);
    }
}

test "decode: a turned, tilted, blurred or noisy symbol still reads" {
    try reads(payload, .{ .quad = square(320, 240, 150, 23) }, 1);
    try reads(payload, .{ .quad = square(330, 230, 180, 90) }, 2);
    try reads(payload, .{ .quad = square(320, 240, 175, 181) }, 3);
    try reads(payload, .{ .quad = square(320, 240, 175, -100) }, 4);
    // Held at an angle: the far edge shrinks.
    const tilt = [4]detect.Point{
        .{ .x = 170, .y = 60 },  .{ .x = 470, .y = 90 },
        .{ .x = 450, .y = 400 }, .{ .x = 150, .y = 430 },
    };
    try reads(payload, .{ .quad = tilt }, 5);
    try reads(payload, .{ .quad = square(320, 240, 180, 10), .blur = true }, 6);
    try reads(payload, .{ .quad = square(320, 240, 160, -15), .noise = 30 }, 7);
    const dim = Scene{ .quad = square(320, 240, 180, 5), .light = 140, .dark = 90, .noise = 8 };
    try reads(payload, dim, 8);
}

test "decode: a mirrored symbol reads" {
    var m: Matrix = .{};
    try encode(payload, .{}, &m);
    transpose(&m);
    render(&m, .{ .quad = square(320, 240, 180, 12) }, 9);
    var out: [300]u8 = undefined;
    const got = decode(test_gray, &test_work, &out) orelse return error.NoRead;
    try testing.expectEqualStrings(payload, got);
}

test "decode: noise, stripes and blank frames read as nothing and never panic" {
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const r = prng.random();
    var out: [64]u8 = undefined;
    for (0..40) |i| {
        switch (i % 4) {
            0 => r.bytes(&test_frame),
            1 => for (&test_frame, 0..) |*p, k| {
                p.* = if ((k / (1 + i)) % 2 == 0) 20 else 230;
            },
            2 => @memset(&test_frame, @intCast(i * 6)),
            else => for (&test_frame, 0..) |*p, k| {
                p.* = if (r.uintLessThan(u8, 10) == 0) 0 else @intCast((k % W) * 255 / W);
            },
        }
        try testing.expect(decode(test_gray, &test_work, &out) == null);
    }
    // Frames too small, or pixels short of what the size claims, are refused outright.
    const tiny = Gray{ .px = &test_frame, .w = 30, .h = 30, .stride = 30 };
    try testing.expect(decode(tiny, &test_work, &out) == null);
    const short = Gray{ .px = test_frame[0..100], .w = W, .h = H, .stride = W };
    try testing.expect(decode(short, &test_work, &out) == null);
}

test "decode: random turns, tilts, sizes, blur and noise mostly read" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    const long = payload ++ payload;
    var tried: usize = 0;
    var read_ok: usize = 0;
    while (tried < 60) {
        const half = 90 + r.float(f32) * 110;
        const cx = 320 + (r.float(f32) - 0.5) * 60;
        const cy = 240 + (r.float(f32) - 0.5) * 40;
        var q = square(cx, cy, half, r.float(f32) * 360);
        // Each corner pushed about on its own: a hand-held phone's perspective, and then some.
        for (&q) |*p| {
            p.x += (r.float(f32) - 0.5) * half * 0.3;
            p.y += (r.float(f32) - 0.5) * half * 0.3;
        }
        const len = 20 + r.uintLessThan(usize, 190);
        const s = Scene{ .quad = q, .noise = r.uintLessThan(u8, 25), .blur = r.boolean() };
        var inside = true;
        for (q) |p| inside = inside and p.x > 4 and p.y > 4 and p.x < W - 4 and p.y < H - 4;
        if (!inside) continue;
        tried += 1;
        if (reads(long[0..len], s, tried)) read_ok += 1 else |_| {}
    }
    // 219 of 225 on a longer run of this sweep; the misses are tiny modules under blur.
    try testing.expect(read_ok >= 55);
}

test {
    _ = spec;
    _ = read_mod;
    _ = encode_mod;
    _ = @import("rs.zig");
}
