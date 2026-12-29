const std = @import("std");
const builtin = @import("builtin");

// smp_allocator needs a thread id and a CPU count, which wasm has no source for.
pub const gpa: std.mem.Allocator = if (builtin.cpu.arch.isWasm() and !builtin.single_threaded)
    @import("platform/web/heap.zig").allocator
else if (builtin.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.smp_allocator;
