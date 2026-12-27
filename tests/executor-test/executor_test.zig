const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const executor_mod = tempus.executor;
const state = executor_mod.state_ops;
const Handle = tempus.Handle;
const Work = tempus.Work;
const WorkState = tempus.WorkState;
const WorkCancelOutcome = tempus.WorkCancelOutcome;
const Phase = tempus.loop.Phase;
const DeferredIo = support.DeferredIo;
const gpa = std.testing.allocator;
const testing_io = std.testing.io;
const expect = std.testing.expect;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Executor = tempus.ExecutorType(Loop);
const max_wait_attempts: usize = 200_000;
const max_worker_spin: usize = 20_000_000;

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
    loop_thread_id: ?std.Thread.Id = null,
    entered: ?*support.FutexGate = null,
    release_gate: ?*support.ManualGate = null,
    work_calls: std.atomic.Value(usize) = .init(0),
    callback_calls: std.atomic.Value(usize) = .init(0),
    callback_state: WorkState = .idle,
    callback_canceled: bool = false,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,
    worker_matches_loop: bool = false,
    callback_matches_loop: bool = false,
    order: [16]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *Probe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const Probe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn perform(work: *Work) tempus.Result {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.work_calls.fetchAdd(1, .acq_rel);
        if (self.loop_thread_id) |id| self.worker_matches_loop = std.Thread.getCurrentId() == id;
        if (self.entered) |gate| gate.open(testing_io);
        if (self.release_gate) |gate| {
            var attempts: usize = 0;
            while (!gate.is_open() and attempts < max_worker_spin) : (attempts += 1) {
                support.yield_quiet();
            }
            std.debug.assert(gate.is_open());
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
        if (self.loop_thread_id) |id| self.callback_matches_loop = std.Thread.getCurrentId() == id;
        self.record('W');
    }
};

const CloseProbe = struct {
    work_probe: ?*Probe = null,
    tracker: ?*PhaseTracker = null,
    close_calls: usize = 0,
    close_phase: u8 = 255,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
        if (self.work_probe) |probe| probe.record('C');
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    try loop.init_in_place(gpa, clock, .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = tracker });
}

fn init_executor(exec: *Executor, loop: *Loop, io: std.Io, limit: u32) !void {
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = limit });
}

fn init_work(work: *Work, probe: *Probe) void {
    work.init_in_place(Probe.perform, Probe.completed, probe);
}

fn wait_for_callbacks(loop: *Loop, io: std.Io, calls: *const std.atomic.Value(usize), expected: usize) !void {
    var attempts: usize = 0;
    while (attempts < max_wait_attempts) : (attempts += 1) {
        try loop.run_now(io);
        if (calls.load(.acquire) >= expected) return;
        support.yield_quiet();
    }
    return error.CallbackTimeout;
}

fn expect_canceled(probe: *const Probe, calls: usize) !void {
    try std.testing.expectEqual(calls, probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try expect(probe.callback_canceled);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try std.testing.expectEqualDeep(@as(?tempus.Failure, .{ .kind = error.Canceled }), probe.callback_failure);
    try expect(probe.callback_progress == null);
}

test "Executor: bounded slots reject without mutation and reuse advances generation" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 1);

    var p1: Probe = .{ .result = .{ .progress = .{ .amount = 101 } } };
    var p2: Probe = .{ .result = .{ .progress = .{ .amount = 202 } } };
    var w1: Work = undefined;
    var w2: Work = undefined;
    init_work(&w1, &p1);
    init_work(&w2, &p2);
    try exec.submit_async(&w1);
    try std.testing.expectEqual(WorkState.queued, w1.state());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());

    const gen_before = w2.request.hot.generation;
    const seq_before = w2.request.hot.sequence;
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit_async(&w2));
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(gen_before, w2.request.hot.generation);
    try std.testing.expectEqual(seq_before, w2.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());

    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try std.testing.expectEqual(WorkState.completing, w1.state());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try exec.submit_async(&w2);
    try std.testing.expectEqual(WorkState.queued, w2.state());
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 2), exec.slot_generation(0));
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), p2.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 101 }), p1.callback_progress);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 202 }), p2.callback_progress);
    try std.testing.expectEqual(WorkState.idle, w1.state());
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    exec.shutdown();
    exec.deinit(gpa);
}

test "Executor: std.Io backpressure rolls back submitted work and retries after release" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 2);

    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    var p1: Probe = .{
        .result = .{ .progress = .{ .amount = 11 } },
        .entered = &entered,
        .release_gate = &release,
    };
    var p2: Probe = .{ .result = .{ .progress = .{ .amount = 22 } } };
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

    try exec.submit(&w1);
    try expect(entered.wait(testing_io, 2 * std.time.ns_per_s));
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&w2));
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation, w2.request.hot.generation);
    try std.testing.expectEqual(@as(u64, 0), w2.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());

    release.open();
    try wait_for_callbacks(&loop, io, &p1.callback_calls, 1);
    var submitted = false;
    var attempts: usize = 0;
    while (attempts < max_wait_attempts and !submitted) : (attempts += 1) {
        exec.submit(&w2) catch |err| {
            try std.testing.expectEqual(error.ConcurrencyUnavailable, err);
            try std.testing.expectEqual(WorkState.idle, w2.state());
            try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
            support.yield_quiet();
            continue;
        };
        submitted = true;
    }
    try expect(submitted);
    try wait_for_callbacks(&loop, io, &p2.callback_calls, 1);
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(w2_generation + 1, w2.request.hot.generation);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 22 }), p2.callback_progress);

    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), close_probe.close_calls);
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
}

test "Executor: worker thread posts completion on loop thread and wakes the poller" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 1);
    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 37 } },
        .loop_thread_id = std.Thread.getCurrentId(),
    };
    var work: Work = undefined;
    init_work(&work, &probe);
    try exec.submit(&work);
    try wait_for_callbacks(&loop, io, &probe.callback_calls, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try expect(!probe.worker_matches_loop);
    try expect(probe.callback_matches_loop);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 37 }), probe.callback_progress);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try expect(loop.backend.wake_count >= 1);
    exec.deinit(gpa);
}

test "Executor: bound handle close drains work callback before phase eight close" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 1);
    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 8 } },
    };
    var close_probe: CloseProbe = .{ .work_probe = &probe, .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place(.stream, CloseProbe.close, &close_probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);
    var work: Work = undefined;
    work.init_in_place_on_handle(&h, Probe.perform, Probe.completed, &probe);
    try exec.submit(&work);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try loop.close_handle(&h);
    try std.testing.expectEqual(tempus.HandleState.closing, loop.handle_hot[h.slot.index].get_state());
    try std.testing.expectEqual(@as(usize, 0), close_probe.close_calls);

    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), close_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), close_probe.close_calls);
    try std.testing.expectEqualStrings("WC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), close_probe.close_phase);
    try expect(!h.slot.is_valid());
    try expect(!loop.alive());
    exec.shutdown();
    exec.deinit(gpa);
}

fn ShutdownObserver(comptime ExecutorType: type) type {
    return struct {
        exec: *ExecutorType,
        release: *support.ManualGate,
        observed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var attempts: usize = 0;
            while (attempts < max_wait_attempts) : (attempts += 1) {
                if (self.exec.lifecycle() == .shutting_down) {
                    self.observed.store(true, .release);
                    self.release.open();
                    return;
                }
                support.yield_quiet();
            }
            self.release.open();
        }
    };
}

test "Executor: shutdown drains active gated work, defers callback, and stops" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 1);
    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 55 } },
        .entered = &entered,
        .release_gate = &release,
    };
    var work: Work = undefined;
    init_work(&work, &probe);
    try exec.submit(&work);
    try expect(entered.wait(testing_io, 2 * std.time.ns_per_s));
    var observer: ShutdownObserver(Executor) = .{ .exec = &exec, .release = &release };
    const helper = try std.Thread.spawn(.{}, ShutdownObserver(Executor).run, .{&observer});
    exec.shutdown();
    helper.join();

    try expect(observer.observed.load(.acquire));
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.completing, work.state());
    var rejected: Work = undefined;
    var rejected_probe: Probe = .{};
    init_work(&rejected, &rejected_probe);
    try std.testing.expectError(error.Closing, exec.submit(&rejected));
    try std.testing.expectEqual(WorkState.idle, rejected.state());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 55 }), probe.callback_progress);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    exec.deinit(gpa);
}

test "Executor: shutdown drains queued DeferredIo work as canceled without running it" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 2);
    var p1: Probe = .{};
    var p2: Probe = .{};
    var w1: Work = undefined;
    var w2: Work = undefined;
    init_work(&w1, &p1);
    init_work(&w2, &p2);
    try exec.submit(&w1);
    try exec.submit(&w2);
    try std.testing.expectEqual(@as(u32, 2), exec.active_count());
    try std.testing.expectEqual(@as(usize, 2), deferred.pending_count());

    exec.shutdown();
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(usize, 0), p1.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), p2.callback_calls.load(.acquire));
    try std.testing.expectEqual(WorkState.completing, w1.state());
    try std.testing.expectEqual(WorkState.completing, w2.state());
    try std.testing.expectEqual(WorkCancelOutcome.accepted, w1.cancel_outcome());
    try std.testing.expectEqual(WorkCancelOutcome.accepted, w2.cancel_outcome());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);

    try loop.run_now(io);
    try expect_canceled(&p1, 1);
    try expect_canceled(&p2, 1);
    try std.testing.expectEqual(WorkState.idle, w1.state());
    try std.testing.expectEqual(WorkState.idle, w2.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    exec.deinit(gpa);
}

test "Executor: validation and lifecycle gates reject invalid, busy, stopped, and queued work" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = DeferredIo.init(gpa, testing_io, .{});
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try init_executor(&exec, &loop, io, 2);

    var empty: Work = .{};
    try std.testing.expectError(error.InvalidArgument, exec.submit(&empty));
    try std.testing.expectError(error.InvalidArgument, exec.submit_async(&empty));
    var idle_probe: Probe = .{};
    var altered: Work = undefined;
    init_work(&altered, &idle_probe);
    altered.callback = null;
    try std.testing.expectError(error.InvalidArgument, exec.submit(&altered));
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    var idle_work: Work = undefined;
    init_work(&idle_work, &idle_probe);
    try std.testing.expectEqual(WorkCancelOutcome.not_submitted, exec.cancel_work(&idle_work));
    try std.testing.expectEqual(WorkState.idle, idle_work.state());

    var probe: Probe = .{ .result = .{ .progress = .{ .amount = 5 } } };
    var work1: Work = undefined;
    init_work(&work1, &probe);
    try exec.submit_async(&work1);
    try std.testing.expectEqual(WorkState.queued, work1.state());
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectError(error.Busy, exec.submit_async(&work1));
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);

    try std.testing.expectEqual(WorkCancelOutcome.accepted, exec.cancel_work(&work1));
    try std.testing.expectEqual(WorkState.completing, work1.state());
    try expect(loop.completions.is_empty(io));
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try loop.run_now(io);
    try expect_canceled(&probe, 1);
    try std.testing.expectEqual(WorkState.idle, work1.state());
    try std.testing.expectEqual(@as(u32, 2), work1.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());

    exec.shutdown();
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    var stopped_probe: Probe = .{};
    var work2: Work = undefined;
    init_work(&work2, &stopped_probe);
    try std.testing.expectError(error.Closing, exec.submit(&work2));
    try std.testing.expectError(error.Closing, exec.submit_async(&work2));
    try std.testing.expectEqual(WorkState.idle, work2.state());
    try std.testing.expectEqual(WorkCancelOutcome.not_submitted, exec.cancel_work(&work2));
    exec.shutdown();
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    exec.deinit(gpa);
}

test "Executor: callback frees heap work before stalled worker releases slot and shutdown is safe" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var entered: support.FutexGate = .{};
    var release: support.ManualGate = .{};
    const BlockingLoop = tempus.LoopType(support.GatedWakeBackend, *support.Clock);
    const BlockingExecutor = tempus.ExecutorType(BlockingLoop);
    var loop: BlockingLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, .{
        .wake_entered = &entered,
        .wake_release = &release,
        .wake_io = io,
    }, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    var exec: BlockingExecutor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    var probe: Probe = .{ .result = .{ .progress = .{ .amount = 77 } } };
    const work = try gpa.create(Work);
    work.init_in_place(Probe.perform, Probe.completed, &probe);
    try exec.submit(work);
    try expect(entered.wait(testing_io, 2 * std.time.ns_per_s));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 77 }), probe.callback_progress);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    gpa.destroy(work);

    var observer: ShutdownObserver(BlockingExecutor) = .{ .exec = &exec, .release = &release };
    const helper = try std.Thread.spawn(.{}, ShutdownObserver(BlockingExecutor).run, .{&observer});
    exec.shutdown();
    helper.join();
    try expect(observer.observed.load(.acquire));
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
}
