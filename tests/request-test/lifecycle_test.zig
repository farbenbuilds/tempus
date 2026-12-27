const std = @import("std");
const tempus = @import("tempus");

const request = tempus.request;

const Request = tempus.Request;

const RequestCancelOutcome = tempus.RequestCancelOutcome;

const RequestControl = tempus.RequestControl;

const RequestEffectSet = tempus.RequestEffectSet;

const RequestFlags = tempus.RequestFlags;

const RequestHotRecord = tempus.RequestHotRecord;

const RequestState = tempus.RequestState;

const RequestProbe = struct {
    calls: usize = 0,

    fn callback(request_ptr: *Request) void {
        const raw = request_ptr.userdata orelse return;
        const probe: *RequestProbe = @ptrCast(@alignCast(raw));
        probe.calls += 1;
    }
};

const max_generation: u32 = std.math.maxInt(u32);

fn hot_with_state(state: RequestState) RequestHotRecord {
    var hot: RequestHotRecord = .{ .generation = 5, .sequence = 11 };
    var ctrl = hot.get_control();
    ctrl.state = state;
    hot.set_control(ctrl);
    return hot;
}

fn prepared_request(probe: *RequestProbe) Request {
    var req: Request = undefined;
    req.init_in_place(RequestProbe.callback, probe);
    return req;
}

fn complete_callback_cycle(hot: RequestHotRecord, sequence: u64) !RequestHotRecord {
    const submitted = try request.transition_submit(hot, sequence);
    const active = try request.transition_activate(submitted.hot);
    const completing = try request.transition_post_completion(active.hot);
    const callback = try request.transition_enter_callback(completing.hot);
    return (try request.transition_finish_callback(callback.hot)).hot;
}

test "Request: layout matches the fixed control word and hot record" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(RequestFlags));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(RequestControl));
    try std.testing.expectEqual(@as(usize, 32), @bitSizeOf(RequestControl));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(RequestHotRecord));
    try std.testing.expect(@alignOf(RequestHotRecord) >= 4);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(RequestHotRecord, "control"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(RequestHotRecord, "generation"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RequestHotRecord, "sequence"));

    const ctrl: RequestControl = .{
        .state = .active,
        .flags = .{ .cancel_requested = true, .in_completion_queue = true, .result_ready = true },
        .cancel_outcome = .busy,
        .reserved = 0x5a,
    };

    const word: u32 = @backingInt(ctrl);
    try std.testing.expectEqualDeep(ctrl, @as(RequestControl, @fromBackingInt(word)));
    try std.testing.expect(word != 0);

    const hot: RequestHotRecord = .{};
    try std.testing.expectEqual(@as(u32, 0), hot.control);
    try std.testing.expectEqual(@as(u32, 1), RequestHotRecord.initial_generation);
    try std.testing.expectEqual(RequestHotRecord.initial_generation, hot.generation);
    try std.testing.expectEqual(@as(u64, 0), hot.sequence);
    try std.testing.expectEqual(RequestState.idle, hot.get_state());
    try std.testing.expectEqual(RequestCancelOutcome.none, hot.get_cancel_outcome());
    try std.testing.expect(!hot.get_flags().cancel_requested);
    try std.testing.expect(!hot.is_in_flight());

    var effects = RequestEffectSet.empty;
    try std.testing.expect(effects.is_empty());
    effects.add(.enqueue_completion);
    try std.testing.expect(effects.has(.enqueue_completion));
    try std.testing.expect(!effects.has(.invoke_callback));
    try std.testing.expect(!effects.is_empty());
    effects.add(.invoke_callback);
    try std.testing.expect(effects.has(.invoke_callback));
}

test "Request: init_in_place resets cold fields and starts idle at generation one" {
    var probe: RequestProbe = .{};
    var dirty_handle: tempus.Handle = .{};
    var dirty_owner: u8 = 0;
    var req: Request = undefined;
    req.hot = hot_with_state(.active);
    req.result = .{ .failure = .{ .kind = error.Busy } };
    req.callback = null;
    req.next = &req;
    req.userdata = null;
    req.handle = &dirty_handle;
    req.owner_loop = @ptrCast(&dirty_owner);

    req.init_in_place(RequestProbe.callback, &probe);

    try std.testing.expectEqualDeep(RequestHotRecord{}, req.hot);
    try std.testing.expectEqual(RequestState.idle, req.hot.get_state());
    try std.testing.expect(!req.hot.is_in_flight());
    try std.testing.expect(req.callback != null and req.callback.? == RequestProbe.callback);
    try std.testing.expect(req.next == null);
    try std.testing.expect(req.handle == null);
    try std.testing.expect(req.owner_loop == null);
    try std.testing.expect(req.matches_generation(1));
    try std.testing.expect(!req.matches_generation(0));
    try std.testing.expectEqual(@as(u64, 0), req.result.progress.amount);
    const raw = req.userdata orelse return error.MissingUserdata;
    const recovered: *RequestProbe = @ptrCast(@alignCast(raw));
    try std.testing.expect(recovered == &probe);
}

test "Request: pure transitions follow the idle to callback cycle" {
    const submitted = try request.transition_submit(.{}, 42);
    try std.testing.expectEqual(RequestState.submitted, submitted.hot.get_state());
    try std.testing.expectEqual(@as(u64, 42), submitted.hot.sequence);
    try std.testing.expectEqual(@as(u32, 1), submitted.hot.generation);
    try std.testing.expectEqual(@as(i8, 1), submitted.pending_delta);
    try std.testing.expect(submitted.effects.is_empty());
    try std.testing.expect(submitted.hot.is_in_flight());
    try std.testing.expect(!submitted.hot.get_flags().result_ready);
    try std.testing.expectEqual(RequestCancelOutcome.none, submitted.hot.get_cancel_outcome());

    const queued = try request.transition_enqueue(submitted.hot);
    try std.testing.expectEqual(RequestState.queued, queued.hot.get_state());
    try std.testing.expectEqual(@as(i8, 0), queued.pending_delta);
    try std.testing.expect(queued.effects.is_empty());
    try std.testing.expectEqual(@as(u64, 42), queued.hot.sequence);

    const active = try request.transition_activate(queued.hot);
    try std.testing.expectEqual(RequestState.active, active.hot.get_state());
    try std.testing.expectEqual(@as(i8, 0), active.pending_delta);
    try std.testing.expect(active.effects.is_empty());

    const completing = try request.transition_post_completion(active.hot);
    try std.testing.expectEqual(RequestState.completing, completing.hot.get_state());
    try std.testing.expect(completing.hot.get_flags().result_ready);
    try std.testing.expectEqual(@as(i8, 0), completing.pending_delta);
    try std.testing.expect(completing.effects.has(.enqueue_completion));
    try std.testing.expect(!completing.effects.has(.invoke_callback));

    const callback = try request.transition_enter_callback(completing.hot);
    try std.testing.expectEqual(RequestState.callback, callback.hot.get_state());
    try std.testing.expect(callback.hot.get_flags().result_ready);
    try std.testing.expectEqual(@as(i8, 0), callback.pending_delta);
    try std.testing.expect(callback.effects.has(.invoke_callback));
    try std.testing.expect(!callback.effects.has(.enqueue_completion));

    const finished = try request.transition_finish_callback(callback.hot);
    try std.testing.expectEqualDeep(RequestHotRecord{ .generation = 2 }, finished.hot);
    try std.testing.expectEqual(@as(u32, 2), finished.hot.generation);
    try std.testing.expectEqual(@as(i8, -1), finished.pending_delta);
    try std.testing.expect(finished.effects.is_empty());
    try std.testing.expect(!finished.hot.is_in_flight());
}

test "Request: submit enforces one active submission and rejects callback resubmission" {
    const submitted = try request.transition_submit(.{}, 1);
    try std.testing.expectError(error.Busy, request.transition_submit(submitted.hot, 2));

    const queued = try request.transition_enqueue(submitted.hot);
    try std.testing.expectError(error.Busy, request.transition_submit(queued.hot, 3));

    const active = try request.transition_activate(queued.hot);
    try std.testing.expectError(error.Busy, request.transition_submit(active.hot, 4));

    const completing = try request.transition_post_completion(active.hot);
    try std.testing.expectError(error.Busy, request.transition_submit(completing.hot, 5));

    const callback = try request.transition_enter_callback(completing.hot);
    try std.testing.expectError(error.Busy, request.transition_submit(callback.hot, 6));

    const finished = try request.transition_finish_callback(callback.hot);
    const reused = try request.transition_submit(finished.hot, 6);
    try std.testing.expectEqual(RequestState.submitted, reused.hot.get_state());
    try std.testing.expectEqual(@as(u64, 6), reused.hot.sequence);
    try std.testing.expectEqual(@as(u32, 2), reused.hot.generation);

    var dirty = hot_with_state(.idle);
    dirty.generation = 9;
    dirty.set_control(.{ .flags = .{ .cancel_requested = true, .result_ready = true }, .cancel_outcome = .busy });
    const clean = try request.transition_submit(dirty, 77);
    try std.testing.expect(!clean.hot.get_flags().cancel_requested);
    try std.testing.expect(!clean.hot.get_flags().result_ready);
    try std.testing.expectEqual(RequestCancelOutcome.none, clean.hot.get_cancel_outcome());
    try std.testing.expectEqual(@as(u32, 9), clean.hot.generation);
}

test "Request: transitions reject out-of-order states and allow direct activation" {
    const idle = hot_with_state(.idle);
    const submitted = hot_with_state(.submitted);
    const queued = hot_with_state(.queued);
    const active = hot_with_state(.active);

    for ([_]RequestHotRecord{ idle, queued, active }) |hot| {
        try std.testing.expectError(error.InvalidArgument, request.transition_enqueue(hot));
    }
    _ = try request.transition_enqueue(submitted);

    for ([_]RequestHotRecord{ idle, active }) |hot| {
        try std.testing.expectError(error.InvalidArgument, request.transition_activate(hot));
    }

    const direct = try request.transition_activate(submitted);
    try std.testing.expectEqual(RequestState.active, direct.hot.get_state());
    try std.testing.expectEqual(@as(u64, 11), direct.hot.sequence);
    try std.testing.expectEqual(@as(i8, 0), direct.pending_delta);
    _ = try request.transition_activate(queued);

    for ([_]RequestHotRecord{ idle, submitted, queued }) |hot| {
        try std.testing.expectError(error.InvalidArgument, request.transition_post_completion(hot));
    }

    const completing = try request.transition_post_completion(active);
    for ([_]RequestHotRecord{ idle, submitted, queued, active }) |hot| {
        try std.testing.expectError(error.InvalidArgument, request.transition_enter_callback(hot));
    }

    const callback = try request.transition_enter_callback(completing.hot);
    try std.testing.expectError(error.Busy, request.transition_post_completion(completing.hot));
    try std.testing.expectError(error.Busy, request.transition_post_completion(callback.hot));

    for ([_]RequestHotRecord{ idle, submitted, queued, active, completing.hot }) |hot| {
        try std.testing.expectError(error.InvalidArgument, request.transition_finish_callback(hot));
    }
    _ = try request.transition_finish_callback(callback.hot);
}

test "Request: embedded next links chain requests in FIFO order without allocation" {
    var requests: [3]Request = undefined;
    var index: usize = 0;
    while (index < requests.len) : (index += 1) {
        requests[index].init_in_place(RequestProbe.callback, null);
    }
    try std.testing.expect(requests[0].next == null);
    requests[0].next = &requests[1];
    requests[1].next = &requests[2];

    var head: ?*Request = &requests[0];
    var visited: usize = 0;
    while (head) |node| : (head = node.next) {
        try std.testing.expect(visited < requests.len);
        try std.testing.expect(node == &requests[visited]);
        visited += 1;
    }
    try std.testing.expectEqual(requests.len, visited);
    try std.testing.expect(requests[2].next == null);
}

test "Request: cancel matrix covers every lifecycle state and never double-completes" {
    const idle_cancel = request.transition_cancel(.{});
    try std.testing.expectEqual(RequestCancelOutcome.not_submitted, idle_cancel.outcome);
    try std.testing.expect(idle_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(RequestControl{}, idle_cancel.control);

    const submitted = try request.transition_submit(.{}, 5);
    const submitted_cancel = request.transition_cancel(submitted.hot);
    try std.testing.expectEqual(RequestCancelOutcome.accepted, submitted_cancel.outcome);
    try std.testing.expectEqual(RequestState.completing, submitted_cancel.control.state);
    const flags = submitted_cancel.control.flags;
    try std.testing.expect(flags.cancel_requested and flags.result_ready);
    try std.testing.expectEqual(RequestCancelOutcome.accepted, submitted_cancel.control.cancel_outcome);
    try std.testing.expect(submitted_cancel.effects.has(.enqueue_completion));
    try std.testing.expect(!submitted_cancel.effects.has(.invoke_callback));

    const queued = try request.transition_enqueue(submitted.hot);
    const queued_cancel = request.transition_cancel(queued.hot);
    try std.testing.expectEqual(RequestCancelOutcome.accepted, queued_cancel.outcome);
    try std.testing.expectEqual(RequestState.completing, queued_cancel.control.state);
    try std.testing.expect(queued_cancel.effects.has(.enqueue_completion));

    const second_cancel = request.transition_cancel_control(submitted_cancel.control);
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, second_cancel.outcome);
    try std.testing.expect(second_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(submitted_cancel.control, second_cancel.control);

    const active = try request.transition_activate(queued.hot);
    const active_cancel = request.transition_cancel(active.hot);
    try std.testing.expectEqual(RequestCancelOutcome.busy, active_cancel.outcome);
    try std.testing.expect(active_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(active.hot.get_control(), active_cancel.control);

    const completed = try request.transition_post_completion(active.hot);
    const completing_cancel = request.transition_cancel(completed.hot);
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, completing_cancel.outcome);
    try std.testing.expect(completing_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(completed.hot.get_control(), completing_cancel.control);

    const callback = try request.transition_enter_callback(completed.hot);
    const callback_cancel = request.transition_cancel(callback.hot);
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, callback_cancel.outcome);
    try std.testing.expect(callback_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(callback.hot.get_control(), callback_cancel.control);

    const finished = try request.transition_finish_callback(callback.hot);
    const reuse_cancel = request.transition_cancel(finished.hot);
    try std.testing.expectEqual(RequestCancelOutcome.not_submitted, reuse_cancel.outcome);
    try std.testing.expect(reuse_cancel.effects.is_empty());
}

test "Request: atomic cancel returns exact control and leaves generation and sequence untouched" {
    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    req.hot.generation = 7;
    req.hot.sequence = 0x1122_3344_5566_7788;
    const idle_cancel = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.not_submitted, idle_cancel.outcome);
    try std.testing.expect(idle_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(RequestControl{}, idle_cancel.control);
    req.store_control_atomic(.{ .state = .submitted });
    const cancelled = req.try_cancel_atomic();
    const accepted_ctrl: RequestControl = .{
        .state = .completing,
        .flags = .{ .cancel_requested = true, .result_ready = true },
        .cancel_outcome = .accepted,
    };
    try std.testing.expectEqual(RequestCancelOutcome.accepted, cancelled.outcome);
    try std.testing.expectEqualDeep(accepted_ctrl, cancelled.control);
    try std.testing.expect(cancelled.effects.has(.enqueue_completion));
    try std.testing.expect(!cancelled.effects.has(.invoke_callback));
    try std.testing.expectEqualDeep(accepted_ctrl, req.load_control_atomic());
    const after_cancel = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, after_cancel.outcome);
    try std.testing.expect(after_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(accepted_ctrl, after_cancel.control);
    req.store_control_atomic(.{ .state = .queued });
    const queued_cancel = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.accepted, queued_cancel.outcome);
    try std.testing.expectEqualDeep(accepted_ctrl, queued_cancel.control);
    try std.testing.expect(queued_cancel.effects.has(.enqueue_completion));
    const active_ctrl: RequestControl = .{ .state = .active };
    req.store_control_atomic(active_ctrl);
    const busy = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.busy, busy.outcome);
    try std.testing.expect(busy.effects.is_empty());
    try std.testing.expectEqualDeep(active_ctrl, busy.control);
    const completed_ctrl: RequestControl = .{ .state = .completing, .flags = .{ .result_ready = true } };
    req.store_control_atomic(completed_ctrl);
    const late = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, late.outcome);
    try std.testing.expect(late.effects.is_empty());
    try std.testing.expectEqualDeep(completed_ctrl, late.control);
    const callback_ctrl: RequestControl = .{ .state = .callback, .flags = .{ .result_ready = true } };
    req.store_control_atomic(callback_ctrl);
    const during = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, during.outcome);
    try std.testing.expect(during.effects.is_empty());
    try std.testing.expectEqualDeep(callback_ctrl, during.control);
    try std.testing.expectEqual(@as(u32, 7), req.hot.generation);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), req.hot.sequence);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Request: loop transition CAS cannot overwrite an accepted concurrent cancel" {
    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    req.hot.generation = 5;
    req.hot.sequence = 11;
    req.store_control_atomic(.{ .state = .submitted });
    const stale_submitted = req.load_control_atomic();
    const queued_next: RequestControl = .{ .state = .queued };
    const cancel_submitted = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.accepted, cancel_submitted.outcome);
    const conflict = req.cmpxchg_control_atomic(stale_submitted, queued_next) orelse return error.CasShouldHaveFailed;
    try std.testing.expectEqualDeep(cancel_submitted.control, conflict);
    try std.testing.expectError(error.Canceled, req.try_enqueue_atomic());
    try std.testing.expectEqualDeep(cancel_submitted.control, req.load_control_atomic());
    req.store_control_atomic(.{ .state = .queued });
    const stale_queued = req.load_control_atomic();
    const active_next: RequestControl = .{ .state = .active };
    const cancel_queued = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.accepted, cancel_queued.outcome);
    const conflict_active = req.cmpxchg_control_atomic(stale_queued, active_next) orelse {
        return error.CasShouldHaveFailed;
    };
    try std.testing.expectEqualDeep(cancel_queued.control, conflict_active);
    try std.testing.expectError(error.Canceled, req.try_activate_atomic());
    try std.testing.expectEqualDeep(cancel_queued.control, req.load_control_atomic());
    const double_cancel = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, double_cancel.outcome);
    try std.testing.expect(double_cancel.effects.is_empty());
    try std.testing.expectEqualDeep(cancel_queued.control, double_cancel.control);
    try std.testing.expectEqual(@as(u32, 5), req.hot.generation);
    try std.testing.expectEqual(@as(u64, 11), req.hot.sequence);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Request: control CAS and completion queue flag preserve concurrent bits" {
    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    const active_ctrl: RequestControl = .{ .state = .active };
    req.store_control_atomic(active_ctrl);
    req.set_in_completion_queue_atomic(true);
    const flagged_active: RequestControl = .{ .state = .active, .flags = .{ .in_completion_queue = true } };
    try std.testing.expectEqualDeep(flagged_active, req.load_control_atomic());
    req.set_in_completion_queue_atomic(true);
    try std.testing.expectEqualDeep(flagged_active, req.load_control_atomic());
    const stale_next: RequestControl = .{ .state = .completing, .flags = .{ .result_ready = true } };
    const conflict = req.cmpxchg_control_atomic(active_ctrl, stale_next) orelse return error.CasShouldHaveFailed;
    try std.testing.expectEqualDeep(flagged_active, conflict);
    try std.testing.expectEqualDeep(flagged_active, req.load_control_atomic());
    const retry_next: RequestControl = .{
        .state = .completing,
        .flags = .{ .in_completion_queue = true, .result_ready = true },
    };
    try std.testing.expect(req.cmpxchg_control_atomic(conflict, retry_next) == null);
    try std.testing.expectEqualDeep(retry_next, req.load_control_atomic());
    req.store_control_atomic(.{ .state = .submitted });
    const accepted = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.accepted, accepted.outcome);
    req.set_in_completion_queue_atomic(true);
    const with_queue: RequestControl = .{
        .state = .completing,
        .flags = .{ .cancel_requested = true, .in_completion_queue = true, .result_ready = true },
        .cancel_outcome = .accepted,
    };
    try std.testing.expectEqualDeep(with_queue, req.load_control_atomic());
    req.set_in_completion_queue_atomic(false);
    try std.testing.expectEqualDeep(accepted.control, req.load_control_atomic());
    const late = req.try_cancel_atomic();
    try std.testing.expectEqual(RequestCancelOutcome.already_completed, late.outcome);
    try std.testing.expectEqualDeep(accepted.control, req.load_control_atomic());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Request: atomic loop-side transitions return next controls and state errors" {
    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    req.store_control_atomic(.{ .state = .submitted });
    const queued = try req.try_enqueue_atomic();
    try std.testing.expectEqualDeep(RequestControl{ .state = .queued }, queued);
    const active = try req.try_activate_atomic();
    try std.testing.expectEqualDeep(RequestControl{ .state = .active }, active);
    const completing = try req.try_post_completion_atomic();
    const expected: RequestControl = .{ .state = .completing, .flags = .{ .result_ready = true } };
    try std.testing.expectEqualDeep(expected, completing);
    try std.testing.expectEqualDeep(expected, req.load_control_atomic());
    try std.testing.expectError(error.Busy, req.try_post_completion_atomic());
    try std.testing.expectError(error.InvalidArgument, req.try_enqueue_atomic());
    req.store_control_atomic(.{ .state = .submitted, .flags = .{ .cancel_requested = true } });
    try std.testing.expectError(error.Canceled, req.try_enqueue_atomic());
    try std.testing.expectEqual(RequestState.submitted, req.load_control_atomic().state);
}

test "Request: reuse after finish increments generation and fails stale generation checks" {
    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    try std.testing.expect(req.matches_generation(1));
    try std.testing.expect(!req.matches_generation(0));

    req.hot = try complete_callback_cycle(req.hot, 8);
    try std.testing.expectEqual(RequestState.idle, req.hot.get_state());
    try std.testing.expectEqual(@as(u32, 2), req.hot.generation);
    try std.testing.expect(req.matches_generation(2));
    try std.testing.expect(!req.matches_generation(1));
    try std.testing.expect(!req.matches_generation(0));

    req.hot = try complete_callback_cycle(req.hot, 9);
    try std.testing.expectEqual(@as(u32, 3), req.hot.generation);
    try std.testing.expect(req.matches_generation(3));
    try std.testing.expect(!req.matches_generation(2));
    try std.testing.expect(!req.matches_generation(1));
}

test "Request: generation wraps from maxInt through zero back to one" {
    const hot: RequestHotRecord = .{ .generation = max_generation, .sequence = 0 };
    const wrapped = try complete_callback_cycle(hot, 1);
    try std.testing.expectEqual(@as(u32, 0), wrapped.generation);
    const rewrapped = try complete_callback_cycle(wrapped, 2);
    try std.testing.expectEqual(@as(u32, 1), rewrapped.generation);

    var probe: RequestProbe = .{};
    var req = prepared_request(&probe);
    req.hot.generation = 0;
    try std.testing.expect(req.matches_generation(0));
    try std.testing.expect(!req.matches_generation(max_generation));
    req.hot.generation = max_generation;
    try std.testing.expect(req.matches_generation(max_generation));
    try std.testing.expect(!req.matches_generation(0));
}

test "Request: pending delta counts one accepted request across the full cycle" {
    var pending: i32 = 0;
    const submitted = try request.transition_submit(.{}, 3);
    pending += submitted.pending_delta;
    try std.testing.expectEqual(@as(i32, 1), pending);

    const queued = try request.transition_enqueue(submitted.hot);
    pending += queued.pending_delta;
    const active = try request.transition_activate(queued.hot);
    pending += active.pending_delta;
    const completing = try request.transition_post_completion(active.hot);
    pending += completing.pending_delta;
    const callback = try request.transition_enter_callback(completing.hot);
    pending += callback.pending_delta;
    try std.testing.expectEqual(@as(i32, 1), pending);

    const finished = try request.transition_finish_callback(callback.hot);
    pending += finished.pending_delta;
    try std.testing.expectEqual(@as(i32, 0), pending);
}
