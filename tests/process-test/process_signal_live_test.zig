const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fx = @import("process_fixture.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;
const platform = tempus.platform;

const is_kqueue_target = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @sizeOf(usize) >= 8,
    else => false,
};
const supported = builtin.os.tag == .windows or builtin.os.tag == .linux or is_kqueue_target;

const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else if (builtin.os.tag == .linux)
    tempus.LinuxLoop
else
    void;

const Executor = if (supported) tempus.ExecutorType(Loop) else void;
const ProcessDriver = if (supported) tempus.ProcessType(Loop) else void;
const SignalDriver = if (supported) tempus.SignalType(Loop) else void;

const Child = struct {
    executable: []const u8,
    argv: []const []const u8,
};

fn sleeper() Child {
    if (comptime builtin.os.tag == .windows) {
        return .{
            .executable = "ping.exe",
            .argv = &.{ "ping.exe", "-n", "30", "127.0.0.1" },
        };
    }
    return .{
        .executable = "/bin/sh",
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
    };
}

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*const PhaseTracker = null,
    process_calls: usize = 0,
    process_close_calls: usize = 0,
    process_phase: u8 = 255,
    process_close_phase: u8 = 255,
    process_result: ?tempus.Result = null,
    signal_calls: usize = 0,
    signal_close_calls: usize = 0,
    signal_phase: u8 = 255,
    signal_close_phase: u8 = 255,
    signal_kind: ?tempus.SignalKind = null,
    signal_count: u32 = 0,

    fn process_callback(process: *tempus.Process) void {
        const self: *Probe = @ptrCast(@alignCast(process.userdata.?));
        self.process_calls += 1;
        self.process_result = process.result();
        if (self.tracker) |tracker| self.process_phase = tracker.current;
    }

    fn process_close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.process_close_calls += 1;
        if (self.tracker) |tracker| self.process_close_phase = tracker.current;
    }

    fn signal_callback(watcher: *tempus.Signal) void {
        const self: *Probe = @ptrCast(@alignCast(watcher.userdata.?));
        self.signal_calls += 1;
        self.signal_kind = watcher.last_event.kind;
        self.signal_count = watcher.last_event.count;
        if (self.tracker) |tracker| self.signal_phase = tracker.current;
    }

    fn signal_close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.signal_close_calls += 1;
        if (self.tracker) |tracker| self.signal_close_phase = tracker.current;
    }

    fn both_called(self: *const Probe) bool {
        return self.process_calls >= 1 and self.signal_calls >= 1;
    }

    fn all_closed(self: *const Probe) bool {
        return self.process_close_calls >= 1 and self.signal_close_calls >= 1;
    }
};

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

fn watching(process: *const tempus.Process) bool {
    return process.state == .watching;
}

fn signal_idle(watcher: *const tempus.Signal) bool {
    return watcher.state == .idle;
}

fn trigger_signal() !void {
    if (comptime builtin.os.tag == .windows) {
        if (!platform.signal.test_deliver_console(.interrupt)) return error.MissingConsoleHandler;
        return;
    }
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.tgkill(linux.getpid(), linux.gettid(), .USR1);
        if (linux.errno(rc) != .SUCCESS) return error.SignalDeliveryFailed;
        return;
    }
    if (comptime is_kqueue_target) {
        std.posix.kill(std.c.getpid(), .USR1) catch return error.SignalDeliveryFailed;
        return;
    }
    return error.SkipZigTest;
}

fn run_combined(preference: tempus.LinuxBackendPreference) !void {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 3 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var processes: ProcessDriver = undefined;
    try processes.init_in_place(&loop, &exec);
    var signals: SignalDriver = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.signal_callback, Probe.signal_close, &probe);
    try loop.register_handle(&watcher.handle, false);
    var process: tempus.Process = undefined;
    process.init_in_place(Probe.process_callback, Probe.process_close, &probe);
    try loop.register_handle(&process.handle, false);
    defer if (loop.alive()) {
        loop.close_handle(&process.handle) catch {}; // Best-effort teardown; deinit reports leaks.
        loop.close_handle(&watcher.handle) catch {}; // Best-effort teardown; deinit reports leaks.
        support.pump_quiet(&loop, 128);
    };

    const kind: tempus.SignalKind = if (comptime builtin.os.tag == .windows) .interrupt else .user1;
    try signals.start(&watcher, kind);
    const signal_token = watcher.token;
    const child = sleeper();
    var scratch: [4096]u8 align(16) = undefined;
    try processes.spawn(&process, .{ .executable = child.executable, .argv = child.argv }, &scratch);
    const process_token = process.token;
    try support.wait_for(Loop, &loop, io, &process, watching, timeout_ns);

    const contract = tempus.platform.contract;
    const observer_flag = contract.TokenNamespace.observer_flag;
    const decoded_signal = contract.TokenNamespace.decode(observer_flag, signal_token) orelse {
        return error.MissingSignalToken;
    };
    const decoded_process = contract.TokenNamespace.decode(observer_flag, process_token) orelse {
        return error.MissingProcessToken;
    };
    try std.testing.expectEqual(
        @as(u32, watcher.handle.slot.index) | (@as(u32, 1) << 29),
        decoded_signal.index,
    );
    try std.testing.expectEqual(
        @as(u32, process.handle.slot.index) | (@as(u32, 1) << 30),
        decoded_process.index,
    );
    try std.testing.expect((decoded_signal.index & (@as(u32, 1) << 31)) == 0);
    try std.testing.expect((decoded_process.index & (@as(u32, 1) << 31)) == 0);
    const signal_codec = tempus.signal_driver.token_codec;
    const fs_event_codec = tempus.fs_event_driver.token_codec;
    try std.testing.expect(signal_codec.decode(signal_token) != null);
    try std.testing.expect(signal_codec.decode(process_token) == null);
    try std.testing.expect(fs_event_codec.decode(signal_token) == null);
    try std.testing.expect(fs_event_codec.decode(process_token) == null);
    try std.testing.expect(signal_token != process_token);

    try trigger_signal();
    try processes.kill(&process, null);
    try support.wait_for(Loop, &loop, io, &probe, Probe.both_called, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.process_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.signal_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.process_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.signal_phase);
    try fx.expect_progress(probe.process_result.?, 0);
    try std.testing.expectEqual(kind, probe.signal_kind.?);
    try std.testing.expect(probe.signal_count >= 1);

    try signals.stop(&watcher);
    try support.wait_for(Loop, &loop, io, &watcher, signal_idle, timeout_ns);
    try loop.close_handle(&process.handle);
    try loop.close_handle(&watcher.handle);
    try support.wait_for(Loop, &loop, io, &probe, Probe.all_closed, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.process_close_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.signal_close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.process_close_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.signal_close_phase);
    try std.testing.expect(!loop.alive());
}

test "Process and signal: observer token markers stay disjoint across live watchers" {
    const contract = tempus.platform.contract;
    const observer_flag = contract.TokenNamespace.observer_flag;
    const signal_codec = tempus.signal_driver.token_codec;
    const fs_event_codec = tempus.fs_event_driver.token_codec;
    const index: u32 = 9;
    const generation: u32 = 4;
    const fs_event_token = fs_event_codec.encode(index, generation);
    const signal_token = signal_codec.encode(index, generation);
    const process_token = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 30),
        generation,
    );
    const decoded_fs = contract.TokenNamespace.decode(observer_flag, fs_event_token) orelse {
        return error.MissingFsToken;
    };
    const decoded_process = contract.TokenNamespace.decode(observer_flag, process_token) orelse {
        return error.MissingProcessToken;
    };
    const decoded_signal = contract.TokenNamespace.decode(observer_flag, signal_token) orelse {
        return error.MissingSignalToken;
    };
    try std.testing.expectEqual(@as(u32, index) | (@as(u32, 1) << 31), decoded_fs.index);
    try std.testing.expectEqual(@as(u32, index) | (@as(u32, 1) << 30), decoded_process.index);
    try std.testing.expectEqual(@as(u32, index) | (@as(u32, 1) << 29), decoded_signal.index);
    try std.testing.expect(fs_event_codec.decode(fs_event_token) != null);
    try std.testing.expect(signal_codec.decode(signal_token) != null);
    try std.testing.expect(fs_event_codec.decode(signal_token) == null);
    try std.testing.expect(fs_event_codec.decode(process_token) == null);
    try std.testing.expect(signal_codec.decode(fs_event_token) == null);
    try std.testing.expect(signal_codec.decode(process_token) == null);
    const forged_process_signal = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 30) | (@as(u32, 1) << 29),
        generation,
    );
    const forged_fs_process = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 31) | (@as(u32, 1) << 30),
        generation,
    );
    try std.testing.expect(signal_codec.decode(forged_process_signal) == null);
    try std.testing.expect(fs_event_codec.decode(forged_process_signal) == null);
    try std.testing.expect(fs_event_codec.decode(forged_fs_process) == null);
    try std.testing.expect(signal_codec.decode(forged_fs_process) == null);
}

test "Process and signal live: concurrent lifecycle shares one loop" {
    if (comptime supported) try run_combined(.auto);
}

test "Process and signal live: linux epoll concurrent lifecycle" {
    if (comptime builtin.os.tag == .linux) try run_combined(.force_epoll);
}
