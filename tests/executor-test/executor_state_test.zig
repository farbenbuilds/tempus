const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const executor_mod = tempus.executor;
const state = executor_mod.state_ops;
const Work = tempus.Work;
const WorkState = tempus.WorkState;
const Phase = tempus.loop.Phase;
const gpa = std.testing.allocator;
const testing_io = std.testing.io;
const expect = std.testing.expect;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Executor = tempus.ExecutorType(Loop);

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const InlineProbe = struct {
    tracker: *PhaseTracker,
    result: tempus.Result,
    work_calls: usize = 0,
    callback_calls: usize = 0,
    callback_phase: u8 = 255,
    callback_progress: ?tempus.Progress = null,

    fn perform(work: *Work) tempus.Result {
        const self: *InlineProbe = @ptrCast(@alignCast(work.userdata.?));
        self.work_calls += 1;
        return self.result;
    }

    fn completed(work: *Work) void {
        const self: *InlineProbe = @ptrCast(@alignCast(work.userdata.?));
        self.callback_calls += 1;
        self.callback_phase = self.tracker.current;
        self.callback_progress = work.progress();
    }
};

const CancelOnConcurrentError = struct {
    exec: *Executor,
    work: *Work,

    fn hook(context: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const outcome = self.exec.cancel_work(self.work);
        std.debug.assert(outcome == .accepted);
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = tracker,
    });
}

test "Executor: state transitions cover admission, slots, shutdown, and generation wrap" {
    try std.testing.expectEqual(@as(u32, 1), state.next_generation(0));
    try std.testing.expectEqual(@as(u32, 6), state.next_generation(5));
    try std.testing.expectEqual(@as(u32, 1), state.next_generation(std.math.maxInt(u32)));

    try std.testing.expectError(error.InvalidArgument, state.validate_config(0));
    try state.validate_config(1);

    try state.evaluate_admission(.running, 0, 2);
    try std.testing.expectError(error.ConcurrencyUnavailable, state.evaluate_admission(.running, 2, 2));
    try std.testing.expectError(error.Closing, state.evaluate_admission(.shutting_down, 0, 2));
    try std.testing.expectError(error.Closing, state.evaluate_admission(.stopped, 0, 2));

    try std.testing.expectEqual(state.SlotState.reserved, try state.reserve_slot(.free));
    try std.testing.expectError(error.Busy, state.reserve_slot(.reserved));

    try std.testing.expectEqual(state.SlotState.dispatched, try state.dispatch_slot(.reserved));
    try std.testing.expectError(error.InvalidArgument, state.dispatch_slot(.free));

    try std.testing.expectEqual(state.SlotState.free, try state.abort_slot(.reserved));
    try std.testing.expectEqual(state.SlotState.free, try state.abort_slot(.dispatched));
    try std.testing.expectError(error.InvalidArgument, state.abort_slot(.free));

    try std.testing.expectEqual(state.SlotState.free, try state.release_slot(.dispatched));
    try std.testing.expectError(error.InvalidArgument, state.release_slot(.reserved));

    try std.testing.expectEqual(state.Lifecycle.shutting_down, try state.begin_shutdown(.running));
    try std.testing.expectEqual(state.Lifecycle.stopped, try state.begin_shutdown(.stopped));
    try std.testing.expectError(error.Busy, state.begin_shutdown(.shutting_down));

    try std.testing.expectEqual(state.Lifecycle.stopped, try state.finish_shutdown(.shutting_down, 0));
    try std.testing.expectError(error.Busy, state.finish_shutdown(.shutting_down, 1));
    try std.testing.expectError(error.InvalidArgument, state.finish_shutdown(.running, 0));
}

test "Executor: config and init validation leave clean leak-free deinit" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    const io = testing_io;

    try std.testing.expectError(
        error.InvalidArgument,
        (tempus.ExecutorConfig{ .concurrent_limit_max = 0 }).validate(),
    );

    var bad: Executor = undefined;
    try std.testing.expectError(
        error.InvalidArgument,
        bad.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 0 }),
    );

    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    try std.testing.expectEqual(@as(u32, 2), exec.capacity());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(state.Lifecycle.running, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.slot_generation(0));

    exec.shutdown();
    try std.testing.expectEqual(state.Lifecycle.stopped, exec.lifecycle());
    exec.deinit(gpa);

    try loop.run_now(io);
    try expect(!loop.alive());
}

test "Executor: inline async task completion defers the user callback to phase six" {
    var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    var probe: InlineProbe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 13 } },
    };
    var work: Work = undefined;
    work.init_in_place(InlineProbe.perform, InlineProbe.completed, &probe);

    try exec.submit_async(&work);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try expect(loop.backend.wake_count >= 1);
    try expect(!loop.completions.is_empty(io));

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 13 }), probe.callback_progress);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());

    exec.shutdown();
    exec.deinit(gpa);
}

test "Executor: failed concurrent dispatch rolls back request and releases slot" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var deferred = support.DeferredIo.init(gpa, testing_io, .{ .concurrent_limit = 0 });
    defer deferred.deinit();
    const io = deferred.io();
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    var probe: InlineProbe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 9 } },
    };
    var work: Work = undefined;
    work.init_in_place(InlineProbe.perform, InlineProbe.completed, &probe);
    const generation_before = work.request.hot.generation;
    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&work));
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(generation_before, work.request.hot.generation);
    try std.testing.expectEqual(@as(u64, 0), work.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));

    try exec.submit_async(&work);
    try std.testing.expectEqual(@as(u32, 1), exec.active_count());
    try std.testing.expectEqual(@as(u32, 2), exec.slot_generation(0));
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    exec.shutdown();
    exec.deinit(gpa);
}

test "Executor: accepted cancel during failed dispatch settles through deferred callback" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var exec: Executor = undefined;
    var probe: InlineProbe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 10 } },
    };
    var work: Work = undefined;
    work.init_in_place(InlineProbe.perform, InlineProbe.completed, &probe);
    var hook: CancelOnConcurrentError = .{ .exec = &exec, .work = &work };
    var deferred = support.DeferredIo.init(gpa, testing_io, .{
        .concurrent_limit = 0,
        .before_concurrent_error = CancelOnConcurrentError.hook,
        .before_concurrent_error_context = &hook,
    });
    defer deferred.deinit();
    const io = deferred.io();
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    try exec.submit(&work);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(tempus.WorkCancelOutcome.accepted, work.cancel_outcome());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), deferred.pending_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try expect(!loop.completions.is_empty(io));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try expect(probe.callback_progress == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    exec.shutdown();
    exec.deinit(gpa);
}
