const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Timer = tempus.Timer;
const Idle = tempus.Idle;
const Prepare = tempus.Prepare;
const Check = tempus.Check;
const Poll = tempus.Poll;

const FakeLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);
const Platform = tempus.platform;

const Phase = tempus.LoopPhase;
const io = std.testing.io;
const gpa = std.testing.allocator;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const EventLog = struct {
    tracker: ?*PhaseTracker = null,
    order: [32]u8 = @splat(0),
    len: usize = 0,

    fn record(self: *EventLog, code: u8) void {
        std.debug.assert(self.len < self.order.len);
        self.order[self.len] = code;
        self.len += 1;
    }

    fn slice(self: *const EventLog) []const u8 {
        return self.order[0..self.len];
    }
};

const IdleProbe = struct {
    log: *EventLog,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,

    fn callback(w: *Idle) void {
        const self: *IdleProbe = @ptrCast(@alignCast(w.userdata.?));
        self.calls += 1;
        if (self.log.tracker) |tracker| self.phase = tracker.current;
        self.log.record('I');
    }

    fn close(h: *Handle) void {
        const self: *IdleProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.log.tracker) |tracker| self.close_phase = tracker.current;
        self.log.record('c');
    }
};

const PrepareProbe = struct {
    log: *EventLog,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,

    fn callback(w: *Prepare) void {
        const self: *PrepareProbe = @ptrCast(@alignCast(w.userdata.?));
        self.calls += 1;
        if (self.log.tracker) |tracker| self.phase = tracker.current;
        self.log.record('P');
    }

    fn close(h: *Handle) void {
        const self: *PrepareProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.log.tracker) |tracker| self.close_phase = tracker.current;
        self.log.record('c');
    }
};

const CheckProbe = struct {
    log: *EventLog,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,

    fn callback(w: *Check) void {
        const self: *CheckProbe = @ptrCast(@alignCast(w.userdata.?));
        self.calls += 1;
        if (self.log.tracker) |tracker| self.phase = tracker.current;
        self.log.record('C');
    }

    fn close(h: *Handle) void {
        const self: *CheckProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.log.tracker) |tracker| self.close_phase = tracker.current;
        self.log.record('c');
    }
};

const PollProbe = struct {
    log: *EventLog,
    loop: ?*FakeLoop = null,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,
    ready: tempus.Interest = .{},
    stop_self: bool = false,
    close_peer: ?*Poll = null,

    fn callback(p: *Poll) void {
        const self: *PollProbe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.ready = p.last_event.interest;
        if (self.log.tracker) |tracker| self.phase = tracker.current;
        self.log.record('R');
        if (self.close_peer) |peer| {
            self.close_peer = null;
            if (self.loop) |loop| loop.close_handle(&peer.handle) catch {}; // Best-effort: test asserts close effect.
        }
        if (self.stop_self) {
            if (self.loop) |loop| loop.poll_stop(p) catch {}; // Best-effort: test asserts stop effect.
        }
    }

    fn close(h: *Handle) void {
        const self: *PollProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.log.tracker) |tracker| self.close_phase = tracker.current;
        self.log.record('c');
    }
};

const TimerProbe = struct {
    loop: *FakeLoop,
    stop_target: ?*Timer = null,
    arm_target: ?*Timer = null,
    fired: usize = 0,
    close_calls: usize = 0,

    fn callback(t: *Timer) void {
        const self: *TimerProbe = @ptrCast(@alignCast(t.userdata.?));
        self.fired += 1;
        if (self.stop_target) |target| {
            self.stop_target = null;
            self.loop.timer_stop(target) catch {}; // Best-effort: test asserts timer disarm state.
        }
        if (self.arm_target) |target| {
            self.arm_target = null;
            self.loop.timer_arm(target, 0, 0) catch {}; // Best-effort: test asserts timer arm state.
        }
    }

    fn close(h: *Handle) void {
        const self: *TimerProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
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

fn start_idle(loop: *FakeLoop, w: *Idle) !void {
    try loop.register_handle(&w.handle, false);
    try loop.idle_start(w);
}

fn start_prepare(loop: *FakeLoop, w: *Prepare) !void {
    try loop.register_handle(&w.handle, false);
    try loop.prepare_start(w);
}

fn start_check(loop: *FakeLoop, w: *Check) !void {
    try loop.register_handle(&w.handle, false);
    try loop.check_start(w);
}

fn close_watchers_fake(
    loop: *FakeLoop,
    idle: []Idle,
    prepare: []Prepare,
    check: []Check,
) !void {
    for (idle) |*w| if (w.handle.slot.is_valid()) try loop.close_handle(&w.handle);
    for (prepare) |*w| if (w.handle.slot.is_valid()) try loop.close_handle(&w.handle);
    for (check) |*w| if (w.handle.slot.is_valid()) try loop.close_handle(&w.handle);
    try loop.run_now(io);
}

test "Observers: idle, prepare, check, and poll callbacks run in their phases" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var log: EventLog = .{ .tracker = &tracker };
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var idle_probe: IdleProbe = .{ .log = &log };
    var idle: Idle = undefined;
    idle.init_in_place(IdleProbe.callback, IdleProbe.close, &idle_probe);
    try start_idle(&loop, &idle);

    var prepare_probe: PrepareProbe = .{ .log = &log };
    var prepare: Prepare = undefined;
    prepare.init_in_place(PrepareProbe.callback, PrepareProbe.close, &prepare_probe);
    try start_prepare(&loop, &prepare);

    var check_probe: CheckProbe = .{ .log = &log };
    var check: Check = undefined;
    check.init_in_place(CheckProbe.callback, CheckProbe.close, &check_probe);
    try start_check(&loop, &check);

    var poll_probe: PollProbe = .{ .log = &log, .loop = &loop, .stop_self = true };
    var poll: Poll = undefined;
    poll.init_in_place(PollProbe.callback, PollProbe.close, &poll_probe);
    try loop.register_handle(&poll.handle, false);
    try loop.poll_start(&poll, 7, .{ .readable = true });
    const token = loop.backend.token_for_fd(7).?;
    try loop.backend.inject(token, .{ .readable = true });

    try loop.run_now(io);
    try std.testing.expectEqualStrings("IPRC", log.slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.idle)), idle_probe.phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.prepare)), prepare_probe.phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.poll)), poll_probe.phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.check)), check_probe.phase);
    try std.testing.expect(poll_probe.ready.readable);

    try loop.close_handle(&poll.handle);
    try loop.close_handle(&idle.handle);
    try loop.close_handle(&prepare.handle);
    try loop.close_handle(&check.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), idle_probe.close_phase);
    try std.testing.expectEqual(@as(usize, 1), poll_probe.close_calls);
}

test "Observers: idle, prepare, and check budgets are bounded and fair" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var log: EventLog = .{ .tracker = &tracker };
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{
        .idle_batch_max = 2,
        .prepare_batch_max = 1,
        .check_batch_max = 1,
    });
    defer loop.deinit(gpa);

    var idle_probes: [3]IdleProbe = @splat(.{ .log = &log });
    var idles: [3]Idle = undefined;
    for (&idles, &idle_probes) |*w, *probe| {
        w.init_in_place(IdleProbe.callback, IdleProbe.close, probe);
        try start_idle(&loop, w);
    }

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), blk: {
        var count: usize = 0;
        for (idle_probes) |probe| count += probe.calls;
        break :blk count;
    });
    try loop.run_now(io);
    try loop.run_now(io);
    for (idle_probes) |probe| try std.testing.expect(probe.calls >= 1);

    var prepare_probes: [2]PrepareProbe = @splat(.{ .log = &log });
    var prepares: [2]Prepare = undefined;
    for (&prepares, &prepare_probes) |*w, *probe| {
        w.init_in_place(PrepareProbe.callback, PrepareProbe.close, probe);
        try start_prepare(&loop, w);
    }
    var check_probes: [2]CheckProbe = @splat(.{ .log = &log });
    var checks: [2]Check = undefined;
    for (&checks, &check_probes) |*w, *probe| {
        w.init_in_place(CheckProbe.callback, CheckProbe.close, probe);
        try start_check(&loop, w);
    }

    try loop.run_now(io);
    var prepare_total: usize = 0;
    for (prepare_probes) |probe| {
        try std.testing.expect(probe.calls <= 1);
        prepare_total += probe.calls;
    }
    try std.testing.expectEqual(@as(usize, 1), prepare_total);
    var check_total: usize = 0;
    for (check_probes) |probe| {
        try std.testing.expect(probe.calls <= 1);
        check_total += probe.calls;
    }
    try std.testing.expectEqual(@as(usize, 1), check_total);
    try loop.run_now(io);
    for (prepare_probes) |probe| try std.testing.expect(probe.calls >= 1);
    for (check_probes) |probe| try std.testing.expect(probe.calls >= 1);

    try close_watchers_fake(&loop, &idles, &prepares, &checks);
}

test "Observers: start stop close lifecycle rejects closing and duplicate close" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var log: EventLog = .{ .tracker = &tracker };
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: IdleProbe = .{ .log = &log };
    var idle: Idle = undefined;
    idle.init_in_place(IdleProbe.callback, IdleProbe.close, &probe);
    try loop.register_handle(&idle.handle, false);
    try std.testing.expect(!loop.alive());
    try loop.idle_stop(&idle);
    try loop.idle_start(&idle);
    try std.testing.expect(loop.alive());
    try loop.idle_start(&idle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.idle_stop(&idle);
    try std.testing.expect(!loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    try loop.idle_start(&idle);
    try loop.close_handle(&idle.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectError(error.Closing, loop.idle_start(&idle));
    try std.testing.expectError(error.Closing, loop.idle_stop(&idle));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expectError(error.InvalidArgument, loop.close_handle(&idle.handle));
    try std.testing.expectError(error.InvalidArgument, loop.idle_start(&idle));
    try std.testing.expect(!idle.handle.slot.is_valid());
}

test "Observers: timer rearm order and callback mutation stay snapshot safe" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probes: [4]TimerProbe = undefined;
    var timers: [4]Timer = undefined;
    for (&timers, &probes) |*t, *probe| {
        probe.* = .{ .loop = &loop };
        t.init_in_place(TimerProbe.callback, TimerProbe.close, probe);
        try loop.register_handle(&t.handle, false);
    }
    probes[0].stop_target = &timers[1];
    probes[0].arm_target = &timers[3];
    try loop.timer_arm(&timers[0], 10, 0);
    try loop.timer_arm(&timers[1], 10, 0);
    try loop.timer_arm(&timers[2], 20, 0);
    try loop.timer_arm(&timers[3], 500, 0);
    try clock.set(100);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[0].fired);
    try std.testing.expectEqual(@as(usize, 0), probes[1].fired);
    try std.testing.expectEqual(@as(usize, 1), probes[2].fired);
    try std.testing.expectEqual(@as(usize, 0), probes[3].fired);
    try std.testing.expect(!timers[1].is_armed());
    try std.testing.expect(timers[3].is_armed());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[3].fired);
    try std.testing.expectEqual(@as(u64, 100), timers[3].deadline_ns);

    for (&timers) |*t| if (t.handle.slot.is_valid()) try loop.close_handle(&t.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Observers: poll registers only while started and ignores stale tokens" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var log: EventLog = .{ .tracker = &tracker };
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var probe: PollProbe = .{ .log = &log, .loop = &loop, .stop_self = true };
    var poll: Poll = undefined;
    poll.init_in_place(PollProbe.callback, PollProbe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.poll_start(&poll, 7, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const first_token = loop.backend.token_for_fd(7).?;
    try loop.poll_start(&poll, 7, .{ .readable = true, .writable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.update_calls);
    try loop.poll_stop(&poll);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.unregister_calls);
    try std.testing.expect(!loop.alive());

    try loop.poll_start(&poll, 7, .{ .writable = true });
    const second_token = loop.backend.token_for_fd(7).?;
    try std.testing.expect(first_token != second_token);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.backend.inject(first_token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.backend.inject(second_token, .{ .writable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.writable);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.poll)), probe.phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
}

test "Observers: poll callback close and stop mutations skip peer delivery" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var log: EventLog = .{ .tracker = &tracker };
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, &tracker, .{});
    defer loop.deinit(gpa);

    var first_probe: PollProbe = .{ .log = &log, .loop = &loop, .stop_self = true };
    var second_probe: PollProbe = .{ .log = &log, .loop = &loop };
    var first: Poll = undefined;
    var second: Poll = undefined;
    first.init_in_place(PollProbe.callback, PollProbe.close, &first_probe);
    second.init_in_place(PollProbe.callback, PollProbe.close, &second_probe);
    try loop.register_handle(&first.handle, false);
    try loop.register_handle(&second.handle, false);
    try loop.poll_start(&first, 9, .{ .readable = true });
    try loop.poll_start(&second, 10, .{ .readable = true });
    first_probe.close_peer = &second;
    const first_token = loop.backend.token_for_fd(9).?;
    const second_token = loop.backend.token_for_fd(10).?;
    try loop.backend.inject(first_token, .{ .readable = true });
    try loop.backend.inject(second_token, .{ .readable = true });

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), second_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expectEqualStrings("Rc", log.slice());
    try loop.close_handle(&first.handle);
    try loop.run_now(io);
    try std.testing.expectEqualStrings("Rcc", log.slice());
    try std.testing.expectEqual(@as(usize, 1), first_probe.close_calls);
    try std.testing.expect(!loop.alive());

    loop.backend.events[0] = .{ .token = second_token, .result_code = 0 };
    loop.backend.events[0].set_interest(.{ .readable = true });
    loop.backend.event_len = 1;
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
}

const LiveTracker = struct {
    current: u8 = 255,
    watchdog: ?*support.Watchdog = null,
    loop: ?*anyopaque = null,
    stop_fn: ?*const fn (?*anyopaque) void = null,
};

const LivePollProbe = struct {
    loop: *tempus.LinuxLoop,
    tracker: *const LiveTracker,
    phase: u8 = 255,
    close_phase: u8 = 255,
    calls: usize = 0,
    close_calls: usize = 0,

    fn callback(p: *Poll) void {
        const self: *LivePollProbe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.phase = self.tracker.current;
        self.loop.poll_stop(p) catch {}; // Best-effort: test asserts poll drain state.
        self.loop.close_handle(&p.handle) catch {}; // Best-effort: test asserts close callback and drain.
    }

    fn close(h: *Handle) void {
        const self: *LivePollProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.close_phase = self.tracker.current;
    }
};

fn live_tracker_hook(context: ?*anyopaque, phase: Phase) void {
    const self: *LiveTracker = @ptrCast(@alignCast(context.?));
    self.current = @backingInt(phase);
    if (self.watchdog) |watchdog| {
        if (watchdog.is_fired()) {
            if (self.stop_fn) |stop_fn| stop_fn(self.loop);
        }
    }
}

fn run_linux_poll(comptime preference: tempus.LinuxBackendPreference) !void {
    var tracker: LiveTracker = .{
        .current = 255,
        .stop_fn = struct {
            fn stop(ctx: ?*anyopaque) void {
                const target: *tempus.LinuxLoop = @ptrCast(@alignCast(ctx.?));
                target.stop();
            }
        }.stop,
    };
    var loop: tempus.LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        Platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{ .phase_hook = live_tracker_hook, .phase_hook_context = &tracker },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    tracker.loop = &loop;

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, 5 * std.time.ns_per_s, &loop, struct {
        fn wake(ctx: ?*anyopaque) void {
            const target: *tempus.LinuxLoop = @ptrCast(@alignCast(ctx.?));
            target.wake();
        }
    }.wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try Platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const written = try Platform.posix.Runtime.write_nonblocking(pair[1], "x");
    try std.testing.expectEqual(@as(usize, 1), written.progress);

    var probe: LivePollProbe = .{ .loop = &loop, .tracker = &tracker };
    var poll: Poll = undefined;
    poll.init_in_place(LivePollProbe.callback, LivePollProbe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.poll_start(&poll, pair[0], .{ .readable = true });
    try loop.run(io);
    watchdog.stop(io);
    tracker.watchdog = null;
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.poll)), probe.phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

test "Observers: observer handles keep the base handle at offset zero" {
    try std.testing.expect(@offsetOf(Idle, "handle") == 0);
    try std.testing.expect(@offsetOf(Prepare, "handle") == 0);
    try std.testing.expect(@offsetOf(Check, "handle") == 0);
    try std.testing.expect(@offsetOf(Poll, "handle") == 0);
}

test "Observers live: linux epoll poll readiness and close drain" {
    if (comptime Platform.is_linux) try run_linux_poll(.force_epoll);
}

test "Observers live: linux io_uring poll readiness and close drain" {
    if (comptime Platform.is_linux) try run_linux_poll(.force_io_uring);
}
