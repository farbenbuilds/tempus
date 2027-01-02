const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const perf_workloads = @import("perf_workloads");

const io = std.testing.io;

fn init_variant_loop(
    loop: *tempus.LinuxLoop,
    counting: *support.CountingAllocator,
    preference: tempus.LinuxBackendPreference,
) !void {
    loop.init_in_place_with_backend_config(
        counting.allocator(),
        tempus.platform.posix.MonotonicClock{},
        .{ .preference = preference },
        perf_workloads.bench_config.capacity.loop,
    ) catch |err| {
        if (preference == .force_io_uring and
            (err == error.AccessDenied or err == error.NotSupported))
        {
            return error.SkipZigTest;
        }
        return err;
    };
}

fn run_controlled_variant(
    preference: tempus.LinuxBackendPreference,
    spec: perf_workloads.Spec,
    controls: perf_workloads.AsyncWakeControls,
    expected_error: ?tempus.Error,
) !void {
    var samples: [8]u64 = @splat(0);
    var counting = support.CountingAllocator.init(std.testing.allocator);
    var loop: tempus.LinuxLoop = undefined;
    try init_variant_loop(&loop, &counting, preference);
    const after_init = counting.snapshot();
    const result = perf_workloads.run_async_wake_with_controls(
        tempus.LinuxLoop,
        &loop,
        io,
        spec,
        &samples,
        controls,
    );
    var outcome: ?perf_workloads.Outcome = null;
    var actual_error: ?tempus.Error = null;
    if (result) |value| {
        outcome = value;
    } else |err| {
        actual_error = err;
    }
    if (expected_error) |expected| {
        try std.testing.expect(actual_error != null);
        try std.testing.expectEqual(expected, actual_error.?);
    } else {
        try std.testing.expectEqual(@as(?tempus.Error, null), actual_error);
        try std.testing.expectEqual(@as(u64, spec.iterations), outcome.?.completed);
        try std.testing.expectEqual(@as(u64, 0), outcome.?.failures);
    }
    try std.testing.expect(counting.is_zero_since(after_init));
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

fn linux_async_wake_controlled_case(preference: tempus.LinuxBackendPreference) !void {
    const spec: perf_workloads.Spec = .{
        .handles = 4,
        .iterations = 32,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    const unsafe = [_]perf_workloads.AsyncWakeControls{
        .{ .drive = .blocking, .watchdog = false },
        .{ .drive = .blocking, .watchdog = false, .stall_helper = true },
        .{ .drive = .blocking, .watchdog = false, .abort_check = false },
        .{ .timeout_ns = 0 },
        .{ .drive = .bounded, .timeout_ns = 0 },
    };
    for (unsafe) |controls| {
        try run_controlled_variant(preference, spec, controls, error.InvalidArgument);
    }

    const safe = [_]perf_workloads.AsyncWakeControls{
        .{},
        .{ .drive = .bounded },
        .{ .drive = .blocking, .abort_check = false },
        .{ .drive = .bounded, .watchdog = false },
        .{ .drive = .bounded, .abort_check = false },
        .{ .drive = .bounded, .watchdog = false, .abort_check = false },
    };
    for (safe) |controls| {
        try run_controlled_variant(preference, spec, controls, null);
    }

    const stall_spec: perf_workloads.Spec = .{
        .handles = 1,
        .iterations = 1,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    const stall_timeout_ns: u64 = 25 * std.time.ns_per_ms;
    for (safe) |controls| {
        var stalled = controls;
        stalled.timeout_ns = stall_timeout_ns;
        stalled.stall_helper = true;
        try run_controlled_variant(preference, stall_spec, stalled, error.Timeout);
    }
}

test "Perf: linux epoll async wake variants bound timeouts and reject unsafe controls" {
    if (comptime builtin.os.tag == .linux) try linux_async_wake_controlled_case(.force_epoll);
}

test "Perf: linux io_uring async wake variants bound timeouts and reject unsafe controls" {
    if (comptime builtin.os.tag == .linux) try linux_async_wake_controlled_case(.force_io_uring);
}
