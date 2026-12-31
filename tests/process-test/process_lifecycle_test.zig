const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fx = @import("process_fixture.zig");

const gpa = fx.gpa;
const io = fx.io;
const timeout_ns = fx.timeout_ns;
const FakeLoop = fx.FakeLoop;
const FakeExecutor = fx.FakeExecutor;
const FakeProcess = fx.FakeProcess;
const Process = fx.Process;
const Handle = fx.Handle;
const PhaseTracker = fx.PhaseTracker;
const Probe = fx.Probe;
const noop_callback = fx.noop_callback;
const noop_close = fx.noop_close;
const init_fake = fx.init_fake;
const init_fake_exec = fx.init_fake_exec;
const deinit_fake_exec = fx.deinit_fake_exec;
const init_driver = fx.init_driver;
const setup_process = fx.setup_process;
const spawn_default = fx.spawn_default;
const wait_armed = fx.wait_armed;
const wait_callback = fx.wait_callback;

test "Process: kill and cancel preserve ownership and deliver Canceled" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{ .use_worker_wait = false };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.not_submitted, driver.cancel(&process));
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try driver.kill(&process, 15);
    try std.testing.expectEqual(@as(u32, 1), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 15), fake.kill_signals[0]);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expectEqual(@as(u32, 1), fake.terminate_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, probe.result.?.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), probe.result.?.failure.os.value);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: close drains readiness without exit callback" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{ .use_worker_wait = false };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    const token = process.token;
    try loop.close_handle(&process.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(u32, 1), fake.terminate_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.backend.push(.{ .token = token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try loop.backend.push(.{ .token = token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Process: arm failure terminates and reaps before failure callback" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{
        .use_worker_wait = false,
        .arm_failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = 24 } },
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_callback(&loop, &probe);
    try std.testing.expectEqual(tempus.Error.Os, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 24), probe.result.?.failure.os.value);
    try std.testing.expect(fake.terminate_calls >= 1);
    try std.testing.expect(fake.wait_calls >= 1);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: SIGCHLD guard rejects auto-reap dispositions" {
    const guard = tempus.platform.process.sigchld_allows_exclusive_reap;
    try guard(true, false);
    if (comptime tempus.platform.is_posix) {
        try std.testing.expectError(error.InvalidArgument, guard(false, false));
        try std.testing.expectError(error.InvalidArgument, guard(true, true));
    }
}

test "Process: spawn validation rejects bounds, NULs, and bad scratch" {
    const validate = tempus.platform.process.validate_spawn;
    var scratch: [4096]u8 align(16) = @splat(0);
    try validate("prog", &.{ "prog", "arg", "" }, &scratch);
    try std.testing.expectError(error.InvalidArgument, validate("", &.{"prog"}, &scratch));
    try std.testing.expectError(error.InvalidArgument, validate("bad\x00prog", &.{"prog"}, &scratch));
    try std.testing.expectError(error.InvalidArgument, validate("prog", &.{"bad\x00arg"}, &scratch));
    try std.testing.expectError(error.BufferTooSmall, validate("prog", &.{"prog"}, scratch[0..1]));
    try std.testing.expectError(error.InvalidArgument, validate("prog", &.{"prog"}, scratch[1..]));
    var long_arg: [tempus.platform.process.max_argument_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidArgument, validate("prog", &.{&long_arg}, &scratch));
}

const CloseProbe = struct {
    tracker: *const PhaseTracker,
    loop: *FakeLoop,
    calls: usize = 0,
    close_calls: usize = 0,
    close_calls_after_close: usize = 0,
    phase: u8 = 255,

    fn callback(process: *Process) void {
        const self: *CloseProbe = @ptrCast(@alignCast(process.userdata.?));
        self.calls += 1;
        self.phase = self.tracker.current;
        self.loop.close_handle(&process.handle) catch return;
        self.close_calls_after_close = self.close_calls;
    }

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Process: callback-triggered close defers until delivery returns" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{ .use_worker_wait = false };
    var probe: CloseProbe = .{ .tracker = &tracker, .loop = &loop };
    var process: Process = undefined;
    process.init_in_place(CloseProbe.callback, CloseProbe.close, &probe);
    process.seam_data = &fake;
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls_after_close);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Process: shutdown during spawn retains cleanup until child is reaped" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{
        .use_worker_wait = true,
        .reap_would_block_once = true,
        .exit_code = 7,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    exec.shutdown();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, process.state);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.terminate_calls);
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, probe.result.?.failure.os.domain);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 1), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 2), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: close during pending cleanup waits for child reap" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{
        .use_worker_wait = true,
        .reap_would_block_once = true,
        .exit_code = 7,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    exec.shutdown();
    try loop.run_now(io);
    try std.testing.expect(process.cleanup_pending);
    try loop.close_handle(&process.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 1), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 2), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
}

test "Process: pending failure cleanup settles without wait worker on shutdown" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .reap_would_block_once = true };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    exec.shutdown();
    try loop.backend.push(.{ .token = process.token, .result_code = -13 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Os, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), probe.result.?.failure.os.value);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try loop.close_handle(&process.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Process: timeout resubmission settles without worker when executor closes" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{
        .use_worker_wait = true,
        .wait_failure_times = 16,
        .reap_would_block_once = true,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    fake.wait_failure = .{ .kind = error.Timeout };
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expect(process.wait_submit_pending);
    exec.shutdown();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 2), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: cleanup registration failure delivers typed failure once" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, io, 2);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .stop_failure = error.AccessDenied };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.AccessDenied, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: cleanup exhaustion retains raw failure and recovers by reap" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    const denied: tempus.Failure = .{ .kind = error.AccessDenied, .os = .{ .domain = .posix, .value = 13 } };
    var fake: support.FakeProcessState = .{
        .use_worker_wait = true,
        .terminate_failure_always = denied,
        .reap_would_block_always = true,
        .exit_code = 7,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    exec.shutdown();
    try loop.run_now(io);
    try std.testing.expect(process.cleanup_pending);
    const pid_value = process.native.pid;
    try std.testing.expect(pid_value > 0);
    var rounds: usize = 0;
    while (rounds < 16 and process.state != .idle) : (rounds += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 8), rounds);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.AccessDenied, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.result.?.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 13), probe.result.?.failure.os.value);
    try std.testing.expect(process.cleanup_exhausted);
    try std.testing.expectEqual(@as(u32, 8), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 8), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    const record = process.cleanup_record() orelse return error.MissingCleanupRecord;
    try std.testing.expectEqual(denied.kind, record.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), record.failure.os.value);
    try std.testing.expectEqual(@as(?u32, @intCast(pid_value)), record.pid);
    try std.testing.expectEqual(pid_value, process.native.pid);
    try std.testing.expectError(error.Busy, spawn_default(&process, &driver, &scratch));

    const pending = try driver.retry_cleanup(&process);
    try std.testing.expect(pending == .pending);
    try std.testing.expect(process.cleanup_record() != null);
    fake.reap_would_block_always = false;
    const outcome = try driver.retry_cleanup(&process);
    switch (outcome) {
        .reaped => |exit| try std.testing.expectEqual(@as(u32, 7), exit.code),
        else => return error.ExpectedReap,
    }
    try std.testing.expect(!process.cleanup_exhausted);
    try std.testing.expect(process.cleanup_record() == null);
    try std.testing.expectEqual(@as(i32, 0), process.native.pid);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try std.testing.expectError(error.Closing, driver.adopt(&process, .{ .pid = 5555 }, &scratch));
    try close_after_drain(&loop, &process, &probe);
}

test "Process: cleanup exhaustion after close retains record for take" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_fake_exec(&exec);
    var driver: FakeProcess = undefined;
    try init_driver(&driver, &loop, &exec);

    const denied: tempus.Failure = .{ .kind = error.AccessDenied, .os = .{ .domain = .posix, .value = 13 } };
    var fake: support.FakeProcessState = .{
        .use_worker_wait = true,
        .terminate_failure_always = denied,
        .reap_would_block_always = true,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    exec.shutdown();
    try loop.run_now(io);
    const pid_value = process.native.pid;
    try loop.close_handle(&process.handle);
    var rounds: usize = 0;
    while (rounds < 16 and probe.close_calls == 0) : (rounds += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(process.cleanup_exhausted);
    try std.testing.expectEqual(pid_value, process.native.pid);
    const record = driver.take_cleanup(&process) orelse return error.MissingCleanupRecord;
    try std.testing.expectEqual(denied.kind, record.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), record.failure.os.value);
    try std.testing.expectEqual(@as(?u32, @intCast(pid_value)), record.pid);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try std.testing.expect(process.cleanup_record() == null);
    try std.testing.expect(!process.cleanup_exhausted);
    try std.testing.expectEqual(@as(i32, 0), process.native.pid);
    try std.testing.expect(driver.take_cleanup(&process) == null);
}

fn close_after_drain(loop: *FakeLoop, process: *Process, probe: *Probe) !void {
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, loop, io, probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}
