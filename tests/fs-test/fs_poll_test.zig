const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const FakeLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);
const FsPoll = tempus.FsPoll;
const Handle = tempus.Handle;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    loop: ?*FakeLoop = null,
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,
    ready: tempus.Interest = .{},
    flags: tempus.ReadyFlags = .{},
    result: ?tempus.Result = null,
    stop_self: bool = false,

    fn callback(p: *FsPoll) void {
        const self: *Probe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.ready = p.last_event.interest;
        self.flags = p.last_event.flags;
        self.result = p.last_event.result;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.stop_self) {
            if (self.loop) |loop| loop.fs_poll_stop(p) catch {}; // Best-effort: test asserts stop effect.
        }
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }
};

fn noop_callback(_: *FsPoll) void {}

fn noop_close(_: *Handle) void {}

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    tracker: *const PhaseTracker,
    backend: support.FakeObserverBackend,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn expect_progress(probe: *const Probe, expected: u64) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

test "Filesystem poll: root and fs exports use the fs_poll handle kind" {
    try std.testing.expect(@hasDecl(tempus, "FsPoll"));
    try std.testing.expect(@hasDecl(tempus, "FsPollCallback"));
    try std.testing.expect(@hasDecl(tempus, "FsPollEvent"));
    try std.testing.expect(@hasDecl(tempus.fs, "FsPoll"));
    try std.testing.expect(tempus.FsPoll == tempus.fs.FsPoll);
    try std.testing.expect(tempus.FsPollCallback == tempus.fs.FsPollCallback);
    try std.testing.expect(tempus.FsPollEvent == tempus.fs.FsPollEvent);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(FsPoll, "handle"));

    var poll: FsPoll = undefined;
    poll.init_in_place(noop_callback, noop_close, null);
    try std.testing.expectEqual(tempus.HandleKind.fs_poll, poll.handle.kind);
    try std.testing.expect(poll.callback != null);
}

test "Filesystem poll: fake readiness update stop and stale token filtering" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{ .loop = &loop, .tracker = &tracker };
    var poll: FsPoll = undefined;
    poll.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.fs_poll_start(&poll, 14, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    const first_token = loop.backend.token_for_fd(14).?;
    try loop.backend.push(first_token, .{ .readable = true }, .{}, 0);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.poll)), probe.phase);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.flags.canceled);
    try expect_progress(&probe, 0);

    const updates_before = loop.backend.update_calls;
    try loop.fs_poll_update(&poll, .{ .writable = true });
    try std.testing.expectEqual(updates_before + 1, loop.backend.update_calls);
    try std.testing.expect(poll.interest.writable);
    try std.testing.expect(!poll.interest.readable);
    try loop.backend.push(first_token, .{ .writable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.ready.writable);
    try std.testing.expect(!probe.ready.readable);

    try std.testing.expectError(
        error.Busy,
        loop.fs_poll_start(&poll, 15, .{ .readable = true }),
    );
    const updates_before_restart_interest = loop.backend.update_calls;
    try loop.fs_poll_start(&poll, 14, .{ .readable = true });
    try std.testing.expectEqual(updates_before_restart_interest + 1, loop.backend.update_calls);

    try loop.fs_poll_stop(&poll);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
    try loop.backend.push(first_token, .{ .readable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    try loop.fs_poll_start(&poll, 14, .{ .readable = true });
    const second_token = loop.backend.token_for_fd(14).?;
    try std.testing.expect(first_token != second_token);
    try loop.backend.push(first_token, .{ .readable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.backend.push(second_token, .{ .readable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expect(probe.ready.readable);

    probe.stop_self = true;
    try loop.backend.push(second_token, .{ .writable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());

    try loop.close_handle(&poll.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try loop.backend.push(second_token, .{ .readable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
}
test "Filesystem poll: update rejects invalid interest and stopped handle" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var poll: FsPoll = undefined;
    poll.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try std.testing.expectError(error.InvalidArgument, loop.fs_poll_update(&poll, .{ .readable = true }));
    try loop.fs_poll_stop(&poll);
    try std.testing.expectError(
        error.InvalidArgument,
        loop.fs_poll_start(&poll, 14, .{ .readable = false, .writable = false }),
    );
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.fs_poll_start(&poll, 14, .{ .readable = true });
    try std.testing.expectError(
        error.InvalidArgument,
        loop.fs_poll_update(&poll, .{ .readable = false, .writable = false }),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.fs_poll_stop(&poll);
    try std.testing.expectError(error.InvalidArgument, loop.fs_poll_update(&poll, .{ .writable = true }));
    try std.testing.expect(!loop.alive());

    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Filesystem poll: one-shot queue full rolls back and update cancels old token" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{
        .persistent_mode = false,
        .fail_watch_queue_full = 1,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var poll: FsPoll = undefined;
    poll.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try std.testing.expectError(
        error.QueueFull,
        loop.fs_poll_start(&poll, 5, .{ .readable = true }),
    );
    try std.testing.expectEqual(@as(u32, 0), loop.poll_registry.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());

    try loop.fs_poll_start(&poll, 5, .{ .readable = true });
    const first_token = loop.backend.token_for_fd(5).?;
    try loop.backend.push(first_token, .{ .readable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.fs_poll_update(&poll, .{ .writable = true });
    const second_token = loop.backend.token_for_fd(5).?;
    try std.testing.expect(first_token != second_token);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    try loop.backend.push(first_token, .{ .readable = true }, .{}, 0);
    try loop.backend.push(second_token, .{ .writable = true }, .{}, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.ready.writable);

    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
}

test "Filesystem poll: one-shot close drains cancel retries and ignores late events" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{
        .persistent_mode = false,
        .fail_cancel_queue_full = 2,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var poll: FsPoll = undefined;
    poll.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.fs_poll_start(&poll, 5, .{ .readable = true });
    const token = loop.backend.token_for_fd(5).?;
    try loop.close_handle(&poll.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());

    loop.backend.events[0] = .{ .token = token, .result_code = 0 };
    loop.backend.events[0].set_interest(.{ .readable = true });
    loop.backend.event_len = 1;
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Filesystem poll: bounded handle capacity rejects extra watchers" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, .{}, .{
        .handle_capacity_max = 1,
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);

    var first: FsPoll = undefined;
    first.init_in_place(noop_callback, noop_close, null);
    try loop.register_handle(&first.handle, false);
    var second: FsPoll = undefined;
    second.init_in_place(noop_callback, noop_close, null);
    try std.testing.expectError(error.QueueFull, loop.register_handle(&second.handle, false));
    try loop.close_handle(&first.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

const LiveTracker = struct {
    current: u8 = 255,
    watchdog: ?*support.Watchdog = null,
    loop: ?*anyopaque = null,
    stop_fn: ?*const fn (?*anyopaque) void = null,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *LiveTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
        if (self.watchdog) |watchdog| {
            if (watchdog.is_fired()) {
                if (self.stop_fn) |stop_fn| stop_fn(self.loop);
            }
        }
    }
};

fn LiveProbe(comptime Loop: type) type {
    return struct {
        loop: *Loop,
        tracker: *const LiveTracker,
        calls: usize = 0,
        close_calls: usize = 0,
        phase: u8 = 255,
        close_phase: u8 = 255,
        ready: tempus.Interest = .{},

        fn callback(p: *FsPoll) void {
            const self: *@This() = @ptrCast(@alignCast(p.userdata.?));
            self.calls += 1;
            self.phase = self.tracker.current;
            self.ready = p.last_event.interest;
            self.loop.fs_poll_stop(p) catch {}; // Best-effort: test asserts stop state.
            self.loop.close_handle(&p.handle) catch {}; // Best-effort: test asserts close.
        }

        fn close(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
            self.close_phase = self.tracker.current;
        }
    };
}

fn run_live_case(
    comptime Loop: type,
    loop: *Loop,
    tracker: *LiveTracker,
    close_without_waiting: bool,
) !void {
    tracker.loop = @ptrCast(loop);
    tracker.stop_fn = struct {
        fn stop(ctx: ?*anyopaque) void {
            const target: *Loop = @ptrCast(@alignCast(ctx.?));
            target.stop();
        }
    }.stop;

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, timeout_ns, loop, struct {
        fn wake(ctx: ?*anyopaque) void {
            const target: *Loop = @ptrCast(@alignCast(ctx.?));
            target.wake();
        }
    }.wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    var pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    if (!close_without_waiting) {
        const written = try posix.Runtime.write_nonblocking(pair[1], "x");
        try std.testing.expectEqual(@as(usize, 1), written.progress);
    }

    var probe: LiveProbe(Loop) = .{ .loop = loop, .tracker = tracker };
    var poll: FsPoll = undefined;
    poll.init_in_place(LiveProbe(Loop).callback, LiveProbe(Loop).close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.fs_poll_start(&poll, pair[0], .{ .readable = true });
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    if (close_without_waiting) {
        try loop.close_handle(&poll.handle);
        try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    }
    try loop.run(io);
    watchdog.stop(io);
    tracker.watchdog = null;
    try std.testing.expect(!watchdog.is_fired());

    if (close_without_waiting) {
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    } else {
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expect(probe.ready.readable);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.poll)), probe.phase);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());

    try posix.Runtime.close_fd(pair[0]);
    pair[0] = posix.Fd.invalid;
}

fn run_linux_live(
    preference: tempus.LinuxBackendPreference,
    close_without_waiting: bool,
) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var tracker: LiveTracker = .{};
    var loop: tempus.LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = preference },
        .{
            .phase_hook = LiveTracker.hook,
            .phase_hook_context = &tracker,
        },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    try run_live_case(tempus.LinuxLoop, &loop, &tracker, close_without_waiting);
}

test "Filesystem poll live: linux epoll readiness reuses borrowed pipe fd" {
    if (comptime platform.is_linux) try run_linux_live(.force_epoll, false);
}

test "Filesystem poll live: linux epoll close drain cancels armed watcher" {
    if (comptime platform.is_linux) try run_linux_live(.force_epoll, true);
}

test "Filesystem poll live: linux io_uring readiness reuses borrowed pipe fd" {
    if (comptime platform.is_linux) try run_linux_live(.force_io_uring, false);
}

test "Filesystem poll live: linux io_uring close drain waits for cancel" {
    if (comptime platform.is_linux) try run_linux_live(.force_io_uring, true);
}

fn run_kqueue_live(close_without_waiting: bool) !void {
    if (comptime !platform.is_kqueue) return error.SkipZigTest;
    var tracker: LiveTracker = .{};
    var loop: tempus.KqueueLoop = undefined;
    try loop.init_in_place(gpa, posix.MonotonicClock{}, .{
        .phase_hook = LiveTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    try run_live_case(tempus.KqueueLoop, &loop, &tracker, close_without_waiting);
}

test "Filesystem poll live: kqueue readiness and close drain" {
    if (comptime platform.is_kqueue) {
        try run_kqueue_live(false);
        try run_kqueue_live(true);
    }
}

test "Filesystem poll live: windows IOCP rejects readiness explicitly" {
    if (comptime platform.is_windows) {
        var loop: tempus.WindowsLoop = undefined;
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{});
        defer loop.deinit(gpa);

        var bound = platform.windows.BoundHandle.init(
            platform.windows.Handle.from_raw(@ptrFromInt(1)),
        );
        var probe: Probe = .{};
        var poll: FsPoll = undefined;
        poll.init_in_place(Probe.callback, Probe.close, &probe);
        try loop.register_handle(&poll.handle, false);
        try std.testing.expectError(
            error.NotSupported,
            loop.fs_poll_start(&poll, &bound, .{ .readable = true }),
        );
        try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expect(!loop.alive());
        try loop.close_handle(&poll.handle);
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expect(!loop.alive());
    }
}
