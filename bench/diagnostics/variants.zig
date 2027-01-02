//! Controlled async_wake variant driver. Only timeout-safe combinations are
//! accepted by the workload controls; unsafe blocking variants reject before
//! registering handles, and bounded watchdog-free variants remain available.

const std = @import("std");
const tempus = @import("tempus");
const perf_workloads = @import("perf_workloads");
const common = @import("common.zig");

const max_rounds: usize = 64;
const max_samples: usize = 8192;

const Options = struct {
    backend: common.BackendChoice = .epoll,
    rounds: usize = 7,
    handles: u32 = 32,
    iterations: u32 = 5000,
};

fn parse_options(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--backend=")) {
            options.backend = try common.parse_backend(arg["--backend=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--rounds=")) {
            options.rounds = try common.parse_usize(arg["--rounds=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--handles=")) {
            options.handles = try common.parse_u32(arg["--handles=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            options.iterations = try common.parse_u32(arg["--iterations=".len..]);
            continue;
        }
        return error.InvalidArgument;
    }
    if (options.rounds == 0 or options.rounds > max_rounds) return error.InvalidArgument;
    if (options.iterations == 0 or options.iterations > max_samples) return error.InvalidArgument;
    return options;
}

const Variant = struct {
    name: []const u8,
    controls: perf_workloads.AsyncWakeControls,
};

const variants = [_]Variant{
    .{ .name = "blocking-watchdog-check", .controls = .{} },
    .{ .name = "blocking-watchdog-nocheck", .controls = .{ .abort_check = false } },
    .{ .name = "bounded-watchdog-check", .controls = .{ .drive = .bounded } },
    .{ .name = "bounded-nowatchdog-check", .controls = .{ .drive = .bounded, .watchdog = false } },
    .{ .name = "bounded-watchdog-nocheck", .controls = .{ .drive = .bounded, .abort_check = false } },
    .{ .name = "bounded-nowatchdog-nocheck", .controls = .{
        .drive = .bounded,
        .watchdog = false,
        .abort_check = false,
    } },
};

const Measurement = struct {
    throughput: u64 = 0,
    p50_ns: u64 = 0,
    p99_ns: u64 = 0,
};

fn median(values: []u64) u64 {
    common.sort_u64(values);
    return values[values.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_options(args[1..]);

    const spec: perf_workloads.Spec = .{
        .handles = options.handles,
        .iterations = options.iterations,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    var results: [variants.len][max_rounds]Measurement = undefined;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);

    var round: usize = 0;
    while (round < options.rounds) : (round += 1) {
        var offset: usize = 0;
        while (offset < variants.len) : (offset += 1) {
            const index = (offset + round) % variants.len;
            const variant = variants[index];
            const samples = try gpa.alloc(u64, options.iterations);
            defer gpa.free(samples);
            @memset(samples, 0);
            var loop: tempus.LinuxLoop = undefined;
            try loop.init_in_place_with_backend_config(
                gpa,
                tempus.platform.posix.MonotonicClock{},
                .{ .preference = common.preference(options.backend) },
                common.loop_config,
            );
            const start = common.now_ns(io);
            const outcome_result = perf_workloads.run_async_wake_with_controls(
                tempus.LinuxLoop,
                &loop,
                io,
                spec,
                samples,
                variant.controls,
            );
            const elapsed = common.elapsed_ns(start, common.now_ns(io));
            loop.deinit(gpa);
            const outcome = try outcome_result;
            if (outcome.completed != options.iterations or outcome.failures != 0) {
                return error.UnexpectedOutcome;
            }
            const throughput: u64 = if (elapsed == 0)
                0
            else
                @intCast((@as(u128, outcome.completed) * std.time.ns_per_s) / elapsed);
            const p50 = if (samples.len > 0) common.percentile(samples, 50) else 0;
            const p99 = if (samples.len > 0) common.percentile(samples, 99) else 0;
            results[index][round] = .{
                .throughput = throughput,
                .p50_ns = p50,
                .p99_ns = p99,
            };
            try common.append_fmt(
                &output,
                gpa,
                "round={d} backend={s} variant={s} throughput={d} p50_ns={d} p99_ns={d}\n",
                .{
                    round,
                    @tagName(options.backend),
                    variant.name,
                    throughput,
                    p50,
                    p99,
                },
            );
        }
    }

    var throughput_values: [max_rounds]u64 = undefined;
    var p50_values: [max_rounds]u64 = undefined;
    var p99_values: [max_rounds]u64 = undefined;
    for (variants, 0..) |variant, index| {
        for (0..options.rounds) |round_index| {
            throughput_values[round_index] = results[index][round_index].throughput;
            p50_values[round_index] = results[index][round_index].p50_ns;
            p99_values[round_index] = results[index][round_index].p99_ns;
        }
        try common.append_fmt(
            &output,
            gpa,
            "summary backend={s} variant={s} rounds={d} median_throughput={d} " ++
                "median_p50_ns={d} median_p99_ns={d}\n",
            .{
                @tagName(options.backend),
                variant.name,
                options.rounds,
                median(throughput_values[0..options.rounds]),
                median(p50_values[0..options.rounds]),
                median(p99_values[0..options.rounds]),
            },
        );
    }
    try common.write_stdout(io, output.items);
}
