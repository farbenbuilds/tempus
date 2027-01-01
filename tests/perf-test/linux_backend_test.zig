const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const perf_workloads = @import("perf_workloads");

const loop_config: tempus.LoopConfig = .{
    .handle_capacity_max = 512,
    .timer_capacity_max = 512,
    .completion_capacity_max = 512,
    .op_capacity_max = 512,
    .stream_op_capacity_max = 512,
    .timer_batch_max = 64,
    .idle_batch_max = 32,
    .prepare_batch_max = 32,
    .poll_event_batch_max = 128,
    .completion_batch_max = 64,
    .check_batch_max = 32,
    .async_batch_max = 64,
    .close_batch_max = 128,
};

const sample_len: usize = 16;
const sample_sentinel: u64 = std.math.maxInt(u64);
const io = std.testing.io;

fn expect_metrics_invariants(
    snapshot: tempus.metrics.Snapshot,
    config: tempus.LoopConfig,
    workload: perf_workloads.Workload,
    kind: tempus.BackendKind,
    iterations: u64,
) !void {
    try std.testing.expect(snapshot.loop.iterations > 0);
    try std.testing.expect(snapshot.loop.max_timer_batch <= config.timer_batch_max);
    try std.testing.expect(snapshot.loop.max_completion_batch <= config.completion_batch_max);
    try std.testing.expect(snapshot.loop.max_ready_batch <= config.poll_event_batch_max);
    try std.testing.expect(snapshot.loop.max_close_batch <= config.close_batch_max);
    switch (kind) {
        // epoll poll() issues a single epoll_wait syscall.
        .epoll => try std.testing.expect(snapshot.backend.poll_syscalls <= snapshot.loop.polls),
        // io_uring poll() submits SQEs and reaps ready userspace CQEs without
        // issuing an io_uring_enter reap syscall when none is needed.
        .io_uring => {
            try std.testing.expectEqual(
                snapshot.backend.poll_syscalls,
                snapshot.backend.submit_syscalls + snapshot.backend.reap_syscalls,
            );
            switch (workload) {
                .tcp_echo, .udp_exchange, .cancellation => {
                    try std.testing.expectEqual(@as(u64, 0), snapshot.backend.reap_syscalls);
                    try std.testing.expect(snapshot.backend.poll_syscalls <= snapshot.loop.polls);
                },
                else => try std.testing.expect(snapshot.backend.poll_syscalls <= snapshot.loop.polls * 2),
            }
        },
        else => return error.UnexpectedBackend,
    }
    switch (workload) {
        .tcp_echo, .udp_exchange, .async_wake => {
            try std.testing.expect(snapshot.backend.syscalls > 0);
        },
        else => {},
    }
    if (workload == .async_wake) {
        // Blocking loop.run wakes once per cross-thread send; close drain adds
        // a bounded number of turns rather than busy-spun nonblocking polls.
        try std.testing.expect(snapshot.loop.polls <= iterations + 16);
    }
}

fn expect_single_threaded_wake_budget(
    snapshot: tempus.metrics.Snapshot,
    workload: perf_workloads.Workload,
) !void {
    switch (workload) {
        .tcp_echo, .udp_exchange, .cancellation => {
            // Single-threaded stream, datagram, and cancel completions run on
            // the loop thread and must not wake the backend poller.
            try std.testing.expectEqual(@as(u64, 0), snapshot.backend.wake_syscalls);
        },
        .async_wake => {
            // Cross-thread async wake presents a wake request; the gate may
            // suppress the OS write while the loop is awake.
            try std.testing.expect(snapshot.backend.wake_calls > 0);
            try std.testing.expect(
                snapshot.backend.wake_syscalls <= snapshot.backend.wake_calls * 2,
            );
        },
        else => {},
    }
}

fn run_workload(
    loop: *tempus.LinuxLoop,
    counting: *support.CountingAllocator,
    workload: perf_workloads.Workload,
    spec: perf_workloads.Spec,
    samples: []u64,
) !perf_workloads.Outcome {
    const after_init = counting.snapshot();
    const outcome = try perf_workloads.run(
        tempus.LinuxLoop,
        loop,
        io,
        workload,
        spec,
        samples,
    );
    try std.testing.expectEqual(spec.iterations, outcome.completed);
    try std.testing.expectEqual(@as(u64, 0), outcome.failures);
    switch (workload) {
        .tcp_echo, .udp_exchange => {
            try std.testing.expectEqual(
                @as(u64, spec.iterations) * 2 * @as(u64, spec.payload_len),
                outcome.bytes,
            );
        },
        else => try std.testing.expectEqual(@as(u64, 0), outcome.bytes),
    }
    try std.testing.expect(counting.is_zero_since(after_init));
    const snapshot = loop.metrics();
    try expect_single_threaded_wake_budget(snapshot, workload);
    try expect_metrics_invariants(snapshot, loop_config, workload, loop.backend.active_kind(), spec.iterations);
    return outcome;
}

fn linux_parity_case() !void {
    const gpa = std.testing.allocator;
    for (perf_workloads.all) |workload| {
        const spec = perf_workloads.test_spec(workload);
        var epoll_samples: [sample_len]u64 = @splat(sample_sentinel);
        var io_uring_samples: [sample_len]u64 = @splat(sample_sentinel);

        var epoll_counting = support.CountingAllocator.init(gpa);
        var epoll_loop: tempus.LinuxLoop = undefined;
        try epoll_loop.init_in_place_with_backend_config(
            epoll_counting.allocator(),
            tempus.platform.posix.MonotonicClock{},
            .{
                .preference = .force_epoll,
                .io_uring = .{
                    .sq_entries = 256,
                    .cq_entries = 1024,
                    .cq_cancel_reserve = 512,
                    .cq_batch_max = 128,
                    .max_oneshot = 256,
                },
            },
            loop_config,
        );
        try std.testing.expectEqual(tempus.BackendKind.epoll, epoll_loop.backend.active_kind());
        const epoll_outcome = run_workload(
            &epoll_loop,
            &epoll_counting,
            workload,
            spec,
            &epoll_samples,
        ) catch |err| {
            epoll_loop.deinit(epoll_counting.allocator());
            return err;
        };
        epoll_loop.deinit(epoll_counting.allocator());
        try std.testing.expectEqual(@as(usize, 0), epoll_counting.snapshot().live_bytes);
        try std.testing.expectEqual(tempus.BackendKind.epoll, epoll_outcome.backend_kind);
        try std.testing.expect(epoll_samples[0] != sample_sentinel);

        var uring_counting = support.CountingAllocator.init(gpa);
        var uring_loop: tempus.LinuxLoop = undefined;
        uring_loop.init_in_place_with_backend_config(
            uring_counting.allocator(),
            tempus.platform.posix.MonotonicClock{},
            .{
                .preference = .force_io_uring,
                .io_uring = .{
                    .sq_entries = 256,
                    .cq_entries = 1024,
                    .cq_cancel_reserve = 512,
                    .cq_batch_max = 128,
                    .max_oneshot = 256,
                },
            },
            loop_config,
        ) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
        try std.testing.expectEqual(tempus.BackendKind.io_uring, uring_loop.backend.active_kind());
        const uring_outcome = run_workload(
            &uring_loop,
            &uring_counting,
            workload,
            spec,
            &io_uring_samples,
        ) catch |err| {
            uring_loop.deinit(uring_counting.allocator());
            return err;
        };
        uring_loop.deinit(uring_counting.allocator());
        try std.testing.expectEqual(@as(usize, 0), uring_counting.snapshot().live_bytes);
        try std.testing.expectEqual(tempus.BackendKind.io_uring, uring_outcome.backend_kind);
        try std.testing.expect(io_uring_samples[0] != sample_sentinel);

        try std.testing.expectEqual(epoll_outcome.completed, uring_outcome.completed);
        try std.testing.expectEqual(epoll_outcome.bytes, uring_outcome.bytes);
        try std.testing.expectEqual(epoll_outcome.failures, uring_outcome.failures);
    }
}

fn linux_async_wake_blocking_case() !void {
    const gpa = std.testing.allocator;
    const spec: perf_workloads.Spec = .{
        .handles = 8,
        .iterations = 512,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    var samples: [sample_len]u64 = @splat(sample_sentinel);
    var counting = support.CountingAllocator.init(gpa);
    var loop: tempus.LinuxLoop = undefined;
    try loop.init_in_place_with_backend_config(
        counting.allocator(),
        tempus.platform.posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        loop_config,
    );
    const outcome = run_workload(&loop, &counting, .async_wake, spec, &samples) catch |err| {
        loop.deinit(counting.allocator());
        return err;
    };
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
    try std.testing.expectEqual(spec.iterations, outcome.completed);
    try std.testing.expectEqual(@as(u64, 0), outcome.failures);
    try std.testing.expect(samples[0] != sample_sentinel);
}

fn linux_forced_ring_denied_case() !void {
    const gpa = std.testing.allocator;
    var counting = support.CountingAllocator.init(gpa);
    var loop: tempus.LinuxLoop = undefined;
    try std.testing.expectError(
        error.AccessDenied,
        loop.init_in_place_with_backend_config(
            counting.allocator(),
            tempus.platform.posix.MonotonicClock{},
            .{
                .preference = .force_io_uring,
                .probe_override = .{ .status = .blocked },
            },
            loop_config,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);

    try std.testing.expectError(
        error.NotSupported,
        loop.init_in_place_with_backend_config(
            counting.allocator(),
            tempus.platform.posix.MonotonicClock{},
            .{
                .preference = .force_io_uring,
                .probe_override = .{ .status = .unavailable },
            },
            loop_config,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

test "Perf: linux forced epoll and io_uring workloads match with zero post-init allocations" {
    if (comptime builtin.os.tag == .linux) try linux_parity_case();
}

test "Perf: linux forced io_uring denied probe returns typed error without epoll fallback" {
    if (comptime builtin.os.tag == .linux) try linux_forced_ring_denied_case();
}

test "Perf: linux async wake blocks in loop.run with bounded polls" {
    if (comptime builtin.os.tag == .linux) try linux_async_wake_blocking_case();
}
