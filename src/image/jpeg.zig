const std = @import("std");

// Baseline (SOF0) and progressive (SOF2) Huffman JPEG decoder with no external deps.
// Handles grayscale and YCbCr with any subsampling and restart markers. Picture data cut short
// or damaged gives what can be read over gray, as browsers and photo viewers show it.

pub const Rgba = @import("pixels.zig").Rgba;
pub const Error = error{ InvalidJpeg, Unsupported } || std.mem.Allocator.Error;

const dim_max: u32 = 16384; // the largest texture the GPU backends take
const pixels_max: u64 = 128 * 1024 * 1024;
// A progressive picture is held as coefficients, twice its samples, until the last scan.
const progressive_pixels_max: u64 = 64 * 1024 * 1024;
// A few bytes can make a scan visit every block. Encoders write 6 to 20 scans.
const scans_max: u32 = 100;

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const cos_table: [8][8]f32 = blk: {
    @setEvalBranchQuota(10000);
    var table: [8][8]f32 = undefined;
    for (0..8) |x| {
        for (0..8) |u| {
            const cu: f32 = if (u == 0) 0.70710678 else 1.0;
            const angle = @as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
            table[x][u] = cu * @cos(angle);
        }
    }
    break :blk table;
};

const Huff = struct {
    // Canonical Huffman per JPEG Annex F: mincode/maxcode/valptr keyed by code length.
    mincode: [17]i32 = @splat(0),
    maxcode: [18]i32 = @splat(-1),
    valptr: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),
    present: bool = false,

    fn build(self: *Huff, counts: *const [16]u8, syms: []const u8) void {
        std.debug.assert(syms.len <= 256);
        std.debug.assert(counts.len == 16);
        @memcpy(self.symbols[0..syms.len], syms);
        var code: i32 = 0;
        var k: u16 = 0;
        var len: u8 = 1;
        while (len <= 16) : (len += 1) {
            const c = counts[len - 1];
            if (c == 0) {
                self.maxcode[len] = -1;
            } else {
                self.valptr[len] = k;
                self.mincode[len] = code;
                code += c;
                k += c;
                self.maxcode[len] = code - 1;
            }
            code <<= 1;
        }
        std.debug.assert(k == syms.len);
        self.present = true;
    }

    fn decode(self: *const Huff, br: *BitReader) Error!u8 {
        if (!self.present) return error.InvalidJpeg;
        std.debug.assert(br.n <= 8);
        var code: i32 = 0;
        var len: u8 = 1;
        while (len <= 16) : (len += 1) {
            code = (code << 1) | br.bit();
            if (self.maxcode[len] >= 0 and code <= self.maxcode[len]) {
                const idx = self.valptr[len] + @as(u16, @intCast(code - self.mincode[len]));
                std.debug.assert(idx < 256);
                return self.symbols[idx];
            }
        }
        return error.InvalidJpeg;
    }
};

const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    acc: u32 = 0,
    n: u5 = 0,
    ended: bool = false, // read past the data or into a marker: zeros from there on

    fn bit(self: *BitReader) i32 {
        std.debug.assert(self.pos <= self.data.len);
        std.debug.assert(self.n <= 8);
        if (self.n == 0) {
            self.acc = self.next_byte() orelse blk: {
                self.ended = true;
                break :blk 0;
            };
            self.n = 8;
        }
        self.n -= 1;
        return @intCast((self.acc >> @intCast(self.n)) & 1);
    }

    fn next_byte(self: *BitReader) ?u8 {
        if (self.ended or self.pos >= self.data.len) return null;
        const b = self.data[self.pos];
        if (b == 0xFF) {
            // 0xFF00 is a stuffed literal 0xFF; anything else is a marker, so pos stays on it.
            if (self.pos + 1 >= self.data.len or self.data[self.pos + 1] != 0) return null;
            self.pos += 1;
        }
        self.pos += 1;
        return b;
    }

    fn receive(self: *BitReader, s: u8) i32 {
        std.debug.assert(s <= 16);
        var v: i32 = 0;
        var i: u8 = 0;
        while (i < s) : (i += 1) v = (v << 1) | self.bit();
        return v;
    }

    fn extend(v: i32, s: u8) i32 {
        std.debug.assert(s <= 16);
        std.debug.assert(v >= 0);
        if (s == 0) return 0;
        const vt = @as(i32, 1) << @intCast(s - 1);
        return if (v < vt) v - (@as(i32, 1) << @intCast(s)) + 1 else v;
    }

    fn restart_at(self: *BitReader, pos: usize) void {
        std.debug.assert(pos <= self.data.len);
        self.* = .{ .data = self.data, .pos = pos };
    }
};

const Component = struct {
    id: u8 = 0,
    h: u8 = 1,
    v: u8 = 1,
    quant: u8 = 0,
    dc_table: u8 = 0,
    ac_table: u8 = 0,
    pred: i32 = 0,
    bpl: u32 = 0, // MCU-padded blocks per line
    bpc: u32 = 0, // MCU-padded block rows
    raw_bpl: u32 = 0, // unpadded blocks per line (non-interleaved scans)
    raw_bpc: u32 = 0, // unpadded block rows (non-interleaved scans)
    pw: u32 = 0,
    ph: u32 = 0,
    plane: []u8 = &.{},
    coefs: []i16 = &.{}, // progressive only
    // The quantization table as the component's first scan found it: a file may load another
    // into the same slot for the next component.
    q: [64]u16 = @splat(0),
    scanned: bool = false,
    // Progressive: the lowest bit read so far of each coefficient, in zigzag order.
    low_bit: [64]u8 = @splat(UNREAD),
};

const UNREAD: u8 = 0xFF;

const ScanSpec = struct {
    indices: [4]u8 = @splat(0),
    ns: u8 = 0,
    ss: u8 = 0,
    se: u8 = 63,
    ah: u4 = 0,
    al: u4 = 0,
};

const Frame = struct {
    comps: [4]Component = @splat(.{}),
    ncomp: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    max_h: u8 = 1,
    max_v: u8 = 1,
    mcus_x: u32 = 0,
    mcus_y: u32 = 0,
    progressive: bool = false,
    seen_sof: bool = false,
};

const Tables = struct {
    quant: [4][64]u16 = @splat(@splat(0)),
    quant_present: [4]bool = @splat(false),
    dc: [4]Huff = @splat(.{}),
    ac: [4]Huff = @splat(.{}),
    restart: u32 = 0,
};

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Rgba {
    if (bytes.len < 2 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    std.debug.assert(bytes.len >= 2);

    var tables: Tables = .{};
    var frame: Frame = .{};
    defer free_components(gpa, frame.comps[0..frame.ncomp]);

    var scan_count: u32 = 0;
    var i: usize = 2;
    while (i + 2 <= bytes.len) {
        if (bytes[i] != 0xFF) {
            i += 1;
            continue;
        }
        while (i < bytes.len and bytes[i] == 0xFF) i += 1;
        if (i >= bytes.len) break;
        const marker = bytes[i];
        i += 1;
        if (marker == 0xD9) break; // EOI
        // Below the first segment are damaged data bytes; restart markers have no length.
        if (marker < 0xC0 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        const seg_len = if (i + 2 <= bytes.len) read_u16(bytes[i..][0..2]) else 0;
        if (seg_len < 2 or i + seg_len > bytes.len) {
            if (scan_count > 0) break; // cut between two scans
            return error.InvalidJpeg;
        }
        const seg = bytes[i + 2 .. i + seg_len];
        i += seg_len;

        switch (marker) {
            0xDB => try read_dqt(seg, &tables),
            0xC0, 0xC2 => try read_sof(gpa, marker, seg, &frame),
            0xC1, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF => {
                return error.Unsupported;
            },
            0xC4 => try read_dht(seg, &tables.dc, &tables.ac),
            0xDD => {
                if (seg.len != 2) return error.InvalidJpeg;
                tables.restart = read_u16(seg[0..2]);
            },
            0xDA => {
                if (!frame.seen_sof or scan_count >= scans_max) return error.InvalidJpeg;
                const spec = try read_sos(seg, &frame, &tables);
                i += try decode_scan(bytes[i..], &frame, &tables, &spec);
                scan_count += 1;
                // Nothing after the last baseline scan can change the picture.
                if (!frame.progressive and all_scanned(&frame)) break;
            },
            else => {},
        }
    }

    if (!frame.seen_sof or scan_count == 0) return error.InvalidJpeg;
    std.debug.assert(frame.ncomp == 1 or frame.ncomp == 3);
    std.debug.assert(frame.width > 0 and frame.height > 0);
    if (frame.progressive) try idct_progressive(gpa, &frame);
    return finish(gpa, frame.comps[0..frame.ncomp], frame.width, frame.height);
}

fn all_scanned(frame: *const Frame) bool {
    std.debug.assert(frame.ncomp >= 1);
    for (frame.comps[0..frame.ncomp]) |c| if (!c.scanned) return false;
    return true;
}

fn free_components(gpa: std.mem.Allocator, comps: []Component) void {
    std.debug.assert(comps.len <= 4);
    for (comps) |*c| {
        if (c.plane.len > 0) gpa.free(c.plane);
        if (c.coefs.len > 0) gpa.free(c.coefs);
        c.plane = &.{};
        c.coefs = &.{};
    }
    std.debug.assert(comps.len == 0 or comps[0].plane.len == 0);
}

fn read_sof(gpa: std.mem.Allocator, marker: u8, seg: []const u8, frame: *Frame) Error!void {
    std.debug.assert(marker == 0xC0 or marker == 0xC2);
    if (frame.seen_sof or seg.len < 6) return error.InvalidJpeg;
    if (seg[0] != 8) return error.Unsupported;
    const height: u32 = read_u16(seg[1..3]);
    const width: u32 = read_u16(seg[3..5]);
    const ncomp = seg[5];
    if (width == 0 or height == 0) return error.InvalidJpeg;
    if (width > dim_max or height > dim_max) return error.Unsupported;
    const most = if (marker == 0xC2) progressive_pixels_max else pixels_max;
    if (@as(u64, width) * height > most) return error.Unsupported;
    if (ncomp == 0 or ncomp > 4) return error.InvalidJpeg;
    if (ncomp != 1 and ncomp != 3) return error.Unsupported;
    if (seg.len != 6 + @as(usize, ncomp) * 3) return error.InvalidJpeg;

    var max_h: u8 = 1;
    var max_v: u8 = 1;
    for (0..ncomp) |c| {
        const o = 6 + c * 3;
        const id = seg[o];
        const h: u8 = seg[o + 1] >> 4;
        const v: u8 = seg[o + 1] & 0xF;
        const quant = seg[o + 2];
        if (h == 0 or h > 4 or v == 0 or v > 4 or quant > 3) return error.InvalidJpeg;
        max_h = @max(max_h, h);
        max_v = @max(max_v, v);
        frame.comps[c] = .{ .id = id, .h = h, .v = v, .quant = quant };
    }

    frame.ncomp = ncomp;
    frame.width = width;
    frame.height = height;
    frame.max_h = max_h;
    frame.max_v = max_v;
    frame.mcus_x = ceil_div(width, @as(u32, 8) * max_h);
    frame.mcus_y = ceil_div(height, @as(u32, 8) * max_v);
    frame.progressive = (marker == 0xC2);
    frame.seen_sof = true;
    std.debug.assert(frame.mcus_x > 0 and frame.mcus_y > 0);
    try alloc_component_buffers(gpa, frame);
}

fn alloc_component_buffers(gpa: std.mem.Allocator, frame: *Frame) Error!void {
    std.debug.assert(frame.ncomp == 1 or frame.ncomp == 3);
    std.debug.assert(frame.mcus_x > 0 and frame.mcus_y > 0);
    for (frame.comps[0..frame.ncomp]) |*c| {
        c.bpl = frame.mcus_x * c.h;
        c.bpc = frame.mcus_y * c.v;
        c.raw_bpl = ceil_div(ceil_div(frame.width * c.h, frame.max_h), 8);
        c.raw_bpc = ceil_div(ceil_div(frame.height * c.v, frame.max_v), 8);
        c.pw = c.bpl * 8;
        c.ph = c.bpc * 8;
        const plane_len = std.math.mul(usize, c.pw, c.ph) catch return error.InvalidJpeg;
        if (frame.progressive) {
            c.coefs = try gpa.alloc(i16, plane_len);
            @memset(c.coefs, 0);
        } else {
            c.plane = try gpa.alloc(u8, plane_len);
            @memset(c.plane, 128);
        }
    }
}

fn read_dqt(seg: []const u8, tables: *Tables) Error!void {
    var p: usize = 0;
    var count: u32 = 0;
    while (p < seg.len) {
        if (count >= 4) return error.InvalidJpeg;
        count += 1;
        const pq = seg[p] >> 4;
        const tq = seg[p] & 0xF;
        p += 1;
        if (pq > 1) return error.Unsupported;
        if (tq > 3) return error.InvalidJpeg;
        std.debug.assert(tq <= 3);
        for (0..64) |k| {
            if (pq == 0) {
                if (p >= seg.len) return error.InvalidJpeg;
                tables.quant[tq][k] = seg[p];
                p += 1;
            } else {
                if (p + 1 >= seg.len) return error.InvalidJpeg;
                tables.quant[tq][k] = read_u16(seg[p..][0..2]);
                p += 2;
            }
        }
        tables.quant_present[tq] = true;
    }
    std.debug.assert(p == seg.len);
}

fn read_dht(seg: []const u8, dc: *[4]Huff, ac: *[4]Huff) Error!void {
    var p: usize = 0;
    var count: u32 = 0;
    while (p < seg.len) {
        if (count >= 8 or p + 17 > seg.len) return error.InvalidJpeg;
        count += 1;
        const class = seg[p] >> 4;
        const id = seg[p] & 0xF;
        p += 1;
        if (class > 1 or id > 3) return error.InvalidJpeg;
        const counts = seg[p..][0..16];
        p += 16;
        var total: usize = 0;
        for (counts) |c| total += c;
        if (total > 256 or p + total > seg.len) return error.InvalidJpeg;
        std.debug.assert(total <= 256);
        const syms = seg[p..][0..total];
        p += total;
        if (class == 0) dc[id].build(counts, syms) else ac[id].build(counts, syms);
    }
    std.debug.assert(p == seg.len);
}

fn read_sos(seg: []const u8, frame: *Frame, tables: *const Tables) Error!ScanSpec {
    std.debug.assert(frame.ncomp == 1 or frame.ncomp == 3);
    if (seg.len < 4) return error.InvalidJpeg;
    const ns = seg[0];
    if (ns == 0 or ns > frame.ncomp) return error.InvalidJpeg;
    if (seg.len != 1 + @as(usize, ns) * 2 + 3) return error.InvalidJpeg;

    var spec: ScanSpec = .{ .ns = ns };
    for (0..ns) |s| {
        const cid = seg[1 + s * 2];
        const tbl = seg[2 + s * 2];
        const dc_t: u8 = tbl >> 4;
        const ac_t: u8 = tbl & 0xF;
        if (dc_t > 3 or ac_t > 3) return error.InvalidJpeg;
        const ci = find_component(frame.comps[0..frame.ncomp], cid, spec.indices[0..s]) orelse
            return error.InvalidJpeg;
        spec.indices[s] = ci;
        frame.comps[ci].dc_table = dc_t;
        frame.comps[ci].ac_table = ac_t;
    }

    if (frame.progressive) try read_progression(seg[seg.len - 3 ..][0..3], frame, &spec);
    for (spec.indices[0..ns]) |ci| {
        const c = &frame.comps[ci];
        if (spec.ss == 0 and spec.ah == 0 and !tables.dc[c.dc_table].present) {
            return error.InvalidJpeg;
        }
        if (spec.se > 0 and !tables.ac[c.ac_table].present) return error.InvalidJpeg;
        if (c.scanned and !frame.progressive) return error.InvalidJpeg; // one scan each
        if (c.scanned) continue;
        if (!tables.quant_present[c.quant]) return error.InvalidJpeg;
        c.q = tables.quant[c.quant];
        c.scanned = true;
    }
    std.debug.assert(spec.ns >= 1 and spec.se <= 63);
    return spec;
}

// Which coefficients and which of their bits a progressive scan carries. A coefficient's bits
// come once each, from the top down, so a file that sends the same scan again and again is
// refused rather than worked through.
fn read_progression(tail: *const [3]u8, frame: *Frame, spec: *ScanSpec) Error!void {
    std.debug.assert(frame.progressive);
    std.debug.assert(spec.ns >= 1);
    spec.ss = tail[0];
    spec.se = tail[1];
    spec.ah = @intCast(tail[2] >> 4);
    spec.al = @intCast(tail[2] & 0xF);
    if (spec.al > 13 or spec.ss > spec.se or spec.se > 63) return error.InvalidJpeg;
    if ((spec.ss == 0) != (spec.se == 0)) return error.InvalidJpeg;
    if (spec.ss > 0 and spec.ns != 1) return error.InvalidJpeg;
    if (spec.ah != 0 and spec.ah != spec.al + 1) return error.InvalidJpeg;
    const want: u8 = if (spec.ah == 0) UNREAD else spec.ah;
    for (spec.indices[0..spec.ns]) |ci| {
        for (frame.comps[ci].low_bit[spec.ss .. spec.se + 1]) |*low| {
            if (low.* != want) return error.InvalidJpeg;
            low.* = spec.al;
        }
    }
}

// The first component called `cid` that the scan does not have yet: some files give them all one
// id and mean them in order.
fn find_component(comps: []const Component, cid: u8, taken: []const u8) ?u8 {
    std.debug.assert(comps.len >= 1);
    std.debug.assert(comps.len <= 4);
    for (comps, 0..) |c, i| {
        const ci: u8 = @intCast(i);
        if (c.id == cid and std.mem.indexOfScalar(u8, taken, ci) == null) return ci;
    }
    return null;
}

// Returns how much of `scan` it took, up to the next marker.
fn decode_scan(
    scan: []const u8,
    frame: *Frame,
    tables: *const Tables,
    spec: *const ScanSpec,
) Error!usize {
    std.debug.assert(spec.ns >= 1);
    std.debug.assert(frame.ncomp >= spec.ns);
    for (spec.indices[0..spec.ns]) |ci| frame.comps[ci].pred = 0;

    // One component on its own comes block by block, without the padding of whole MCUs.
    const alone = &frame.comps[spec.indices[0]];
    const across = if (spec.ns == 1) alone.raw_bpl else frame.mcus_x;
    const total = across * if (spec.ns == 1) alone.raw_bpc else frame.mcus_y;
    std.debug.assert(across > 0);
    const restart = tables.restart;
    var br: BitReader = .{ .data = scan };
    var eobrun: u32 = 0;
    var mcu: u32 = 0;
    while (mcu < total) : (mcu += 1) {
        if (restart != 0 and mcu != 0 and mcu % restart == 0) {
            if (!next_restart(&br)) break;
            eobrun = 0;
            for (spec.indices[0..spec.ns]) |ci| frame.comps[ci].pred = 0;
        }
        const x = mcu % across;
        const y = mcu / across;
        // After a code that does not exist the rest can't be read either.
        decode_mcu(&br, frame, x, y, tables, spec, &eobrun) catch {
            br.ended = true;
        };
        if (br.ended) {
            // Cut short or damaged. The next restart interval, if there is one, starts afresh.
            if (restart == 0) break;
            mcu += restart - 1 - mcu % restart;
        }
    }
    return skip_to_marker(scan, br.pos);
}

fn decode_mcu(
    br: *BitReader,
    frame: *Frame,
    x: u32,
    y: u32,
    tables: *const Tables,
    spec: *const ScanSpec,
    eobrun: *u32,
) Error!void {
    if (spec.ns == 1) {
        const c = &frame.comps[spec.indices[0]];
        return decode_scan_block(br, c, x, y, frame.progressive, tables, spec, eobrun);
    }
    std.debug.assert(x < frame.mcus_x);
    std.debug.assert(y < frame.mcus_y);
    for (spec.indices[0..spec.ns]) |ci| {
        const c = &frame.comps[ci];
        var i: u32 = 0;
        while (i < @as(u32, c.h) * c.v) : (i += 1) {
            const bx = x * c.h + i % c.h;
            const by = y * c.v + i / c.h;
            try decode_scan_block(br, c, bx, by, frame.progressive, tables, spec, eobrun);
        }
    }
}

// Moves past the next restart marker, whatever its number: a wrong one says nothing about the
// data after it. False when the scan has no more.
fn next_restart(br: *BitReader) bool {
    var pos = br.pos;
    while (true) {
        pos = skip_to_marker(br.data, pos);
        if (pos + 1 >= br.data.len) return false;
        const marker = br.data[pos + 1];
        pos += 2;
        if (marker >= 0xD0 and marker <= 0xD7) break;
        if (marker >= 0xC0) return false; // the next segment; below are damaged data bytes
    }
    br.restart_at(pos);
    return true;
}

fn skip_to_marker(scan: []const u8, start: usize) usize {
    std.debug.assert(start <= scan.len);
    var pos = start;
    while (pos + 1 < scan.len) {
        if (scan[pos] == 0xFF) {
            if (scan[pos + 1] == 0x00) {
                pos += 2;
                continue;
            }
            if (scan[pos + 1] == 0xFF) {
                pos += 1;
                continue;
            }
            std.debug.assert(pos < scan.len);
            return pos;
        }
        pos += 1;
    }
    return scan.len;
}

fn decode_scan_block(
    br: *BitReader,
    c: *Component,
    bx: u32,
    by: u32,
    progressive: bool,
    tables: *const Tables,
    spec: *const ScanSpec,
    eobrun: *u32,
) Error!void {
    std.debug.assert(bx < c.bpl);
    std.debug.assert(by < c.bpc);
    if (!progressive) {
        var block: [64]i32 = undefined;
        try decode_baseline_block(br, &block, c, &tables.dc, &tables.ac);
        place_block(&block, c.plane, c.pw, bx * 8, by * 8);
        return;
    }
    const base = (@as(usize, by) * c.bpl + bx) * 64;
    const coef = c.coefs[base..][0..64];
    if (spec.ss == 0) {
        if (spec.ah == 0) {
            try decode_dc_first(br, coef, c, &tables.dc[c.dc_table], spec.al);
        } else {
            try decode_dc_refine(br, coef, spec.al);
        }
    } else if (spec.ah == 0) {
        try decode_ac_first(br, coef, &tables.ac[c.ac_table], spec, eobrun);
    } else {
        try decode_ac_refine(br, coef, &tables.ac[c.ac_table], spec, eobrun);
    }
}

fn decode_baseline_block(
    br: *BitReader,
    out: *[64]i32,
    c: *Component,
    dc: *const [4]Huff,
    ac: *const [4]Huff,
) Error!void {
    std.debug.assert(c.dc_table < 4);
    std.debug.assert(c.ac_table < 4);
    var coef: [64]i32 = @splat(0);
    const t = try dc[c.dc_table].decode(br);
    if (t > 11) return error.InvalidJpeg;
    const diff = BitReader.extend(br.receive(t), t);
    c.pred = std.math.add(i32, c.pred, diff) catch return error.InvalidJpeg;
    coef[0] = std.math.mul(i32, c.pred, c.q[0]) catch return error.InvalidJpeg;
    var k: usize = 1;
    while (k < 64) {
        const rs = try ac[c.ac_table].decode(br);
        const run = rs >> 4;
        const size = rs & 0xF;
        if (size == 0) {
            if (run != 15) break;
            k += 16;
            continue;
        }
        if (size > 10) return error.InvalidJpeg;
        k += run;
        if (k >= 64) return error.InvalidJpeg;
        const val = BitReader.extend(br.receive(size), size);
        coef[zigzag[k]] = std.math.mul(i32, val, c.q[k]) catch return error.InvalidJpeg;
        k += 1;
    }
    idct(&coef, out);
}

fn decode_dc_first(
    br: *BitReader,
    coef: *[64]i16,
    c: *Component,
    huff: *const Huff,
    al: u4,
) Error!void {
    std.debug.assert(al <= 13);
    std.debug.assert(huff.present);
    const t = try huff.decode(br);
    if (t > 11) return error.InvalidJpeg;
    const diff = BitReader.extend(br.receive(t), t);
    c.pred = std.math.add(i32, c.pred, diff) catch return error.InvalidJpeg;
    const shifted = @as(i64, c.pred) << al;
    coef[0] = std.math.cast(i16, shifted) orelse return error.InvalidJpeg;
}

fn decode_dc_refine(br: *BitReader, coef: *[64]i16, al: u4) Error!void {
    std.debug.assert(al <= 13);
    if (br.bit() != 0) {
        coef[0] |= @as(i16, 1) << al;
    }
    std.debug.assert(br.n <= 8);
}

fn decode_ac_first(
    br: *BitReader,
    coef: *[64]i16,
    huff: *const Huff,
    spec: *const ScanSpec,
    eobrun: *u32,
) Error!void {
    std.debug.assert(spec.ss >= 1);
    std.debug.assert(spec.se <= 63);
    if (eobrun.* > 0) {
        eobrun.* -= 1;
        return;
    }
    var k: usize = spec.ss;
    while (k <= spec.se) {
        const rs = try huff.decode(br);
        const r = rs >> 4;
        const s = rs & 0xF;
        if (s == 0) {
            if (r == 15) {
                k += 16;
                continue;
            }
            const extra: u32 = @intCast(br.receive(r));
            eobrun.* = ((@as(u32, 1) << @intCast(r)) + extra) - 1;
            return;
        }
        if (s > 10) return error.InvalidJpeg;
        k += r;
        if (k > spec.se) return error.InvalidJpeg;
        const val = BitReader.extend(br.receive(s), s);
        const shifted = @as(i64, val) << spec.al;
        coef[zigzag[k]] = std.math.cast(i16, shifted) orelse return error.InvalidJpeg;
        k += 1;
    }
}

fn refine_nonzero(br: *BitReader, slot: *i16, p1: i16, m1: i16) Error!void {
    std.debug.assert(p1 > 0);
    std.debug.assert(m1 == -p1);
    if (br.bit() != 0) {
        const delta = if (slot.* > 0) p1 else m1;
        slot.* = std.math.add(i16, slot.*, delta) catch return error.InvalidJpeg;
    }
}

fn decode_ac_refine(
    br: *BitReader,
    coef: *[64]i16,
    huff: *const Huff,
    spec: *const ScanSpec,
    eobrun: *u32,
) Error!void {
    std.debug.assert(spec.ss >= 1);
    std.debug.assert(spec.se <= 63);
    const p1: i16 = @as(i16, 1) << spec.al;
    const m1: i16 = -p1;
    var k: usize = spec.ss;
    if (eobrun.* == 0) {
        while (k <= spec.se) {
            const rs = try huff.decode(br);
            var r: usize = rs >> 4;
            const s = rs & 0xF;
            var new_val: i16 = 0;
            if (s == 1) {
                new_val = if (br.bit() != 0) p1 else m1;
            } else if (s == 0) {
                if (r != 15) {
                    const extra: u32 = @intCast(br.receive(@intCast(r)));
                    eobrun.* = (@as(u32, 1) << @intCast(r)) + extra;
                    break;
                }
            } else {
                return error.InvalidJpeg;
            }
            while (true) {
                const slot = &coef[zigzag[k]];
                if (slot.* != 0) {
                    try refine_nonzero(br, slot, p1, m1);
                } else {
                    if (r == 0) break;
                    r -= 1;
                }
                k += 1;
                if (k > spec.se) return error.InvalidJpeg;
            }
            if (new_val != 0) coef[zigzag[k]] = new_val;
            k += 1;
        }
    }
    if (eobrun.* > 0) {
        while (k <= spec.se) : (k += 1) {
            const slot = &coef[zigzag[k]];
            if (slot.* != 0) try refine_nonzero(br, slot, p1, m1);
        }
        eobrun.* -= 1;
    }
}

// Component by component, freeing its coefficients at once: with the planes and the RGBA output
// they would be the peak of the whole decode.
fn idct_progressive(gpa: std.mem.Allocator, frame: *Frame) Error!void {
    std.debug.assert(frame.progressive);
    std.debug.assert(frame.ncomp == 1 or frame.ncomp == 3);
    var in: [64]i32 = undefined;
    var out: [64]i32 = undefined;
    for (frame.comps[0..frame.ncomp]) |*c| {
        c.plane = try gpa.alloc(u8, c.coefs.len);
        for (0..c.bpc) |by| {
            for (0..c.bpl) |bx| {
                const raw = c.coefs[(by * c.bpl + bx) * 64 ..][0..64];
                for (zigzag, c.q) |z, q| in[z] = @as(i32, raw[z]) * q;
                idct(&in, &out);
                place_block(&out, c.plane, c.pw, @intCast(bx * 8), @intCast(by * 8));
            }
        }
        gpa.free(c.coefs);
        c.coefs = &.{};
    }
}

fn idct(in: *const [64]i32, out: *[64]i32) void {
    std.debug.assert(in.len == 64);
    std.debug.assert(out.len == 64);
    var tmp: [64]f32 = undefined;
    for (0..8) |y| {
        for (0..8) |x| {
            var s: f32 = 0;
            for (0..8) |u| s += cos_table[x][u] * @as(f32, @floatFromInt(in[y * 8 + u]));
            tmp[y * 8 + x] = s * 0.5;
        }
    }
    for (0..8) |x| {
        for (0..8) |y| {
            var s: f32 = 0;
            for (0..8) |u| s += cos_table[y][u] * tmp[u * 8 + x];
            out[y * 8 + x] = @intFromFloat(std.math.clamp(s * 0.5 + 128.0, 0.0, 255.0));
        }
    }
}

fn place_block(block: *const [64]i32, plane: []u8, pw: u32, px: u32, py: u32) void {
    std.debug.assert(px + 8 <= pw);
    std.debug.assert(@as(usize, py + 7) * pw + px + 8 <= plane.len);
    for (0..8) |y| {
        for (0..8) |x| {
            plane[(py + @as(u32, @intCast(y))) * pw + (px + @as(u32, @intCast(x)))] =
                @intCast(block[y * 8 + x]);
        }
    }
}

fn finish(gpa: std.mem.Allocator, comps: []const Component, width: u32, height: u32) Error!Rgba {
    std.debug.assert(comps.len == 1 or comps.len == 3);
    std.debug.assert(width > 0 and height > 0);
    const px_count = std.math.mul(usize, width, height) catch return error.InvalidJpeg;
    const out_len = std.math.mul(usize, px_count, 4) catch return error.InvalidJpeg;
    const out = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out);

    var max_h: u8 = 1;
    var max_v: u8 = 1;
    for (comps) |c| {
        max_h = @max(max_h, c.h);
        max_v = @max(max_v, c.v);
    }

    for (0..height) |py_z| {
        const py: u32 = @intCast(py_z);
        for (0..width) |px_z| {
            const px: u32 = @intCast(px_z);
            const o = (@as(usize, py) * width + px) * 4;
            if (comps.len == 1) {
                const g = sample(comps[0], max_h, max_v, px, py);
                out[o] = g;
                out[o + 1] = g;
                out[o + 2] = g;
                out[o + 3] = 255;
            } else {
                const y_val: f32 = @floatFromInt(sample(comps[0], max_h, max_v, px, py));
                const cb_s: f32 = @floatFromInt(sample(comps[1], max_h, max_v, px, py));
                const cr_s: f32 = @floatFromInt(sample(comps[2], max_h, max_v, px, py));
                const cb = cb_s - 128.0;
                const cr = cr_s - 128.0;
                out[o] = clamp8(y_val + 1.402 * cr);
                out[o + 1] = clamp8(y_val - 0.344136 * cb - 0.714136 * cr);
                out[o + 2] = clamp8(y_val + 1.772 * cb);
                out[o + 3] = 255;
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = out };
}

fn sample(c: Component, max_h: u8, max_v: u8, px: u32, py: u32) u8 {
    std.debug.assert(max_h > 0 and max_v > 0);
    std.debug.assert(c.pw > 0 and c.ph > 0);
    const sx = px * c.h / max_h;
    const sy = py * c.v / max_v;
    return c.plane[@min(sy, c.ph - 1) * c.pw + @min(sx, c.pw - 1)];
}

fn clamp8(v: f32) u8 {
    const out: u8 = @intFromFloat(std.math.clamp(v, 0.0, 255.0));
    std.debug.assert(out <= 255);
    return out;
}

fn read_u16(b: *const [2]u8) u16 {
    std.debug.assert(b.len == 2);
    return std.mem.readInt(u16, b, .big);
}

fn ceil_div(a: u32, b: u32) u32 {
    std.debug.assert(b > 0);
    const res = (a + b - 1) / b;
    std.debug.assert(res * b >= a);
    std.debug.assert(a == 0 or res >= 1);
    return res;
}

const testing = std.testing;

test "jpeg: baseline RGB 16x16 matches source colors" {
    const img = try decode(testing.allocator, @embedFile("testdata/rgb_16.jpg"));
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 16), img.width);
    try testing.expectEqual(@as(u32, 16), img.height);
    try near(img.pixels, img.width, 2, 2, .{ 255, 0, 0 }, 40);
    try near(img.pixels, img.width, 13, 2, .{ 0, 255, 0 }, 40);
    try near(img.pixels, img.width, 2, 13, .{ 0, 0, 255 }, 40);
}

test "jpeg: baseline multi-MCU 48x32 tiles blocks" {
    const img = try decode(testing.allocator, @embedFile("testdata/quad_48x32.jpg"));
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 48), img.width);
    try testing.expectEqual(@as(u32, 32), img.height);
    try near(img.pixels, img.width, 6, 5, .{ 255, 0, 0 }, 40);
    try near(img.pixels, img.width, 40, 5, .{ 0, 255, 0 }, 40);
    try near(img.pixels, img.width, 6, 26, .{ 0, 0, 255 }, 40);
    try near(img.pixels, img.width, 40, 26, .{ 200, 200, 0 }, 40);
}

test "jpeg: progressive 4:2:0 40x24 matches baseline decode" {
    const prog = try decode(testing.allocator, @embedFile("testdata/prog_quad_40x24.jpg"));
    defer prog.deinit(testing.allocator);
    const base = try decode(testing.allocator, @embedFile("testdata/base_quad_40x24.jpg"));
    defer base.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 40), prog.width);
    try testing.expectEqual(@as(u32, 24), prog.height);
    try near(prog.pixels, prog.width, 5, 4, .{ 255, 0, 0 }, 40);
    try near(prog.pixels, prog.width, 34, 4, .{ 0, 255, 0 }, 40);
    try near(prog.pixels, prog.width, 5, 19, .{ 0, 0, 255 }, 40);
    try near(prog.pixels, prog.width, 34, 19, .{ 200, 200, 0 }, 40);
    try testing.expectEqualSlices(u8, base.pixels, prog.pixels);
}

test "jpeg: progressive grayscale 16x16 decodes both halves" {
    const img = try decode(testing.allocator, @embedFile("testdata/prog_gray_16x16.jpg"));
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 16), img.width);
    try testing.expectEqual(@as(u32, 16), img.height);
    try near(img.pixels, img.width, 2, 8, .{ 30, 30, 30 }, 20);
    try near(img.pixels, img.width, 13, 8, .{ 220, 220, 220 }, 20);
}

test "jpeg: progressive image with restart markers matches plain progressive" {
    const plain = try decode(testing.allocator, @embedFile("testdata/prog_quad_40x24.jpg"));
    defer plain.deinit(testing.allocator);
    const rst = try decode(testing.allocator, @embedFile("testdata/prog_restart_40x24.jpg"));
    defer rst.deinit(testing.allocator);
    try testing.expectEqual(plain.width, rst.width);
    try testing.expectEqual(plain.height, rst.height);
    try testing.expectEqualSlices(u8, plain.pixels, rst.pixels);
}

fn sos_end(data: []const u8) usize {
    const at = std.mem.indexOf(u8, data, &.{ 0xFF, 0xDA }).?;
    return at + 2 + read_u16(data[at + 2 ..][0..2]);
}

test "jpeg: a file cut short gives what arrived" {
    inline for (.{ "base_quad_40x24", "prog_quad_40x24", "prog_restart_40x24" }) |name| {
        const data = @embedFile("testdata/" ++ name ++ ".jpg");
        const start = sos_end(data);
        for (0..start) |len| {
            try testing.expectError(error.InvalidJpeg, decode(testing.allocator, data[0..len]));
        }
        for (start..data.len) |len| {
            const img = try decode(testing.allocator, data[0..len]);
            defer img.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 40 * 24 * 4), img.pixels.len);
            if (len == start) {
                const gray = [_]u8{ 128, 128, 128, 255 };
                try testing.expectEqualSlices(u8, &gray, img.pixels[39 * 4 ..][0..4]);
            }
        }
    }
    // Cut in the last rows of a baseline file, the rows above are whole.
    const data = @embedFile("testdata/base_quad_40x24.jpg");
    const whole = try decode(testing.allocator, data);
    defer whole.deinit(testing.allocator);
    const cut = try decode(testing.allocator, data[0 .. data.len - 20]);
    defer cut.deinit(testing.allocator);
    const top = 40 * 16 * 4;
    try testing.expectEqualSlices(u8, whole.pixels[0..top], cut.pixels[0..top]);
    try testing.expect(!std.mem.eql(u8, whole.pixels, cut.pixels));
}

test "jpeg: a baseline scan's progression bytes and what follows it do not matter" {
    const data = @embedFile("testdata/base_quad_40x24.jpg");
    const whole = try decode(testing.allocator, data);
    defer whole.deinit(testing.allocator);
    var buf: [1024]u8 = undefined;
    @memcpy(buf[0..data.len], data);
    @memset(buf[sos_end(data) - 3 ..][0..3], 0);
    @memcpy(buf[data.len - 2 ..][0..6], &[_]u8{ 0xFF, 0xC2, 0x00, 0x03, 0x01, 0xFF });
    const odd = try decode(testing.allocator, buf[0 .. data.len + 4]);
    defer odd.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, whole.pixels, odd.pixels);
}

// The segments of an 8x8 progressive picture up to its first scan. DC codes: 0 is no change,
// 10 is a 4-bit change; AC codes: 0 is the end of the block.
const test_dht = [_]u8{ 0xFF, 0xC4, 0x00, 0x15, 0x00, 1, 1 } ++ test_zeros(14) ++ [_]u8{ 0, 4 } ++
    [_]u8{ 0xFF, 0xC4, 0x00, 0x14, 0x10, 1 } ++ test_zeros(16);
const test_sof = [_]u8{ 0xFF, 0xC2, 0x00, 0x0B, 8, 0, 8, 0, 8, 1, 1, 0x11, 0 };
const test_gray = [_]u8{ 0xFF, 0xD8 } ++ test_dqt(1) ++ test_dht ++ test_sof;

fn test_sof_3(a: u8, b: u8, c: u8) [19]u8 {
    return .{ 0xFF, 0xC2, 0, 17, 8, 0, 8, 0, 8, 3, a, 0x11, 0, b, 0x11, 0, c, 0x11, 0 };
}

fn test_sof_base(a: u8, b: u8, c: u8) [19]u8 {
    var sof = test_sof_3(a, b, c);
    sof[1] = 0xC0;
    return sof;
}

fn test_zeros(comptime n: usize) [n]u8 {
    return @splat(0);
}

fn test_dqt(q: u8) [69]u8 {
    return [_]u8{ 0xFF, 0xDB, 0x00, 0x43, 0x00 } ++ @as([64]u8, @splat(q));
}

fn test_scan(ss: u8, se: u8, ah_al: u8) [11]u8 {
    return .{ 0xFF, 0xDA, 0x00, 0x08, 1, 1, 0x00, ss, se, ah_al, 0x00 };
}

test "jpeg: damage costs its restart interval and no more" {
    // 64x8 baseline, an interval of 3 blocks, each interval 10 above gray.
    const head = [_]u8{ 0xFF, 0xD8 } ++ test_dqt(8) ++ test_dht ++
        [_]u8{ 0xFF, 0xC0, 0x00, 0x0B, 8, 0, 8, 0, 64, 1, 1, 0x11, 0 } ++
        [_]u8{ 0xFF, 0xDD, 0, 4, 0, 3, 0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0 };
    const first = [_]u8{ 0xA8, 0x1F };
    const rest = [_]u8{ 0xA8, 0x1F, 0xFF, 0xD1, 0xA8, 0x7F };
    const cases = [_]struct { data: []const u8, gray: usize }{
        .{ .data = &(first ++ .{ 0xFF, 0xD0 } ++ rest), .gray = 0 },
        .{ .data = &(first ++ .{ 0xFF, 0xD5 } ++ rest), .gray = 0 }, // a wrong number
        .{ .data = &(first ++ .{ 0xFF, 0xFF, 0xFF, 0xD0 } ++ rest), .gray = 0 }, // fill bytes
        .{ .data = &(first ++ .{ 0xFF, 0x40, 0xFF, 0xD0 } ++ rest), .gray = 0 }, // stray bytes
        .{ .data = &(.{ 0xFF, 0xD0 } ++ rest), .gray = 3 }, // a lost interval
        // No such code, with good ones after it.
        .{ .data = &(.{ 0xAB, 0xFE, 0xFE, 0x54, 0xA9, 0x52, 0xFF, 0xD0 } ++ rest), .gray = 3 },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        @memcpy(buf[0..head.len], &head);
        @memcpy(buf[head.len..][0..case.data.len], case.data);
        const img = try decode(testing.allocator, buf[0 .. head.len + case.data.len]);
        defer img.deinit(testing.allocator);
        for (0..8) |block| {
            const want: u8 = if (block < case.gray) 128 else 138;
            try testing.expectEqual(want, img.pixels[block * 8 * 4]);
        }
    }
}

test "jpeg: a restart ends what the interval before it began" {
    // 64x8 progressive, an interval of 3 blocks. AC codes: 0 and 3 bits is a run of empty
    // blocks, 10 and 1 bit is a coefficient of one.
    const head = [_]u8{ 0xFF, 0xD8 } ++ test_dqt(80) ++ test_dht ++
        [_]u8{ 0xFF, 0xC4, 0x00, 0x15, 0x10, 1, 1 } ++ test_zeros(14) ++ [_]u8{ 0x30, 0x01 } ++
        [_]u8{ 0xFF, 0xC2, 0x00, 0x0B, 8, 0, 8, 0, 64, 1, 1, 0x11, 0, 0xFF, 0xDD, 0, 4, 0, 3 };
    // A run of 8 blocks where 3 are left, then a coefficient and a run.
    const run = [_]u8{ 0xFF, 0xDA, 0, 8, 1, 1, 0, 1, 63, 0, 0x0F, 0xFF, 0xD0, 0xA1 };
    const img = try decode(testing.allocator, &(head ++ run));
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 128), img.pixels[0]);
    try testing.expect(img.pixels[3 * 8 * 4] > 130);

    // The DC scan has one interval of three. The markers of the scan after it are not its own.
    const short = [_]u8{ 0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 0, 0, 0x1F } ++
        [_]u8{ 0xFF, 0xDA, 0, 8, 1, 1, 0, 1, 63, 0, 0x0F, 0xFF, 0xD0, 0xA8, 0x1F };
    const gray = try decode(testing.allocator, &(head ++ short));
    defer gray.deinit(testing.allocator);
    // As DC those bytes would lift every pixel of the block, the last one too.
    try testing.expectEqual(@as(u8, 128), gray.pixels[0]);
    var sum: u32 = 0;
    for (0..8) |x| sum += gray.pixels[(3 * 8 + x) * 4];
    try testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(sum)) / 8, 1);
}

test "jpeg: stray bytes after a scan do not hide the next one" {
    const file = test_gray ++ test_scan(1, 63, 0) ++ [_]u8{ 0xFF, 0x40, 0x7F, 0x7F } ++
        test_scan(0, 0, 0)[0..10].* ++ [_]u8{0b10101000};
    const img = try decode(testing.allocator, &file);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 129, 129, 129, 255 }, img.pixels[0..4]);
}

test "jpeg: scans that break the progression are refused" {
    const Case = struct { scans: []const [3]u8, ok: bool };
    const cases = [_]Case{
        .{
            .scans = &.{ .{ 0, 0, 1 }, .{ 1, 63, 1 }, .{ 0, 0, 0x10 }, .{ 1, 63, 0x10 } },
            .ok = true,
        },
        .{ .scans = &.{.{ 0, 5, 0 }}, .ok = false }, // DC and AC together
        .{ .scans = &.{.{ 5, 2, 0 }}, .ok = false },
        .{ .scans = &.{.{ 1, 64, 0 }}, .ok = false },
        .{ .scans = &.{.{ 0, 0, 14 }}, .ok = false },
        .{ .scans = &.{ .{ 0, 0, 2 }, .{ 0, 0, 0x20 } }, .ok = false }, // skips a bit
        .{ .scans = &.{.{ 1, 63, 0x10 }}, .ok = false }, // refines what never came
        .{ .scans = &.{ .{ 1, 63, 0 }, .{ 1, 63, 0 } }, .ok = false }, // the same again
        .{ .scans = &.{ .{ 1, 63, 1 }, .{ 1, 63, 0x10 }, .{ 1, 63, 0x10 } }, .ok = false },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll(&test_gray);
        for (case.scans) |s| try w.writeAll(&test_scan(s[0], s[1], s[2]));
        if (decode(testing.allocator, w.buffered())) |img| {
            img.deinit(testing.allocator);
            try testing.expect(case.ok);
        } else |err| {
            try testing.expectEqual(error.InvalidJpeg, err);
            try testing.expect(!case.ok);
        }
    }
}

test "jpeg: a component keeps the quantization table its first scan found" {
    // Luma: a change of 10 without its lowest bit, which comes after the slot is loaded again:
    // 21, times 16, over 8, is 42 above gray.
    const luma = [_]u8{ 0xFF, 0xFF, 0xFF, 0xDA, 0x00, 0x08, 1, 1, 0x00, 0, 0, 1, 0b10101011 };
    const chroma = [_]u8{ 0xFF, 0xDA, 0x00, 0x0A, 2, 2, 0x00, 3, 0x00, 0, 0, 0, 0b00111111 };
    const file = [_]u8{ 0xFF, 0xD8 } ++ test_dqt(16) ++ test_dht ++ test_sof_3(1, 2, 3) ++ luma ++
        test_dqt(1) ++ chroma ++ test_scan(0, 0, 0x10)[0..10].* ++ [_]u8{0b10000000};
    const img = try decode(testing.allocator, &file);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 170, 170, 170, 255 }, img.pixels[0..4]);
}

test "jpeg: headers it cannot use are refused before anything is allocated" {
    // Marker, height, width, components, the first one's sampling.
    const Case = struct { u8, u16, u16, u8, u8, Error };
    const cases = [_]Case{
        .{ 0xC2, 0, 8, 1, 0x11, error.InvalidJpeg },
        .{ 0xC2, 8, 8, 1, 0x51, error.InvalidJpeg },
        .{ 0xC2, 8, 8, 2, 0x11, error.Unsupported },
        .{ 0xC0, 8, 8, 4, 0x11, error.Unsupported },
        .{ 0xC0, 8, 16385, 1, 0x11, error.Unsupported },
        .{ 0xC2, 16384, 8192, 1, 0x11, error.Unsupported },
        .{ 0xC0, 16384, 12288, 1, 0x11, error.Unsupported },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll(&.{ 0xFF, 0xD8, 0xFF, c[0], 0, 8 + 3 * c[3], 8 });
        try w.writeInt(u16, c[1], .big);
        try w.writeInt(u16, c[2], .big);
        try w.writeByte(c[3]);
        for (0..c[3]) |i| try w.writeAll(&.{ @intCast(i), c[4], 0 });
        try testing.expectError(c[5], decode(testing.failing_allocator, w.buffered()));
    }
    const scan_first = [_]u8{ 0xFF, 0xD8 } ++ test_scan(0, 0, 0);
    try testing.expectError(error.InvalidJpeg, decode(testing.failing_allocator, &scan_first));
    // More codes than there are symbols.
    const crowded = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC4, 0x01, 0x14, 0x00, 255, 2 } ++ test_zeros(271);
    try testing.expectError(error.InvalidJpeg, decode(testing.failing_allocator, &crowded));
    const refused = [_][]const u8{
        &(test_gray ++ test_sof), // two frames
        &([_]u8{ 0xFF, 0xD8 } ++ test_dht ++ test_sof ++ test_scan(0, 0, 0)), // no quantization
        &([_]u8{ 0xFF, 0xD8 } ++ test_dqt(1) ++ test_sof ++ test_scan(0, 0, 0)), // no codes
        &([_]u8{ 0xFF, 0xD8 } ++ test_dqt(1) ++ test_dht ++ test_sof_3(1, 2, 3) ++
            [_]u8{ 0xFF, 0xDA, 0, 10, 2, 1, 0, 2, 0, 1, 63, 0, 0 }), // AC of two components
        &([_]u8{ 0xFF, 0xD8 } ++ test_dqt(1) ++ test_dht ++ test_sof_3(1, 2, 3) ++
            [_]u8{ 0xFF, 0xDA, 0, 10, 2, 1, 0, 1, 0, 0, 0, 0, 0 }), // the same one twice
        &([_]u8{ 0xFF, 0xD8 } ++ test_dqt(1) ++ test_dht ++ test_sof_base(1, 2, 3) ++
            test_scan(0, 63, 0) ++ test_scan(0, 63, 0)), // a baseline component again
    };
    for (refused) |file| {
        try testing.expectError(error.InvalidJpeg, decode(testing.allocator, file));
    }
}

test "jpeg: components may share one id" {
    const file = [_]u8{ 0xFF, 0xD8 } ++ test_dqt(8) ++ test_dht ++ test_sof_3(1, 1, 1) ++
        [_]u8{ 0xFF, 0xDA, 0, 12, 3, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0b10101000 };
    const img = try decode(testing.allocator, &file);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 138, 138, 138, 255 }, img.pixels[0..4]);
}

test "jpeg: a file of endless scans is refused" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll(&test_gray);
    for (0..scans_max) |i| {
        const k: u8 = @intCast(i % 63 + 1);
        try w.writeAll(&test_scan(k, k, if (i < 63) 1 else 0x10));
    }
    const img = try decode(testing.allocator, w.buffered());
    img.deinit(testing.allocator);
    try w.writeAll(&test_scan(0, 0, 0));
    try testing.expectError(error.InvalidJpeg, decode(testing.allocator, w.buffered()));
}

fn near(px: []const u8, w: u32, x: u32, y: u32, want: [3]u8, tol: i32) !void {
    std.debug.assert(x < w);
    std.debug.assert(tol >= 0);
    const o = (@as(usize, y) * w + x) * 4;
    for (0..3) |ch| {
        const got: i32 = px[o + ch];
        if (@abs(got - @as(i32, want[ch])) > tol) return error.TestUnexpectedResult;
    }
}
