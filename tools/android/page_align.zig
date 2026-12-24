// page_align <lib.so>...: fails unless every PT_LOAD segment of every given 64-bit ELF
// library is aligned to a multiple of 16 KB. Google Play refuses an app whose native
// libraries cannot load on a 16 KB page device; androidApk's bundle step runs this on
// each ABI's library before packing it.
const std = @import("std");

const PAGE: u64 = 16 * 1024;
const PT_LOAD: u32 = 1;
const HEADER_SIZE = 64;
// A shared library has a handful of program headers; far more means a corrupt file.
const PHDRS_MAX: u16 = 64;
const PHDR64_SIZE: u16 = 56;
const TABLE_MAX = @as(usize, PHDRS_MAX) * PHDR64_SIZE;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 2) {
        std.debug.print("usage: page_align <lib.so>...\n", .{});
        std.process.exit(2);
    }
    std.debug.assert(argv.len >= 2);
    var failed: u32 = 0;
    for (argv[1..]) |path| {
        const verdict = check_file(io, path) catch |err| {
            std.debug.print("{s}: cannot read it ({s})\n", .{ path, @errorName(err) });
            failed += 1;
            continue;
        };
        if (verdict == .ok) continue;
        failed += 1;
        report(path, verdict);
    }
    std.debug.assert(failed <= argv.len - 1);
    if (failed > 0) std.process.exit(1);
}

const Verdict = union(enum) {
    ok,
    not_elf,
    not_elf64_le,
    truncated_header,
    bad_phentsize: u16,
    no_phdrs,
    too_many_phdrs: u16,
    truncated_phdrs,
    no_load,
    misaligned: u64,
};

fn report(path: []const u8, verdict: Verdict) void {
    std.debug.assert(verdict != .ok);
    switch (verdict) {
        .ok => unreachable,
        .not_elf => std.debug.print("{s}: not an ELF file\n", .{path}),
        .not_elf64_le => std.debug.print("{s}: not a little-endian 64-bit ELF file\n", .{path}),
        .truncated_header => std.debug.print("{s}: shorter than an ELF header\n", .{path}),
        .bad_phentsize => |size| std.debug.print(
            "{s}: program headers are {d} bytes each, not {d}\n",
            .{ path, size, PHDR64_SIZE },
        ),
        .no_phdrs => std.debug.print("{s}: no program headers\n", .{path}),
        .too_many_phdrs => |count| std.debug.print(
            "{s}: {d} program headers, more than {d}\n",
            .{ path, count, PHDRS_MAX },
        ),
        .truncated_phdrs => std.debug.print(
            "{s}: the program header table runs past the end\n",
            .{path},
        ),
        .no_load => std.debug.print("{s}: no loadable segment\n", .{path}),
        .misaligned => |alignment| std.debug.print(
            "{s}: a loadable segment is aligned to {d} bytes, not a multiple of {d}; " ++
                "link with -z max-page-size={d}\n",
            .{ path, alignment, PAGE, PAGE },
        ),
    }
}

fn check_file(io: std.Io, path: []const u8) !Verdict {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var header: [HEADER_SIZE]u8 = undefined;
    const header_len = try file.readPositionalAll(io, &header, 0);
    const shape = check_header(header[0..header_len]);
    const table_len = switch (shape) {
        .table => |t| t,
        .verdict => |v| return v,
    };
    var table: [TABLE_MAX]u8 = undefined;
    std.debug.assert(table_len.size <= table.len);
    const bytes = table[0..table_len.size];
    const got = try file.readPositionalAll(io, bytes, table_len.offset);
    return check_table(bytes[0..got], table_len.size);
}

const TableAt = struct { offset: u64, size: usize };
const Shape = union(enum) { table: TableAt, verdict: Verdict };

// The ELF header: where the program header table is and how long it is, or why it cannot be read.
fn check_header(header: []const u8) Shape {
    std.debug.assert(header.len <= HEADER_SIZE);
    if (header.len < 4 or !std.mem.eql(u8, header[0..4], "\x7fELF")) {
        return .{ .verdict = if (header.len < 4) .truncated_header else .not_elf };
    }
    if (header.len < HEADER_SIZE) return .{ .verdict = .truncated_header };
    if (header[4] != 2 or header[5] != 1) return .{ .verdict = .not_elf64_le };
    const phoff = std.mem.readInt(u64, header[0x20..0x28], .little);
    const phentsize = std.mem.readInt(u16, header[0x36..0x38], .little);
    const phnum = std.mem.readInt(u16, header[0x38..0x3a], .little);
    if (phentsize != PHDR64_SIZE) return .{ .verdict = .{ .bad_phentsize = phentsize } };
    if (phnum == 0) return .{ .verdict = .no_phdrs };
    if (phnum > PHDRS_MAX) return .{ .verdict = .{ .too_many_phdrs = phnum } };
    const size = @as(usize, phnum) * PHDR64_SIZE;
    std.debug.assert(size <= TABLE_MAX);
    return .{ .table = .{ .offset = phoff, .size = size } };
}

// The program header table: every PT_LOAD aligned to a multiple of 16 KB, and at least one.
fn check_table(bytes: []const u8, size: usize) Verdict {
    std.debug.assert(size <= TABLE_MAX);
    std.debug.assert(size % PHDR64_SIZE == 0);
    if (bytes.len < size) return .truncated_phdrs;
    const phnum = size / PHDR64_SIZE;
    std.debug.assert(phnum <= PHDRS_MAX);
    var loads: u32 = 0;
    var index: usize = 0;
    while (index < phnum) : (index += 1) {
        const phdr = bytes[index * PHDR64_SIZE ..][0..PHDR64_SIZE];
        if (std.mem.readInt(u32, phdr[0..4], .little) != PT_LOAD) continue;
        loads += 1;
        const alignment = std.mem.readInt(u64, phdr[0x30..0x38], .little);
        if (alignment < PAGE or alignment % PAGE != 0) return .{ .misaligned = alignment };
    }
    std.debug.assert(loads <= phnum);
    if (loads == 0) return .no_load;
    return .ok;
}

// A 64-bit little-endian ELF header followed by its program headers, one per alignment
// (a PT_LOAD each) plus one PT_DYNAMIC, as a linker lays them out.
fn fake_elf(buf: []u8, alignments: []const u64) []u8 {
    const phnum = alignments.len + 1;
    const len = HEADER_SIZE + phnum * PHDR64_SIZE;
    std.debug.assert(len <= buf.len);
    const out = buf[0..len];
    @memset(out, 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 2;
    out[5] = 1;
    std.mem.writeInt(u64, out[0x20..0x28], HEADER_SIZE, .little);
    std.mem.writeInt(u16, out[0x36..0x38], PHDR64_SIZE, .little);
    std.mem.writeInt(u16, out[0x38..0x3a], @intCast(phnum), .little);
    for (alignments, 0..) |alignment, i| {
        const phdr = out[HEADER_SIZE + i * PHDR64_SIZE ..][0..PHDR64_SIZE];
        std.mem.writeInt(u32, phdr[0..4], PT_LOAD, .little);
        std.mem.writeInt(u64, phdr[0x30..0x38], alignment, .little);
    }
    const dynamic = out[HEADER_SIZE + alignments.len * PHDR64_SIZE ..][0..PHDR64_SIZE];
    std.mem.writeInt(u32, dynamic[0..4], 2, .little);
    std.mem.writeInt(u64, dynamic[0x30..0x38], 8, .little);
    return out;
}

fn check_bytes(bytes: []const u8) Verdict {
    const head = bytes[0..@min(bytes.len, HEADER_SIZE)];
    return switch (check_header(head)) {
        .verdict => |v| v,
        .table => |t| check_table(bytes[@min(bytes.len, t.offset)..], t.size),
    };
}

test "16 KB and 64 KB aligned segments pass, a 4 KB one fails" {
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqual(Verdict.ok, check_bytes(fake_elf(&buf, &.{ 0x4000, 0x4000 })));
    try std.testing.expectEqual(Verdict.ok, check_bytes(fake_elf(&buf, &.{ 0x10000, 0x10000 })));
    try std.testing.expectEqual(
        Verdict{ .misaligned = 0x1000 },
        check_bytes(fake_elf(&buf, &.{ 0x4000, 0x1000 })),
    );
    // 24 KB is past 16 KB but not a multiple of it.
    try std.testing.expectEqual(
        Verdict{ .misaligned = 0x6000 },
        check_bytes(fake_elf(&buf, &.{0x6000})),
    );
}

test "a file that is not a 64-bit ELF library says why" {
    try std.testing.expectEqual(Verdict.not_elf, check_bytes("const std = @import(\"std\");"));
    try std.testing.expectEqual(Verdict.truncated_header, check_bytes("\x7fEL"));
    try std.testing.expectEqual(Verdict.truncated_header, check_bytes("\x7fELF\x02\x01"));
    var buf: [1024]u8 = undefined;
    const elf32 = fake_elf(&buf, &.{0x4000});
    elf32[4] = 1;
    try std.testing.expectEqual(Verdict.not_elf64_le, check_bytes(elf32));
    try std.testing.expectEqual(Verdict.no_load, check_bytes(fake_elf(&buf, &.{})));
}

test "a damaged program header table says how" {
    var buf: [1024]u8 = undefined;
    const elf = fake_elf(&buf, &.{ 0x4000, 0x4000 });
    try std.testing.expectEqual(Verdict.truncated_phdrs, check_bytes(elf[0 .. elf.len - 1]));
    std.mem.writeInt(u16, elf[0x36..0x38], 32, .little);
    try std.testing.expectEqual(Verdict{ .bad_phentsize = 32 }, check_bytes(elf));
    std.mem.writeInt(u16, elf[0x36..0x38], PHDR64_SIZE, .little);
    std.mem.writeInt(u16, elf[0x38..0x3a], PHDRS_MAX + 1, .little);
    try std.testing.expectEqual(Verdict{ .too_many_phdrs = PHDRS_MAX + 1 }, check_bytes(elf));
    std.mem.writeInt(u16, elf[0x38..0x3a], 0, .little);
    try std.testing.expectEqual(Verdict.no_phdrs, check_bytes(elf));
}
