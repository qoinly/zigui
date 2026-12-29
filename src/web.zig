const builtin = @import("builtin");

pub const is_web = builtin.os.tag == .freestanding and builtin.cpu.arch.isWasm();

const host = if (is_web) @import("platform/web/host.zig") else struct {};

pub const now_ms = host.now_ms;
pub const keyboard = if (is_web) @import("platform/web/keyboard.zig") else struct {};
pub const shell = if (is_web) @import("platform/web/custom_shell.zig") else struct {};
pub const jobs = if (is_web) @import("platform/web/jobs.zig") else struct {};
pub const rooms = if (is_web) @import("platform/web/rooms.zig") else struct {};
