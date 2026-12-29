//! Background jobs in workers of the page, in a build whose threads share memory. A worker has its
//! own instance of the module over the app's memory, and lives as long as its job.

const std = @import("std");
const builtin = @import("builtin");
const heap = @import("heap.zig");
const host = @import("host.zig");

const JOBS_MAX = 8;
const STACK_BYTES = 1024 * 1024;
const GUARD: [16]u8 = "zigui's stack ends".*[0..16].*;

const State = enum(u8) { free, taken, queued, running, done };

const Job = struct {
    state: std.atomic.Value(State) = .init(.free),
    run: *const fn (*anyopaque) void = undefined,
    arg: *anyopaque = undefined,
    // From its low end, where the stack grows to: the worker's thread-locals, then the guard.
    stack: []align(16) u8 = undefined,

    fn move(self: *Job, from: State, to: State) bool {
        return self.state.cmpxchgStrong(from, to, .acq_rel, .monotonic) == null;
    }
};

// Global, as a worker knows its job by the index only.
var g_jobs: [JOBS_MAX]Job = @splat(.{});

comptime {
    if (!builtin.single_threaded) {
        @export(&run_job, .{ .name = "zigui_run_job" });
        @export(&end_job, .{ .name = "zigui_end_job" });
        @export(&lose_job, .{ .name = "zigui_lose_job" });
    }
}

// Whether a worker takes the job; if not, the caller runs it.
pub fn start(run: *const fn (*anyopaque) void, arg: *anyopaque) bool {
    comptime std.debug.assert(!builtin.single_threaded);
    // Only the page starts workers.
    if (heap.g_self != heap.PAGE) return false;
    const index = for (&g_jobs, 0..) |*job, at| {
        if (job.move(.free, .taken)) break at;
    } else return false;
    const job = &g_jobs[index];
    job.stack = heap.allocator.alignedAlloc(u8, .@"16", STACK_BYTES) catch {
        job.state.store(.free, .release);
        return false;
    };
    job.run = run;
    job.arg = arg;
    job.state.store(.queued, .release);
    if (host.start_job(@intCast(index), job.stack.ptr + STACK_BYTES)) return true;
    free(job);
    return false;
}

// A page that waits starts no workers, so what none has begun is run here. That may submit more,
// which finds a slot at most `JOBS_MAX` times: none is freed meanwhile.
pub fn drain() void {
    var is_done = false;
    while (!is_done) {
        is_done = true;
        for (&g_jobs) |*job| {
            if (job.move(.queued, .running)) {
                finish(job);
                is_done = false;
            }
            while (job.state.load(.acquire) == .running) std.atomic.spinLoopHint();
        }
    }
}

fn finish(job: *Job) void {
    job.run(job.arg);
    job.state.store(.done, .release);
}

fn free(job: *Job) void {
    std.debug.assert(job.state.load(.monotonic) != .free);
    heap.allocator.free(job.stack);
    job.state.store(.free, .release);
}

extern fn __wasm_init_tls(memory: [*]u8) void;

// Called in the worker, on the job's stack. False when the job used more than that.
fn run_job(index: u32) callconv(.c) bool {
    std.debug.assert(index < JOBS_MAX);
    const job = &g_jobs[index];
    if (!job.move(.queued, .running)) return true;
    const guard = job.stack[std.mem.alignForward(usize, tls_size(), 16)..][0..GUARD.len];
    guard.* = GUARD;
    __wasm_init_tls(job.stack.ptr);
    heap.g_self = holder_of(index);
    finish(job);
    return std.mem.eql(u8, guard, &GUARD);
}

fn holder_of(index: u32) u8 {
    return @intCast(heap.PAGE + 1 + index);
}

fn tls_size() usize {
    return asm volatile (
        \\ .globaltype __tls_size, i32, immutable
        \\ global.get __tls_size
        \\ local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

// Called in the worker when the job trapped: nobody is to wait for it.
fn lose_job(index: u32) callconv(.c) void {
    std.debug.assert(index < JOBS_MAX);
    const job = &g_jobs[index];
    _ = job.move(.running, .done);
    heap.release(holder_of(index));
}

// Called in the page once the worker is gone, which may be before it began the job.
fn end_job(index: u32) callconv(.c) void {
    std.debug.assert(index < JOBS_MAX);
    const job = &g_jobs[index];
    if (job.move(.queued, .running)) finish(job);
    free(job);
}
