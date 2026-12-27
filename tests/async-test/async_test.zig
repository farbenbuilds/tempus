const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Async = tempus.Async;
const async_mod = tempus.async;
const Handle = tempus.Handle;
const Platform = tempus.platform;

const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const GatedLoop = tempus.LoopType(support.GatedWakeBackend, *support.Clock);

const Phase = tempus.LoopPhase;
const io = std.testing.io;
const gpa = std.testing.allocator;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const AsyncProbe = struct {
    loop: ?*FakeLoop = null,
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    phase: u8 = 255,
    close_calls: usize = 0,
    close_phase: u8 = 255,
    reentrant: bool = false,
    stop_self: bool = false,
    close_peer: ?*Async = null,
    wake_count: usize = 0,
    callback_wake_count: usize = 0,
    loop_error: ?tempus.Error = null,

    fn callback(a: *Async) void {
        const self: *AsyncProbe = @ptrCast(@alignCast(a.userdata.?));
        self.calls += 1;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.loop) |loop| self.callback_wake_count = loop.backend.wake_count;
        if (self.close_peer) |peer| {
            self.close_peer = null;
            if (self.loop) |loop| loop.close_handle(&peer.handle) catch |err| {
                self.loop_error = err;
            };
        }
        if (self.reentrant) {
            self.reentrant = false;
            a.send() catch |err| {
                self.loop_error = err;
            };
        }
        if (self.stop_self) {
            if (self.loop) |loop| loop.async_stop(a) catch |err| {
                self.loop_error = err;
            };
        }
    }

    fn close(h: *Handle) void {
        const self: *AsyncProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }
};

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    tracker: *const PhaseTracker,
    config: tempus.LoopConfig,
) !void {
    var effective = config;
    effective.phase_hook = PhaseTracker.hook;
    effective.phase_hook_context = @constCast(tracker);
    try loop.init_in_place(gpa, clock, effective);
}

fn init_async(loop: *FakeLoop, a: *Async, probe: *AsyncProbe) !void {
    probe.loop = loop;
    try loop.async_init(a, AsyncProbe.callback, AsyncProbe.close, probe);
}

test "Async: coalesces sends, defers callbacks, and reenters on the next turn" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: AsyncProbe = .{ .tracker = &tracker };
    var a: Async = undefined;
    try init_async(&loop, &a, &probe);

    try a.send();
    try a.send();
    try a.send();
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.wake_count);
    try std.testing.expect(a.is_pending());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.phase);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_wake_count);
    try std.testing.expect(!a.is_pending());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    probe.reentrant = true;
    try a.send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.loop_error == null);
    try std.testing.expect(a.is_pending());
    try std.testing.expectEqual(@as(u32, 3), loop.backend.wake_count);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expect(!a.is_pending());

    try loop.close_handle(&a.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
}

test "Async: async_batch_max is validated and limits fair snapshots" {
    try std.testing.expectError(error.InvalidArgument, (tempus.LoopConfig{ .async_batch_max = 0 }).validate());

    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{ .async_batch_max = 1 });
    defer loop.deinit(gpa);

    var probes: [2]AsyncProbe = @splat(.{ .tracker = &tracker });
    var handles: [2]Async = undefined;
    for (&handles, &probes) |*a, *probe| try init_async(&loop, a, probe);
    try handles[0].send();
    try handles[1].send();
    try std.testing.expectEqual(@as(u32, 2), loop.backend.wake_count);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[0].calls + probes[1].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probes[0].calls + probes[1].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[0].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[1].calls);

    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
}

test "Async: retained pending async keeps the poll timeout at zero" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const StopHook = struct {
        loop: *FakeLoop,
        checks: u32 = 0,

        fn hook(context: ?*anyopaque, phase: Phase) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (phase != .check) return;
            self.checks += 1;
            if (self.checks >= 2) self.loop.stop();
        }
    };
    var stop_hook: StopHook = .{ .loop = &loop };
    try loop.init_in_place(gpa, &clock, .{
        .async_batch_max = 1,
        .phase_hook = StopHook.hook,
        .phase_hook_context = &stop_hook,
    });
    defer loop.deinit(gpa);

    var probes: [2]AsyncProbe = @splat(.{});
    var handles: [2]Async = undefined;
    for (&handles, &probes) |*a, *probe| try init_async(&loop, a, probe);
    try handles[0].send();
    try handles[1].send();
    try loop.run(io);
    try std.testing.expectEqual(@as(u32, 2), stop_hook.checks);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), probes[0].calls + probes[1].calls);
    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
}

test "Async: send reports typed backpressure when sender capacity is saturated" {
    var a: Async = undefined;
    a.init_in_place(AsyncProbe.callback, AsyncProbe.close, null);
    const saturating = (@as(u32, @backingInt(tempus.AsyncState.active)) << async_mod.state_shift) |
        async_mod.sender_mask;
    a.state_word.store(saturating, .release);
    try std.testing.expectError(error.QueueFull, a.send());
    a.state_word.store(0, .release);
    try std.testing.expectError(error.Busy, a.send());
}

test "Async: stop rejects an in-flight sender until it drains" {
    var clock: support.Clock = .{};
    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    const backend: support.GatedWakeBackend = .{
        .wake_entered = &entered,
        .wake_release = &release,
        .wake_io = io,
    };
    var loop: GatedLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, backend, .{});
    defer loop.deinit(gpa);

    var probe: AsyncProbe = .{};
    var a: Async = undefined;
    a.init_in_place(AsyncProbe.callback, AsyncProbe.close, &probe);
    try loop.register_handle(&a.handle, false);
    try loop.async_start(&a);

    var attempt: support.AsyncSendAttempt = .{ .target = &a };
    const thread = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&attempt});
    var joined = false;
    defer {
        release.open();
        if (!joined) thread.join();
    }
    try std.testing.expect(entered.wait(io, watchdog_timeout_ns));
    try std.testing.expectError(error.Busy, loop.async_stop(&a));
    try std.testing.expectEqual(tempus.AsyncState.active, a.state());
    try std.testing.expect(a.is_pending());

    release.open();
    thread.join();
    joined = true;
    try attempt.expect_ok();
    try loop.async_stop(&a);
    try std.testing.expectEqual(tempus.AsyncState.idle, a.state());
    try std.testing.expect(!a.is_pending());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.async_start(&a);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try a.send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&a.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Async: stop clears pending and close rejects further sends without callbacks" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: AsyncProbe = .{ .tracker = &tracker };
    var a: Async = undefined;
    try init_async(&loop, &a, &probe);

    try a.send();
    try loop.async_stop(&a);
    try std.testing.expect(!a.is_pending());
    try std.testing.expect(!loop.alive());
    const wakes_after_stop = loop.backend.wake_count;
    try std.testing.expectError(error.Busy, a.send());
    try std.testing.expectEqual(wakes_after_stop, loop.backend.wake_count);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.async_start(&a);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try a.send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    try a.send();
    try loop.close_handle(&a.handle);
    const wakes_at_close = loop.backend.wake_count;
    try std.testing.expectError(error.Closing, a.send());
    try std.testing.expectEqual(wakes_at_close, loop.backend.wake_count);
    try std.testing.expectError(error.Closing, loop.async_start(&a));
    try std.testing.expectError(error.Closing, loop.async_stop(&a));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);

    try std.testing.expectError(error.Closing, a.send());
    try std.testing.expectEqual(wakes_at_close, loop.backend.wake_count);
    try std.testing.expectError(error.InvalidArgument, loop.close_handle(&a.handle));
    try std.testing.expectError(error.InvalidArgument, loop.async_start(&a));
}

test "Async: callback close and stop mutations skip peer callbacks" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var first_probe: AsyncProbe = .{ .tracker = &tracker };
    var second_probe: AsyncProbe = .{ .tracker = &tracker };
    var first: Async = undefined;
    var second: Async = undefined;
    try init_async(&loop, &first, &first_probe);
    try init_async(&loop, &second, &second_probe);
    first_probe.close_peer = &second;
    try first.send();
    try second.send();
    try std.testing.expectEqual(@as(u32, 2), loop.backend.wake_count);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), second_probe.close_calls);
    try std.testing.expect(first_probe.loop_error == null);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try loop.close_handle(&first.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), first_probe.close_calls);
}

test "Async: close waits for an in-flight sender before the close callback" {
    var clock: support.Clock = .{};
    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    const backend: support.GatedWakeBackend = .{
        .wake_entered = &entered,
        .wake_release = &release,
        .wake_io = io,
    };
    var loop: GatedLoop = undefined;
    const StopHook = struct {
        loop: *GatedLoop,

        fn hook(context: ?*anyopaque, phase: Phase) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (phase == .check) self.loop.stop();
        }
    };
    var stop_hook: StopHook = .{ .loop = &loop };
    try loop.init_in_place_with_backend(gpa, &clock, backend, .{
        .phase_hook = StopHook.hook,
        .phase_hook_context = &stop_hook,
    });
    defer loop.deinit(gpa);

    var probe: AsyncProbe = .{};
    var a: Async = undefined;
    a.init_in_place(AsyncProbe.callback, AsyncProbe.close, &probe);
    try loop.register_handle(&a.handle, false);
    try loop.async_start(&a);

    var attempt: support.AsyncSendAttempt = .{ .target = &a };
    const thread = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&attempt});
    var joined = false;
    defer {
        release.open();
        if (!joined) thread.join();
    }

    try std.testing.expect(entered.wait(io, watchdog_timeout_ns));
    try loop.close_handle(&a.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, null), loop.backend.inner.last_timeout_ns);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.inner.polls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());

    release.open();
    thread.join();
    joined = true;
    try attempt.expect_ok();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

fn PollTrackerType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        current: u8 = 255,
        poll_gate: ?*support.FutexGate = null,
        loop: ?*Loop = null,
        watchdog: ?*support.Watchdog = null,

        pub fn hook(context: ?*anyopaque, phase: Phase) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.current = @backingInt(phase);
            if (self.watchdog) |watchdog| {
                if (watchdog.is_fired()) {
                    if (self.loop) |target| target.stop();
                    return;
                }
            }
            if (phase == .poll) {
                if (self.poll_gate) |gate| gate.open(io);
            }
        }
    };
}

const LiveAsyncProbe = struct {
    current_phase: *const u8,
    loop_thread: std.Thread.Id,
    stop_context: ?*anyopaque = null,
    stop_fn: ?*const fn (?*anyopaque) void = null,
    calls: std.atomic.Value(usize) = .init(0),
    phase: u8 = 255,
    callback_thread: ?std.Thread.Id = null,

    fn callback(a: *Async) void {
        const self: *LiveAsyncProbe = @ptrCast(@alignCast(a.userdata.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        self.phase = self.current_phase.*;
        self.callback_thread = std.Thread.getCurrentId();
        if (self.stop_fn) |stop_fn| stop_fn(self.stop_context);
    }
};

const SendAfterPoll = struct {
    target: *Async,
    gate: *support.FutexGate,
    observed: std.atomic.Value(bool) = .init(false),
    error_value: ?tempus.Error = null,

    fn run(self: *SendAfterPoll) void {
        const opened = self.gate.wait(io, watchdog_timeout_ns);
        self.observed.store(opened, .release);
        if (opened) self.target.send() catch |err| {
            self.error_value = err;
        };
    }
};

fn live_async_case(
    comptime Loop: type,
    loop: *Loop,
    tracker: *PollTrackerType(Loop),
    target_loop: *anyopaque,
) !void {
    var poll_gate: support.FutexGate = .{};
    tracker.poll_gate = &poll_gate;
    tracker.loop = loop;

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, target_loop, struct {
        fn wake(ctx: ?*anyopaque) void {
            const target: *Loop = @ptrCast(@alignCast(ctx.?));
            target.wake();
        }
    }.wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    var probe: LiveAsyncProbe = .{
        .current_phase = &tracker.current,
        .loop_thread = std.Thread.getCurrentId(),
        .stop_context = target_loop,
        .stop_fn = struct {
            fn stop(ctx: ?*anyopaque) void {
                const target: *Loop = @ptrCast(@alignCast(ctx.?));
                target.stop();
            }
        }.stop,
    };
    var a: Async = undefined;
    a.init_in_place(LiveAsyncProbe.callback, struct {
        fn close(_: *Handle) void {}
    }.close, &probe);
    try loop.register_handle(&a.handle, false);
    try loop.async_start(&a);

    var sender: SendAfterPoll = .{ .target = &a, .gate = &poll_gate };
    const helper = try std.Thread.spawn(.{}, SendAfterPoll.run, .{&sender});
    var joined = false;
    defer if (!joined) helper.join();

    try loop.run(io);
    helper.join();
    joined = true;
    watchdog.stop(io);
    tracker.watchdog = null;
    tracker.poll_gate = null;
    try std.testing.expect(sender.observed.load(.acquire));
    try std.testing.expect(sender.error_value == null);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expectEqual(@as(usize, 1), probe.calls.load(.acquire));
    const callback_thread = probe.callback_thread orelse return error.MissingCallbackThread;
    try std.testing.expectEqual(probe.loop_thread, callback_thread);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.phase);
    try loop.close_handle(&a.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

fn run_linux_async(comptime preference: tempus.LinuxBackendPreference) !void {
    const Loop = if (Platform.is_linux) tempus.LinuxLoop else void;
    var tracker: PollTrackerType(Loop) = .{};
    var loop: Loop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        Platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{ .phase_hook = @TypeOf(tracker).hook, .phase_hook_context = &tracker },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    try live_async_case(Loop, &loop, &tracker, &loop);
}

fn run_kqueue_async() !void {
    const Loop = tempus.KqueueLoop;
    var tracker: PollTrackerType(Loop) = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, Platform.posix.MonotonicClock{}, .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    try live_async_case(Loop, &loop, &tracker, &loop);
}

fn run_windows_async() !void {
    const Loop = tempus.WindowsLoop;
    var tracker: PollTrackerType(Loop) = .{};
    var loop: Loop = undefined;
    const clock = try Platform.windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    try live_async_case(Loop, &loop, &tracker, &loop);
}

test "Async live: linux epoll send wakes blocking poll and defers callback" {
    if (comptime Platform.is_linux) try run_linux_async(.force_epoll);
}

test "Async live: linux io_uring send wakes blocking poll and defers callback" {
    if (comptime Platform.is_linux) try run_linux_async(.force_io_uring);
}

test "Async live: kqueue send wakes blocking poll and defers callback" {
    if (comptime Platform.is_kqueue) try run_kqueue_async();
}

test "Async live: windows IOCP send wakes blocking poll and defers callback" {
    if (comptime Platform.is_windows) try run_windows_async();
}
