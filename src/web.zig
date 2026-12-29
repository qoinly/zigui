const builtin = @import("builtin");

pub const is_web = builtin.os.tag == .freestanding and builtin.cpu.arch.isWasm();

const host = if (is_web) @import("platform/web/host.zig") else struct {};

pub const now_ms = host.now_ms;
