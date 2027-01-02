//! WakeGate sequence microbenchmark using only the public atomic record.

const std = @import("std");
const tempus = @import("tempus");
const common = @import("common.zig");

const WakeGate = tempus.platform.wake_gate.WakeGate;

const Options = struct {
    rounds: u64 = 2_000_000,
    samples: usize = 7,
};

fn parse_options(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--rounds=")) {
            options.rounds = try common.parse_u64(arg["--rounds=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--samples=")) {
            options.samples = try common.parse_usize(arg["--samples=".len..]);
            continue;
        }
        return error.InvalidArgument;
    }
    if (options.rounds == 0 or options.samples == 0 or options.samples > 64) {
        return error.InvalidArgument;
    }
    return options;
}

fn measure_full_cycle(io: std.Io, rounds: u64) u64 {
    var gate: WakeGate = .{};
    const start = common.now_ns(io);
    var index: u64 = 0;
    while (index < rounds) : (index += 1) {
        std.debug.assert(gate.enter_sleep());
        std.debug.assert(gate.notify());
        gate.exit_sleep();
        std.debug.assert(gate.consume_awake());
    }
    const elapsed = common.elapsed_ns(start, common.now_ns(io));
    return @intCast((@as(u128, elapsed) * 1000) / rounds);
}

fn measure_notify_consume(io: std.Io, rounds: u64) u64 {
    var gate: WakeGate = .{};
    const start = common.now_ns(io);
    var index: u64 = 0;
    while (index < rounds) : (index += 1) {
        std.debug.assert(!gate.notify());
        std.debug.assert(gate.consume_awake());
    }
    const elapsed = common.elapsed_ns(start, common.now_ns(io));
    return @intCast((@as(u128, elapsed) * 1000) / rounds);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_options(args[1..]);

    var full_samples: [64]u64 = undefined;
    var notify_samples: [64]u64 = undefined;
    var sample_index: usize = 0;
    while (sample_index < options.samples) : (sample_index += 1) {
        full_samples[sample_index] = measure_full_cycle(io, options.rounds);
        notify_samples[sample_index] = measure_notify_consume(io, options.rounds);
    }
    const full = full_samples[0..options.samples];
    const notify = notify_samples[0..options.samples];
    common.sort_u64(full);
    common.sort_u64(notify);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    try common.append_fmt(
        &output,
        gpa,
        "gate rounds={d} samples={d} full_median_ps={d} notify_consume_median_ps={d}\n",
        .{
            options.rounds,
            options.samples,
            full[full.len / 2],
            notify[notify.len / 2],
        },
    );
    try common.write_stdout(io, output.items);
}
