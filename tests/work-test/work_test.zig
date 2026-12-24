const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const errors = tempus.errors;
const handle = tempus.handle;
const request = tempus.request;
const work_mod = tempus.work;

const Work = tempus.Work;
const WorkCancelOutcome = tempus.WorkCancelOutcome;
const WorkState = tempus.WorkState;
const Handle = tempus.Handle;
const Request = tempus.Request;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Phase = tempus.loop.Phase;
const io = std.testing.io;
const gpa = std.testing.allocator;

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
    work_calls: usize = 0,
    callback_calls: usize = 0,
    close_calls: usize = 0,
    worker_state: WorkState = .idle,
    callback_state: WorkState = .idle,
    callback_canceled: bool = false,
    callback_work: ?*Work = null,
    callback_result: ?tempus.Result = null,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,
    callback_userdata: ?*anyopaque = null,
    close_phase: u8 = 255,

    fn perform(work: *Work) tempus.Result {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        self.work_calls += 1;
        self.worker_state = work.state();
        return self.result;
    }

    fn completed(work: *Work) void {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        self.callback_calls += 1;
        self.callback_state = work.state();
        self.callback_canceled = work.is_canceled();
        self.callback_work = work;
        self.callback_result = work.result();
        self.callback_progress = work.progress();
        self.callback_failure = work.failure();
        self.callback_userdata = work.userdata;
        if (self.tracker) |tracker| self.callback_phase = tracker.current;
    }

    fn close_handle(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }
};

fn stray_request_callback(_: *Request) void {}

fn hot_with_state(state: WorkState) request.HotRecord {
    var hot: request.HotRecord = .{ .generation = 5, .sequence = 11 };
    hot.set_control(.{ .state = state });
    return hot;
}

fn init_work(work: *Work, probe: *Probe) void {
    work.init_in_place(Probe.perform, Probe.completed, probe);
}

fn store_transition(work: *Work, tr: request.Transition) void {
    work.request.hot = tr.hot;
    work.request.store_control_atomic(tr.hot.get_control());
}

fn expect_transition_match(
    expected: errors.Error!request.Transition,
    actual: errors.Error!request.Transition,
) !void {
    if (expected) |tr| {
        try std.testing.expectEqualDeep(tr, try actual);
    } else |err| {
        try std.testing.expectError(err, actual);
    }
}

test "Work: layout pins the embedded request at offset zero and recovers the parent" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Work, "request"));
    try std.testing.expect(@alignOf(Work) >= @alignOf(Request));
    try std.testing.expect(@sizeOf(Work) >= @sizeOf(Request));
    try std.testing.expect(@offsetOf(Work, "work_fn") >= @sizeOf(Request));
    var work: Work = .{};
    const req_ptr: *Request = &work.request;
    const recovered: *Work = @fieldParentPtr("request", req_ptr);
    try std.testing.expect(recovered == &work);
    try std.testing.expect(@intFromPtr(&work) == @intFromPtr(req_ptr));
}

test "Work: init_in_place resets dirty fields and init_in_place_on_handle binds a handle" {
    var probe: Probe = .{};
    var dirty_handle: Handle = .{};
    var work: Work = undefined;
    work.request.hot = .{ .generation = 9, .sequence = 4 };
    work.request.hot.set_control(.{ .state = .active, .flags = .{ .result_ready = true } });
    work.request.result = .{ .failure = .{ .kind = error.Busy } };
    work.request.callback = null;
    work.request.userdata = null;
    work.request.next = &work.request;
    work.request.handle = &dirty_handle;
    work.work_fn = null;
    work.callback = null;
    work.userdata = null;

    init_work(&work, &probe);

    const expected_userdata: *anyopaque = @ptrCast(&probe);
    try std.testing.expectEqual(@as(?tempus.WorkFn, Probe.perform), work.work_fn);
    try std.testing.expectEqual(@as(?tempus.WorkCallback, Probe.completed), work.callback);
    try std.testing.expectEqual(@as(?*anyopaque, expected_userdata), work.userdata);
    try std.testing.expectEqual(@as(?*anyopaque, expected_userdata), work.request.userdata);
    try std.testing.expect(work.request.next == null);
    try std.testing.expect(work.request.handle == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(WorkCancelOutcome.none, work.cancel_outcome());
    try std.testing.expect(!work.is_in_flight());
    try std.testing.expect(!work.is_canceled());
    try std.testing.expectEqual(@as(u32, request.HotRecord.initial_generation), work.request.hot.generation);
    try std.testing.expectEqual(@as(u64, 0), work.request.hot.sequence);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 0 }), work.progress());
    try std.testing.expect(work.failure() == null);
    try work.validate();
    try work.validate_submission();

    var h: Handle = .{};
    var bound: Work = undefined;
    bound.init_in_place_on_handle(&h, Probe.perform, Probe.completed, &probe);
    try std.testing.expect(bound.request.handle == &h);
    try std.testing.expectEqual(@as(?*anyopaque, expected_userdata), bound.request.userdata);
    try std.testing.expectEqual(WorkState.idle, bound.state());
    try bound.validate();
    try bound.validate_submission();
}

test "Work: validate rejects default, missing callbacks, and altered request callback" {
    var empty: Work = .{};
    try std.testing.expectError(error.InvalidArgument, empty.validate());
    try std.testing.expectError(error.InvalidArgument, empty.validate_submission());

    var probe: Probe = .{};
    var work: Work = undefined;
    init_work(&work, &probe);
    try work.validate();
    try work.validate_submission();

    const saved_fn = work.work_fn;
    work.work_fn = null;
    try std.testing.expectError(error.InvalidArgument, work.validate());
    work.work_fn = saved_fn;

    const saved_callback = work.callback;
    work.callback = null;
    try std.testing.expectError(error.InvalidArgument, work.validate());
    work.callback = saved_callback;

    const saved_request_callback = work.request.callback;
    work.request.callback = null;
    try std.testing.expectError(error.InvalidArgument, work.validate());
    work.request.callback = stray_request_callback;
    try std.testing.expectError(error.InvalidArgument, work.validate());
    work.request.callback = saved_request_callback;
    try work.validate();
}

test "Work: validate_submission rejects in-flight states and accepts idle reuse" {
    var probe: Probe = .{};
    var work: Work = undefined;
    init_work(&work, &probe);

    const states = [_]WorkState{ .submitted, .queued, .active, .completing, .callback };
    for (states) |state| {
        work.request.store_control_atomic(.{ .state = state });
        try std.testing.expectError(error.Busy, work.validate_submission());
        try std.testing.expectEqual(state, work.state());
    }

    work.request.store_control_atomic(.{});
    try work.validate_submission();

    const submitted = try work_mod.transition_submit_work(work.request.hot, 12);
    store_transition(&work, submitted);
    try std.testing.expectError(error.Busy, work.validate_submission());
    const active = try work_mod.transition_begin_work(work.request.hot);
    store_transition(&work, active);
    try std.testing.expectError(error.Busy, work.validate_submission());
    const completing = try work_mod.transition_finish_work(work.request.hot);
    store_transition(&work, completing);
    try std.testing.expectError(error.Busy, work.validate_submission());
    const callback = try request.transition_enter_callback(work.request.hot);
    store_transition(&work, callback);
    try std.testing.expectError(error.Busy, work.validate_submission());
    const finished = try request.transition_finish_callback(work.request.hot);
    store_transition(&work, finished);
    try work.validate_submission();
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(WorkState.idle, work.state());
}

test "Work: transition delegates match request transitions for valid and invalid states" {
    for ([_]WorkState{ .idle, .submitted, .queued, .active, .completing, .callback }) |state| {
        const hot = hot_with_state(state);
        try expect_transition_match(
            request.transition_submit(hot, 7),
            work_mod.transition_submit_work(hot, 7),
        );
        try expect_transition_match(
            request.transition_activate(hot),
            work_mod.transition_begin_work(hot),
        );
        try expect_transition_match(
            request.transition_post_completion(hot),
            work_mod.transition_finish_work(hot),
        );
        try std.testing.expectEqualDeep(
            request.transition_cancel(hot),
            work_mod.transition_cancel_work(hot),
        );
    }

    const expected_canceled: tempus.Result = .{ .failure = .{ .kind = error.Canceled } };
    try std.testing.expectEqualDeep(expected_canceled, work_mod.canceled_result());
}

test "Work: cancellation matrix covers every state and blocks double cancel" {
    var probe: Probe = .{};
    var work: Work = undefined;
    init_work(&work, &probe);

    const idle_cancel = work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.not_submitted, idle_cancel.outcome);
    try std.testing.expect(idle_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(request.Control{}, idle_cancel.control);
    try std.testing.expect(!work.is_canceled());

    const submitted = try work_mod.transition_submit_work(work.request.hot, 3);
    store_transition(&work, submitted);
    const submitted_cancel = work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.accepted, submitted_cancel.outcome);
    try std.testing.expectEqual(WorkState.completing, submitted_cancel.control.state);
    try std.testing.expect(submitted_cancel.control.flags.cancel_requested);
    try std.testing.expect(submitted_cancel.control.flags.result_ready);
    try std.testing.expectEqual(WorkCancelOutcome.accepted, submitted_cancel.control.cancel_outcome);
    try std.testing.expect(submitted_cancel.effects.has(.enqueue_completion));
    try std.testing.expect(!submitted_cancel.effects.has(.invoke_callback));
    try std.testing.expect(work.is_in_flight());
    try std.testing.expect(work.is_canceled());
    try std.testing.expectEqual(WorkCancelOutcome.accepted, work.cancel_outcome());

    const double_cancel = work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.already_completed, double_cancel.outcome);
    try std.testing.expect(double_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(submitted_cancel.control, double_cancel.control);
    try std.testing.expectEqualDeep(submitted_cancel.control, work.request.load_control_atomic());

    var queued_work: Work = undefined;
    init_work(&queued_work, &probe);
    const queued_submit = try work_mod.transition_submit_work(queued_work.request.hot, 4);
    store_transition(&queued_work, queued_submit);
    const queued = try request.transition_enqueue(queued_work.request.hot);
    store_transition(&queued_work, queued);
    const queued_cancel = queued_work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.accepted, queued_cancel.outcome);
    try std.testing.expectEqual(WorkState.completing, queued_cancel.control.state);
    try std.testing.expect(queued_cancel.effects.has(.enqueue_completion));
    try std.testing.expect(queued_work.is_canceled());

    var active_work: Work = undefined;
    init_work(&active_work, &probe);
    active_work.request.store_control_atomic(.{ .state = .active });
    const active_ctrl = active_work.request.load_control_atomic();
    const active_cancel = active_work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.busy, active_cancel.outcome);
    try std.testing.expect(active_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(active_ctrl, active_cancel.control);
    try std.testing.expect(!active_work.is_canceled());

    var completing_work: Work = undefined;
    init_work(&completing_work, &probe);
    const completing_ctrl: request.Control = .{ .state = .completing, .flags = .{ .result_ready = true } };
    completing_work.request.store_control_atomic(completing_ctrl);
    const completing_cancel = completing_work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.already_completed, completing_cancel.outcome);
    try std.testing.expect(completing_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(completing_ctrl, completing_cancel.control);

    var callback_work: Work = undefined;
    init_work(&callback_work, &probe);
    const callback_ctrl: request.Control = .{ .state = .callback, .flags = .{ .result_ready = true } };
    callback_work.request.store_control_atomic(callback_ctrl);
    const callback_cancel = callback_work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.already_completed, callback_cancel.outcome);
    try std.testing.expect(callback_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(callback_ctrl, callback_cancel.control);

    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
}

test "Work: race linearization covers cancel-first and activate-first orderings" {
    var probe: Probe = .{ .result = .{ .progress = .{ .amount = 11 } } };
    var work: Work = undefined;
    init_work(&work, &probe);

    const submitted = try work_mod.transition_submit_work(work.request.hot, 1);
    store_transition(&work, submitted);
    const queued = try request.transition_enqueue(work.request.hot);
    store_transition(&work, queued);

    const cancel_first = work.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.accepted, cancel_first.outcome);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectError(error.Canceled, work.try_activate_atomic());
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectError(error.Canceled, work.request.try_post_completion_atomic());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);

    var ready: Work = undefined;
    init_work(&ready, &probe);
    const ready_submit = try work_mod.transition_submit_work(ready.request.hot, 2);
    store_transition(&ready, ready_submit);
    const ready_queued = try request.transition_enqueue(ready.request.hot);
    store_transition(&ready, ready_queued);
    const active_ctrl = try ready.try_activate_atomic();
    try std.testing.expectEqual(WorkState.active, active_ctrl.state);
    try std.testing.expectEqual(WorkState.active, ready.state());
    const active_snapshot = ready.request.load_control_atomic();

    const cancel_after = ready.try_cancel_atomic();
    try std.testing.expectEqual(WorkCancelOutcome.busy, cancel_after.outcome);
    try std.testing.expect(cancel_after.effects.is_empty());
    try std.testing.expectEqualDeep(active_snapshot, cancel_after.control);
    try std.testing.expectEqualDeep(active_snapshot, ready.request.load_control_atomic());

    const executed = ready.execute();
    try std.testing.expectEqual(WorkState.active, probe.worker_state);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqualDeep(probe.result, executed);
    // execute runs on a worker and must leave loop-owned result storage untouched.
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 0 }), ready.progress());
    try std.testing.expect(ready.failure() == null);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);

    const completed_ctrl = try ready.request.try_post_completion_atomic();
    const expected: request.Control = .{ .state = .completing, .flags = .{ .result_ready = true } };
    try std.testing.expectEqualDeep(expected, completed_ctrl);
    try std.testing.expectEqual(WorkState.completing, ready.state());
}

test "Work: loop trampoline defers callback to completions phase and supports reuse" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 7 } },
    };
    var work: Work = undefined;
    init_work(&work, &probe);
    try work.validate_submission();
    try loop.submit_request(&work.request);
    try std.testing.expectEqual(WorkState.submitted, work.state());
    try std.testing.expect(work.is_in_flight());
    try loop.activate_request(&work.request);
    try std.testing.expectEqual(WorkState.active, work.state());

    const first_result = work.execute();
    try std.testing.expectEqual(WorkState.active, probe.worker_state);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqualDeep(probe.result, first_result);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try loop.post_completion(io, &work.request, first_result);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expect(probe.callback_work == &work);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqualDeep(first_result, probe.callback_result.?);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 7 }), probe.callback_progress);
    try std.testing.expect(probe.callback_failure == null);
    const expected_userdata: *anyopaque = @ptrCast(&probe);
    try std.testing.expect(probe.callback_userdata != null);
    try std.testing.expectEqual(expected_userdata, probe.callback_userdata.?);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(WorkCancelOutcome.none, work.cancel_outcome());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u64, 0), work.request.hot.sequence);
    try std.testing.expect(!work.is_in_flight());
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    try work.validate_submission();
    const expected_failure: tempus.Failure = .{ .kind = error.Busy, .os = .{ .domain = .posix, .value = 13 } };
    probe.result = .{ .failure = expected_failure };
    const generation_before = work.request.hot.generation;
    try loop.submit_request(&work.request);
    try loop.activate_request(&work.request);
    const second_result = work.execute();
    try loop.post_completion(io, &work.request, second_result);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 2), probe.work_calls);
    try std.testing.expect(probe.callback_progress == null);
    try std.testing.expectEqualDeep(expected_failure, probe.callback_failure.?);
    try std.testing.expectEqualDeep(second_result, probe.callback_result.?);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(generation_before + 1, work.request.hot.generation);
    try std.testing.expect(!loop.alive());
}

test "Work: bound handle close waits for work callback and closes in phase eight" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 5 } },
    };
    var h: Handle = undefined;
    h.init_in_place(.stream, Probe.close_handle, &probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);

    var work: Work = undefined;
    work.init_in_place_on_handle(&h, Probe.perform, Probe.completed, &probe);
    try std.testing.expect(work.request.handle == &h);
    try work.validate_submission();
    try loop.submit_request(&work.request);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);

    try loop.close_handle(&h);
    const closing_hot = try loop.validated_hot(&h);
    try std.testing.expectEqual(handle.State.closing, closing_hot.get_state());
    try std.testing.expect(closing_hot.is_alive());
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);

    try loop.activate_request(&work.request);
    const result = work.execute();
    try loop.post_completion(io, &work.request, result);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(h.slot.is_valid());
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
}

test "Work: loop cancel settles callback once in completions phase and allows reuse" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var work: Work = undefined;
    init_work(&work, &probe);
    try work.validate_submission();
    try loop.submit_request(&work.request);
    try loop.enqueue_request(&work.request);
    try std.testing.expectEqual(WorkState.queued, work.state());
    const generation_before = work.request.hot.generation;

    try std.testing.expectEqual(WorkCancelOutcome.accepted, try loop.cancel_request(io, &work.request));
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expect(work.is_in_flight());
    try std.testing.expect(work.is_canceled());
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try std.testing.expect(probe.callback_canceled);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqualDeep(@as(?tempus.Failure, .{ .kind = error.Canceled }), probe.callback_failure);
    try std.testing.expect(probe.callback_progress == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expect(!work.is_canceled());
    try std.testing.expectEqual(generation_before + 1, work.request.hot.generation);
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    probe.result = .{ .progress = .{ .amount = 9 } };
    try work.validate_submission();
    try loop.submit_request(&work.request);
    try loop.enqueue_request(&work.request);
    try loop.activate_request(&work.request);
    const result = work.execute();
    try loop.post_completion(io, &work.request, result);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expect(!probe.callback_canceled);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 9 }), probe.callback_progress);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(generation_before + 2, work.request.hot.generation);
    try std.testing.expect(!loop.alive());
}
