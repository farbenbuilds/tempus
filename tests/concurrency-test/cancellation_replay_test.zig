const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const race = @import("cancellation_support.zig");

const gpa = race.gpa;
const testing_io = race.testing_io;
const expect = race.expect;

const Work = race.Work;
const WorkState = race.WorkState;
const WorkCancelOutcome = race.WorkCancelOutcome;
const Phase = race.Phase;
const Executor = race.Executor;
const Env = race.Env;
const gate_timeout_ns = race.gate_timeout_ns;
const watchdog_timeout_ns = race.watchdog_timeout_ns;
const make_probe = race.make_probe;
const init_work = race.init_work;
const allocate_buffer = race.allocate_buffer;
const wait_for_callback = race.wait_for_callback;
const wait_for_active_zero = race.wait_for_active_zero;
const wake_loop = race.wake_loop;

const RaceCancel = struct {
    exec: *const Executor,
    work: *Work,
    start: *support.FutexGate,
    gate_ok: bool = false,
    outcome: WorkCancelOutcome = .none,

    fn run(self: *RaceCancel) void {
        self.gate_ok = self.start.wait(testing_io, gate_timeout_ns);
        if (!self.gate_ok) return;
        self.outcome = self.exec.cancel_work(self.work);
    }
};

fn run_race_round(env: *Env, io: std.Io, round: usize) !void {
    const buffer = try allocate_buffer();
    var probe = make_probe(&env.tracker, buffer, 0x7B, @intCast(round));
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    var work: Work = undefined;
    init_work(&work, &probe);

    var start_gate: support.FutexGate = .{};
    var helper: RaceCancel = .{ .exec = &env.exec, .work = &work, .start = &start_gate };
    const thread = try std.Thread.spawn(.{}, RaceCancel.run, .{&helper});
    var joined = false;
    defer if (!joined) thread.join();

    try env.exec.submit(&work);
    start_gate.open(testing_io);
    thread.join();
    joined = true;
    try expect(helper.gate_ok);
    try expect(helper.outcome != .none and helper.outcome != .not_submitted);

    try wait_for_callback(&env.loop, io, &probe.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try wait_for_active_zero(&env.exec, io);

    if (probe.work_calls.load(.acquire) == 1) {
        try expect(!probe.callback_canceled);
        try expect(probe.callback_failure == null);
        try expect(helper.outcome == .busy or helper.outcome == .already_completed);
        try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = @intCast(round) }), probe.callback_progress);
    } else {
        try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
        try std.testing.expectEqual(WorkCancelOutcome.accepted, helper.outcome);
        try expect(probe.callback_canceled);
        try expect(probe.callback_progress == null);
        try std.testing.expectEqualDeep(@as(?tempus.Failure, .{ .kind = error.Canceled }), probe.callback_failure);
    }
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
}

test "Concurrency cancel race: bounded multi-thread rounds settle exactly once" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .unlimited });
    defer threaded.deinit();
    const io = threaded.io();
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, &env.loop, wake_loop);
    defer watchdog.stop(testing_io);

    var round: usize = 0;
    while (round < 32) : (round += 1) {
        try run_race_round(&env, io, round);
        try std.testing.expectEqual(@as(u32, 0), env.exec.active_count());
    }
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
}

const replay_ops = 24;
const replay_workers = 3;

const ReplayOutcome = struct {
    log: [replay_ops]u8 = @splat(0),
    callbacks: usize = 0,
};

fn submit_code(err: tempus.Error) u8 {
    return switch (err) {
        error.ConcurrencyUnavailable => 'C',
        error.Busy => 'B',
        error.Closing => 'X',
        else => 'E',
    };
}

fn run_replay(seed: u64) !ReplayOutcome {
    var deferred = support.DeferredIo.init(gpa, testing_io, .{ .concurrent_limit = 1 });
    defer deferred.deinit();
    const io = deferred.io();
    var env: Env = .{};
    try env.init(io, replay_workers);
    defer env.deinit();
    var probes: [replay_workers]race.Probe = undefined;
    var works: [replay_workers]Work = undefined;
    for (&probes, &works, 0..) |*probe, *work, index| {
        probe.* = make_probe(&env.tracker, &.{}, 0, index + 1);
        init_work(work, probe);
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var outcome: ReplayOutcome = .{};
    var accepted_per_work: [replay_workers]usize = @splat(0);
    for (&outcome.log) |*slot| {
        const action = rand.uintLessThan(u8, 4);
        const index = rand.uintLessThan(usize, replay_workers);
        switch (action) {
            0 => {
                if (env.exec.submit(&works[index])) |_| {
                    slot.* = 'A';
                    accepted_per_work[index] += 1;
                } else |err| {
                    slot.* = submit_code(err);
                }
            },
            1 => slot.* = switch (env.exec.cancel_work(&works[index])) {
                .accepted => 'a',
                .busy => 'b',
                .already_completed => 'c',
                .not_submitted => 'n',
                .none => '0',
            },
            2 => slot.* = if (deferred.run_next()) 'R' else 'r',
            3 => {
                try env.loop.run_now(io);
                slot.* = 'N';
            },
            else => unreachable,
        }
    }

    var drain_attempts: usize = 0;
    while (drain_attempts < 16) : (drain_attempts += 1) {
        if (!deferred.run_next()) break;
    }
    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
    var accepted: usize = 0;
    for (outcome.log) |code| {
        if (code == 'A') accepted += 1;
    }
    for (&probes, &works, 0..) |*probe, *work, index| {
        const callbacks = probe.callback_calls.load(.acquire);
        try std.testing.expectEqual(WorkState.idle, work.state());
        try std.testing.expectEqual(accepted_per_work[index], callbacks);
        try std.testing.expectEqual(@as(u32, @intCast(1 + callbacks)), work.request.hot.generation);
        outcome.callbacks += callbacks;
    }
    try std.testing.expectEqual(accepted, outcome.callbacks);
    return outcome;
}

test "Concurrency cancel race: fixed-seed operation replay matches byte for byte" {
    const first = try run_replay(0x5eed_1238);
    const second = try run_replay(0x5eed_1238);
    try std.testing.expectEqualDeep(first, second);
    try expect(first.callbacks > 0);
    try expect(std.mem.indexOfScalar(u8, &first.log, 'A') != null);
}
