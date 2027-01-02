//! Producer attribution driver: compiles the diagnostic profile hooks into
//! Async.send and the async phase scan for this executable only.

const std = @import("std");
const tempus = @import("tempus");
const perf_workloads = @import("perf_workloads");
const common = @import("common.zig");

pub const tempus_profile = @import("profile_state.zig");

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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_options(args[1..]);

    tempus_profile.init(io);
    tempus_profile.reset();
    var loop: tempus.LinuxLoop = undefined;
    try loop.init_in_place_with_backend_config(
        gpa,
        tempus.platform.posix.MonotonicClock{},
        .{ .preference = common.preference(options.backend) },
        common.loop_config,
    );
    defer loop.deinit(gpa);

    const spec: perf_workloads.Spec = .{
        .handles = options.handles,
        .iterations = options.iterations,
        .payload_len = 0,
        .seed = perf_workloads.default_seed,
    };
    var samples: [8]u64 = @splat(0);
    const outcome = try perf_workloads.run_async_wake_with_controls(
        tempus.LinuxLoop,
        &loop,
        io,
        spec,
        &samples,
        .{},
    );

    const profile = tempus_profile.snapshot();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    try common.append_fmt(
        &output,
        gpa,
        "producer backend={s} handles={d} iterations={d} completed={d} failures={d}\n",
        .{
            @tagName(options.backend),
            options.handles,
            options.iterations,
            outcome.completed,
            outcome.failures,
        },
    );
    try common.append_fmt(
        &output,
        gpa,
        "send sends={d} cas_ns={d} pending_ns={d} wake_ns={d} end_ns={d}\n",
        .{
            profile.send_count,
            profile.send_cas_ns,
            profile.send_pending_ns,
            profile.send_wake_ns,
            profile.send_end_ns,
        },
    );
    try common.append_fmt(
        &output,
        gpa,
        "phase_scans scans={d} clear_ns={d} take_ns={d} resolve_ns={d} dispatch_ns={d}\n",
        .{
            profile.phase_scans,
            profile.phase_clear_ns,
            profile.phase_take_ns,
            profile.phase_resolve_ns,
            profile.phase_dispatch_ns,
        },
    );
    try common.write_stdout(io, output.items);
}
