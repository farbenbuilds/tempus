const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;
const is_linux = builtin.os.tag == .linux;
const LinuxLoop = if (is_linux) tempus.LinuxLoop else void;
const linux = std.os.linux;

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
    close_calls: usize = 0,
    close_target: usize = 0,
    phase: u8 = 255,
    last_event: ?tempus.SignalEvent = null,
    saw_failure: bool = false,

    fn callback(watcher: *tempus.Signal) void {
        const self: *Probe = @ptrCast(@alignCast(watcher.userdata.?));
        self.calls += 1;
        self.last_event = watcher.last_event;
        switch (watcher.last_event.result) {
            .failure => self.saw_failure = true,
            .progress => {},
        }
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    fn close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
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

fn linux_get_mask() linux.sigset_t {
    var current = linux.sigemptyset();
    const rc = linux.sigprocmask(linux.SIG.BLOCK, null, &current);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return current;
}

fn linux_set_mask(mask: *const linux.sigset_t) !void {
    const rc = linux.sigprocmask(linux.SIG.SETMASK, mask, null);
    if (linux.errno(rc) != .SUCCESS) return error.Os;
}

fn linux_set_blocked(sig: linux.SIG, blocked: bool) !void {
    var current = linux_get_mask();
    if (blocked) {
        linux.sigaddset(&current, sig);
    } else {
        linux.sigdelset(&current, sig);
    }
    try linux_set_mask(&current);
}

fn linux_blocked(sig: linux.SIG) bool {
    return linux.sigismember(&linux_get_mask(), sig);
}

fn linux_pending(sig: linux.SIG) bool {
    var pending = linux.sigemptyset();
    const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return linux.sigismember(&pending, sig);
}

fn linux_send_process(sig: linux.SIG) !void {
    const rc = linux.kill(linux.getpid(), sig);
    if (linux.errno(rc) != .SUCCESS) return error.Os;
}

fn linux_consume_pending(sig: linux.SIG) void {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    const raw_fd = linux.signalfd(-1, &mask, @intCast(linux.SFD.NONBLOCK | linux.SFD.CLOEXEC));
    if (linux.errno(raw_fd) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(raw_fd);
    defer {
        const close_rc = linux.close(fd);
        std.debug.assert(linux.errno(close_rc) == .SUCCESS or linux.errno(close_rc) == .INTR);
    }
    var info: linux.signalfd_siginfo = undefined;
    const bytes: [*]u8 = @ptrCast(&info);
    const raw = linux.read(fd, bytes, @sizeOf(linux.signalfd_siginfo));
    std.debug.assert(linux.errno(raw) == .SUCCESS or linux.errno(raw) == .AGAIN);
}

fn init_loop(
    loop: *LinuxLoop,
    tracker: *const PhaseTracker,
    preference: tempus.LinuxBackendPreference,
) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(tracker),
        },
    );
}

const Fixture = struct {
    loop: LinuxLoop = undefined,
    threaded: std.Io.Threaded = undefined,
    exec: tempus.ExecutorType(LinuxLoop) = undefined,
    signals: tempus.SignalType(LinuxLoop) = undefined,
    loop_ready: bool = false,
    exec_ready: bool = false,
    exec_cleaned: bool = false,

    fn init(self: *Fixture, tracker: *const PhaseTracker) !void {
        return self.init_with_preference(tracker, .auto);
    }

    fn init_with_preference(
        self: *Fixture,
        tracker: *const PhaseTracker,
        preference: tempus.LinuxBackendPreference,
    ) !void {
        try init_loop(&self.loop, tracker, preference);
        self.loop_ready = true;
        self.threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
        try self.exec.init_in_place(gpa, &self.loop, self.threaded.io(), .{ .concurrent_limit_max = 1 });
        self.exec_ready = true;
        try self.signals.init_in_place(&self.loop, &self.exec);
    }

    fn drain_executor(self: *Fixture) void {
        if (!self.exec_ready or self.exec_cleaned) return;
        self.exec.shutdown();
        self.exec_cleaned = true;
    }

    fn deinit(self: *Fixture) void {
        self.drain_executor();
        if (self.exec_ready) self.exec.deinit(gpa);
        if (self.loop_ready) self.loop.deinit(gpa);
        self.threaded.deinit();
    }
};

fn restore_linux_mask(original: *const linux.sigset_t) void {
    linux_consume_pending(.USR1);
    linux_consume_pending(.USR2);
    linux_set_mask(original) catch {
        // Best-effort test cleanup restores the caller's mask.
    };
}

fn fallback_forced_process_signal() !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);
    try linux_set_blocked(.USR2, true);

    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    try fixture.init(&tracker);
    defer fixture.deinit();
    try std.testing.expect(tempus.signal_executor_fallback_supported());
    try std.testing.expect(platform.signal.executor_fallback_supported());

    var probe: Probe = .{ .tracker = &tracker, .target_calls = 1 };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try fixture.loop.register_handle(&watcher.handle, false);
    try std.testing.expectError(
        error.NotSupported,
        fixture.signals.start_with_options(&watcher, .user1, .{
            .scope = .thread,
            .plan = .executor,
        }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        fixture.signals.start_with_options(&watcher, .interrupt, .{
            .scope = .process,
            .plan = .executor,
        }),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try fixture.signals.start_with_options(&watcher, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    try std.testing.expectEqual(tempus.SignalStatus.armed, watcher.state);
    try std.testing.expectEqual(tempus.SignalPlan.executor, watcher.plan);
    try std.testing.expect(linux_blocked(.USR1));

    try linux_send_process(.USR1);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.SignalKind.user1, probe.last_event.?.kind);
    try std.testing.expectEqual(@as(u32, 1), probe.last_event.?.count);
    try std.testing.expectEqual(tempus.SignalStatus.armed, watcher.state);

    try linux_send_process(.USR1);
    probe.target_calls = 2;
    try support.wait_for(LinuxLoop, &fixture.loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(linux_blocked(.USR1));

    try fixture.signals.stop(&watcher);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(linux_blocked(.USR1));
    try std.testing.expect(!linux_pending(.USR1));
    try fixture.loop.close_handle(&watcher.handle);
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!fixture.loop.alive());
    fixture.drain_executor();
}

test "Signal fallback: linux executor plan delivers process signals and rejects incompatible options" {
    if (comptime is_linux) try fallback_forced_process_signal();
}

fn fallback_saturation_and_close() !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);
    try linux_set_blocked(.USR2, true);

    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    try fixture.init(&tracker);
    defer fixture.deinit();

    var probe_a: Probe = .{ .tracker = &tracker };
    var watcher_a: tempus.Signal = undefined;
    watcher_a.init_in_place(Probe.callback, Probe.close, &probe_a);
    var probe_b: Probe = .{ .tracker = &tracker };
    var watcher_b: tempus.Signal = undefined;
    watcher_b.init_in_place(Probe.callback, Probe.close, &probe_b);
    try fixture.loop.register_handle(&watcher_a.handle, false);
    try fixture.loop.register_handle(&watcher_b.handle, false);

    try fixture.signals.start_with_options(&watcher_a, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    try std.testing.expectEqual(@as(u32, 1), fixture.exec.active_count());
    try std.testing.expectError(
        error.ConcurrencyUnavailable,
        fixture.signals.start_with_options(&watcher_b, .user2, .{
            .scope = .process,
            .plan = .executor,
        }),
    );
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher_b.state);
    const hot_b = fixture.loop.handle_hot[watcher_b.handle.slot.index];
    try std.testing.expectEqual(tempus.HandleState.idle, hot_b.get_state());
    try std.testing.expectEqual(@as(u32, 1), fixture.loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), probe_b.calls);
    try std.testing.expect(fixture.loop.alive());

    probe_a.close_target = 1;
    try fixture.loop.close_handle(&watcher_a.handle);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &probe_a, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe_a.calls);
    try std.testing.expectEqual(@as(usize, 1), probe_a.close_calls);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher_a.state);
    try std.testing.expect(!fixture.loop.alive());
    fixture.drain_executor();
    try std.testing.expectEqual(@as(u32, 0), fixture.exec.active_count());
    try fixture.loop.close_handle(&watcher_b.handle);
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe_b.close_calls);
}

test "Signal fallback: linux saturation rejects before acceptance and close drains" {
    if (comptime is_linux) try fallback_saturation_and_close();
}

fn fallback_shutdown_cancel_once() !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);

    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    try fixture.init(&tracker);
    defer fixture.deinit();

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try fixture.loop.register_handle(&watcher.handle, false);
    try fixture.signals.start_with_options(&watcher, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    try std.testing.expectEqual(@as(u32, 1), fixture.exec.active_count());
    fixture.drain_executor();
    try std.testing.expectEqual(@as(u32, 0), fixture.exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    probe.target_calls = 1;
    try support.wait_for(LinuxLoop, &fixture.loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.saw_failure);
    const event = probe.last_event orelse return error.MissingEvent;
    switch (event.result) {
        .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    const hot_shutdown = fixture.loop.handle_hot[watcher.handle.slot.index];
    try std.testing.expectEqual(tempus.HandleState.idle, hot_shutdown.get_state());
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try fixture.loop.close_handle(&watcher.handle);
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!fixture.loop.alive());
}

test "Signal fallback: linux executor shutdown delivers one terminal Canceled" {
    if (comptime is_linux) try fallback_shutdown_cancel_once();
}

fn fallback_stop_before_delivery_drains() !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);

    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    try fixture.init(&tracker);
    defer fixture.deinit();
    var probe: Probe = .{ .tracker = &tracker };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try fixture.loop.register_handle(&watcher.handle, false);
    try fixture.signals.start_with_options(&watcher, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    try linux_send_process(.USR1);
    try fixture.signals.stop(&watcher);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!linux_pending(.USR1));
    try std.testing.expect(linux_blocked(.USR1));
    try fixture.loop.close_handle(&watcher.handle);
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!fixture.loop.alive());
    fixture.drain_executor();
}

test "Signal fallback: linux stop before delivery drains owned pending signal" {
    if (comptime is_linux) try fallback_stop_before_delivery_drains();
}

fn fallback_queued_shutdown_stop(close_during: bool) !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);
    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    try fixture.init(&tracker);
    defer fixture.deinit();
    var probe: Probe = .{ .tracker = &tracker };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try fixture.loop.register_handle(&watcher.handle, false);
    try fixture.signals.start_with_options(&watcher, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    fixture.drain_executor();
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    if (close_during) {
        try fixture.loop.close_handle(&watcher.handle);
        probe.close_target = 1;
        try support.wait_for(LinuxLoop, &fixture.loop, io, &probe, Probe.closes_reached, timeout_ns);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
        try std.testing.expect(!fixture.loop.alive());
        return;
    }
    try fixture.signals.stop(&watcher);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &watcher, signal_idle, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!fixture.loop.alive());
    try fixture.loop.close_handle(&watcher.handle);
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Signal fallback: linux queued shutdown completion suppresses stop and close callbacks" {
    if (comptime is_linux) {
        try fallback_queued_shutdown_stop(false);
        try fallback_queued_shutdown_stop(true);
    }
}

fn empty_poll_fallback(preference: tempus.LinuxBackendPreference) !void {
    const original = linux_get_mask();
    defer restore_linux_mask(&original);
    try linux_set_blocked(.USR1, true);

    var tracker: PhaseTracker = .{};
    var fixture: Fixture = .{};
    fixture.init_with_preference(&tracker, preference) catch |err| {
        if (fixture.loop_ready) fixture.deinit();
        if (preference == .force_io_uring and
            (err == error.AccessDenied or err == error.NotSupported))
        {
            return error.SkipZigTest;
        }
        return err;
    };
    defer fixture.deinit();
    try std.testing.expect(tempus.signal_executor_fallback_supported());
    if (preference == .force_epoll) {
        try std.testing.expectEqual(tempus.BackendKind.epoll, fixture.loop.backend.active_kind());
    } else {
        try std.testing.expectEqual(tempus.BackendKind.io_uring, fixture.loop.backend.active_kind());
    }

    var probe: Probe = .{ .tracker = &tracker, .target_calls = 1 };
    var watcher: tempus.Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try fixture.loop.register_handle(&watcher.handle, false);
    errdefer {
        fixture.signals.stop(&watcher) catch {}; // Best-effort teardown after a failed assertion.
        fixture.loop.close_handle(&watcher.handle) catch {}; // Best-effort teardown.
        support.pump_quiet(&fixture.loop, 16);
        fixture.drain_executor();
    }
    try fixture.signals.start_with_options(&watcher, .user1, .{
        .scope = .process,
        .plan = .executor,
    });
    try linux_send_process(.USR1);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &probe, Probe.calls_reached, timeout_ns);
    const calls = probe.calls;
    const phase = probe.phase;
    const snapshot = fixture.loop.metrics();

    try fixture.signals.stop(&watcher);
    try support.wait_for(LinuxLoop, &fixture.loop, io, &watcher, signal_idle, timeout_ns);
    try fixture.loop.close_handle(&watcher.handle);
    try fixture.loop.run_now(io);
    const close_calls = probe.close_calls;
    const alive = fixture.loop.alive();
    fixture.drain_executor();

    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), phase);
    try std.testing.expectEqual(@as(u64, 0), snapshot.loop.ready_events);
    try std.testing.expect(snapshot.loop.polls >= 1);
    try std.testing.expectEqual(@as(usize, 1), close_calls);
    try std.testing.expect(!alive);
}

test "Signal fallback: linux empty polls deliver executor fallback on epoll" {
    if (comptime is_linux) try empty_poll_fallback(.force_epoll);
}

test "Signal fallback: linux empty polls deliver executor fallback on io_uring" {
    if (comptime is_linux) try empty_poll_fallback(.force_io_uring);
}
