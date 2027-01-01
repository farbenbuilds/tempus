//! Standalone ReleaseFast comparison harness for pinned zio.ev.

const std = @import("std");
const zio = @import("zio");
const common = @import("common.zig");
const core = @import("zio_core.zig");
const tcp = @import("zio_tcp.zig");
const udp = @import("zio_udp.zig");

const library = "zio";
const backend = "io_uring";
const revision = "732606d7bba70570f9482ea481b1d83f569937aa";

pub const zio_options: zio.Options = .{ .backend = .io_uring };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try common.parse_args(args[1..]);
    var samples: [common.max_samples]u64 = undefined;
    const start_ns = common.now_ns(io);
    const result = switch (options.workload) {
        .timer_churn => try core.run_timer_churn(io, options.spec, &samples),
        .async_wake => try core.run_async_wake(io, options.spec, &samples),
        .tcp_echo => try tcp.run_tcp_echo(io, options.spec, &samples),
        .udp_exchange => try udp.run_udp_exchange(io, options.spec, &samples),
        .cancellation => try core.run_cancellation(io, options.spec, &samples),
        .close_drain => try core.run_close_drain(io, options.spec, &samples),
    };
    const end_ns = common.now_ns(io);
    const stats = common.make_stats(
        start_ns,
        end_ns,
        result.outcome,
        samples[0..result.sample_count],
    );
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
        try common.report_invalid_outcome(io, gpa, options.workload, options.spec, result.outcome);
        return error.InvalidOutcome;
    };
}
