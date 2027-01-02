//! Backend parity and native-loop benchmark records (ReleaseSafe or ReleaseFast).

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const workloads = @import("perf_workloads");
const counting_mod = @import("counting_allocator");
const harness = @import("harness.zig");
const memory_profile = @import("memory_profile.zig");

pub const BackendChoice = enum {
    auto,
    force_epoll,
    force_io_uring,
};

pub const max_samples: usize = 16384;

const kqueue_os = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

pub const NativeLoop = if (builtin.os.tag == .linux)
    tempus.LinuxLoop
else if (kqueue_os)
    tempus.KqueueLoop
else if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else
    void;

fn bench_loop_config() tempus.LoopConfig {
    return workloads.bench_config.capacity.loop;
}

const Measurement = struct {
    outcome: workloads.Outcome,
    stats: harness.Stats,
    metrics: tempus.metrics.Snapshot,
    init_memory: memory_profile.InitMemory,
    alloc_calls: usize,
    live_bytes_after_deinit: usize,
};

fn expected_bytes(workload: workloads.Workload, spec: workloads.Spec) u64 {
    return switch (workload) {
        .tcp_echo, .udp_exchange => 2 * @as(u64, spec.iterations) * @as(u64, spec.payload_len),
        .timer_churn, .async_wake, .cancellation, .close_drain => 0,
    };
}

fn validate_measurement(
    workload: workloads.Workload,
    spec: workloads.Spec,
    measurement: Measurement,
) !void {
    const config = bench_loop_config();
    const metrics = measurement.metrics.loop;
    try workloads.validator.validate(.{
        .expected_completed = spec.iterations,
        .expected_bytes = expected_bytes(workload, spec),
        .completed = measurement.outcome.completed,
        .bytes = measurement.outcome.bytes,
        .failures = measurement.outcome.failures,
        .post_init_alloc_calls = @intCast(measurement.alloc_calls),
        .live_bytes_after_deinit = @intCast(measurement.live_bytes_after_deinit),
        .metrics = .{
            .max_timer_batch = metrics.max_timer_batch,
            .max_completion_batch = metrics.max_completion_batch,
            .max_ready_batch = metrics.max_ready_batch,
            .max_close_batch = metrics.max_close_batch,
        },
        .limits = .{
            .timer_batch_max = config.timer_batch_max,
            .completion_batch_max = config.completion_batch_max,
            .ready_batch_max = config.poll_event_batch_max,
            .close_batch_max = config.close_batch_max,
        },
    });
}

fn measure_initialized(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    counting: *counting_mod.CountingAllocator,
    after_init: counting_mod.CountingAllocator.Snapshot,
    init_memory: memory_profile.InitMemory,
    workload: workloads.Workload,
    samples: []u64,
) !Measurement {
    const spec = workloads.bench_spec(workload);
    const start_ns = harness.now_ns(io);
    const cpu_start = harness.cpu_time_ns(io);
    const outcome = workloads.run(Loop, loop, io, workload, spec, samples) catch |err| {
        loop.deinit(counting.allocator());
        return err;
    };
    const elapsed = harness.elapsed_ns(start_ns, harness.now_ns(io));
    const cpu_elapsed = harness.elapsed_ns(cpu_start, harness.cpu_time_ns(io));
    const metrics = loop.metrics();
    const alloc_calls = counting.allocations_since(after_init);
    const sample_count: usize = @intCast(@min(outcome.completed, @as(u64, samples.len)));
    const stats = harness.make_stats(
        outcome.completed,
        elapsed,
        samples[0..sample_count],
        cpu_elapsed,
        @intCast(alloc_calls),
        harness.process_peak_rss_bytes(io),
        harness.current_rss_bytes(io),
    );
    loop.deinit(counting.allocator());
    const measurement: Measurement = .{
        .outcome = outcome,
        .stats = stats,
        .metrics = metrics,
        .init_memory = init_memory,
        .alloc_calls = alloc_calls,
        .live_bytes_after_deinit = counting.snapshot().live_bytes,
    };
    try validate_measurement(workload, spec, measurement);
    return measurement;
}

fn append_record(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    workload: workloads.Workload,
    backend_name: []const u8,
    measurement: Measurement,
    first: *bool,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",");
    first.* = false;
    const spec = workloads.bench_spec(workload);
    const metrics = measurement.metrics;
    try harness.append_fmt(
        out,
        gpa,
        "{{\"workload\":\"{s}\",\"backend\":\"{s}\"," ++
            "\"spec\":{{\"handles\":{d},\"iterations\":{d},\"payload_len\":{d},\"seed\":{d}}}," ++
            "\"outcome\":{{\"completed\":{d},\"bytes\":{d},\"failures\":{d},\"backend_kind\":\"{s}\"}}," ++
            "\"stats\":",
        .{
            @tagName(workload),
            backend_name,
            spec.handles,
            spec.iterations,
            spec.payload_len,
            spec.seed,
            measurement.outcome.completed,
            measurement.outcome.bytes,
            measurement.outcome.failures,
            @tagName(measurement.outcome.backend_kind),
        },
    );
    try harness.append_stats_json(out, gpa, measurement.stats);
    try out.appendSlice(gpa, ",\"init_memory\":");
    try memory_profile.append_json(out, gpa, measurement.init_memory);
    try harness.append_fmt(
        out,
        gpa,
        ",\"alloc_calls\":{d},\"live_bytes_after_deinit\":{d}," ++
            "\"metrics\":{{\"poll_syscalls\":{d},\"submit_syscalls\":{d},\"reap_syscalls\":{d}," ++
            "\"wake_calls\":{d},\"wake_syscalls\":{d},\"syscalls\":{d},\"iterations\":{d},\"polls\":{d}," ++
            "\"ready_events\":{d},\"max_sift_up\":{d},\"max_sift_down\":{d}," ++
            "\"max_timer_batch\":{d},\"max_completion_batch\":{d}," ++
            "\"max_ready_batch\":{d},\"max_close_batch\":{d}}}}}",
        .{
            measurement.alloc_calls,
            measurement.live_bytes_after_deinit,
            metrics.backend.poll_syscalls,
            metrics.backend.submit_syscalls,
            metrics.backend.reap_syscalls,
            metrics.backend.wake_calls,
            metrics.backend.wake_syscalls,
            metrics.backend.syscalls,
            metrics.loop.iterations,
            metrics.loop.polls,
            metrics.loop.ready_events,
            metrics.timer.max_sift_up,
            metrics.timer.max_sift_down,
            metrics.loop.max_timer_batch,
            metrics.loop.max_completion_batch,
            metrics.loop.max_ready_batch,
            metrics.loop.max_close_batch,
        },
    );
}

fn append_skipped_record(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    workload: workloads.Workload,
    backend_name: []const u8,
    reason: []const u8,
    first: *bool,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",");
    first.* = false;
    try harness.append_fmt(
        out,
        gpa,
        "{{\"workload\":\"{s}\",\"backend\":\"{s}\",\"skipped\":true,\"reason\":\"{s}\"}}",
        .{ @tagName(workload), backend_name, reason },
    );
}

fn workload_selected(
    workload: workloads.Workload,
    filter: ?workloads.Workload,
) bool {
    const selected = filter orelse return true;
    return workload == selected;
}

fn init_linux_loop(
    loop: *tempus.LinuxLoop,
    gpa: std.mem.Allocator,
    preference: tempus.LinuxBackendPreference,
) !void {
    const capacity = workloads.bench_config.capacity;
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
        bench_loop_config(),
    );
}

fn capture_init_memory(
    comptime Loop: type,
    loop: *Loop,
    counting: *const counting_mod.CountingAllocator,
    io: std.Io,
    scope: memory_profile.RssScope,
    rss_before: memory_profile.Rss,
) !memory_profile.InitMemory {
    const snapshot = counting.snapshot();
    return .{
        .rss_scope = scope,
        .rss_before = rss_before,
        .rss_after_init = memory_profile.sample_rss(io, scope),
        .allocated_bytes = snapshot.bytes_allocated,
        .live_bytes = snapshot.live_bytes,
        .alloc_calls = snapshot.alloc_calls,
        .profile = try memory_profile.capture(Loop, loop, snapshot.live_bytes),
    };
}

fn append_linux_forced(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    samples: []u64,
    filter: ?workloads.Workload,
    preference: tempus.LinuxBackendPreference,
    backend_name: []const u8,
    skip_unavailable: bool,
    scope: memory_profile.RssScope,
    first: *bool,
) !void {
    for (workloads.all) |workload| {
        if (!workload_selected(workload, filter)) continue;
        var counting = counting_mod.CountingAllocator.init(gpa);
        var loop: tempus.LinuxLoop = undefined;
        const rss_before = memory_profile.sample_rss(io, scope);
        init_linux_loop(&loop, counting.allocator(), preference) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => {
                if (!skip_unavailable) return err;
                try append_skipped_record(
                    out,
                    gpa,
                    workload,
                    backend_name,
                    "io_uring_unavailable",
                    first,
                );
                continue;
            },
            else => return err,
        };
        const after_init = counting.snapshot();
        const init_memory = capture_init_memory(
            tempus.LinuxLoop,
            &loop,
            &counting,
            io,
            scope,
            rss_before,
        ) catch |err| {
            loop.deinit(counting.allocator());
            return err;
        };
        const measurement = try measure_initialized(
            tempus.LinuxLoop,
            &loop,
            io,
            &counting,
            after_init,
            init_memory,
            workload,
            samples,
        );
        try append_record(out, gpa, workload, backend_name, measurement, first);
    }
}

fn append_backends_linux(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    filter: ?workloads.Workload,
    choice: BackendChoice,
    scope: memory_profile.RssScope,
) !void {
    var samples: [max_samples]u64 = undefined;
    try out.appendSlice(gpa, "{\"supported\":true,\"records\":[");
    var first = true;
    if (choice == .auto or choice == .force_epoll) {
        try append_linux_forced(
            io,
            gpa,
            out,
            &samples,
            filter,
            .force_epoll,
            "epoll",
            false,
            scope,
            &first,
        );
    }
    if (choice == .auto or choice == .force_io_uring) {
        try append_linux_forced(
            io,
            gpa,
            out,
            &samples,
            filter,
            .force_io_uring,
            "io_uring",
            true,
            scope,
            &first,
        );
    }
    try out.appendSlice(gpa, "]}");
}

pub fn append_backends_section(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    filter: ?workloads.Workload,
    choice: BackendChoice,
    isolated_run: bool,
) !void {
    if (comptime builtin.os.tag != .linux) {
        try out.appendSlice(gpa, "{\"supported\":false,\"reason\":\"requires linux\",\"records\":[]}");
        return;
    }
    const scope = memory_profile.rss_scope_for(isolated_run, true);
    if (comptime builtin.os.tag == .linux) {
        try append_backends_linux(io, gpa, out, filter, choice, scope);
    }
}

fn append_parity_native(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    filter: ?workloads.Workload,
    choice: BackendChoice,
    isolated_run: bool,
) !void {
    if (comptime NativeLoop == void) {
        try out.appendSlice(gpa, "{\"supported\":false,\"reason\":\"no native loop\",\"records\":[]}");
        return;
    }
    const scope = memory_profile.rss_scope_for(isolated_run, builtin.os.tag == .linux);
    var samples: [max_samples]u64 = undefined;
    try out.appendSlice(gpa, "{\"supported\":true,\"records\":[");
    var first = true;
    var native_backend: []const u8 = "unknown";
    for (workloads.all) |workload| {
        if (!workload_selected(workload, filter)) continue;
        var counting = counting_mod.CountingAllocator.init(gpa);
        var loop: NativeLoop = undefined;
        const rss_before = memory_profile.sample_rss(io, scope);
        if (comptime builtin.os.tag == .linux) {
            const preference: tempus.LinuxBackendPreference = switch (choice) {
                .auto => .auto,
                .force_epoll => .force_epoll,
                .force_io_uring => .force_io_uring,
            };
            init_linux_loop(&loop, counting.allocator(), preference) catch |err| switch (err) {
                error.AccessDenied, error.NotSupported => {
                    if (choice != .force_io_uring) return err;
                    try append_skipped_record(
                        out,
                        gpa,
                        workload,
                        "io_uring",
                        "io_uring_unavailable",
                        &first,
                    );
                    native_backend = "io_uring";
                    continue;
                },
                else => return err,
            };
        } else if (comptime kqueue_os) {
            try loop.init_in_place(
                counting.allocator(),
                tempus.platform.posix.MonotonicClock{},
                bench_loop_config(),
            );
        } else if (comptime builtin.os.tag == .windows) {
            const clock = try tempus.platform.windows.MonotonicClock.init();
            try loop.init_in_place(counting.allocator(), clock, bench_loop_config());
        }
        const after_init = counting.snapshot();
        const init_memory = capture_init_memory(
            NativeLoop,
            &loop,
            &counting,
            io,
            scope,
            rss_before,
        ) catch |err| {
            loop.deinit(counting.allocator());
            return err;
        };
        const measurement = try measure_initialized(
            NativeLoop,
            &loop,
            io,
            &counting,
            after_init,
            init_memory,
            workload,
            &samples,
        );
        native_backend = @tagName(measurement.outcome.backend_kind);
        try append_record(out, gpa, workload, native_backend, measurement, &first);
    }
    try harness.append_fmt(out, gpa, "],\"native_backend\":\"{s}\"}}", .{native_backend});
}

pub fn append_parity_section(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    filter: ?workloads.Workload,
    choice: BackendChoice,
    isolated_run: bool,
) !void {
    try append_parity_native(io, gpa, out, filter, choice, isolated_run);
}
