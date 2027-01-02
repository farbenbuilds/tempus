//! Standalone ReleaseFast comparison harness for pinned zix.
//!
//! zix exposes server dispatch engines (TCP framed and UDP raw) and blocking
//! std.Io clients, not a public loop/timer/async/cancel/close handle surface.
//! TCP echo and UDP exchange are measured; the other four workloads emit
//! explicit skipped records for absent primitives rather than fabricating data.

const std = @import("std");
const zix = @import("zix");
const common = @import("common.zig");
const zix_common = @import("zix_common.zig");
const tcp = @import("zix_tcp.zig");
const udp = @import("zix_udp.zig");

pub const std_options: std.Options = .{ .logFn = zix_common.log_capture };

const library = "zix";
const backend = "io_uring";
const revision = "22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed";

comptime {
    _ = zix.VERSION;
}

fn skip_reason(workload: common.Workload) ?[]const u8 {
    return switch (workload) {
        .timer_churn => "no_timer_primitive",
        .async_wake => "no_async_wake_primitive",
        .cancellation => "no_request_cancellation_primitive",
        .close_drain => "no_close_drain_primitive",
        .tcp_echo, .udp_exchange => null,
    };
}

fn fail(io: std.Io, gpa: std.mem.Allocator, workload: common.Workload, err: anyerror) noreturn {
    const text = std.fmt.allocPrint(
        gpa,
        "error: zix {s} failed: {s}\n",
        .{ @tagName(workload), @errorName(err) },
    ) catch "error: zix workload failed\n";
    std.Io.File.stderr().writeStreamingAll(io, text) catch {};
    std.process.exit(1);
}

fn emit_skipped(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: common.Options,
    reason: []const u8,
) !void {
    try common.print_result(
        io,
        gpa,
        library,
        backend,
        revision,
        options,
        .{},
        .{
            .elapsed_ns = 0,
            .throughput_ops_per_sec = 0,
            .p50_ns = 0,
            .p99_ns = 0,
            .peak_rss_bytes = 0,
        },
        true,
        reason,
    );
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try common.parse_args(args[1..]);
    if (init.environ_map.get("BENCH_ZIX_SKIP_PROBE") != null) {
        zix_common.test_skip_probe = true;
    }
    if (init.environ_map.get("BENCH_ZIX_TEST_FORCE_SERVER_FAILURE") != null) {
        zix_common.test_force_server_failure = true;
    }
    if (skip_reason(options.workload)) |reason| {
        try emit_skipped(io, gpa, options, reason);
        std.process.exit(0);
    }

    zix_common.reset_log_state();
    const probe_start_ns = common.now_ns(io);
    const uring_available = zix_common.test_skip_probe or zix_common.io_uring_available();
    const probe_ns = common.elapsed_ns(probe_start_ns, common.now_ns(io));
    if (!uring_available) {
        try emit_skipped(io, gpa, options, "io_uring_unavailable");
        std.process.exit(0);
    }

    var samples: [common.max_samples]u64 = undefined;
    const start_ns = common.now_ns(io);
    const result = switch (options.workload) {
        .tcp_echo => tcp.run_tcp_echo(io, options.spec, &samples) catch |err| {
            switch (err) {
                error.ZixIoUringUnavailable => {
                    try emit_skipped(io, gpa, options, "io_uring_unavailable");
                    std.process.exit(0);
                },
                error.ZixIoUringFallback => {
                    try emit_skipped(io, gpa, options, "io_uring_fallback_detected");
                    std.process.exit(0);
                },
                else => fail(io, gpa, options.workload, err),
            }
        },
        .udp_exchange => udp.run_udp_exchange(io, options.spec, &samples) catch |err| {
            switch (err) {
                error.ZixIoUringUnavailable => {
                    try emit_skipped(io, gpa, options, "io_uring_unavailable");
                    std.process.exit(0);
                },
                error.ZixIoUringFallback => {
                    try emit_skipped(io, gpa, options, "io_uring_fallback_detected");
                    std.process.exit(0);
                },
                else => fail(io, gpa, options.workload, err),
            }
        },
        else => unreachable,
    };
    if (zix_common.fallback_detected()) {
        try emit_skipped(io, gpa, options, "io_uring_fallback_detected");
        std.process.exit(0);
    }
    const end_ns = common.now_ns(io);
    var stats = common.make_stats(
        start_ns,
        end_ns,
        result.outcome,
        samples[0..result.sample_count],
    );
    stats.setup_ns = result.setup_ns;
    stats.probe_ns = probe_ns;
    try common.print_result(
        io,
        gpa,
        library,
        backend,
        revision,
        options,
        result.outcome,
        stats,
        false,
        "",
    );
    common.validate_outcome(options.workload, options.spec, result.outcome) catch {
        try common.report_invalid_outcome(
            io,
            gpa,
            options.workload,
            options.spec,
            result.outcome,
        );
        std.process.exit(1);
    };
    // zix server run() has no shutdown API; exiting the fresh trial process
    // after flushing the result bounds teardown without hanging on the worker.
    std.process.exit(0);
}
