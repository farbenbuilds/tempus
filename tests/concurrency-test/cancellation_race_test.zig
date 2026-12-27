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
const Loop = race.Loop;
const Executor = race.Executor;
const Env = race.Env;
const Probe = race.Probe;
const gate_timeout_ns = race.gate_timeout_ns;
const watchdog_timeout_ns = race.watchdog_timeout_ns;
const make_probe = race.make_probe;
const init_work = race.init_work;
const allocate_buffer = race.allocate_buffer;
const expect_canceled = race.expect_canceled;
const wait_for_active_zero = race.wait_for_active_zero;
const wake_loop = race.wake_loop;

test "Concurrency cancel race: ordering A cancel before activation on DeferredIo" {
    var deferred = support.DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    const buffer = try allocate_buffer();
    var probe = make_probe(&env.tracker, buffer, 0xC3, 71);
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    var work: Work = undefined;
    init_work(&work, &probe);

    try env.exec.submit(&work);
    try std.testing.expectEqual(WorkState.queued, work.state());
    try std.testing.expectEqual(@as(u32, 1), env.exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));

    try std.testing.expectEqual(WorkCancelOutcome.accepted, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try expect(work.is_canceled());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(env.loop.completions.is_empty(io));

    try expect(deferred.run_next());
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 0), env.exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(!env.loop.completions.is_empty(io));
    try expect(env.loop.backend.wake_count >= 1);

    try env.loop.run_now(io);
    try expect_canceled(&probe, 1);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
}

test "Concurrency cancel race: ordering A gated real worker cancels before activation" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    const io = gated.io();
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, &env.loop, wake_loop);
    defer watchdog.stop(testing_io);
    const buffer = try allocate_buffer();
    var probe = make_probe(&env.tracker, buffer, 0xC3, 72);
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    var work: Work = undefined;
    init_work(&work, &probe);

    try env.exec.submit(&work);
    try std.testing.expectEqual(WorkState.queued, work.state());
    try std.testing.expectEqual(@as(u32, 1), env.exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(entered.wait(testing_io, gate_timeout_ns));

    try std.testing.expectEqual(WorkCancelOutcome.accepted, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try expect(work.is_canceled());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(env.loop.completions.is_empty(io));

    release.open(testing_io);
    try wait_for_active_zero(&env.exec, io);
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try expect(!env.loop.completions.is_empty(io));
    try expect(env.loop.backend.wake_count >= 1);

    try env.loop.run_now(io);
    try expect_canceled(&probe, 1);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
}

test "Concurrency cancel race: ordering B worker activates before cancel on DeferredIo" {
    var deferred = support.DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    const buffer = try allocate_buffer();
    var work: Work = undefined;
    var probe = make_probe(&env.tracker, buffer, 0x5A, 88);
    probe.cancel_exec = &env.exec;
    probe.cancel_target = &work;
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    init_work(&work, &probe);

    try env.exec.submit(&work);
    try std.testing.expectEqual(WorkState.queued, work.state());
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 1), env.exec.active_count());
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());

    try expect(deferred.run_next());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(?WorkCancelOutcome, .busy), probe.active_cancel_outcome);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try expect(!work.is_canceled());
    try std.testing.expectEqual(@as(u32, 0), env.exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(!env.loop.completions.is_empty(io));
    try std.testing.expectEqual(@as(u8, 0x5A), probe.buffer[0]);

    try std.testing.expectEqual(WorkCancelOutcome.already_completed, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try expect(!work.is_canceled());
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);

    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try expect(!probe.callback_canceled);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 88 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
}

test "Concurrency cancel race: ordering B real worker active cancel returns busy" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, &env.loop, wake_loop);
    defer watchdog.stop(testing_io);
    const buffer = try allocate_buffer();
    var probe = make_probe(&env.tracker, buffer, 0xA5, 89);
    probe.entered = &entered;
    probe.release = &release;
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    var work: Work = undefined;
    init_work(&work, &probe);

    try env.exec.submit(&work);
    try std.testing.expectEqual(@as(u32, 1), env.exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(entered.wait(testing_io, gate_timeout_ns));
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.active, work.state());
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try expect(env.loop.completions.is_empty(io));

    try std.testing.expectEqual(WorkCancelOutcome.busy, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.active, work.state());
    try expect(!work.is_canceled());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(all_equal_buffer(probe.buffer, 0));

    release.open(testing_io);
    try wait_for_active_zero(&env.exec, io);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);
    try expect(!env.loop.completions.is_empty(io));
    try expect(env.loop.backend.wake_count >= 1);
    try expect(all_equal_buffer(probe.buffer, probe.fill));

    try std.testing.expectEqual(WorkCancelOutcome.already_completed, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try expect(!work.is_canceled());
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);

    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try expect(!probe.callback_canceled);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 89 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
}

test "Concurrency cancel race: ordering C completion callback and idle cancels" {
    var deferred = support.DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var env: Env = .{};
    try env.init(io, 1);
    defer env.deinit();
    const buffer = try allocate_buffer();
    var work: Work = undefined;
    var probe = make_probe(&env.tracker, buffer, 0x3C, 99);
    probe.callback_cancel_exec = &env.exec;
    probe.callback_cancel_target = &work;
    defer if (probe.buffer.len > 0) gpa.free(probe.buffer);
    init_work(&work, &probe);

    try env.exec.submit(&work);
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);
    try expect(deferred.run_next());
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.loop.pending_requests);
    try expect(!env.loop.completions.is_empty(io));

    try std.testing.expectEqual(WorkCancelOutcome.already_completed, env.exec.cancel_work(&work));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try expect(!work.is_canceled());
    try std.testing.expectEqual(@as(u32, 1), work.request.hot.generation);

    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(?WorkCancelOutcome, .already_completed), probe.callback_cancel_outcome);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try expect(!probe.callback_canceled);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 99 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(usize, 0), probe.buffer.len);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);

    try std.testing.expectEqual(WorkCancelOutcome.not_submitted, env.exec.cancel_work(&work));
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try env.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), env.loop.pending_requests);
    try expect(!env.loop.alive());
}

fn all_equal_buffer(slice: []const u8, value: u8) bool {
    for (slice) |byte| {
        if (byte != value) return false;
    }
    return true;
}
