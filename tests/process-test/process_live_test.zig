const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fx = @import("process_fixture.zig");

const gpa = fx.gpa;
const io = fx.io;
const timeout_ns = fx.timeout_ns;
const PhaseTracker = fx.PhaseTracker;
const Probe = fx.Probe;
const Process = tempus.Process;
const platform = tempus.platform;
const is_kqueue_target = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;
const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else
    tempus.LinuxLoop;
const Executor = tempus.ExecutorType(Loop);
const Driver = tempus.ProcessType(Loop);

const Child = struct {
    executable: []const u8,
    argv: []const []const u8,
    code: u32,
};

fn exit_child() Child {
    if (comptime builtin.os.tag == .windows) {
        return .{ .executable = "cmd.exe", .argv = &.{ "cmd.exe", "/c", "exit", "7" }, .code = 7 };
    }
    return .{ .executable = "/bin/sh", .argv = &.{ "/bin/sh", "-c", "exit 7" }, .code = 7 };
}

fn exit_child_for_adopt() Child {
    if (comptime builtin.os.tag == .windows) {
        return .{ .executable = "cmd.exe", .argv = &.{ "cmd.exe", "/c", "exit", "5" }, .code = 5 };
    }
    return .{ .executable = "/bin/sh", .argv = &.{ "/bin/sh", "-c", "exit 5" }, .code = 5 };
}

fn sleeper() Child {
    if (comptime builtin.os.tag == .windows) {
        return .{
            .executable = "ping.exe",
            .argv = &.{ "ping.exe", "-n", "30", "127.0.0.1" },
            .code = 0,
        };
    }
    return .{
        .executable = "/bin/sh",
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .code = 0,
    };
}

fn init_loop(loop: *Loop, tracker: *const PhaseTracker, preference: tempus.LinuxBackendPreference) !void {
    if (comptime builtin.os.tag == .linux) {
        loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = preference },
            .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = @constCast(tracker) },
        ) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
    } else if (comptime builtin.os.tag == .windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(tracker),
        });
    } else {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(tracker),
        });
    }
}

fn watching(process: *const Process) bool {
    return process.state == .watching;
}

fn wait_watching(loop: *Loop, process: *Process) !void {
    try support.wait_for(Loop, loop, io, process, watching, timeout_ns);
}

fn wait_closed(loop: *Loop, probe: *Probe) !void {
    try support.wait_for(Loop, loop, io, probe, Probe.closes_reached, timeout_ns);
}

fn close_after_idle(loop: *Loop, process: *Process, probe: *Probe) !void {
    try loop.close_handle(&process.handle);
    try wait_closed(loop, probe);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
}

fn run_exit_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    const child = exit_child();
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = child.executable, .argv = child.argv }, &scratch);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    const result = probe.result.?;
    try fx.expect_progress(result, 0);
    try std.testing.expectEqual(child.code, probe.exit.code);
    try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_idle(&loop, &process, &probe);
}

fn run_registration_miss_case() !void {
    var raw: tempus.platform.process.State = .{};
    var scratch: [4096]u8 align(16) = undefined;
    const spawn_result = tempus.platform.process.spawn(
        &raw,
        "/bin/sh",
        &.{ "/bin/sh", "-c", "exit 7" },
        &scratch,
    );
    switch (spawn_result) {
        .failure => |value| {
            std.debug.print(
                "raw spawn expected progress, got failure {s} raw {s}:{d}\n",
                .{ @errorName(value.kind), @tagName(value.os.domain), value.os.value },
            );
            return value.kind;
        },
        .progress => {},
    }
    const Backend = @TypeOf(@as(Loop, undefined).backend);
    defer tempus.platform.process.discard(Backend, undefined, &raw, null);
    var reaped = false;
    var attempts: usize = 0;
    while (attempts < 2000) : (attempts += 1) {
        reaped = tempus.platform.process.reap_registration_miss(&raw);
        if (reaped) break;
        try std.testing.expect(!raw.reaped);
        try std.testing.expect(!raw.early_exit);
        const duration = std.Io.Duration.fromNanoseconds(std.time.ns_per_ms);
        io.sleep(duration, .awake) catch |err| switch (err) {
            error.Canceled => {},
        };
    }
    if (!reaped and !raw.reaped and raw.pid > 0) {
        _ = std.c.kill(raw.pid, std.c.SIG.KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(raw.pid, &status, 0);
    }
    try std.testing.expect(reaped);
    try std.testing.expect(raw.reaped);
    try std.testing.expect(raw.early_exit);
    var dummy_backend: Backend = undefined;
    const exit = tempus.platform.process.decode_exit(
        Backend,
        &dummy_backend,
        .{ .progress = .{ .amount = raw.early_status } },
        null,
    );
    try std.testing.expectEqual(@as(u32, 7), exit.code);
}

test "Process live: registration miss reaps exited child and preserves status" {
    if (comptime tempus.platform.is_posix) try run_registration_miss_case();
}

fn run_minimal_scratch_path_case() !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, .auto);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [24]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = "true", .argv = &.{"true"} }, &scratch);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try fx.expect_progress(probe.result.?, 0);
    try std.testing.expectEqual(@as(u32, 0), probe.exit.code);
    try close_after_idle(&loop, &process, &probe);
}

test "Process live: PATH resolved executable fits minimal validation scratch" {
    if (comptime tempus.platform.is_posix) try run_minimal_scratch_path_case();
}

fn run_kill_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    const child = sleeper();
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = child.executable, .argv = child.argv }, &scratch);
    try wait_watching(&loop, &process);
    try std.testing.expect(process.pid() != null);
    try driver.kill(&process, null);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const result = probe.result.?;
    try fx.expect_progress(result, 0);
    try close_after_idle(&loop, &process, &probe);
}

fn run_cancel_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    const child = sleeper();
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = child.executable, .argv = child.argv }, &scratch);
    try wait_watching(&loop, &process);
    try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, probe.result.?.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), probe.result.?.failure.os.value);
    try close_after_idle(&loop, &process, &probe);
}

fn run_close_running_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    const child = sleeper();
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = child.executable, .argv = child.argv }, &scratch);
    try wait_watching(&loop, &process);
    try loop.close_handle(&process.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try wait_closed(&loop, &probe);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

fn run_spawn_failure_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{
        .executable = "tempus-missing-executable-xyz",
        .argv = &.{"tempus-missing-executable-xyz"},
    }, &scratch);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    const result = probe.result.?;
    try std.testing.expectEqual(tempus.Error.NotFound, result.failure.kind);
    const expected_domain: tempus.OsDomain = if (builtin.os.tag == .windows) .windows else .posix;
    try std.testing.expectEqual(expected_domain, result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 2), result.failure.os.value);
    try close_after_idle(&loop, &process, &probe);
}

fn run_adopt_case(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: Driver = undefined;
    try driver.init_in_place(&loop, &exec);

    const child = exit_child_for_adopt();
    var raw = tempus.platform.process.State{};
    var raw_scratch: [4096]u8 align(16) = undefined;
    const raw_result = tempus.platform.process.spawn(&raw, child.executable, child.argv, &raw_scratch);
    if (raw_result == .failure) return error.SkipZigTest;
    var id: tempus.ProcessNativeId = .{};
    if (comptime builtin.os.tag == .windows) {
        id = .{ .pid = raw.process_id, .handle = @ptrFromInt(raw.handle) };
    } else {
        id = .{ .pid = @intCast(raw.pid) };
        tempus.platform.process.discard(comptime @TypeOf(loop.backend), &loop.backend, &raw, null);
    }
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.adopt(&process, id, &scratch);
    if (comptime builtin.os.tag == .windows) {
        tempus.platform.process.discard(comptime @TypeOf(loop.backend), &loop.backend, &raw, null);
    }
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(child.code, probe.exit.code);
    try close_after_idle(&loop, &process, &probe);
}

test "Process live: spawn exit and close drain" {
    try run_exit_case(.auto);
}

test "Process live: kill delivers termination status" {
    try run_kill_case(.auto);
}

test "Process live: cancel terminates spawned child once" {
    try run_cancel_case(.auto);
}

test "Process live: close running child drains without callback" {
    try run_close_running_case(.auto);
}

test "Process live: spawn failure reports typed raw OS error" {
    try run_spawn_failure_case(.auto);
}

test "Process live: adopted immediate exit delivers status" {
    try run_adopt_case(.auto);
}

test "Process live: linux epoll spawn exit" {
    if (comptime builtin.os.tag == .linux) try run_exit_case(.force_epoll);
}

test "Process live: linux io_uring spawn exit" {
    if (comptime builtin.os.tag == .linux) try run_exit_case(.force_io_uring);
}

fn init_arm_wait_loop(loop: *fx.ArmWaitLoop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    const backend = try fx.ArmWorkerWaitBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

test "Process: arm worker_wait progress routes spawn into executor wait" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: fx.ArmWaitLoop = undefined;
    try init_arm_wait_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: fx.ArmWaitExecutor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: fx.ArmWaitProcess = undefined;
    try driver.init_in_place(&loop, &exec);
    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .exit_code = 9 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    process.seam_data = &fake;
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{ .executable = "fake", .argv = &.{"fake"} }, &scratch);
    try support.wait_for(fx.ArmWaitLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try fx.expect_progress(probe.result.?, 0);
    try std.testing.expectEqual(@as(u32, 9), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 1), fake.arm_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.wait_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(fx.ArmWaitLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: arm worker_wait progress routes adopt into executor wait" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: fx.ArmWaitLoop = undefined;
    try init_arm_wait_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: fx.ArmWaitExecutor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: fx.ArmWaitProcess = undefined;
    try driver.init_in_place(&loop, &exec);
    var fake: support.FakeProcessState = .{ .use_worker_wait = false, .exit_code = 4 };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    process.seam_data = &fake;
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.adopt(&process, .{ .pid = 6001 }, &scratch);
    try support.wait_for(fx.ArmWaitLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try fx.expect_progress(probe.result.?, 0);
    try std.testing.expectEqual(@as(u32, 4), probe.exit.code);
    try std.testing.expectEqual(@as(u32, 1), fake.adopt_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.arm_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.wait_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.active_registrations);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try loop.close_handle(&process.handle);
    try support.wait_for(fx.ArmWaitLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
}

test "Process: adopt arm worker_wait rolls back when executor is saturated" {
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: fx.ArmWaitLoop = undefined;
    try init_arm_wait_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: fx.ArmWaitExecutor = undefined;
    try exec.init_in_place(gpa, &loop, deferred.io(), .{ .concurrent_limit_max = 1 });
    defer {
        if (exec.lifecycle() != .stopped) exec.shutdown();
        exec.deinit(gpa);
    }
    var driver: fx.ArmWaitSaturatingProcess = undefined;
    try driver.init_in_place(&loop, &exec);
    var context: fx.ArmWaitContext = .{ .executor = &exec };
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    process.seam_data = &context;
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try std.testing.expectError(error.ConcurrencyUnavailable, driver.adopt(&process, .{ .pid = 6002 }, &scratch));
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try std.testing.expectEqual(@as(u32, 1), context.fake.adopt_calls);
    try std.testing.expectEqual(@as(u32, 1), context.fake.arm_calls);
    try std.testing.expectEqual(@as(u32, 1), context.fake.stop_calls);
    try std.testing.expectEqual(@as(u32, 0), context.fake.active_registrations);
    try std.testing.expectEqual(@as(u32, 1), context.fake.relinquish_calls);
    try std.testing.expectEqual(@as(u32, 0), context.fake.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try loop.close_handle(&process.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}
