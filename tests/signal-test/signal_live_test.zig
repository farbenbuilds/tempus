const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const is_kqueue_target = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @sizeOf(usize) >= 8,
    else => false,
};
const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const KqueueLoop = if (is_kqueue_target) tempus.KqueueLoop else void;
const WindowsLoopType = if (platform.is_windows) tempus.WindowsLoop else void;

/// One-shot readiness backend seam that exercises Linux signalfd rearm faults.
const LinuxFakeBackend = if (platform.is_linux) struct {
    pub const Event = tempus.ReadyEvent;
    pub const Fd = platform.posix.Fd;
    pub const Interest = tempus.Interest;

    events: [4]Event = @splat(.{}),
    event_len: usize = 0,
    watch_calls: u32 = 0,
    cancel_calls: u32 = 0,
    fail_watch_queue_full: u32 = 0,
    active_token: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!@This() {
        _ = allocator;
        return .{};
    }

    pub fn deinit(_: *@This()) void {}

    pub fn poll_event_limit(_: *const @This()) u32 {
        return 4;
    }

    pub fn poll(self: *@This(), poll_timeout_ns: ?u64) tempus.Error![]const Event {
        _ = poll_timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(_: *@This()) void {}

    pub fn poll_observer_fd_supported(_: *const @This()) bool {
        return false;
    }

    pub fn as_epoll(_: *@This()) ?*platform.epoll.EpollBackend {
        return null;
    }

    pub fn submit_read(
        self: *@This(),
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        _ = self;
        _ = fd;
        _ = buf;
        _ = offset;
        _ = token;
        return error.NotSupported;
    }

    pub fn finish_token(self: *@This(), token: u64) tempus.Error!void {
        _ = self;
        _ = token;
    }

    pub fn event_result(self: *const @This(), event: Event) tempus.Result {
        _ = self;
        _ = event;
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn watch_fd(
        self: *@This(),
        fd: Fd,
        interest: Interest,
        token: u64,
    ) tempus.Error!void {
        _ = fd;
        _ = interest;
        self.watch_calls += 1;
        if (self.fail_watch_queue_full > 0) {
            self.fail_watch_queue_full -= 1;
            return error.QueueFull;
        }
        self.active_token = token;
    }

    pub fn unregister_fd(
        self: *@This(),
        id: platform.contract.RegistrationId,
    ) tempus.Error!void {
        _ = self;
        _ = id;
    }

    pub fn cancel_token(self: *@This(), token: u64) tempus.Error!void {
        self.cancel_calls += 1;
        if (self.active_token != token) return;
        self.active_token = 0;
        self.events[self.event_len] = .{ .token = token, .result_code = -5 };
        self.event_len += 1;
    }

    pub fn trigger(self: *@This(), token: u64) tempus.Error!void {
        if (self.active_token != token) return error.InvalidArgument;
        self.active_token = 0;
        self.events[self.event_len] = .{ .token = token, .result_code = 0 };
        self.event_len += 1;
    }
} else struct {};

const LinuxFakeLoop = if (platform.is_linux) tempus.LoopType(LinuxFakeBackend, *support.Clock) else void;
const LinuxFakeSignals = if (platform.is_linux) tempus.SignalType(LinuxFakeLoop) else void;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    target_calls: usize = 0,
    phase: u8 = 255,
    close_calls: usize = 0,
    close_phase: u8 = 255,
    close_target: usize = 0,
    last_kind: ?tempus.SignalKind = null,
    last_count: u32 = 0,

    fn callback(watcher: *tempus.Signal) void {
        const self: *Probe = @ptrCast(@alignCast(watcher.userdata.?));
        self.calls += 1;
        self.last_kind = watcher.last_event.kind;
        self.last_count = watcher.last_event.count;
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    fn close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn calls_reached(self: *const Probe) bool {
        return self.calls >= self.target_calls;
    }

    fn closes_reached(self: *const Probe) bool {
        return self.close_calls >= self.close_target;
    }
};

fn signal_idle(w: *tempus.Signal) bool {
    return w.state == .idle;
}

fn send_linux_self(sig: std.os.linux.SIG) !void {
    const linux = std.os.linux;
    const rc = linux.tgkill(linux.getpid(), linux.gettid(), sig);
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) return error.Os;
}

fn linux_signal_blocked(sig: std.os.linux.SIG) bool {
    const linux = std.os.linux;
    var current = linux.sigemptyset();
    const rc = linux.sigprocmask(linux.SIG.BLOCK, null, &current);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return linux.sigismember(&current, sig);
}

fn linux_signal_pending(sig: std.os.linux.SIG) bool {
    const linux = std.os.linux;
    var pending = linux.sigemptyset();
    const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return linux.sigismember(&pending, sig);
}

fn run_linux_live(preference: tempus.LinuxBackendPreference, close_only: bool) !void {
    var tracker: PhaseTracker = .{};
    var loop: LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(&tracker),
        },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(LinuxLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var signals: tempus.SignalType(LinuxLoop) = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker, .target_calls = 1 };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    try std.testing.expectEqual(tempus.SignalScope.thread, watcher.scope);
    try std.testing.expect(linux_signal_blocked(.USR1));

    if (close_only) {
        try send_linux_self(.USR1);
        try loop.close_handle(&watcher.handle);
        probe.close_target = 1;
        try support.wait_for(LinuxLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
        try std.testing.expect(!linux_signal_blocked(.USR1));
        try std.testing.expect(!linux_signal_pending(.USR1));
        try std.testing.expect(!loop.alive());
        return;
    }

    try send_linux_self(.USR1);
    try support.wait_for(LinuxLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.SignalKind.user1, probe.last_kind.?);
    try std.testing.expectEqual(@as(u32, 1), probe.last_count);

    try send_linux_self(.USR1);
    probe.target_calls = 2;
    try support.wait_for(LinuxLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    try signals.stop(&watcher);
    try support.wait_for(LinuxLoop, &loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!linux_signal_blocked(.USR1));
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal live: linux epoll and io_uring self signal rearm and close drain" {
    if (comptime platform.is_linux) {
        try run_linux_live(.force_epoll, false);
        try run_linux_live(.force_epoll, true);
        run_linux_live(.force_io_uring, false) catch |err| switch (err) {
            error.SkipZigTest, error.AccessDenied, error.NotSupported => {},
            else => return err,
        };
        run_linux_live(.force_io_uring, true) catch |err| switch (err) {
            error.SkipZigTest, error.AccessDenied, error.NotSupported => {},
            else => return err,
        };
    }
}

fn run_linux_cross_loop_duplicate() !void {
    var tracker: PhaseTracker = .{};
    var loop_a: LinuxLoop = undefined;
    try loop_a.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = @constCast(&tracker) },
    );
    defer loop_a.deinit(gpa);
    var loop_b: LinuxLoop = undefined;
    try loop_b.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = @constCast(&tracker) },
    );
    defer loop_b.deinit(gpa);
    var exec_a: tempus.ExecutorType(LinuxLoop) = undefined;
    try exec_a.init_in_place(gpa, &loop_a, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec_a.shutdown();
        exec_a.deinit(gpa);
    }
    var exec_b: tempus.ExecutorType(LinuxLoop) = undefined;
    try exec_b.init_in_place(gpa, &loop_b, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec_b.shutdown();
        exec_b.deinit(gpa);
    }
    var signals_a: tempus.SignalType(LinuxLoop) = undefined;
    try signals_a.init_in_place(&loop_a, &exec_a);
    var signals_b: tempus.SignalType(LinuxLoop) = undefined;
    try signals_b.init_in_place(&loop_b, &exec_b);
    var probe_a: Probe = .{ .tracker = &tracker };
    var watcher_a: tempus.Signal = undefined;
    watcher_a.init_in_place(Probe.callback, Probe.close, &probe_a);
    var probe_b: Probe = .{ .tracker = &tracker };
    var watcher_b: tempus.Signal = undefined;
    watcher_b.init_in_place(Probe.callback, Probe.close, &probe_b);
    try loop_a.register_handle(&watcher_a.handle, false);
    try loop_b.register_handle(&watcher_b.handle, false);
    try signals_a.start(&watcher_a, .user1);
    try std.testing.expectError(error.AlreadyExists, signals_b.start(&watcher_b, .user1));
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher_b.state);
    const hot_b = loop_b.handle_hot[watcher_b.handle.slot.index];
    try std.testing.expectEqual(tempus.HandleState.idle, hot_b.get_state());
    try std.testing.expect(!loop_b.alive());
    const failure = watcher_b.last_failure() orelse return error.MissingStartFailure;
    try std.testing.expectEqual(error.AlreadyExists, failure.kind);
    try signals_a.stop(&watcher_a);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher_a.state);
    try std.testing.expect(!loop_a.alive());
    try loop_a.close_handle(&watcher_a.handle);
    try loop_b.close_handle(&watcher_b.handle);
    try loop_a.run_now(io);
    try loop_b.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe_a.close_calls);
    try std.testing.expectEqual(@as(usize, 1), probe_b.close_calls);
    try std.testing.expect(!linux_signal_blocked(.USR1));
}

test "Signal live: linux cross-loop duplicate rejects synchronously" {
    if (comptime platform.is_linux) try run_linux_cross_loop_duplicate();
}

const LinuxRearmMode = enum { stop_pending, close_pending, retry_then_stop };

fn run_linux_rearm_fault(mode: LinuxRearmMode) !void {
    var clock: support.Clock = .{};
    var loop: LinuxFakeLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, .{}, .{});
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(LinuxFakeLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var signals: LinuxFakeSignals = undefined;
    try signals.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    const token = watcher.token;
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try send_linux_self(.USR1);
    try std.testing.expect(linux_signal_pending(.USR1));
    loop.backend.fail_watch_queue_full = 1;
    try loop.backend.trigger(token);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(watcher.rearm_pending);
    try std.testing.expect(!watcher.native.watching);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.watch_calls);
    switch (mode) {
        .retry_then_stop => {
            try loop.run_now(io);
            try std.testing.expect(!watcher.rearm_pending);
            try std.testing.expect(watcher.native.watching);
            try std.testing.expectEqual(@as(u32, 3), loop.backend.watch_calls);
            try signals.stop(&watcher);
            try std.testing.expectEqual(tempus.SignalStatus.cancelling, watcher.state);
            try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
            try loop.run_now(io);
        },
        .close_pending => {
            try loop.close_handle(&watcher.handle);
            try loop.run_now(io);
        },
        .stop_pending => {
            try signals.stop(&watcher);
        },
    }
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!linux_signal_blocked(.USR1));
    try std.testing.expect(!linux_signal_pending(.USR1));
    if (mode == .close_pending) {
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expect(!loop.alive());
        return;
    }
    if (mode == .stop_pending) try std.testing.expectEqual(@as(u32, 0), loop.backend.cancel_calls);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal live: linux one-shot rearm QueueFull retry and pending stop or close" {
    if (comptime platform.is_linux) {
        try run_linux_rearm_fault(.retry_then_stop);
        try run_linux_rearm_fault(.stop_pending);
        try run_linux_rearm_fault(.close_pending);
    }
}

fn run_kqueue_live() !void {
    var tracker: PhaseTracker = .{};
    var loop: KqueueLoop = undefined;
    try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(&tracker),
    });
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(KqueueLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var signals: tempus.SignalType(KqueueLoop) = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker, .target_calls = 1 };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try std.testing.expectError(
        error.NotSupported,
        signals.start_with_options(&watcher, .user1, .{
            .scope = .thread,
            .plan = .native,
        }),
    );
    try signals.start(&watcher, .user1);
    try std.testing.expectEqual(tempus.SignalScope.process, watcher.scope);
    std.posix.kill(std.c.getpid(), .USR1) catch return error.Os;
    try support.wait_for(KqueueLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.SignalKind.user1, probe.last_kind.?);
    try std.testing.expect(probe.last_count >= 1);

    std.posix.kill(std.c.getpid(), .USR1) catch return error.Os;
    probe.target_calls = 2;
    try support.wait_for(KqueueLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    try signals.stop(&watcher);
    try support.wait_for(KqueueLoop, &loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal live: kqueue EVFILT_SIGNAL self signal rearm and close drain" {
    if (comptime is_kqueue_target) try run_kqueue_live();
}

fn run_windows_live(coalesce: bool) !void {
    var tracker: PhaseTracker = .{};
    var loop: WindowsLoopType = undefined;
    const clock = try platform.windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(&tracker),
    });
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(WindowsLoopType) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var signals: tempus.SignalType(WindowsLoopType) = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker, .target_calls = 1 };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try std.testing.expectError(
        error.NotSupported,
        signals.start_with_options(&watcher, .interrupt, .{
            .scope = .process,
            .plan = .executor,
        }),
    );
    try std.testing.expectError(
        error.NotSupported,
        signals.start_with_options(&watcher, .interrupt, .{
            .scope = .thread,
            .plan = .native,
        }),
    );
    try signals.start(&watcher, .interrupt);
    try std.testing.expectEqual(tempus.SignalScope.process, watcher.scope);
    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    if (coalesce) try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    try support.wait_for(WindowsLoopType, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.SignalKind.interrupt, probe.last_kind.?);
    try std.testing.expectEqual(@as(u32, if (coalesce) 2 else 1), probe.last_count);

    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    probe.target_calls = 2;
    try support.wait_for(WindowsLoopType, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), probe.last_count);

    try signals.stop(&watcher);
    try support.wait_for(WindowsLoopType, &loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!platform.signal.test_deliver_console(.interrupt));
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(!loop.alive());

    var silent_probe: Probe = .{ .tracker = &tracker };
    var silent: tempus.Signal = undefined;
    silent.init_in_place(Probe.callback, Probe.close, &silent_probe);
    try loop.register_handle(&silent.handle, false);
    try signals.start(&silent, .console_break);
    try loop.close_handle(&silent.handle);
    silent_probe.close_target = 1;
    try support.wait_for(
        WindowsLoopType,
        &loop,
        io,
        &silent_probe,
        Probe.closes_reached,
        timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 0), silent_probe.calls);
    try std.testing.expect(!platform.signal.test_deliver_console(.console_break));
    try std.testing.expect(!loop.alive());
}

test "Signal live: windows console handler body coalesces and drains safely" {
    if (comptime platform.is_windows) {
        try run_windows_live(false);
        try run_windows_live(true);
    }
}
