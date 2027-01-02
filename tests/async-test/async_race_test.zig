const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Async = tempus.Async;
const async_mod = tempus.async;
const Handle = tempus.Handle;
const Phase = tempus.LoopPhase;
const BlockingLoop = tempus.LoopType(support.BlockingWakeBackend, *support.Clock);
const GatedLoop = tempus.LoopType(support.GatedWakeBackend, *support.Clock);
const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);

const io = std.testing.io;
const gpa = std.testing.allocator;
const gate_timeout_ns: u64 = 2 * std.time.ns_per_s;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

const Progress = struct {
    total: usize = 0,
    stop_at: usize = 0,
    stop_context: ?*anyopaque = null,
    stop_fn: ?*const fn (?*anyopaque) void = null,

    fn note(self: *Progress) void {
        self.total += 1;
        if (self.total >= self.stop_at) {
            if (self.stop_fn) |stop_fn| stop_fn(self.stop_context);
        }
    }
};

const RaceProbe = struct {
    calls: usize = 0,
    close_calls: usize = 0,
    close_phase: u8 = 255,
    progress: ?*Progress = null,
    close_gate: ?*support.FutexGate = null,
    current_phase: ?*const u8 = null,

    fn callback(a: *Async) void {
        const self: *RaceProbe = @ptrCast(@alignCast(a.userdata.?));
        self.calls += 1;
        if (self.progress) |progress| progress.note();
    }

    fn close(h: *Handle) void {
        const self: *RaceProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.close_gate) |gate| gate.open(io);
    }
};

fn stop_blocking_loop(context: ?*anyopaque) void {
    const loop: *BlockingLoop = @ptrCast(@alignCast(context.?));
    loop.stop();
}

fn wake_blocking_loop(context: ?*anyopaque) void {
    const loop: *BlockingLoop = @ptrCast(@alignCast(context.?));
    loop.wake();
}

const BlockingWatchdogHook = struct {
    loop: *BlockingLoop,
    watchdog: ?*support.Watchdog = null,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        _ = phase;
        const self: *BlockingWatchdogHook = @ptrCast(@alignCast(context.?));
        if (self.watchdog) |watchdog| {
            if (watchdog.is_fired()) self.loop.stop();
        }
    }
};

test "Async: blocking run delivers async backlog without sleeping" {
    var clock: support.Clock = .{};
    var loop: BlockingLoop = undefined;
    var hook: BlockingWatchdogHook = undefined;
    hook = .{ .loop = &loop };
    try loop.init_in_place_with_backend(gpa, &clock, .{ .io = io }, .{
        .async_batch_max = 1,
        .phase_hook = BlockingWatchdogHook.hook,
        .phase_hook_context = &hook,
    });
    defer loop.deinit(gpa);

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, wake_blocking_loop);
    defer watchdog.stop(io);
    hook.watchdog = &watchdog;

    var progress: Progress = .{
        .stop_at = 2,
        .stop_context = &loop,
        .stop_fn = stop_blocking_loop,
    };
    var probes: [2]RaceProbe = @splat(.{ .progress = &progress });
    var handles: [2]Async = undefined;
    for (&handles, &probes) |*a, *probe| {
        try loop.async_init(a, RaceProbe.callback, RaceProbe.close, probe);
    }
    try handles[0].send();
    try handles[1].send();
    try loop.run(io);
    watchdog.stop(io);
    hook.watchdog = null;
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expectEqual(@as(usize, 2), progress.total);
    try std.testing.expectEqual(@as(usize, 1), probes[0].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[1].calls);
    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
}

test "Async: stop rejects in-flight sender and close still drains it" {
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

    var probe: RaceProbe = .{};
    var a: Async = undefined;
    try loop.async_init(&a, RaceProbe.callback, RaceProbe.close, &probe);
    var attempt: support.AsyncSendAttempt = .{ .target = &a };
    const thread = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&attempt});
    var joined = false;
    defer {
        release.open();
        if (!joined) thread.join();
    }
    try std.testing.expect(entered.wait(io, gate_timeout_ns));
    try std.testing.expectError(error.Busy, loop.async_stop(&a));
    try std.testing.expectEqual(tempus.AsyncState.active, a.state());
    try std.testing.expect(loop.alive());
    try std.testing.expect(a.is_pending());

    try loop.close_handle(&a.handle);
    try loop.run_now(io);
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

const PollGates = struct {
    loop: *BlockingLoop,
    watchdog: ?*support.Watchdog = null,
    poll_count: u32 = 0,
    poll1: support.FutexGate = .{},
    poll2: support.FutexGate = .{},
    poll3: support.FutexGate = .{},

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PollGates = @ptrCast(@alignCast(context.?));
        if (self.watchdog) |watchdog| {
            if (watchdog.is_fired()) {
                self.loop.stop();
                return;
            }
        }
        if (phase != .poll) return;
        self.poll_count += 1;
        switch (self.poll_count) {
            1 => self.poll1.open(io),
            2 => self.poll2.open(io),
            3 => self.poll3.open(io),
            else => {},
        }
    }
};

const CloseWakeRace = struct {
    backend: *support.BlockingWakeBackend,
    entered: *support.FutexGate,
    release: *support.FutexGate,
    gates: *PollGates,
    calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn wake(context: ?*anyopaque) void {
        const self: *CloseWakeRace = @ptrCast(@alignCast(context.?));
        const call = self.calls.fetchAdd(1, .acq_rel) + 1;
        if (call == 1) {
            self.backend.wake();
            self.entered.open(io);
            _ = self.release.wait(io, gate_timeout_ns);
            return;
        }
        self.backend.wake();
        _ = self.gates.poll3.wait(io, gate_timeout_ns);
    }
};

const LoopRunner = struct {
    loop: *BlockingLoop,
    error_value: ?tempus.Error = null,

    fn run(self: *LoopRunner) void {
        self.error_value = null;
        self.loop.run(io) catch |err| {
            self.error_value = err;
        };
    }
};

test "Async: blocking close drain wakes after final sender decrement" {
    var clock: support.Clock = .{};
    var loop: BlockingLoop = undefined;
    var gates: PollGates = undefined;
    gates = .{ .loop = &loop };
    try loop.init_in_place_with_backend(gpa, &clock, .{ .io = io }, .{
        .phase_hook = PollGates.hook,
        .phase_hook_context = &gates,
    });
    defer loop.deinit(gpa);

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, wake_blocking_loop);
    defer watchdog.stop(io);
    gates.watchdog = &watchdog;

    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var close_gate: support.FutexGate = .{};
    var wake_race: CloseWakeRace = .{
        .backend = &loop.backend,
        .entered = &entered,
        .release = &release,
        .gates = &gates,
    };
    var probe: RaceProbe = .{ .close_gate = &close_gate };
    var a: Async = undefined;
    try loop.async_init(&a, RaceProbe.callback, RaceProbe.close, &probe);
    a.wake_fn = CloseWakeRace.wake;
    a.wake_context = &wake_race;

    var sender_attempt: support.AsyncSendAttempt = .{ .target = &a };
    const sender = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&sender_attempt});
    var sender_joined = false;
    defer if (!sender_joined) {
        release.open(io);
        sender.join();
    };
    try std.testing.expect(entered.wait(io, gate_timeout_ns));
    try loop.close_handle(&a.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    var runner: LoopRunner = .{ .loop = &loop };
    const loop_thread = try std.Thread.spawn(.{}, LoopRunner.run, .{&runner});
    var loop_joined = false;
    defer {
        if (!loop_joined) {
            release.open(io);
            loop.wake();
            loop_thread.join();
        }
    }
    const reached_poll2 = gates.poll2.wait(io, gate_timeout_ns);
    release.open(io);
    const closed = close_gate.wait(io, gate_timeout_ns);
    if (!closed) loop.wake();
    sender.join();
    sender_joined = true;
    try sender_attempt.expect_ok();
    loop_thread.join();
    loop_joined = true;
    watchdog.stop(io);
    gates.watchdog = null;
    try std.testing.expect(reached_poll2);
    try std.testing.expect(closed);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(runner.error_value == null);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

const SendWorker = struct {
    target: *Async,
    start: *support.FutexGate,
    errors: *std.atomic.Value(u32),
    iterations: usize,

    fn run(self: *SendWorker) void {
        if (!self.start.wait(io, gate_timeout_ns)) {
            _ = self.errors.fetchAdd(1, .acq_rel);
            return;
        }
        var count: usize = 0;
        while (count < self.iterations) : (count += 1) {
            self.target.send() catch {
                _ = self.errors.fetchAdd(1, .acq_rel);
            };
        }
    }
};

test "Async: fixed-gate concurrent sends never drop accepted notifications" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var probe: RaceProbe = .{};
    var a: Async = undefined;
    try loop.async_init(&a, RaceProbe.callback, RaceProbe.close, &probe);
    var start: support.FutexGate = .{};
    var errors = std.atomic.Value(u32).init(0);
    var workers: [4]SendWorker = undefined;
    for (&workers) |*worker| {
        worker.* = .{
            .target = &a,
            .start = &start,
            .errors = &errors,
            .iterations = 512,
        };
    }
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, SendWorker.run, .{&workers[spawned]});
    }
    start.open(io);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    try std.testing.expectEqual(@as(u32, 0), errors.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), a.sender_count());
    try std.testing.expect(a.is_pending());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.wake_count);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&a.handle);
    try loop.run_now(io);
}

fn noop_wake(_: ?*anyopaque) void {}

test "Async: abort transitions restore lifecycle state" {
    var a: Async = undefined;
    a.init_in_place(RaceProbe.callback, RaceProbe.close, null);
    try a.activate(noop_wake, null);
    try std.testing.expectEqual(tempus.AsyncState.active, a.state());
    a.abort_start();
    try std.testing.expectEqual(tempus.AsyncState.idle, a.state());
    try a.activate(noop_wake, null);
    const close = try a.begin_close();
    try std.testing.expect(!close.had_senders);
    try std.testing.expectEqual(tempus.AsyncState.closing, a.state());
    a.abort_close(close.previous);
    try std.testing.expectEqual(tempus.AsyncState.active, a.state());
}

const CloseWorker = struct {
    target: *Async,
    start: *support.FutexGate,
    errors: *std.atomic.Value(u32),

    fn run(self: *CloseWorker) void {
        if (!self.start.wait(io, gate_timeout_ns)) {
            _ = self.errors.fetchAdd(1, .acq_rel);
            return;
        }
        var count: usize = 0;
        while (count < 512) : (count += 1) {
            self.target.send() catch |err| switch (err) {
                error.Closing => return,
                error.Busy => continue,
                else => {
                    _ = self.errors.fetchAdd(1, .acq_rel);
                    return;
                },
            };
        }
    }
};

test "Async: fixed-gate send close contention linearizes safely" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var probe: RaceProbe = .{};
    var a: Async = undefined;
    try loop.async_init(&a, RaceProbe.callback, RaceProbe.close, &probe);
    var start: support.FutexGate = .{};
    var errors = std.atomic.Value(u32).init(0);
    var workers: [4]CloseWorker = undefined;
    for (&workers) |*worker| {
        worker.* = .{ .target = &a, .start = &start, .errors = &errors };
    }
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, CloseWorker.run, .{&workers[spawned]});
    }
    start.open(io);
    try loop.close_handle(&a.handle);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    try std.testing.expectEqual(@as(u32, 0), errors.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), a.sender_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(tempus.AsyncState.closed, a.state());
    try std.testing.expect(!loop.alive());
}

const PeerAbortProbe = struct {
    calls: usize = 0,
    close_calls: usize = 0,
    target: ?*Async = null,
    aborted: bool = false,

    fn callback(a: *Async) void {
        const self: *PeerAbortProbe = @ptrCast(@alignCast(a.userdata.?));
        self.calls += 1;
        if (self.target) |target| {
            target.abort_start();
            self.aborted = true;
        }
    }

    fn close(h: *Handle) void {
        const self: *PeerAbortProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Async: snapshot rechecks lifecycle state before peer callback" {
    var clock: support.Clock = .{};
    var loop: GatedLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, .{}, .{});
    defer loop.deinit(gpa);

    var probe_a: PeerAbortProbe = .{};
    var probe_b: PeerAbortProbe = .{};
    var a: Async = undefined;
    var b: Async = undefined;
    try loop.async_init(&a, PeerAbortProbe.callback, PeerAbortProbe.close, &probe_a);
    try loop.async_init(&b, PeerAbortProbe.callback, PeerAbortProbe.close, &probe_b);
    try a.send();
    try std.testing.expect(a.is_pending());

    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    loop.backend.wake_entered = &entered;
    loop.backend.wake_release = &release;
    loop.backend.wake_io = io;
    var attempt: support.AsyncSendAttempt = .{ .target = &b };
    const thread = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&attempt});
    var joined = false;
    defer {
        release.open();
        if (!joined) thread.join();
    }
    try std.testing.expect(entered.wait(io, gate_timeout_ns));
    try std.testing.expect(b.is_pending());
    try std.testing.expectEqual(@as(u32, 1), b.sender_count());

    probe_a.target = &b;
    try loop.run_now(io);
    try std.testing.expect(probe_a.aborted);
    try std.testing.expectEqual(@as(usize, 1), probe_a.calls);
    try std.testing.expectEqual(@as(usize, 0), probe_b.calls);
    try std.testing.expectEqual(tempus.AsyncState.stopping, b.state());
    try std.testing.expect(b.is_pending());
    try std.testing.expectEqual(tempus.HandleState.active, loop.handle_hot[b.handle.slot.index].get_state());

    release.open();
    thread.join();
    joined = true;
    try attempt.expect_ok();
    try std.testing.expectEqual(tempus.AsyncState.idle, b.state());
    try std.testing.expect(!b.is_pending());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe_b.calls);

    try loop.close_handle(&a.handle);
    try loop.close_handle(&b.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe_a.close_calls);
    try std.testing.expectEqual(@as(usize, 1), probe_b.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Async: snapshot exposes one atomic close-progress view" {
    var a: Async = undefined;
    a.init_in_place(RaceProbe.callback, RaceProbe.close, null);
    const closing_base: u32 = @as(u32, @backingInt(tempus.AsyncState.closing)) << async_mod.state_shift;
    a.state_word.store(closing_base | async_mod.finishing_bit | 1, .release);
    const finishing = a.snapshot();
    try std.testing.expectEqual(tempus.AsyncState.closing, finishing.state);
    try std.testing.expectEqual(@as(u32, 1), finishing.senders);
    try std.testing.expect(finishing.finishing);
    try std.testing.expect(finishing.close_progress());
    try std.testing.expect(!finishing.close_ready());

    a.state_word.store(closing_base, .release);
    const ready = a.snapshot();
    try std.testing.expectEqual(tempus.AsyncState.closing, ready.state);
    try std.testing.expectEqual(@as(u32, 0), ready.senders);
    try std.testing.expect(!ready.finishing);
    try std.testing.expect(ready.close_progress());
    try std.testing.expect(ready.close_ready());

    a.state_word.store(0, .release);
    const idle = a.snapshot();
    try std.testing.expectEqual(tempus.AsyncState.idle, idle.state);
    try std.testing.expect(!idle.close_progress());
    try std.testing.expect(!idle.close_ready());
}
