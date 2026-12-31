//! Shared fixed-seed workload types, quotas, sampling, and bounded driving.
//!
//! Every workload uses caller-owned stack storage bounded by `max_handles` and
//! the loop's already-allocated storage, so `run` performs zero allocations.

const std = @import("std");
const tempus = @import("tempus");

pub const max_handles: usize = 256;
pub const max_payload: usize = 1024;
pub const max_pairs: usize = 32;
pub const default_seed: u64 = 0x9e37_79b9_7f4a_7c15;
pub const timeout_ns: u64 = 10 * std.time.ns_per_s;
pub const drain_steps: usize = 4096;

pub const Workload = enum(u8) {
    timer_churn = 0,
    async_wake = 1,
    tcp_echo = 2,
    udp_exchange = 3,
    cancellation = 4,
    close_drain = 5,
};

pub const Spec = struct {
    handles: u32,
    iterations: u32,
    payload_len: usize,
    seed: u64,
};

pub const Outcome = struct {
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,
    backend_kind: tempus.BackendKind = .fake,
};

pub const all = [_]Workload{
    .timer_churn,
    .async_wake,
    .tcp_echo,
    .udp_exchange,
    .cancellation,
    .close_drain,
};

pub fn active_count(handles: u32, iterations: u32, limit: usize) usize {
    std.debug.assert(handles > 0);
    std.debug.assert(limit > 0);
    const wanted: u32 = @min(handles, iterations);
    return @min(@as(usize, wanted), limit);
}

pub fn quota_for(index: usize, active: usize, iterations: u32) u32 {
    std.debug.assert(active > 0);
    std.debug.assert(index < active);
    const total: u64 = iterations;
    const base: u32 = @intCast(total / active);
    const remainder: u32 = @intCast(total % active);
    return base + (if (index < remainder) @as(u32, 1) else 0);
}

pub fn now_ns(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

pub fn elapsed_ns(start_ns: u64, end_ns: u64) u64 {
    return if (end_ns >= start_ns) end_ns - start_ns else 0;
}

pub fn record_sample(samples: []u64, index: *usize, value: u64) void {
    if (index.* >= samples.len) return;
    samples[index.*] = value;
    index.* += 1;
}

pub fn backend_kind(comptime Loop: type, loop: *const Loop) tempus.BackendKind {
    if (comptime @hasDecl(@TypeOf(loop.backend), "active_kind")) return loop.backend.active_kind();
    return .fake;
}

pub fn outcome_for(
    comptime Loop: type,
    loop: *const Loop,
    completed: u64,
    bytes: u64,
    failures: u64,
) Outcome {
    return .{
        .completed = completed,
        .bytes = bytes,
        .failures = failures,
        .backend_kind = backend_kind(Loop, loop),
    };
}

pub fn close_quiet(
    comptime Loop: type,
    loop: *Loop,
    h: *tempus.Handle,
    failures: *u64,
) void {
    loop.close_handle(h) catch |err| switch (err) {
        // Already-closing and unregistered handles are expected during teardown.
        error.Closing, error.InvalidArgument => {},
        // Unexpected close failures are recorded so callers see a nonzero failure count.
        else => failures.* += 1,
    };
}

pub fn drain_quiet(comptime Loop: type, loop: *Loop, io: std.Io) void {
    var steps: usize = 0;
    while (steps < drain_steps and loop.alive()) : (steps += 1) {
        // Best-effort teardown after a workload timeout; the error is already set.
        loop.run_now(io) catch return;
    }
}

/// Drives a workload with nonblocking loop turns bounded by a monotonic
/// deadline. The state must expose `done()` and `progress_count()`.
pub fn drive_bounded(
    comptime Loop: type,
    comptime State: type,
    loop: *Loop,
    io: std.Io,
    state: *State,
    timeout: u64,
) tempus.Error!void {
    const start_ns = now_ns(io);
    var last_progress = state.progress_count();
    var idle_steps: usize = 0;
    var steps: usize = 0;
    // Bounded by the deadline check and the state completion predicate.
    while (!state.done()) {
        try loop.run_now(io);
        steps += 1;
        if (state.done()) return;
        if (!loop.alive()) return error.Timeout;
        if (steps % 64 == 0 and elapsed_ns(start_ns, now_ns(io)) >= timeout) return error.Timeout;
        const progress = state.progress_count();
        if (progress != last_progress) {
            last_progress = progress;
            idle_steps = 0;
            continue;
        }
        idle_steps += 1;
        if (idle_steps % 64 == 0) {
            // Yield is best-effort backoff; the deadline bounds the wait.
            std.Thread.yield() catch {};
        }
    }
}

pub fn fill_payload(dst: []u8, seed: u64) void {
    var state = seed;
    for (dst) |*byte| {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        byte.* = @intCast(0x61 + ((state *% 0x2545_f491_4f6c_dd1d) % 25));
    }
}

comptime {
    std.debug.assert(max_handles > 0);
    std.debug.assert(max_handles % 2 == 0);
    std.debug.assert(max_pairs * 2 <= max_handles);
    std.debug.assert(max_pairs * 3 <= max_handles);
    std.debug.assert(max_payload >= 1024);
    std.debug.assert(default_seed != 0);
}
