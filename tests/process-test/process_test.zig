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

test "Process: root and platform exports expose process surface" {
    try std.testing.expect(@hasDecl(tempus, "process"));
    try std.testing.expect(@hasDecl(tempus, "ProcessType"));
    try std.testing.expect(@hasDecl(tempus, "ProcessTypeWith"));
    try std.testing.expect(@hasDecl(tempus, "Process"));
    try std.testing.expect(@hasDecl(tempus, "ProcessCallback"));
    try std.testing.expect(@hasDecl(tempus, "ProcessOptions"));
    try std.testing.expect(@hasDecl(tempus, "ProcessEvent"));
    try std.testing.expect(@hasDecl(tempus, "ProcessExitStatus"));
    try std.testing.expect(@hasDecl(tempus, "ProcessStatus"));
    try std.testing.expect(@hasDecl(tempus, "ProcessNativeId"));
    try std.testing.expect(@hasDecl(tempus, "ProcessCleanup"));
    try std.testing.expect(@hasDecl(tempus, "ProcessCleanupOutcome"));
    try std.testing.expect(@hasDecl(tempus, "LinuxProcess"));
    try std.testing.expect(@hasDecl(tempus, "KqueueProcess"));
    try std.testing.expect(@hasDecl(tempus, "WindowsProcess"));
    try std.testing.expect(tempus.Process == tempus.process.Process);
    try std.testing.expect(tempus.ProcessCallback == tempus.process.Callback);
    try std.testing.expect(tempus.ProcessOptions == tempus.process.Options);
    try std.testing.expect(tempus.ProcessEvent == tempus.process.Event);
    try std.testing.expect(tempus.ProcessExitStatus == tempus.process.ExitStatus);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.Process, "handle"));
    try std.testing.expect(@hasDecl(tempus.platform, "process"));
    try std.testing.expect(@hasDecl(tempus.platform.process, "State"));
}

test "Process: handle initializes as a process handle" {
    var process: Process = undefined;
    process.init_in_place(noop_callback, noop_close, null);
    try std.testing.expectEqual(tempus.HandleKind.process, process.handle.kind);
    try std.testing.expect(process.callback != null);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expect(!process.is_active());
}

test "Process: deterministic spawn delivers exit in completions phase" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = true, .exit_code = 7 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_callback(&loop, &probe);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const result = probe.result.?;
    try fx.expect_progress(result, 0);
    try std.testing.expectEqual(@as(u32, 7), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 0), probe.exit.signal);
    try std.testing.expect(probe.spawned);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
    try std.testing.expectEqual(@as(u32, 1), fake.spawn_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.wait_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.arm_calls);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(?u32, null), process.pid());
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
}

test "Process: spawn arm-time early exit preserves status without termination" {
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
        .arm_early_exit = true,
        .exit_code = 11,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_callback(&loop, &probe);
    try fx.expect_progress(probe.result.?, 0);
    try std.testing.expectEqual(@as(u32, 11), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 1), fake.arm_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: adopted arm-time early exit preserves status without termination" {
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
        .arm_early_exit = true,
        .exit_code = 5,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try driver.adopt(&process, .{ .pid = 5555 }, &scratch);
    try std.testing.expectEqual(tempus.ProcessStatus.ready, process.state);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try fx.expect_progress(probe.result.?, 0);
    try std.testing.expectEqual(@as(u32, 5), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: deterministic readiness delivers exit and rejects stale tokens" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .exit_code = 9 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    const first_token = process.token;
    try std.testing.expect(first_token != 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.push(.{ .token = first_token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(@as(u32, 9), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);

    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    const second_token = process.token;
    try std.testing.expect(first_token != second_token);
    try loop.backend.push(.{ .token = first_token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.backend.push(.{ .token = second_token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: observer token markers stay disjoint from fs_event and signal space" {
    const contract = tempus.platform.contract;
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
    const index = process.handle.slot.index;
    const generation = process.generation;
    const fs_event_token = contract.TokenNamespace.encode(
        contract.TokenNamespace.observer_flag,
        index | (1 << 31),
        generation,
    );
    const signal_token = contract.TokenNamespace.encode(
        contract.TokenNamespace.observer_flag,
        index | (1 << 29),
        generation,
    );
    const stream_token = contract.TokenNamespace.encode(contract.TokenNamespace.stream_flag, index, generation);
    try loop.backend.push(.{ .token = fs_event_token, .result_code = 0 });
    try loop.backend.push(.{ .token = signal_token, .result_code = 0 });
    try loop.backend.push(.{ .token = stream_token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: spawn validation rejects bad input and NotSupported" {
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

    var fake: support.FakeProcessState = .{ .supported = false };
    var probe: Probe = .{};
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try std.testing.expectError(
        error.NotSupported,
        driver.spawn(&process, .{ .executable = "prog", .argv = &.{"prog"} }, &scratch),
    );
    fake.supported = true;
    try std.testing.expectError(
        error.InvalidArgument,
        driver.spawn(&process, .{ .executable = "", .argv = &.{"prog"} }, &scratch),
    );
    try std.testing.expectError(
        error.BufferTooSmall,
        driver.spawn(&process, .{ .executable = "prog", .argv = &.{"prog"} }, scratch[0..1]),
    );
    try std.testing.expectError(error.InvalidArgument, driver.kill(&process, 9));
    try std.testing.expectEqual(@as(u32, 0), fake.spawn_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: deterministic spawn failure callback preserves raw error" {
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
        .spawn_failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = 13 } },
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_callback(&loop, &probe);
    const result = probe.result.?;
    try std.testing.expectEqual(tempus.Error.Os, result.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 13), result.failure.os.value);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: prepare_close terminate failure retains cleanup and retries termination" {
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

    const denied: tempus.Failure = .{ .kind = error.AccessDenied, .os = .{ .domain = .posix, .value = 13 } };
    var fake: support.FakeProcessState = .{
        .use_worker_wait = false,
        .terminate_failure_always = denied,
        .reap_would_block_always = true,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try loop.close_handle(&process.handle);
    var rounds: usize = 0;
    while (rounds < 16 and probe.close_calls == 0) : (rounds += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_exhausted);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expect(!process.terminate_sent);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try std.testing.expectEqual(@as(u32, 8), fake.reap_calls);
    const record = process.cleanup_record() orelse return error.MissingCleanupRecord;
    try std.testing.expectEqual(denied.kind, record.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), record.failure.os.value);
    try std.testing.expect(record.pid != null);
    try std.testing.expect(process.native.pid > 0);
    fake.terminate_failure_always = null;
    fake.reap_would_block_always = false;
    switch (try driver.retry_cleanup(&process)) {
        .reaped => |exit| try std.testing.expectEqual(@as(u32, 7), exit.code),
        else => return error.ExpectedReap,
    }
    try std.testing.expect(!process.cleanup_exhausted);
    try std.testing.expect(process.cleanup_record() == null);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
}

test "Process: deliver_ready termination failure retains cleanup and recovers" {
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

    const denied: tempus.Failure = .{ .kind = error.AccessDenied, .os = .{ .domain = .posix, .value = 13 } };
    var fake: support.FakeProcessState = .{
        .use_worker_wait = false,
        .terminate_failure_always = denied,
        .reap_would_block_always = true,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try loop.backend.push(.{ .token = process.token, .result_code = -13 });
    var rounds: usize = 0;
    while (rounds < 16 and probe.calls == 0) : (rounds += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.AccessDenied, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), probe.result.?.failure.os.value);
    try std.testing.expect(process.cleanup_exhausted);
    try std.testing.expect(!process.terminate_sent);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    const record = process.cleanup_record() orelse return error.MissingCleanupRecord;
    try std.testing.expectEqual(denied.kind, record.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), record.failure.os.value);
    fake.terminate_failure_always = null;
    fake.reap_would_block_always = false;
    switch (try driver.retry_cleanup(&process)) {
        .reaped => |exit| try std.testing.expectEqual(@as(u32, 7), exit.code),
        else => return error.ExpectedReap,
    }
    try std.testing.expect(process.cleanup_record() == null);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: saturation rejects before acceptance and allows retry" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = false };
    var first_probe: Probe = .{};
    var second_probe: Probe = .{};
    var first: Process = undefined;
    var second: Process = undefined;
    var scratch_a: [4096]u8 align(16) = undefined;
    var scratch_b: [4096]u8 align(16) = undefined;
    try setup_process(&first, &first_probe, &driver, &fake, &loop, &exec, &scratch_a);
    try setup_process(&second, &second_probe, &driver, &fake, &loop, &exec, &scratch_b);
    try spawn_default(&first, &driver, &scratch_a);
    try std.testing.expectEqual(tempus.ProcessStatus.spawning, first.state);
    try std.testing.expectEqual(@as(u32, 0), fake.spawn_calls);
    try std.testing.expectError(
        error.ConcurrencyUnavailable,
        spawn_default(&second, &driver, &scratch_b),
    );
    try std.testing.expectEqual(tempus.ProcessStatus.idle, second.state);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 1), fake.spawn_calls);
    try std.testing.expectEqual(std.Thread.getCurrentId(), fake.spawn_thread);
    try std.testing.expectEqual(tempus.ProcessStatus.watching, first.state);
    try spawn_default(&second, &driver, &scratch_b);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), fake.spawn_calls);
    try loop.close_handle(&first.handle);
    try loop.close_handle(&second.handle);
    try loop.backend.push(.{ .token = first.token, .result_code = 0 });
    try loop.backend.push(.{ .token = second.token, .result_code = 0 });
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &first_probe, Probe.closes_reached, timeout_ns);
    try support.wait_for(FakeLoop, &loop, io, &second_probe, Probe.closes_reached, timeout_ns);
}
