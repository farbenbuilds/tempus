//! Phase attribution driver: samples one blocking async_wake workload through
//! the loop's existing cold phase hook (no normal-build instrumentation).

const std = @import("std");
const tempus = @import("tempus");
const perf_workloads = @import("perf_workloads");
const common = @import("common.zig");

const Options = struct {
    backend: common.BackendChoice = .epoll,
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
    return options;
}

const phase_names = [_][]const u8{
    "update_time",
    "timers",
    "idle",
    "prepare",
    "poll",
    "completions",
    "check",
    "close",
};

const PhaseProfiler = struct {
    io: std.Io,
    last_ns: u64 = 0,
    pending: u8 = 255,
    totals: [phase_names.len]u64 = @splat(0),

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseProfiler = @ptrCast(@alignCast(context.?));
        const now = common.now_ns(self.io);
        if (self.pending != 255) {
            self.totals[self.pending] +%= common.elapsed_ns(self.last_ns, now);
        }
        self.pending = @intCast(@backingInt(phase));
        self.last_ns = now;
    }

    fn finish(self: *PhaseProfiler) void {
        if (self.pending == 255) return;
        self.totals[self.pending] +%= common.elapsed_ns(self.last_ns, common.now_ns(self.io));
        self.pending = 255;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_options(args[1..]);

    var profiler: PhaseProfiler = .{ .io = io };
    var config = common.loop_config;
    config.phase_hook = PhaseProfiler.hook;
    config.phase_hook_context = &profiler;
    var loop: tempus.LinuxLoop = undefined;
    try loop.init_in_place_with_backend_config(
        gpa,
        tempus.platform.posix.MonotonicClock{},
        .{ .preference = common.preference(options.backend) },
        config,
    );
    defer loop.deinit(gpa);

    const spec: perf_workloads.Spec = .{
        .handles = options.handles,
        .iterations = options.iterations,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    var samples: [8]u64 = @splat(0);
    const outcome_result = perf_workloads.run_async_wake_with_controls(
        tempus.LinuxLoop,
        &loop,
        io,
        spec,
        &samples,
        .{},
    );
    profiler.finish();
    const outcome = try outcome_result;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    try common.append_fmt(
        &output,
        gpa,
        "phase backend={s} handles={d} iterations={d} completed={d} failures={d}\n",
        .{
            @tagName(options.backend),
            options.handles,
            options.iterations,
            outcome.completed,
            outcome.failures,
        },
    );
    var total_ns: u64 = 0;
    for (profiler.totals) |value| total_ns +%= value;
    try common.append_fmt(&output, gpa, "total_ns={d}\n", .{total_ns});
    for (phase_names, profiler.totals) |name, value| {
        try common.append_fmt(&output, gpa, "{s}={d}\n", .{ name, value });
    }
    try common.write_stdout(io, output.items);
}
