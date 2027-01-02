//! Fixed-seed workload harness shared by the Linux parity tests and the
//! in-tree benchmark suite. Every workload uses caller-owned stack storage and
//! allocates nothing after loop initialization.

const std = @import("std");
const tempus = @import("tempus");
const core = @import("workload_core_helpers.zig");
const lifecycle = @import("workload_lifecycle_helpers.zig");
const tcp = @import("workload_tcp_helpers.zig");
const udp = @import("workload_udp_helpers.zig");
const common = @import("workload_helpers.zig");

pub const bench_config = @import("perf_bench_config.zig");
pub const validator = @import("validator.zig");
pub const Workload = common.Workload;
pub const Spec = common.Spec;
pub const Outcome = common.Outcome;
pub const default_seed = common.default_seed;
pub const max_handles = common.max_handles;
pub const all = common.all;
pub const AsyncWakeControls = core.AsyncWakeControls;
pub const AsyncWakeDrive = core.AsyncWakeDrive;

pub fn run_async_wake_with_controls(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
    controls: AsyncWakeControls,
) tempus.Error!Outcome {
    return core.run_async_wake_with_controls(Loop, loop, io, spec, samples, controls);
}

pub fn test_spec(workload: Workload) Spec {
    return switch (workload) {
        .timer_churn => .{ .handles = 16, .iterations = 128, .payload_len = 0, .seed = default_seed },
        .async_wake => .{ .handles = 8, .iterations = 64, .payload_len = 0, .seed = default_seed },
        .tcp_echo => .{ .handles = 8, .iterations = 64, .payload_len = 128, .seed = default_seed },
        .udp_exchange => .{ .handles = 8, .iterations = 64, .payload_len = 64, .seed = default_seed },
        .cancellation => .{ .handles = 8, .iterations = 64, .payload_len = 0, .seed = default_seed },
        .close_drain => .{ .handles = 8, .iterations = 64, .payload_len = 0, .seed = default_seed },
    };
}

pub fn bench_spec(workload: Workload) Spec {
    return switch (workload) {
        .timer_churn => .{ .handles = 256, .iterations = 10_000, .payload_len = 0, .seed = default_seed },
        .async_wake => .{ .handles = 32, .iterations = 5_000, .payload_len = 0, .seed = default_seed },
        .tcp_echo => .{ .handles = 16, .iterations = 2_000, .payload_len = 1024, .seed = default_seed },
        .udp_exchange => .{ .handles = 16, .iterations = 5_000, .payload_len = 512, .seed = default_seed },
        .cancellation => .{ .handles = 64, .iterations = 2_000, .payload_len = 0, .seed = default_seed },
        .close_drain => .{ .handles = 64, .iterations = 1_000, .payload_len = 0, .seed = default_seed },
    };
}

/// Runs one fixed-seed workload on the caller's initialized loop and drains
/// every handle before returning; `samples`, when non-empty, receives per-op
/// monotonic latency in nanoseconds up to its capacity.
pub fn run(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    workload: Workload,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    return switch (workload) {
        .timer_churn => core.run_timer_churn(Loop, loop, io, spec, samples),
        .async_wake => core.run_async_wake(Loop, loop, io, spec, samples),
        .tcp_echo => tcp.run_tcp_echo(Loop, loop, io, spec, samples),
        .udp_exchange => udp.run_udp_exchange(Loop, loop, io, spec, samples),
        .cancellation => lifecycle.run_cancellation(Loop, loop, io, spec, samples),
        .close_drain => lifecycle.run_close_drain(Loop, loop, io, spec, samples),
    };
}
