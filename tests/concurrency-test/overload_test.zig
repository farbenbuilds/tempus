const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const gpa = std.testing.allocator;
const testing_io = std.testing.io;
const expect = std.testing.expect;
const Work = tempus.Work;
const WorkState = tempus.WorkState;
const Handle = tempus.Handle;
const Phase = tempus.loop.Phase;
const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Executor = tempus.ExecutorType(Loop);
const wait_timeout_ns: u64 = 5 * std.time.ns_per_s;
const wait_sleep_ns: u64 = std.time.ns_per_ms;
const wait_yield_attempts: usize = 8;
const gate_timeout_ns: u64 = 2 * std.time.ns_per_s;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

fn wake_loop(context: ?*anyopaque) void {
    const loop: *Loop = @ptrCast(@alignCast(context.?));
    loop.wake();
}

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*PhaseTracker = null,
    result: tempus.Result = .{ .progress = .{ .amount = 0 } },
    entered: ?*support.FutexGate = null,
    release: ?*support.FutexGate = null,
    work_calls: std.atomic.Value(usize) = .init(0),
    callback_calls: std.atomic.Value(usize) = .init(0),
    callback_state: WorkState = .idle,
    callback_canceled: bool = false,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,

    fn perform(work: *Work) tempus.Result {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.work_calls.fetchAdd(1, .acq_rel);
        if (self.entered) |gate| gate.open(testing_io);
        if (self.release) |gate| {
            const opened = gate.wait(testing_io, gate_timeout_ns + 3 * std.time.ns_per_s);
            std.debug.assert(opened);
        }
        return self.result;
    }

    fn completed(work: *Work) void {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.callback_calls.fetchAdd(1, .acq_rel);
        self.callback_state = work.state();
        self.callback_canceled = work.is_canceled();
        self.callback_progress = work.progress();
        self.callback_failure = work.failure();
        if (self.tracker) |tracker| self.callback_phase = tracker.current;
    }
};

const CloseProbe = struct {
    close_calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = tracker,
    });
}

fn init_work(work: *Work, probe: *Probe) void {
    work.init_in_place(Probe.perform, Probe.completed, probe);
}

fn wait_deadline_ns(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(wait_timeout_ns));
}

fn wait_expired(io: std.Io, deadline_ns: i96) bool {
    return std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns;
}

fn wait_pause(io: std.Io, attempt: usize) void {
    if (attempt < wait_yield_attempts) {
        support.yield_quiet();
        return;
    }
    const duration = std.Io.Duration.fromNanoseconds(@intCast(wait_sleep_ns));
    io.sleep(duration, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

fn wait_callbacks(
    loop: *Loop,
    io: std.Io,
    calls: *const std.atomic.Value(usize),
    expected: usize,
) !void {
    const deadline_ns = wait_deadline_ns(io);
    var attempt: usize = 0;
    // Bounded by the monotonic deadline check below.
    while (true) : (attempt += 1) {
        try loop.run_now(io);
        if (calls.load(.acquire) >= expected) return;
        if (wait_expired(io, deadline_ns)) return error.CallbackTimeout;
        wait_pause(io, attempt);
    }
}

test "Concurrency overload: std.Io limit rejects before acceptance and retries after drain" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, &loop, wake_loop);
    defer watchdog.stop(testing_io);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var p1: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 11 } },
        .entered = &entered,
        .release = &release,
    };
    var p2: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 22 } },
    };
    var w1: Work = undefined;
    init_work(&w1, &p1);
    var close_probe: CloseProbe = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, CloseProbe.close, &close_probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);
    var w2: Work = undefined;
    w2.init_in_place_on_handle(&h, Probe.perform, Probe.completed, &p2);
    const w2_generation = w2.request.hot.generation;
    const w2_sequence = w2.request.hot.sequence;
    try exec.submit(&w1);
    try expect(entered.wait(testing_io, gate_timeout_ns));
    try std.testing.expectEqual(@as(usize, 1), p1.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&w2));
    try std.testing.expectEqual(@as(usize, 0), p2.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
    try std.testing.expectEqual(w2_sequence, w2.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), p1.callback_calls.load(.acquire));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    release.open(testing_io);
    try wait_callbacks(&loop, io, &p1.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), p1.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 11 }), p1.callback_progress);
    try std.testing.expectEqual(WorkState.idle, w1.state());
    var submitted = false;
    const retry_deadline_ns = wait_deadline_ns(io);
    var attempt: usize = 0;
    // Bounded by the retry deadline check below.
    while (!submitted) : (attempt += 1) {
        exec.submit(&w2) catch |err| {
            try std.testing.expectEqual(error.ConcurrencyUnavailable, err);
            try std.testing.expectEqual(WorkState.idle, w2.state());
            try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
            try std.testing.expectEqual(w2_sequence, w2.request.hot.sequence);
            try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
            try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
            if (wait_expired(io, retry_deadline_ns)) return error.SubmitTimeout;
            wait_pause(io, attempt);
            continue;
        };
        submitted = true;
    }
    try expect(submitted);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try wait_callbacks(&loop, io, &p2.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), p2.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 22 }), p2.callback_progress);
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation + 1, w2.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), close_probe.close_calls);
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
}

test "Concurrency overload: tempus admission bound rejects excess work and retries after drain" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .unlimited });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, &loop, wake_loop);
    defer watchdog.stop(testing_io);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var p1: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 31 } },
        .entered = &entered,
        .release = &release,
    };
    var p2: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 32 } },
    };
    var w1: Work = undefined;
    var w2: Work = undefined;
    init_work(&w1, &p1);
    init_work(&w2, &p2);
    const w2_generation = w2.request.hot.generation;
    const w2_sequence = w2.request.hot.sequence;
    try exec.submit(&w1);
    try expect(entered.wait(testing_io, gate_timeout_ns));
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    const wakes_before = loop.backend.wake_count;
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&w2));
    try std.testing.expectEqual(@as(usize, 0), p2.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
    try std.testing.expectEqual(w2_sequence, w2.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try std.testing.expectEqual(wakes_before, loop.backend.wake_count);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    release.open(testing_io);
    try wait_callbacks(&loop, io, &p1.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), p1.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 31 }), p1.callback_progress);
    try std.testing.expectEqual(WorkState.idle, w1.state());
    var submitted = false;
    const retry_deadline_ns = wait_deadline_ns(io);
    var attempt: usize = 0;
    // Bounded by the retry deadline check below.
    while (!submitted) : (attempt += 1) {
        exec.submit(&w2) catch |err| {
            try std.testing.expectEqual(error.ConcurrencyUnavailable, err);
            try std.testing.expectEqual(WorkState.idle, w2.state());
            try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
            try std.testing.expectEqual(w2_sequence, w2.request.hot.sequence);
            try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
            if (wait_expired(io, retry_deadline_ns)) return error.SubmitTimeout;
            wait_pause(io, attempt);
            continue;
        };
        submitted = true;
    }
    try expect(submitted);
    try wait_callbacks(&loop, io, &p2.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), p2.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 32 }), p2.callback_progress);
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation + 1, w2.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
}

test "Concurrency overload: deferred single-thread limit rejects rolls back and retries after run_next" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = support.DeferredIo.init(gpa, testing_io, .{ .concurrent_limit = 1 });
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    var p1: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 41 } },
    };
    var p2: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 42 } },
    };
    var w1: Work = undefined;
    var w2: Work = undefined;
    init_work(&w1, &p1);
    init_work(&w2, &p2);
    const w2_generation = w2.request.hot.generation;
    const w2_sequence = w2.request.hot.sequence;
    try exec.submit(&w1);
    try std.testing.expectEqual(WorkState.queued, w1.state());
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(usize, 0), p1.work_calls.load(.acquire));
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&w2));
    try std.testing.expectEqual(@as(usize, 0), p2.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
    try std.testing.expectEqual(w2_sequence, w2.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try expect(deferred.run_next());
    try std.testing.expectEqual(@as(usize, 1), p1.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.completing, w1.state());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try expect(!loop.completions.is_empty(io));
    try exec.submit(&w2);
    try std.testing.expectEqual(WorkState.queued, w2.state());
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 2), exec.slot_generation(0));
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(1));
    try expect(deferred.run_next());
    try std.testing.expectEqual(@as(usize, 1), p2.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.completing, w2.state());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), p2.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 41 }), p1.callback_progress);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 42 }), p2.callback_progress);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), p1.callback_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), p2.callback_phase);
    try std.testing.expectEqual(WorkState.idle, w1.state());
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
}

const burst_len = 24;
const burst_workers = 4;

const BurstOutcome = struct {
    outcomes: [burst_len]u8 = @splat(0),
    callbacks: usize = 0,
    work_calls: usize = 0,
};

fn run_burst_tick(
    deferred: *support.DeferredIo,
    loop: *Loop,
    io: std.Io,
    rand: std.Random,
) !u8 {
    if (rand.uintLessThan(u8, 2) == 0) {
        return if (deferred.run_next()) 'R' else 'r';
    }
    try loop.run_now(io);
    return 'N';
}

fn submit_code(err: tempus.Error) u8 {
    return switch (err) {
        error.ConcurrencyUnavailable => 'C',
        error.Busy => 'B',
        error.Closing => 'X',
        else => 'E',
    };
}

fn run_burst(seed: u64) !BurstOutcome {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = support.DeferredIo.init(gpa, testing_io, .{ .concurrent_limit = 2 });
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 4 });
    var probes: [burst_workers]Probe = undefined;
    var works: [burst_workers]Work = undefined;
    for (&probes, &works, 0..) |*probe, *work, index| {
        probe.* = .{
            .tracker = &tracker,
            .result = .{ .progress = .{ .amount = @intCast(index + 1) } },
        };
        work.init_in_place(Probe.perform, Probe.completed, probe);
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var outcome: BurstOutcome = .{};
    for (&outcome.outcomes) |*slot| {
        const action = rand.uintLessThan(u8, 4);
        switch (action) {
            0, 1 => {
                const index = rand.uintLessThan(usize, burst_workers);
                if (exec.submit(&works[index])) |_| {
                    slot.* = 'A';
                } else |err| {
                    slot.* = submit_code(err);
                }
            },
            2 => {
                const index = rand.uintLessThan(usize, burst_workers);
                slot.* = switch (exec.cancel_work(&works[index])) {
                    .accepted => 'a',
                    .busy => 'b',
                    .already_completed => 'c',
                    .not_submitted => 'n',
                    .none => '0',
                };
            },
            3 => slot.* = try run_burst_tick(&deferred, &loop, io, rand),
            else => unreachable,
        }
    }
    var drain_attempts: usize = 0;
    while (drain_attempts < 16) : (drain_attempts += 1) {
        if (!deferred.run_next()) break;
    }
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    for (&probes, &works) |*probe, *work| {
        try std.testing.expectEqual(WorkState.idle, work.state());
        outcome.callbacks += probe.callback_calls.load(.acquire);
        outcome.work_calls += probe.work_calls.load(.acquire);
    }
    var accepted: usize = 0;
    for (outcome.outcomes) |code| {
        if (code == 'A') accepted += 1;
    }
    try std.testing.expectEqual(accepted, outcome.callbacks);
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
    return outcome;
}

test "Concurrency overload: fixed-seed burst replay produces identical outcome arrays" {
    const first = try run_burst(0x5eed_cafe);
    const second = try run_burst(0x5eed_cafe);
    try std.testing.expectEqualDeep(first, second);
    try expect(first.callbacks > 0);
    try expect(std.mem.indexOfScalar(u8, &first.outcomes, 'A') != null);
    try expect(std.mem.indexOfScalar(u8, &first.outcomes, 'C') != null);
}
