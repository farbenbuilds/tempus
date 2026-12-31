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
    try std.testing.expectEqual(@as(u64, 0), result.progress.amount);
    try std.testing.expectEqual(child.code, probe.exit.code);
    try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_idle(&loop, &process, &probe);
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
    try std.testing.expectEqual(@as(u64, 0), result.progress.amount);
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

fn run_signal_mask_case(preference: tempus.LinuxBackendPreference) !void {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const c = std.c;
    var saved: c.sigset_t = undefined;
    if (c.sigprocmask(0, null, &saved) != 0) return error.SkipZigTest;
    var blocked = saved;
    _ = c.sigaddset(&blocked, c.SIG.PIPE);
    if (c.sigprocmask(2, &blocked, null) != 0) return error.SkipZigTest;
    defer _ = c.sigprocmask(2, &saved, null);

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

    const script = "while IFS= read -r line; do case \"$line\" in SigBlk:*) " ++
        "set -- $line; [ $((0x$2 & 4096)) -eq 0 ] && exit 0; exit 9;; esac; done " ++
        "< /proc/self/status; exit 8";
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{
        .executable = "/bin/sh",
        .argv = &.{ "/bin/sh", "-c", script },
    }, &scratch);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(u64, 0), probe.result.?.progress.amount);
    try std.testing.expectEqual(@as(u32, 0), probe.exit.code);
    var after: c.sigset_t = undefined;
    _ = c.sigprocmask(0, null, &after);
    try std.testing.expectEqual(@as(c_int, 1), c.sigismember(&after, c.SIG.PIPE));
    try close_after_idle(&loop, &process, &probe);
}

fn run_shutdown_case() !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, .auto);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer exec.deinit(gpa);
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
    exec.shutdown();
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(tempus.ProcessStatus.idle, process.state);
    try close_after_idle(&loop, &process, &probe);
}

test "Process live: posix spawn resets inherited signal mask and preserves parent" {
    if (comptime builtin.os.tag == .linux) try run_signal_mask_case(.auto);
}

test "Process live: windows executor shutdown stops wait and terminates child" {
    if (comptime builtin.os.tag == .windows) try run_shutdown_case();
}

fn run_executable_mismatch_case() !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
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
    var scratch: [4096]u8 align(16) = undefined;
    try driver.spawn(&process, .{
        .executable = "cmd.exe",
        .argv = &.{ "custom-name", "/c", "exit", "4" },
    }, &scratch);
    try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(u32, 4), probe.exit.code);
    try close_after_idle(&loop, &process, &probe);
}

fn run_adopted_running_stop_case(preference: tempus.LinuxBackendPreference, cancel: bool) !void {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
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
    var raw = tempus.platform.process.State{};
    var raw_scratch: [4096]u8 align(16) = undefined;
    const raw_result = tempus.platform.process.spawn(&raw, child.executable, child.argv, &raw_scratch);
    if (raw_result == .failure) return error.SkipZigTest;
    const pid = raw.pid;
    tempus.platform.process.discard(comptime @TypeOf(loop.backend), &loop.backend, &raw, null);
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.adopt(&process, .{ .pid = @intCast(pid) }, &scratch);
    try wait_watching(&loop, &process);
    if (cancel) {
        try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
        try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
        try close_after_idle(&loop, &process, &probe);
    } else {
        try loop.close_handle(&process.handle);
        try wait_closed(&loop, &probe);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    }
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}", .{pid});
    try std.Io.Dir.cwd().access(io, path, .{});
    var cleanup: tempus.platform.process.State = .{ .pid = pid, .worker_wait = true };
    _ = tempus.platform.process.terminate(comptime @TypeOf(loop.backend), &loop.backend, &cleanup, null);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
}

test "Process live: windows executable may differ from argv zero" {
    if (comptime builtin.os.tag == .windows) try run_executable_mismatch_case();
}

test "Process live: linux adopted close preserves running child" {
    if (comptime builtin.os.tag == .linux) try run_adopted_running_stop_case(.auto, false);
}

test "Process live: linux adopted cancel preserves running child" {
    if (comptime builtin.os.tag == .linux) try run_adopted_running_stop_case(.auto, true);
}

test "Process live: linux io_uring adopted close preserves running child" {
    if (comptime builtin.os.tag == .linux) try run_adopted_running_stop_case(.force_io_uring, false);
}

fn run_windows_adopted_ownership_case(cancel: bool, normal_exit: bool) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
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
    const child = if (normal_exit) exit_child() else sleeper();
    var raw = tempus.platform.process.State{};
    var raw_scratch: [4096]u8 align(16) = undefined;
    const raw_result = tempus.platform.process.spawn(&raw, child.executable, child.argv, &raw_scratch);
    if (raw_result == .failure) return error.SkipZigTest;
    var probe: Probe = .{ .tracker = &tracker };
    var process: Process = undefined;
    process.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&process.handle, false);
    var scratch: [4096]u8 align(16) = undefined;
    try driver.adopt(&process, .{
        .pid = raw.process_id,
        .handle = @ptrFromInt(raw.handle),
    }, &scratch);
    if (normal_exit) {
        try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
        try std.testing.expectEqual(@as(u32, 7), probe.exit.code);
    } else {
        try wait_watching(&loop, &process);
        if (cancel) {
            try std.testing.expectEqual(tempus.ProcessCancelOutcome.accepted, driver.cancel(&process));
            try support.wait_for(Loop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
            try std.testing.expectEqual(tempus.Error.Canceled, probe.result.?.failure.kind);
            try close_after_idle(&loop, &process, &probe);
        } else {
            try loop.close_handle(&process.handle);
            try wait_closed(&loop, &probe);
            try std.testing.expectEqual(@as(usize, 0), probe.calls);
        }
    }
    var borrowed = tempus.platform.process.State{ .handle = raw.handle };
    const check = tempus.platform.process.kill(
        comptime @TypeOf(loop.backend),
        &loop.backend,
        &borrowed,
        15,
        null,
    );
    if (normal_exit) {
        switch (check) {
            .failure => |value| try std.testing.expectEqual(tempus.Error.NotFound, value.kind),
            .progress => return error.BorrowedHandleLost,
        }
        try close_after_idle(&loop, &process, &probe);
    } else {
        switch (check) {
            .progress => {},
            .failure => return error.BorrowedHandleLost,
        }
    }
    tempus.platform.process.discard(comptime @TypeOf(loop.backend), &loop.backend, &raw, null);
}

test "Process live: windows borrowed handle survives adopted cancel" {
    if (comptime builtin.os.tag == .windows) try run_windows_adopted_ownership_case(true, false);
}

test "Process live: windows borrowed handle survives adopted close" {
    if (comptime builtin.os.tag == .windows) try run_windows_adopted_ownership_case(false, false);
}

test "Process live: windows borrowed handle survives adopted normal exit" {
    if (comptime builtin.os.tag == .windows) try run_windows_adopted_ownership_case(false, true);
}
