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

test "Process: adopted close and cancel never kill or reap implicitly" {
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
    var close_probe: Probe = .{ .tracker = &tracker };
    var close_process: Process = undefined;
    var scratch_a: [4096]u8 align(16) = undefined;
    try setup_process(&close_process, &close_probe, &driver, &fake, &loop, &exec, &scratch_a);
    try driver.adopt(&close_process, .{ .pid = 4242 }, &scratch_a);
    try wait_armed(&loop, &close_process);
    try loop.close_handle(&close_process.handle);
    try support.wait_for(FakeLoop, &loop, io, &close_probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), close_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.reap_calls);

    fake.stop_async_cancel = true;
    var cancel_probe: Probe = .{ .tracker = &tracker };
    var cancel_process: Process = undefined;
    var scratch_b: [4096]u8 align(16) = undefined;
    try setup_process(&cancel_process, &cancel_probe, &driver, &fake, &loop, &exec, &scratch_b);
    try driver.adopt(&cancel_process, .{ .pid = 4343 }, &scratch_b);
    try wait_armed(&loop, &cancel_process);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&cancel_process));
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, cancel_process.state);
    try std.testing.expect(!cancel_process.cancel_retry);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), cancel_probe.calls);
    try loop.backend.push(.{ .token = cancel_process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), cancel_probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, cancel_probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.finish_stop_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try loop.close_handle(&cancel_process.handle);
    try support.wait_for(FakeLoop, &loop, io, &cancel_probe, Probe.closes_reached, timeout_ns);
}

test "Process: adopted early exit delivers without arming" {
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

    var fake: support.FakeProcessState = .{ .adopt_early_exit = true, .adopt_exit_code = 5 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try driver.adopt(&process, .{ .pid = 5555 }, &scratch);
    try std.testing.expectEqual(tempus.ProcessStatus.ready, process.state);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u32, 5), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 0), fake.arm_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: timeout retains cleanup ownership until cancel settles" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = true, .wait_failure_times = 1 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.ProcessStatus.watching, process.state);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    fake.wait_failure = .{ .kind = error.Timeout };
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, process.state);
    try std.testing.expect(process.wait_submit_pending);
    try loop.run_now(io);
    try std.testing.expect(!process.wait_submit_pending);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: close drains a queued spawn and a spawned race" {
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
    var queued_probe: Probe = .{ .tracker = &tracker };
    var queued: Process = undefined;
    var scratch_a: [4096]u8 align(16) = undefined;
    try setup_process(&queued, &queued_probe, &driver, &fake, &loop, &exec, &scratch_a);
    try spawn_default(&queued, &driver, &scratch_a);
    try loop.close_handle(&queued.handle);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &queued_probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), queued_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), queued_probe.close_calls);

    var race_probe: Probe = .{ .tracker = &tracker };
    var race: Process = undefined;
    var scratch_b: [4096]u8 align(16) = undefined;
    try setup_process(&race, &race_probe, &driver, &fake, &loop, &exec, &scratch_b);
    const spawn_before = fake.spawn_calls;
    try spawn_default(&race, &driver, &scratch_b);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.close_handle(&race.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, race.state);
    try std.testing.expectEqual(@as(u32, spawn_before + 1), fake.spawn_calls);
    try std.testing.expect(fake.terminate_calls >= 1);
    try std.testing.expect(loop.alive());
    try loop.backend.push(.{ .token = race.token, .result_code = 0 });
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &race_probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), race_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), race_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
}

test "Process: adopted cancel retries registration stop before callback" {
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
        .stop_cancel_retry_once = true,
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try driver.adopt(&process, .{ .pid = 6363 }, &scratch);
    try wait_armed(&loop, &process);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, process.state);
    try std.testing.expect(process.cancel_retry);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 1), fake.retry_cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: kill failure preserves typed raw OS error" {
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
        .kill_failure = .{ .kind = error.AccessDenied, .os = .{ .domain = .posix, .value = 13 } },
    };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try wait_armed(&loop, &process);
    try std.testing.expectError(error.AccessDenied, driver.kill(&process, 15));
    const saved = process.last_failure.?;
    try std.testing.expectEqual(tempus.Error.AccessDenied, saved.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, saved.os.domain);
    try std.testing.expectEqual(@as(u32, 13), saved.os.value);
    try std.testing.expectEqual(tempus.ProcessStatus.watching, process.state);
    try loop.close_handle(&process.handle);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: executor shutdown drains queued wait without hanging" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = true };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.ProcessStatus.watching, process.state);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    exec.shutdown();
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_drain(&loop, &process, &probe);
}

fn close_after_drain(loop: *FakeLoop, process: *Process, probe: *Probe) !void {
    try loop.close_handle(&process.handle);
    try support.wait_for(FakeLoop, loop, io, probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Process: adopted async-stop close finishes cancellation without kill" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .stop_async_cancel = true };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try driver.adopt(&process, .{ .pid = 7777 }, &scratch);
    try std.testing.expectEqual(@as(?u32, 7777), process.pid());
    try wait_armed(&loop, &process);
    try loop.close_handle(&process.handle);
    try std.testing.expectEqual(tempus.ProcessStatus.cancelling, process.state);
    try std.testing.expect(!process.pending_cancel);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.finish_stop_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.relinquish_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.terminate_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.reap_calls);
}

test "Process: adopted cancel then close drains once" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .stop_async_cancel = true };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try driver.adopt(&process, .{ .pid = 7878 }, &scratch);
    try wait_armed(&loop, &process);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try std.testing.expect(process.pending_cancel);
    try loop.close_handle(&process.handle);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.finish_stop_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.kill_calls);
}

test "Process: adopt rejects on saturation and closing before native side effects" {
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
    var first_probe: Probe = .{ .tracker = &tracker };
    var second_probe: Probe = .{ .tracker = &tracker };
    var first: Process = undefined;
    var second: Process = undefined;
    var scratch_a: [4096]u8 align(16) = undefined;
    var scratch_b: [4096]u8 align(16) = undefined;
    try setup_process(&first, &first_probe, &driver, &fake, &loop, &exec, &scratch_a);
    try setup_process(&second, &second_probe, &driver, &fake, &loop, &exec, &scratch_b);
    try spawn_default(&first, &driver, &scratch_a);
    try std.testing.expectError(
        error.ConcurrencyUnavailable,
        driver.adopt(&second, .{ .pid = 8888 }, &scratch_b),
    );
    try std.testing.expectEqual(@as(u32, 0), fake.adopt_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.relinquish_calls);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, second.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[second.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try wait_armed(&loop, &first);
    try loop.close_handle(&first.handle);
    try loop.backend.push(.{ .token = first.token, .result_code = 0 });
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &first_probe, Probe.closes_reached, timeout_ns);
    exec.shutdown();
    try std.testing.expectError(error.Closing, driver.adopt(&second, .{ .pid = 9999 }, &scratch_b));
    try std.testing.expectEqual(@as(u32, 0), fake.adopt_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.relinquish_calls);
    try loop.close_handle(&second.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), second_probe.close_calls);
}

test "Process: adopted early exit reports pid and running adopt reports pid" {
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
    try driver.adopt(&process, .{ .pid = 6464 }, &scratch);
    try std.testing.expectEqual(@as(?u32, 6464), process.pid());
    try wait_armed(&loop, &process);
    try loop.close_handle(&process.handle);
    try loop.backend.push(.{ .token = process.token, .result_code = 0 });
    try loop.run_now(io);
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: duplicate same-token readiness events deliver once" {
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
    try loop.backend.push(.{ .token = token, .result_code = 0 });
    try loop.backend.push(.{ .token = token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.backend.push(.{ .token = token, .result_code = 0 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: backend readiness failure is delivered once with raw code" {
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
    try loop.backend.push(.{ .token = process.token, .result_code = -13 });
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Os, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 13), probe.result.?.failure.os.value);
    try std.testing.expect(fake.terminate_calls >= 1);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: timeout exhaustion settles with terminal Timeout failure" {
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

    var fake: support.FakeProcessState = .{ .use_worker_wait = true, .wait_failure_times = 16 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    var scratch: [4096]u8 align(16) = undefined;
    try setup_process(&process, &probe, &driver, &fake, &loop, &exec, &scratch);
    try spawn_default(&process, &driver, &scratch);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    fake.wait_failure = .{ .kind = error.Timeout };
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    var rounds: usize = 0;
    while (rounds < 12 and process.state != .idle) : (rounds += 1) {
        if (!process.cleanup_pending) {
            try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        }
        try loop.run_now(io);
        if (process.wait_submit_pending) try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Timeout, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 4), fake.wait_calls);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_drain(&loop, &process, &probe);
}

test "Process: arm failure cleanup settles when executor is closing" {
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
        .use_worker_wait = false,
        .reap_would_block_once = true,
        .arm_failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = 24 } },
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
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(process.cleanup_pending);
    try std.testing.expectEqual(@as(u32, 1), fake.reap_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.discard_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Os, probe.result.?.failure.kind);
    try std.testing.expectEqual(@as(u32, 24), probe.result.?.failure.os.value);
    try std.testing.expect(!process.cleanup_pending);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 1), fake.discard_calls);
    try loop.close_handle(&process.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}
