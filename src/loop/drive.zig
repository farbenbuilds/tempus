//! Eight-phase iteration driver extracted from loop.zig.
//!
//! Phase order and budgets stay identical to the core loop contract; observer
//! and async drivers plug into their phases without adding categories.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const timer = @import("timer.zig");
const loop_config = @import("config.zig");
const loop_handles = @import("handles.zig");
const loop_ops = @import("ops.zig");
const observers_driver = @import("observers_driver.zig");
const poll_rearm = @import("poll_rearm.zig");
const async_driver = @import("async_driver.zig");
const async_mod = @import("async.zig");
const stream_driver = @import("stream_driver.zig");
const fs_event_driver = @import("fs_event_driver.zig");
const process_driver = @import("process_driver.zig");
const signal_driver = @import("signal_driver.zig");
const platform_signal = @import("../platform/signal.zig");

const Phase = loop_config.Phase;

fn has_runnable_observers(
    comptime Loop: type,
    loop: *const Loop,
) bool {
    if (loop.active_kind_count(.idle) > 0) return true;
    if (loop.active_kind_count(.async) == 0) return false;
    return loop.async_wake_hint.is_set();
}

fn observe_phase(
    comptime Loop: type,
    loop: *Loop,
    phase: Phase,
) void {
    if (loop.config.phase_hook) |hook| hook(loop.config.phase_hook_context, phase);
}

pub fn submit_request(
    comptime Loop: type,
    loop: *Loop,
    req: *request.Request,
) errors.Error!void {
    if (loop.pending_requests >= loop.config.completion_capacity_max) return error.QueueFull;
    if (req.handle) |h| {
        const hot = try loop.validated_hot(h);
        switch (hot.get_state()) {
            .closing, .closed => return error.Closing,
            .active => {},
            .idle, .unused => return error.InvalidArgument,
        }

        const sequence = loop.request_sequence_next;
        const req_tr = try request.transition_submit(req.hot_snapshot(), sequence);
        const handle_tr = try handle.transition_begin_op(hot.*);
        loop.request_sequence_next +%= 1;
        req.hot.sequence = sequence;
        req.owner_loop = null;
        req.store_control_atomic(req_tr.hot.get_control());
        loop.pending_requests += 1;
        loop.apply_handle_transition(h, handle_tr);
        return;
    }

    const sequence = loop.request_sequence_next;
    const tr = try request.transition_submit(req.hot_snapshot(), sequence);
    loop.request_sequence_next +%= 1;
    req.hot.sequence = sequence;
    req.owner_loop = @ptrCast(loop);
    req.store_control_atomic(tr.hot.get_control());
    loop.pending_requests += 1;
}

pub fn iterate(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    run_now_mode: bool,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    std.debug.assert(loop.iterating);
    loop.iteration_id +%= 1;
    loop.counters.iterations += 1;
    observe_phase(Loop, loop, .update_time);
    loop.update_time();
    observe_phase(Loop, loop, .timers);
    try run_timers(Loop, loop);
    try run_observer_phase(Loop, .idle, loop, &loop.idle_cursor, loop.config.idle_batch_max);
    try run_observer_phase(Loop, .prepare, loop, &loop.prepare_cursor, loop.config.prepare_batch_max);
    try loop.stream_ops.run_ready(Loop, loop, io);
    observe_phase(Loop, loop, .poll);
    var deferred_error = try poll_and_process(Loop, Backend, loop, io, run_now_mode);
    observe_phase(Loop, loop, .completions);
    try async_driver.run_phase(Loop, loop);
    try fs_event_driver.deliver_ready(Loop, loop, io);
    try process_driver.deliver_ready(Loop, loop, io);
    try signal_driver.deliver_ready(Loop, platform_signal.NativeBackend(Loop), loop, io);
    const retained_error = try run_retained_completions(Loop, Backend, loop, io);
    if (deferred_error == null) deferred_error = retained_error;
    try run_observer_phase(Loop, .check, loop, &loop.check_cursor, loop.config.check_batch_max);
    observe_phase(Loop, loop, .close);
    try async_driver.reap_closing(Loop, loop);
    try run_closes(Loop, loop);
    if (deferred_error) |err| return err;
}

fn run_observer_phase(
    comptime Loop: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    cursor: *u32,
    budget: u32,
) errors.Error!void {
    observe_phase(Loop, loop, switch (kind) {
        .idle => .idle,
        .prepare => .prepare,
        .check => .check,
        else => std.debug.assert(false),
    });
    if (loop.active_kind_count(kind) == 0) return;
    try observers_driver.run_phase(Loop, kind, loop, cursor, budget);
}

/// Posts a completion, retaining the completing request in bounded loop
/// storage when the completion queue is full. The retained FIFO drains before
/// the next poll, so an accepted completion is never lost or resubmitted.
/// Loop-thread only: queued completions drain this turn or keep the next poll
/// nonblocking, so no cross-thread backend wake is issued.
pub fn post_completion_or_retain(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
    result: errors.Result,
) errors.Error!void {
    const before = req.load_control_atomic();
    const next = try req.try_post_completion_atomic();
    const previous_result = req.result;
    req.result = result;
    loop.completions.push(io, req) catch |err| switch (err) {
        error.QueueFull => {
            const index: usize = @intCast(loop.retained_completion_len);
            std.debug.assert(index < loop.retained_completions.len);
            loop.retained_completions[index] = req;
            loop.retained_completion_len += 1;
            loop.counters.retained_completions_peak = @max(
                loop.counters.retained_completions_peak,
                loop.retained_completion_len,
            );
            return;
        },
        else => {
            req.result = previous_result;
            std.debug.assert(req.cmpxchg_control_atomic(next, before) == null);
            return err;
        },
    };
}

/// Moves retained completions into the completion queue in FIFO order while
/// capacity is available. Returns how many entries entered the queue.
fn flush_retained_completions(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
) errors.Error!u32 {
    var posted: u32 = 0;
    var push_error: ?errors.Error = null;
    while (posted < loop.retained_completion_len) : (posted += 1) {
        const req = loop.retained_completions[@intCast(posted)];
        loop.completions.push(io, req) catch |err| {
            if (err != error.QueueFull) push_error = err;
            break;
        };
    }
    if (posted > 0) {
        const remaining = loop.retained_completion_len - posted;
        var index: u32 = 0;
        while (index < remaining) : (index += 1) {
            const source: usize = @intCast(posted + index);
            const destination: usize = @intCast(index);
            loop.retained_completions[destination] = loop.retained_completions[source];
        }
        loop.retained_completion_len = remaining;
    }
    if (push_error) |err| return err;
    return posted;
}

fn run_retained_completions(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    io: std.Io,
) errors.Error!?errors.Error {
    try run_completions(Loop, loop, io);
    const posted = try flush_retained_completions(Loop, loop, io);
    if (posted > 0) try run_completions(Loop, loop, io);
    if (loop.deferred_len == 0) return null;
    const retained = loop.deferred_events[0..loop.deferred_len];
    const observer_error = try process_events(Loop, Backend, loop, io, retained, false);
    try run_completions(Loop, loop, io);
    return observer_error;
}

fn poll_and_process(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    io: std.Io,
    run_now_mode: bool,
) errors.Error!?errors.Error {
    const had_pending_cancels = loop.ops.has_pending_cancels() or loop.stream_ops.has_pending_cancels();
    try fs_event_driver.retry_pending(Loop, loop);
    try process_driver.retry_pending(Loop, loop);
    try signal_driver.retry_pending(Loop, platform_signal.NativeBackend(Loop), loop);
    try observers_driver.retry_cancels(Loop, loop);
    try poll_rearm.retry_rearms(Loop, loop);
    try loop.ops.retry_cancels(Loop, loop);
    try loop.stream_ops.retry_cancels(Loop, loop);
    if (loop.deferred_len != 0 or loop.retained_completion_len != 0) return null;

    const has_in_flight_cancels = if (comptime @hasDecl(Backend, "pending_cancel_count"))
        loop.backend.pending_cancel_count() > 0
    else
        false;
    const cancel_retry = loop.poll_registry.needs_cancel_retry();
    const rearm_pending = loop.poll_registry.needs_rearm();
    const close_progress = cancel_retry or rearm_pending or
        loop.stream_ops.close_pending_count() > 0 or
        async_driver.has_closing_progress(Loop, loop) or
        fs_event_driver.has_pending_work(Loop, loop) or
        process_driver.has_pending_work(Loop, loop) or
        signal_driver.has_pending_work(Loop, loop);
    // Retained completions and events, pending async sends, active idle handles,
    // poll rearm retries, and close progress keep the next poll nonblocking.
    const runnable = loop.completions.has_pending() or loop.retained_completion_len != 0 or
        close_progress or has_runnable_observers(Loop, loop);
    const timeout_ns: ?u64 = if (had_pending_cancels)
        0
    else
        loop_config.derive_poll_timeout_ns(
            run_now_mode,
            loop.stop_requested,
            runnable,
            (!loop.close.is_empty() and !has_in_flight_cancels) or close_progress,
            loop.timer_heap.next_timeout_ns(loop.now_ns),
        );
    loop.counters.polls += 1;
    const event_slice: []const Backend.Event = try loop.backend.poll(timeout_ns);
    std.debug.assert(event_slice.len <= loop.config.poll_event_batch_max);
    const ready_count: u32 = @intCast(event_slice.len);
    loop.counters.ready_events += @as(u64, ready_count);
    loop.counters.max_ready_batch = @max(loop.counters.max_ready_batch, ready_count);
    if (ready_count == 0 and loop.active_kind_count(.signal) == 0 and
        loop.closing_kind_count(.signal) == 0)
    {
        // Empty batches have no event work; signal fallback polling still runs.
        return null;
    }
    return try process_events(Loop, Backend, loop, io, event_slice, true);
}

fn is_stream_event(token: u64) bool {
    return stream_driver.decode_wait_token(token) != null or
        stream_driver.decode_token(token) != null;
}

fn defer_pending_events(
    comptime Loop: type,
    comptime Event: type,
    loop: *Loop,
    events: []const Event,
    stream_pending_from: ?usize,
    ops_pending_from: ?usize,
) void {
    std.debug.assert(events.len <= loop.deferred_events.len);
    var kept: u32 = 0;
    for (events, 0..) |event, index| {
        const keep_stream = if (stream_pending_from) |start|
            index >= start and is_stream_event(event.token)
        else
            false;
        const keep_ops = if (ops_pending_from) |start|
            index >= start and loop_ops.Token.decode(event.token) != null
        else
            false;
        if (!keep_stream and !keep_ops) continue;
        loop.deferred_events[kept] = event;
        kept += 1;
    }
    std.debug.assert(kept <= loop.deferred_events.len);
    loop.deferred_len = kept;
    loop.counters.retained_events_peak = @max(loop.counters.retained_events_peak, kept);
}

fn process_events(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    io: std.Io,
    events: []const Backend.Event,
    run_observers: bool,
) errors.Error!?errors.Error {
    var observer_error: ?errors.Error = null;
    // Retained batches were already observed; replay only pending stream and op work.
    try process_driver.process_events(Loop, loop, events);
    try fs_event_driver.process_events(Loop, loop, events);
    try signal_driver.process_events(Loop, platform_signal.NativeBackend(Loop), loop, events);
    if (run_observers and comptime observers_driver.events_supported(Backend)) {
        observers_driver.process_events(Loop, loop, events) catch |err| {
            observer_error = err;
        };
    }
    var stream_processed: usize = 0;
    loop.stream_ops.process_events(Loop, loop, io, events, &stream_processed) catch |err| {
        // Stream processing stopped at the failing event. Retain only pending
        // stream events plus unprocessed operations in original batch order.
        defer_pending_events(Loop, Backend.Event, loop, events, stream_processed, 0);
        return err;
    };
    var ops_processed: usize = 0;
    if (loop.ops.active_count() != 0) {
        loop.ops.process_ready(Loop, loop, io, events, &ops_processed) catch |err| {
            defer_pending_events(Loop, Backend.Event, loop, events, null, ops_processed);
            return err;
        };
    }
    loop.deferred_len = 0;
    return observer_error;
}

fn run_timers(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    const batch_max = loop.config.timer_batch_max;
    var count: u32 = 0;
    while (count < batch_max) : (count += 1) {
        const t = loop.timer_heap.pop_due(loop.now_ns) orelse break;
        loop.timer_batch[count] = t;
    }
    if (count > 0) {
        loop.counters.timer_batches += 1;
        loop.counters.max_timer_batch = @max(loop.counters.max_timer_batch, count);
    }
    // Snapshot due timers first: a callback that arms an earlier timer waits
    // for the next iteration, and the batch budget keeps timers fair.
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        try fire_timer(Loop, loop, loop.timer_batch[index]);
    }
}

fn fire_timer(
    comptime Loop: type,
    loop: *Loop,
    t: *timer.Timer,
) errors.Error!void {
    // Stale batch entry after close or disarm is skipped.
    const hot = loop.validated_hot(&t.handle) catch return;
    if (hot.get_state() != .active) return;
    if (t.is_armed()) return;
    std.debug.assert(hot.get_kind() == .timer);
    const sequence = loop.timer_heap.sequence_next;
    const fire = try timer.transition_fire(hot.*, t.deadline_ns, t.repeat_ns, sequence);
    if (fire.next_deadline_ns) |next_deadline_ns| {
        std.debug.assert(fire.effects.has(.heap_rearm));
        try loop.timer_heap.arm_at_now(t, next_deadline_ns, t.repeat_ns, loop.now_ns);
        std.debug.assert(t.sequence == sequence);
    } else {
        std.debug.assert(fire.handle_transition != null);
        loop.apply_handle_transition(&t.handle, fire.handle_transition.?);
    }
    loop.counters.timers_fired += 1;
    if (t.callback) |callback| callback(t);
}

fn run_completions(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
) errors.Error!void {
    if (!loop.completions.has_pending()) return;
    var batch = loop.completions.splice_batch(io, loop.config.completion_batch_max);
    const batch_len = batch.count();
    std.debug.assert(batch_len <= loop.config.completion_batch_max);
    if (batch_len > 0) {
        loop.counters.completion_batches += 1;
        loop.counters.max_completion_batch = @max(loop.counters.max_completion_batch, batch_len);
    }
    // The spliced batch is bounded by completion_batch_max.
    while (batch.pop()) |req| {
        try deliver_completion(Loop, loop, req);
    }
}

fn deliver_completion(
    comptime Loop: type,
    loop: *Loop,
    req: *request.Request,
) errors.Error!void {
    const bound_handle = req.handle;
    const entered = try request.transition_enter_callback(req.hot_snapshot());
    req.store_control_atomic(entered.hot.get_control());
    if (req.callback) |callback| callback(req);
    const finished = try request.transition_finish_callback(req.hot_snapshot());
    req.hot.generation = finished.hot.generation;
    req.hot.sequence = 0;
    req.owner_loop = null;
    req.store_control_atomic(finished.hot.get_control());
    std.debug.assert(loop.pending_requests > 0);
    loop.pending_requests -= 1;
    if (bound_handle) |h| {
        const hot = try loop.validated_hot(h);
        const tr = try handle.transition_finish_op(hot.*);
        loop.apply_handle_transition(h, tr);
    }
    loop.counters.completions_delivered += 1;
}

fn run_closes(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    if (comptime @hasDecl(Backend, "pending_cancel_count")) {
        if (loop.backend.pending_cancel_count() > 0) return;
    }
    if (loop.poll_registry.close_pending_count() > 0) return;
    if (loop.stream_ops.close_pending_count() > 0) return;
    if (fs_event_driver.close_pending_count(Loop, loop) > 0) return;
    if (process_driver.close_pending_count(Loop, loop) > 0) return;
    if (signal_driver.close_pending_count(Loop, loop) > 0) return;

    const count = loop.close.pop_batch(loop.close_batch);
    std.debug.assert(count <= loop.config.close_batch_max);
    if (count > 0) {
        loop.counters.close_batches += 1;
        loop.counters.max_close_batch = @max(loop.counters.max_close_batch, count);
    }
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        try complete_close(Loop, loop, loop.close_batch[index]);
    }
}

fn complete_close(
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
) errors.Error!void {
    const slot = h.slot;
    std.debug.assert(slot.is_valid());
    const index: usize = @intCast(slot.index);
    std.debug.assert(index < loop.handle_hot.len);
    const hot = &loop.handle_hot[index];
    std.debug.assert(hot.generation == slot.generation);
    const flags = hot.get_flags();
    const release_callback = h.release_callback;
    const close_callback = h.close_callback;
    std.debug.assert(hot.get_state() == .closing and hot.pending_ops == 0);
    std.debug.assert(!flags.adopted or flags.descriptor_released);
    if (h.kind == .async) {
        const async_handle: *async_mod.Async = @fieldParentPtr("handle", h);
        async_driver.complete_close(async_handle);
    }
    loop_handles.unlink(&loop.walk_head, h);
    std.debug.assert(loop.handle_ptrs[index] == h);
    loop.handle_ptrs[index] = null;
    const tr = try handle.transition_complete_close(hot.*);
    std.debug.assert(tr.alive_delta == -1);
    std.debug.assert(tr.effects.has(.release_slot));
    std.debug.assert(tr.effects.has(.invoke_close_callback));
    std.debug.assert(!tr.effects.has(.release_descriptor));
    loop.apply_handle_transition(h, tr);
    hot.* = .{
        .index = slot.index,
        .generation = handle.SlotId.next_generation(slot.generation),
    };
    std.debug.assert(loop.handle_free_len < loop.handle_free.len);
    loop.handle_free[loop.handle_free_len] = slot.index;
    loop.handle_free_len += 1;
    h.slot = .invalid;
    if (flags.adopted) {
        if (release_callback) |callback| callback(h);
    }
    if (close_callback) |callback| callback(h);
    loop.counters.close_callbacks += 1;
}
