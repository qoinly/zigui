// Reed-Solomon over GF(2^8), the error correction QR codes carry. The field is built on
// x^8 + x^4 + x^3 + x^2 + 1 (0x11d) with 2 as its generator, and a block's check bytes are
// the remainder of its data over (x - 2^0)(x - 2^1)...(x - 2^(n-1)).
const std = @import("std");

// The most check bytes one block carries up to version 10 (version 9 at level L).
pub const MAX_EC = 30;
// The longest block up to version 10: 116 data + 30 check bytes. Positions stay under 255.
pub const MAX_BLOCK = 146;

const tables = build_tables();
const exp_table = tables.exp;
const log_table = tables.log;

fn build_tables() struct { exp: [510]u8, log: [256]u8 } {
    var e: [510]u8 = undefined;
    var l: [256]u8 = @splat(0);
    var x: u16 = 1;
    for (0..255) |i| {
        e[i] = @intCast(x);
        e[i + 255] = @intCast(x);
        l[x] = @intCast(i);
        x <<= 1;
        if (x & 0x100 != 0) x ^= 0x11d;
    }
    std.debug.assert(x == 1); // 2 generates the whole field: back to 1 after 255 steps
    std.debug.assert(e[8] == 0x1d);
    return .{ .exp = e, .log = l };
}

pub fn mul(a: u8, b: u8) u8 {
    if (a == 0 or b == 0) return 0;
    const s = @as(usize, log_table[a]) + log_table[b];
    std.debug.assert(s < exp_table.len);
    const r = exp_table[s];
    std.debug.assert(r != 0); // a field has no zero divisors
    return r;
}

pub fn div(a: u8, b: u8) u8 {
    std.debug.assert(b != 0);
    if (a == 0) return 0;
    const s = @as(usize, log_table[a]) + 255 - log_table[b];
    std.debug.assert(s < exp_table.len);
    return exp_table[s];
}

// 2^e, for any e: the field's multiplicative group has order 255.
pub fn pow2(e: usize) u8 {
    const r = exp_table[e % 255];
    std.debug.assert(r != 0);
    std.debug.assert(e % 255 != 0 or r == 1);
    return r;
}

// The generator's coefficients below its leading 1, highest degree first.
fn generator(n: usize, out: []u8) void {
    std.debug.assert(n > 0);
    std.debug.assert(n <= MAX_EC);
    std.debug.assert(out.len >= n);
    @memset(out[0..n], 0);
    out[n - 1] = 1;
    var root: u8 = 1;
    for (0..n) |_| {
        for (0..n) |j| {
            out[j] = mul(out[j], root);
            if (j + 1 < n) out[j] ^= out[j + 1];
        }
        root = mul(root, 2);
    }
}

// The check bytes for `data`, written to `ec` (its length is the count).
pub fn encode(data: []const u8, ec: []u8) void {
    std.debug.assert(ec.len > 0);
    std.debug.assert(ec.len <= MAX_EC);
    std.debug.assert(data.len + ec.len <= MAX_BLOCK);
    var gen: [MAX_EC]u8 = undefined;
    generator(ec.len, &gen);
    @memset(ec, 0);
    for (data) |b| {
        const factor = b ^ ec[0];
        std.mem.copyForwards(u8, ec[0 .. ec.len - 1], ec[1..]);
        ec[ec.len - 1] = 0;
        for (ec, 0..) |*c, i| c.* ^= mul(gen[i], factor);
    }
}

pub const DecodeError = error{TooManyErrors};

// Corrects `block` (data then `n_ec` check bytes) in place; returns how many bytes it fixed.
// It finds at most n_ec / 2 errors; a block past that fails, or rarely miscorrects, which the
// caller's segment parse then has to survive like any other garbage.
pub fn correct(block: []u8, n_ec: usize) DecodeError!usize {
    std.debug.assert(n_ec > 0);
    std.debug.assert(n_ec <= MAX_EC);
    std.debug.assert(block.len > n_ec);
    std.debug.assert(block.len <= MAX_BLOCK);
    var syn: [MAX_EC]u8 = undefined;
    if (!syndromes(block, n_ec, &syn)) return 0;
    var lambda: [MAX_EC + 1]u8 = undefined;
    const errors = berlekamp_massey(syn[0..n_ec], &lambda);
    if (errors == 0 or 2 * errors > n_ec) return error.TooManyErrors;
    var omega: [MAX_EC]u8 = @splat(0);
    for (0..n_ec) |i| {
        for (0..i + 1) |j| omega[i] ^= mul(syn[j], lambda[i - j]);
    }
    var fixed: usize = 0;
    for (0..block.len) |p| {
        const e = block.len - 1 - p; // the power of x this byte multiplies
        const x_inv = pow2(255 - e);
        if (eval(lambda[0 .. errors + 1], x_inv) != 0) continue;
        // Forney, first root 2^0: the magnitude is X * omega(X^-1) / lambda'(X^-1).
        var deriv: u8 = 0;
        var i: usize = 1;
        while (i <= errors) : (i += 2) deriv ^= mul(lambda[i], pow_of(x_inv, i - 1));
        if (deriv == 0) return error.TooManyErrors;
        block[p] ^= mul(pow2(e), div(eval(omega[0..n_ec], x_inv), deriv));
        fixed += 1;
    }
    if (fixed != errors) return error.TooManyErrors;
    if (syndromes(block, n_ec, &syn)) return error.TooManyErrors;
    return fixed;
}

// S_j = r(2^j) for j < n; true when any is nonzero, so the block holds an error.
fn syndromes(block: []const u8, n: usize, out: *[MAX_EC]u8) bool {
    std.debug.assert(n <= MAX_EC);
    std.debug.assert(block.len > 0);
    var any = false;
    for (0..n) |j| {
        const a = pow2(j);
        var s: u8 = 0;
        for (block) |b| s = mul(s, a) ^ b;
        out[j] = s;
        any = any or s != 0;
    }
    return any;
}

// The error locator lambda (lowest degree first) for syndromes `s`; returns its degree.
fn berlekamp_massey(s: []const u8, lambda: *[MAX_EC + 1]u8) usize {
    std.debug.assert(s.len > 0);
    std.debug.assert(s.len <= MAX_EC);
    var b_poly: [MAX_EC + 1]u8 = @splat(0);
    lambda.* = @splat(0);
    lambda[0] = 1;
    b_poly[0] = 1;
    var l: usize = 0;
    var m: usize = 1;
    var b: u8 = 1;
    for (0..s.len) |k| {
        var d = s[k];
        for (1..l + 1) |i| d ^= mul(lambda[i], s[k - i]);
        if (d == 0) {
            m += 1;
            continue;
        }
        const coef = div(d, b);
        const prev = lambda.*;
        for (m..MAX_EC + 1) |i| lambda[i] ^= mul(coef, b_poly[i - m]);
        if (2 * l <= k) {
            l = k + 1 - l;
            b_poly = prev;
            b = d;
            m = 1;
        } else m += 1;
    }
    std.debug.assert(lambda[0] == 1);
    return l;
}

// p(x) for coefficients lowest degree first.
fn eval(p: []const u8, x: u8) u8 {
    std.debug.assert(p.len > 0);
    std.debug.assert(p.len <= MAX_EC + 1);
    var r: u8 = 0;
    var i = p.len;
    while (i > 0) {
        i -= 1;
        r = mul(r, x) ^ p[i];
    }
    return r;
}

fn pow_of(x: u8, n: usize) u8 {
    std.debug.assert(x != 0);
    std.debug.assert(n < 256);
    var r: u8 = 1;
    for (0..n) |_| r = mul(r, x);
    return r;
}

test "rs: the check bytes match a known block, and a clean block needs no fixing" {
    // Version 1-M "01234567" from the standard's worked example (ISO 18004 annex I).
    const data = [_]u8{
        0x10, 0x20, 0x0c, 0x56, 0x61, 0x80, 0xec, 0x11,
        0xec, 0x11, 0xec, 0x11, 0xec, 0x11, 0xec, 0x11,
    };
    var ec: [10]u8 = undefined;
    encode(&data, &ec);
    const want = [_]u8{ 0xa5, 0x24, 0xd4, 0xc1, 0xed, 0x36, 0xc7, 0x87, 0x2c, 0x55 };
    try std.testing.expectEqualSlices(u8, &want, &ec);
    var block: [26]u8 = undefined;
    @memcpy(block[0..16], &data);
    @memcpy(block[16..], &ec);
    try std.testing.expectEqual(@as(usize, 0), try correct(&block, 10));
}

test "rs: up to n/2 errors anywhere in a block are fixed" {
    var prng = std.Random.DefaultPrng.init(0x51);
    const r = prng.random();
    for (0..200) |round| {
        const n_ec: usize = 2 + r.uintLessThan(usize, MAX_EC - 1);
        const n_data: usize = 1 + r.uintLessThan(usize, MAX_BLOCK - n_ec);
        var block: [MAX_BLOCK]u8 = undefined;
        r.bytes(block[0..n_data]);
        encode(block[0..n_data], block[n_data .. n_data + n_ec]);
        var clean: [MAX_BLOCK]u8 = undefined;
        @memcpy(clean[0 .. n_data + n_ec], block[0 .. n_data + n_ec]);
        const len = n_data + n_ec;
        const errs = if (round % 2 == 0) n_ec / 2 else r.uintLessThan(usize, n_ec / 2 + 1);
        var hit: [MAX_BLOCK]bool = @splat(false);
        var made: usize = 0;
        while (made < errs) {
            const p = r.uintLessThan(usize, len);
            if (hit[p]) continue;
            hit[p] = true;
            block[p] ^= 1 + r.uintLessThan(u8, 255);
            made += 1;
        }
        try std.testing.expectEqual(errs, try correct(block[0..len], n_ec));
        try std.testing.expectEqualSlices(u8, clean[0..len], block[0..len]);
    }
}
