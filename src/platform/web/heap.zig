//! The heap of a build whose threads share memory; std's own for WebAssembly is for one thread.
//! Blocks are powers of two, and a freed one is kept for the next of its size.

const std = @import("std");
const Alignment = std.mem.Alignment;

const PAGE_BYTES = std.wasm.page_size;
const PAGE_CLASS = std.math.log2_int(usize, PAGE_BYTES);
const CLASS_MIN = 3;
const CLASS_MAX = 30;

pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
} };

const NOBODY = 0;
pub const PAGE = 1;

// Who asks: the page, or a worker by a number of its own.
pub threadlocal var g_self: u8 = PAGE;

const Freed = struct { next: ?*Freed };

// Global, as the memory they share out is.
var g_holder: std.atomic.Value(u8) = .init(NOBODY);
var g_freed: [CLASS_MAX + 1]?*Freed = @splat(null);
// Where the next block of a class is cut from its page; a page's start means it is used up.
var g_next: [PAGE_CLASS]usize = @splat(0);

// The browser lets no page sleep, so a wait is a spin.
fn lock() void {
    std.debug.assert(g_self != NOBODY);
    while (g_holder.cmpxchgWeak(NOBODY, g_self, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

// Also for a job that trapped, whether it held the heap or not.
pub fn release(holder: u8) void {
    std.debug.assert(holder != NOBODY);
    _ = g_holder.cmpxchgStrong(holder, NOBODY, .release, .monotonic);
}

fn class_of(len: usize, alignment: Alignment) usize {
    std.debug.assert(len > 0);
    return @max(std.math.log2_int_ceil(usize, len), @backingInt(alignment), CLASS_MIN);
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    if (len > 1 << CLASS_MAX or @backingInt(alignment) > PAGE_CLASS) return null;
    const class = class_of(len, alignment);
    lock();
    defer release(g_self);
    if (g_freed[class]) |freed| {
        g_freed[class] = freed.next;
        return @ptrCast(freed);
    }
    const size = @as(usize, 1) << @intCast(class);
    if (class >= PAGE_CLASS) return @ptrFromInt(grow(size / PAGE_BYTES) orelse return null);
    if (g_next[class] % PAGE_BYTES == 0) g_next[class] = grow(1) orelse return null;
    defer g_next[class] += size;
    return @ptrFromInt(g_next[class]);
}

fn grow(pages: usize) ?usize {
    std.debug.assert(pages > 0);
    const before = @wasmMemoryGrow(0, pages);
    return if (before < 0) null else @as(usize, @intCast(before)) * PAGE_BYTES;
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    if (new_len > 1 << CLASS_MAX) return false;
    return class_of(memory.len, alignment) == class_of(new_len, alignment);
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const class = class_of(memory.len, alignment);
    const freed: *Freed = @ptrCast(@alignCast(memory.ptr));
    lock();
    defer release(g_self);
    freed.next = g_freed[class];
    g_freed[class] = freed;
}
