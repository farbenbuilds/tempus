const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const perf_workloads = @import("perf_workloads");
const memory_profile = @import("memory_profile");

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

const rss_init_bytes_budget: usize = 56 * 1024;

fn rss_init_linux_loop(
    loop: *tempus.LinuxLoop,
    gpa: std.mem.Allocator,
    preference: tempus.LinuxBackendPreference,
) !void {
    const capacity = perf_workloads.bench_config.capacity;
    try loop.init_in_place_with_backend_config(
        gpa,
        tempus.platform.posix.MonotonicClock{},
        .{
            .preference = preference,
            .epoll = .{
                .max_registrations = capacity.epoll_max_registrations,
                .event_batch_max = capacity.epoll_event_batch_max,
            },
            .io_uring = .{
                .sq_entries = capacity.io_uring_sq_entries,
                .cq_entries = capacity.io_uring_cq_entries,
                .cq_cancel_reserve = capacity.io_uring_cq_cancel_reserve,
                .cq_batch_max = capacity.io_uring_cq_batch_max,
                .max_oneshot = capacity.io_uring_max_oneshot,
            },
        },
        capacity.loop,
    );
}

fn rss_expected_bytes(workload: perf_workloads.Workload, spec: perf_workloads.Spec) !u64 {
    return switch (workload) {
        .tcp_echo, .udp_exchange => 2 * @as(u64, spec.iterations) * @as(u64, spec.payload_len),
        .timer_churn, .async_wake, .cancellation, .close_drain => 0,
    };
}

fn rss_expect_workload_case(
    preference: tempus.LinuxBackendPreference,
    workload: perf_workloads.Workload,
) !void {
    const spec = perf_workloads.bench_spec(workload);
    var counting = support.CountingAllocator.init(std.testing.allocator);
    var loop: tempus.LinuxLoop = undefined;
    rss_init_linux_loop(&loop, counting.allocator(), preference) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => {
            if (preference == .force_io_uring) return error.SkipZigTest;
            return err;
        },
        else => return err,
    };
    errdefer loop.deinit(counting.allocator());
    const after_init = counting.snapshot();
    try std.testing.expect(after_init.bytes_allocated <= rss_init_bytes_budget);
    try std.testing.expect(after_init.bytes_allocated > 0);

    var samples: [0]u64 = .{};
    const outcome = try perf_workloads.run(
        tempus.LinuxLoop,
        &loop,
        io,
        workload,
        spec,
        samples[0..],
    );
    try std.testing.expectEqual(spec.iterations, outcome.completed);
    try std.testing.expectEqual(@as(u64, 0), outcome.failures);
    try std.testing.expectEqual(try rss_expected_bytes(workload, spec), outcome.bytes);
    try std.testing.expect(counting.is_zero_since(after_init));
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

fn rss_linux_budget_case() !void {
    try std.testing.expectEqual(@as(u32, 256), perf_workloads.bench_config.capacity.loop.handle_capacity_max);
    try std.testing.expectEqual(@as(u32, 256), perf_workloads.bench_config.capacity.loop.timer_capacity_max);
    try std.testing.expectEqual(@as(u32, 128), perf_workloads.bench_config.capacity.loop.completion_capacity_max);
    try std.testing.expectEqual(@as(u32, 64), perf_workloads.bench_config.capacity.loop.stream_op_capacity_max);
    try std.testing.expectEqual(@as(u32, 96), perf_workloads.bench_config.capacity.epoll_max_registrations);
    try std.testing.expectEqual(@as(u16, 128), perf_workloads.bench_config.capacity.io_uring_sq_entries);
    try std.testing.expectEqual(@as(u32, 256), perf_workloads.bench_config.capacity.io_uring_cq_entries);
    try std.testing.expectEqual(@as(u32, 96), perf_workloads.bench_config.capacity.io_uring_cq_cancel_reserve);
    try std.testing.expectEqual(@as(u32, 64), perf_workloads.bench_config.capacity.io_uring_max_oneshot);

    const preferences = [_]tempus.LinuxBackendPreference{
        .force_epoll,
        .force_io_uring,
    };
    for (preferences) |preference| {
        var counting = support.CountingAllocator.init(std.testing.allocator);
        var loop: tempus.LinuxLoop = undefined;
        rss_init_linux_loop(&loop, counting.allocator(), preference) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => {
                if (preference == .force_io_uring) continue;
                return err;
            },
            else => return err,
        };
        const snapshot = counting.snapshot();
        try std.testing.expect(snapshot.bytes_allocated <= rss_init_bytes_budget);
        try std.testing.expect(snapshot.alloc_calls > 0);
        loop.deinit(counting.allocator());
        try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
    }
}

fn rss_linux_epoll_workloads_case() !void {
    for (perf_workloads.all) |workload| {
        try rss_expect_workload_case(.force_epoll, workload);
    }
}

fn rss_linux_io_uring_workloads_case() !void {
    for (perf_workloads.all) |workload| {
        try rss_expect_workload_case(.force_io_uring, workload);
    }
}

test "Perf RSS: compact benchmark capacities bound init bytes on Linux backends" {
    if (comptime builtin.os.tag == .linux) try rss_linux_budget_case();
}

test "Perf RSS: epoll runs all benchmark workloads within compact capacities" {
    if (comptime builtin.os.tag == .linux) try rss_linux_epoll_workloads_case();
}

test "Perf RSS: io_uring runs all benchmark workloads within compact capacities" {
    if (comptime builtin.os.tag == .linux) try rss_linux_io_uring_workloads_case();
}

test "Perf RSS: benchmark workloads keep their fixed full sizes" {
    const expected = [_]struct {
        workload: perf_workloads.Workload,
        handles: u32,
        iterations: u32,
        payload_len: usize,
    }{
        .{ .workload = .timer_churn, .handles = 256, .iterations = 10_000, .payload_len = 0 },
        .{ .workload = .async_wake, .handles = 32, .iterations = 5_000, .payload_len = 0 },
        .{ .workload = .tcp_echo, .handles = 16, .iterations = 2_000, .payload_len = 1024 },
        .{ .workload = .udp_exchange, .handles = 16, .iterations = 5_000, .payload_len = 512 },
        .{ .workload = .cancellation, .handles = 64, .iterations = 2_000, .payload_len = 0 },
        .{ .workload = .close_drain, .handles = 64, .iterations = 1_000, .payload_len = 0 },
    };
    for (expected) |entry| {
        const spec = perf_workloads.bench_spec(entry.workload);
        try std.testing.expectEqual(entry.handles, spec.handles);
        try std.testing.expectEqual(entry.iterations, spec.iterations);
        try std.testing.expectEqual(entry.payload_len, spec.payload_len);
    }
}

fn rss_profile_accounting_case(preference: tempus.LinuxBackendPreference) !void {
    var counting = support.CountingAllocator.init(std.testing.allocator);
    var loop: tempus.LinuxLoop = undefined;
    rss_init_linux_loop(&loop, counting.allocator(), preference) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => {
            if (preference == .force_io_uring) return error.SkipZigTest;
            return err;
        },
        else => return err,
    };
    const snapshot = counting.snapshot();
    const profile = memory_profile.capture(tempus.LinuxLoop, &loop, snapshot.live_bytes) catch |err| {
        loop.deinit(counting.allocator());
        return err;
    };
    defer loop.deinit(counting.allocator());

    try std.testing.expect(snapshot.live_bytes > 0);
    try std.testing.expectEqual(snapshot.live_bytes, profile.total_bytes);
    try std.testing.expectEqual(@as(usize, 0), profile.categories.other_bytes);
    for (profile.entries[0..profile.len]) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.name, "other.unattributed"));
    }
    try std.testing.expectError(
        error.ProfileOvercount,
        memory_profile.capture(tempus.LinuxLoop, &loop, snapshot.live_bytes - 1),
    );
}

fn rss_linux_profile_accounting_case() !void {
    try rss_profile_accounting_case(.force_epoll);
    try rss_profile_accounting_case(.force_io_uring);
}

fn rss_scope_case() !void {
    try std.testing.expectEqual(
        memory_profile.RssScope.unsupported_platform,
        memory_profile.rss_scope_for(true, false),
    );
    try std.testing.expectEqual(
        memory_profile.RssScope.unsupported_platform,
        memory_profile.rss_scope_for(false, false),
    );
    try std.testing.expectEqual(
        memory_profile.RssScope.non_isolated_run,
        memory_profile.rss_scope_for(false, true),
    );
    try std.testing.expectEqual(
        memory_profile.RssScope.isolated_linux_process,
        memory_profile.rss_scope_for(true, true),
    );
    try std.testing.expectEqual(
        memory_profile.Rss{},
        memory_profile.sample_rss(io, .non_isolated_run),
    );
    try std.testing.expectEqual(
        memory_profile.Rss{},
        memory_profile.sample_rss(io, .unsupported_platform),
    );
    if (comptime builtin.os.tag == .linux) {
        const isolated = memory_profile.sample_rss(io, .isolated_linux_process);
        try std.testing.expect(isolated.peak_bytes > 0);
        try std.testing.expect(isolated.current_bytes > 0);
    }
}

test "Perf RSS: init attribution reconciles exactly to live bytes on Linux backends" {
    if (comptime builtin.os.tag == .linux) try rss_linux_profile_accounting_case();
}

test "Perf RSS: RSS scope rejects non-isolated and non-Linux attribution" {
    try rss_scope_case();
}
