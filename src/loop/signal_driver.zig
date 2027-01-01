//! Loop-side signal watcher lifecycle and completion delivery.
//!
//! Native readiness arrives during the poll phase and is marked pending without
//! invoking callbacks. Translation, bounded multi-event delivery, and callbacks
//! run only in the completions phase. Stop and close drain cancellation through
//! bounded retry before each poll and in the close phase.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_signal = @import("../platform/signal.zig");
const signal_mod = @import("../process/signal.zig");
const token_mod = @import("signal_driver/token.zig");
const fallback_driver = @import("signal_driver/fallback.zig");
pub const token_codec = token_mod;

const Signal = signal_mod.Signal;
const Event = platform_signal.Event;
const StopOutcome = platform_signal.StopOutcome;

const max_rearm_attempts: u32 = 8;
const max_cancel_attempts: u32 = 8;
const max_events_per_turn: u32 = 16;

fn unexpected(err: errors.Error) noreturn {
    std.debug.assert(false);
    std.debug.panic("unexpected signal lifecycle error: {s}", .{@errorName(err)});
}

fn parent_signal(h: *handle.Handle) *Signal {
    std.debug.assert(@offsetOf(Signal, "handle") == 0);
    return @ptrCast(@alignCast(h));
}

pub fn clear_state(signal: *Signal) void {
    if (signal.plan == .executor) platform_signal.fallback_release(signal.kind);
    signal.token = 0;
    signal.generation = token_mod.next_generation(signal.generation);
    signal.work_generation = 0;
    signal.kind = .interrupt;
    signal.last_event = .{};
    signal.state = .idle;
    signal.native = .{};
    signal.rearm_pending = false;
    signal.rearm_attempts = 0;
    signal.cancel_retry = false;
    signal.cancel_attempts = 0;
    signal.pending_result_code = 0;
    signal.pending_flags = 0;
    signal.pending_failure = null;
    signal.loop_ptr = null;
    signal.scope = .thread;
    signal.plan = .auto;
    signal.fallback_stop.store(false, .release);
    signal.fallback_pending.store(0, .release);
    signal.wake_fn = null;
    signal.executor_lifecycle = null;
}

fn SignalDriverHook(comptime Loop: type, comptime Backend: type) type {
    return struct {
        fn prepare_close_hook(h: *handle.Handle) errors.Error!void {
            const signal: *Signal = parent_signal(h);
            signal.pending_failure = null;
            if (signal.state == .idle or signal.state == .cancelling) return;
            const raw = signal.loop_ptr orelse return;
            const loop: *Loop = @ptrCast(@alignCast(raw));
            return @import("signal_driver.zig").prepare_close(Loop, Backend, loop, h);
        }
    };
}

pub fn deactivate_if_active(comptime Loop: type, loop: *Loop, signal: *Signal) errors.Error!void {
    const hot = loop.validated_hot(&signal.handle) catch return;
    if (hot.get_state() == .active) try loop.handle_deactivate(&signal.handle);
}

fn enter_cancelling(signal: *Signal, cancel_retry: bool) void {
    signal.state = .cancelling;
    signal.cancel_retry = cancel_retry;
    signal.cancel_attempts = 0;
    signal.rearm_pending = false;
    signal.rearm_attempts = 0;
}

fn ready_pending_failure(signal: *Signal) void {
    signal.state = .ready;
    signal.cancel_retry = false;
    signal.cancel_attempts = 0;
    signal.rearm_pending = false;
    signal.rearm_attempts = 0;
}

fn same_kind_active(comptime Loop: type, loop: *const Loop, signal: *const Signal, kind: signal_mod.Kind) bool {
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_kind() != .signal) continue;
        const hot_state = snapshot.get_state();
        if (hot_state != .active and hot_state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const other: *const Signal = parent_signal(h);
        if (other == signal) continue;
        if (other.state == .idle) continue;
        if (other.kind == kind) return true;
    }
    return false;
}

pub fn start(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    executor: *executor_mod.ExecutorType(Loop),
    signal: *Signal,
    kind: signal_mod.Kind,
    options: signal_mod.Options,
) errors.Error!void {
    const hot = try loop.validated_hot(&signal.handle);
    if (hot.get_kind() != .signal) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle => {},
        .active => return error.Busy,
    }
    if (signal.state != .idle) return error.Busy;
    if (signal.callback == null) return error.InvalidArgument;
    const chosen = try platform_signal.resolve_plan(kind, options);
    if (chosen == .native) {
        try Backend.validate(loop, kind);
    } else {
        try platform_signal.fallback_claim(kind);
    }
    if (same_kind_active(Loop, loop, signal, kind)) {
        if (chosen == .executor) platform_signal.fallback_release(kind);
        return error.AlreadyExists;
    }

    const generation = token_mod.next_generation(signal.generation);
    const token = token_mod.encode(signal.handle.slot.index, generation);
    signal.generation = generation;
    signal.work_generation = 0;
    signal.token = token;
    signal.kind = kind;
    signal.last_event = .{};
    signal.native = .{};
    signal.rearm_pending = false;
    signal.rearm_attempts = 0;
    signal.cancel_retry = false;
    signal.cancel_attempts = 0;
    signal.pending_result_code = 0;
    signal.pending_flags = 0;
    signal.pending_failure = null;
    signal.last_failure_value = null;
    signal.loop_ptr = @ptrCast(loop);
    signal.scope = platform_signal.effective_scope(options);
    signal.plan = if (chosen == .executor) .executor else .native;
    signal.fallback_stop.store(false, .release);
    signal.fallback_pending.store(0, .release);
    signal.wake_fn = fallback_driver.LoopWake(Loop).wake;
    signal.executor_lifecycle = &executor.lifecycle_state;
    signal.handle.prepare_close = SignalDriverHook(Loop, Backend).prepare_close_hook;

    loop.handle_activate(&signal.handle) catch |err| {
        clear_state(signal);
        return err;
    };
    if (chosen == .executor) {
        signal.work_generation = generation;
        try fallback_driver.start(Loop, loop, executor, signal);
        return;
    }
    switch (Backend.start(loop, &signal.native, token, kind)) {
        .progress => signal.state = .armed,
        .failure => |failure| {
            signal.last_failure_value = failure;
            loop.handle_deactivate(&signal.handle) catch |err| unexpected(err);
            clear_state(signal);
            return failure.kind;
        },
    }
}

fn begin_stop(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
    completed: bool,
) errors.Error!StopOutcome {
    signal.cancel_attempts = 0;
    const outcome = try Backend.stop(loop, &signal.native, signal.token, completed);
    switch (outcome) {
        .stopped => clear_state(signal),
        .cancelling => enter_cancelling(signal, false),
        .cancel_retry => enter_cancelling(signal, true),
    }
    return outcome;
}

pub fn stop(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
) errors.Error!void {
    const hot = try loop.validated_hot(&signal.handle);
    if (hot.get_kind() != .signal) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    if (signal.state == .idle) {
        if (hot.get_state() == .active) try loop.handle_deactivate(&signal.handle);
        return;
    }
    signal.pending_failure = null;
    if (signal.state == .cancelling) return;
    if (signal.plan == .executor) {
        signal.fallback_stop.store(true, .release);
        enter_cancelling(signal, false);
        return;
    }
    const completed = signal.state == .ready or signal.state == .delivering;
    const outcome = try begin_stop(Loop, Backend, loop, signal, completed);
    if (outcome == .stopped and hot.get_state() == .active) {
        try loop.handle_deactivate(&signal.handle);
    }
}

pub fn prepare_close(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    h: *handle.Handle,
) errors.Error!void {
    const signal: *Signal = parent_signal(h);
    signal.pending_failure = null;
    if (signal.state == .idle or signal.state == .cancelling) return;
    if (signal.plan == .executor) {
        signal.fallback_stop.store(true, .release);
        enter_cancelling(signal, false);
        return;
    }
    const completed = signal.state == .ready or signal.state == .delivering;
    _ = begin_stop(Loop, Backend, loop, signal, completed) catch |err| {
        if (signal.last_failure_value == null) {
            signal.last_failure_value = .{ .kind = err };
        }
        enter_cancelling(signal, true);
        return;
    };
}

fn attempt_failure_stop(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
) StopOutcome {
    return Backend.stop(loop, &signal.native, signal.token, true) catch |err| {
        if (signal.last_failure_value == null) {
            signal.last_failure_value = .{ .kind = err };
        }
        return .cancel_retry;
    };
}

fn retain_failure_teardown(
    signal: *Signal,
    failure: errors.Failure,
    outcome: StopOutcome,
) void {
    std.debug.assert(outcome != .stopped);
    signal.pending_failure = failure;
    enter_cancelling(signal, outcome == .cancel_retry);
}

fn schedule_failure(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
    failure: errors.Failure,
) void {
    const outcome = attempt_failure_stop(Loop, Backend, loop, signal);
    if (outcome != .stopped) {
        retain_failure_teardown(signal, failure, outcome);
        return;
    }
    signal.pending_failure = failure;
    ready_pending_failure(signal);
}

fn collect_pending_for(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
) bool {
    const pending = if (signal.plan == .executor)
        signal.fallback_pending.swap(0, .acq_rel)
    else
        Backend.collect_pending(loop, &signal.native) orelse return false;
    if (pending == 0) return false;
    const max_count: u32 = @intCast(std.math.maxInt(i32));
    signal.state = .ready;
    signal.pending_result_code = @intCast(@min(pending, max_count));
    signal.pending_flags = 0;
    return true;
}

fn collect_pending_all(comptime Loop: type, comptime Backend: type, loop: *Loop) void {
    if (loop.active_kind_count(.signal) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_state() != .active) continue;
        if (snapshot.get_kind() != .signal) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const signal: *Signal = parent_signal(h);
        if (signal.state != .armed) continue;
        _ = collect_pending_for(Loop, Backend, loop, signal);
    }
}

pub fn retry_pending(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
) errors.Error!void {
    if (loop.active_kind_count(.signal) == 0 and loop.closing_kind_count(.signal) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_kind() != .signal) continue;
        const hot_state = snapshot.get_state();
        if (hot_state != .active and hot_state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const signal: *Signal = parent_signal(h);
        if (signal.state == .cancelling and signal.cancel_retry) {
            const outcome = Backend.retry_cancel(loop, &signal.native, signal.token) catch |err| blk: {
                if (signal.last_failure_value == null) {
                    signal.last_failure_value = .{ .kind = err };
                }
                break :blk .cancel_retry;
            };
            switch (outcome) {
                .stopped => {
                    if (signal.pending_failure != null and hot_state == .active) {
                        ready_pending_failure(signal);
                    } else {
                        clear_state(signal);
                        try deactivate_if_active(Loop, loop, signal);
                    }
                },
                .cancelling => {
                    signal.cancel_retry = false;
                    signal.cancel_attempts = 0;
                },
                .cancel_retry => {
                    signal.cancel_attempts +|= 1;
                    if (signal.last_failure_value == null) {
                        signal.last_failure_value = .{ .kind = error.Busy };
                    }
                    if (signal.cancel_attempts < max_cancel_attempts) {
                        signal.cancel_retry = true;
                        continue;
                    }
                    Backend.finish_stop(loop, &signal.native, signal.token);
                    if (hot_state == .active and signal.pending_failure != null) {
                        ready_pending_failure(signal);
                    } else {
                        clear_state(signal);
                        try deactivate_if_active(Loop, loop, signal);
                    }
                },
            }
            continue;
        }
        if (signal.state != .armed) continue;
        if (hot_state == .active and collect_pending_for(Loop, Backend, loop, signal)) continue;
        if (!signal.rearm_pending) continue;
        if (hot_state != .active) {
            signal.rearm_pending = false;
            continue;
        }
        switch (Backend.rearm(loop, &signal.native, signal.token)) {
            .progress => {
                signal.rearm_pending = false;
                signal.rearm_attempts = 0;
            },
            .failure => |failure| switch (failure.kind) {
                error.QueueFull, error.Busy => {
                    signal.rearm_attempts +|= 1;
                    if (signal.rearm_attempts >= max_rearm_attempts) {
                        schedule_failure(Loop, Backend, loop, signal, .{ .kind = error.Busy });
                    }
                },
                else => schedule_failure(Loop, Backend, loop, signal, failure),
            },
        }
    }
}

pub fn has_pending_work(comptime Loop: type, loop: *const Loop) bool {
    if (loop.active_kind_count(.signal) == 0 and loop.closing_kind_count(.signal) == 0) return false;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .signal) continue;
        const state = hot.get_state();
        if (state != .active and state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const signal: *const Signal = parent_signal(h);
        if (signal.pending_failure != null) return true;
        if (signal.state == .ready) return true;
        if (signal.state == .armed and signal.rearm_pending) return true;
        if (signal.state == .cancelling and signal.cancel_retry) return true;
    }
    return false;
}

pub fn close_pending_count(comptime Loop: type, loop: *const Loop) u32 {
    if (loop.closing_kind_count(.signal) == 0) return 0;
    var count: u32 = 0;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .signal) continue;
        if (hot.get_state() != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const signal: *const Signal = parent_signal(h);
        if (signal.state == .cancelling) count += 1;
    }
    return count;
}

pub fn process_events(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    events: []const @TypeOf(loop.backend).Event,
) errors.Error!void {
    if (loop.active_kind_count(.signal) == 0 and loop.closing_kind_count(.signal) == 0) return;
    if (comptime @hasDecl(@TypeOf(loop.backend).Event, "get_flags")) {
        for (events) |event| {
            const info = token_mod.decode(event.token) orelse continue;
            const index: usize = @intCast(info.index);
            if (index >= loop.handle_ptrs.len) continue;
            const h = loop.handle_ptrs[index] orelse continue;
            const hot = loop.validated_hot(h) catch continue;
            if (hot.get_kind() != .signal) continue;
            const signal: *Signal = parent_signal(h);
            if (signal.token != event.token or signal.generation != info.generation) continue;
            if (signal.state == .cancelling) {
                Backend.finish_stop(loop, &signal.native, signal.token);
                if (signal.pending_failure != null and hot.get_state() == .active) {
                    ready_pending_failure(signal);
                } else {
                    clear_state(signal);
                    if (hot.get_state() == .active) try loop.handle_deactivate(&signal.handle);
                }
                continue;
            }
            if (hot.get_state() != .active) continue;
            if (signal.state != .armed) continue;
            signal.state = .ready;
            signal.pending_result_code = event.result_code;
            signal.pending_flags = event.reserved;
        }
    }
    collect_pending_all(Loop, Backend, loop);
}

fn deliver_failure_event(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
    generation: u32,
    failure: errors.Failure,
) errors.Error!void {
    if (signal.generation != generation or signal.state != .delivering) return;
    const outcome = attempt_failure_stop(Loop, Backend, loop, signal);
    if (outcome != .stopped) {
        retain_failure_teardown(signal, failure, outcome);
        return;
    }
    signal.last_event = .{ .kind = signal.kind, .result = .{ .failure = failure } };
    if (signal.callback) |callback| callback(signal);
    if (signal.generation != generation or signal.state != .delivering) return;
    clear_state(signal);
    try deactivate_if_active(Loop, loop, signal);
}

fn deliver_one(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    signal: *Signal,
) errors.Error!void {
    const hot = loop.validated_hot(&signal.handle) catch return;
    if (hot.get_state() != .active or hot.get_kind() != .signal) return;
    const generation = signal.generation;
    const token = signal.token;
    signal.state = .delivering;
    if (signal.pending_failure) |failure| {
        signal.pending_failure = null;
        signal.last_event = .{ .kind = signal.kind, .result = .{ .failure = failure } };
        if (signal.callback) |callback| callback(signal);
        if (signal.generation == generation and signal.state == .delivering) {
            clear_state(signal);
            try deactivate_if_active(Loop, loop, signal);
        }
        return;
    }

    const pending_code = signal.pending_result_code;
    const pending_flags = signal.pending_flags;
    if (signal.plan == .executor) {
        const count: u32 = if (pending_code > 0) @intCast(pending_code) else 1;
        signal.last_event = .{ .kind = signal.kind, .count = count };
        if (signal.callback) |callback| callback(signal);
        if (signal.generation != generation or signal.state != .delivering) return;
        const post = loop.validated_hot(&signal.handle) catch return;
        if (post.get_state() != .active or post.get_kind() != .signal) return;
        signal.state = .armed;
        signal.pending_result_code = 0;
        signal.rearm_pending = false;
        signal.rearm_attempts = 0;
        return;
    }
    Backend.begin_delivery(loop, &signal.native, token, pending_code, pending_flags);
    var delivered: u32 = 0;
    while (signal.state == .delivering and delivered < max_events_per_turn) : (delivered += 1) {
        var event_out: Event = .{};
        switch (Backend.next_event(
            loop,
            &signal.native,
            token,
            pending_code,
            pending_flags,
            &event_out,
        )) {
            .none => break,
            .failure => |failure| {
                try deliver_failure_event(Loop, Backend, loop, signal, generation, failure);
                return;
            },
            .event => {},
        }
        signal.last_event = event_out;
        if (signal.callback) |callback| callback(signal);
        if (signal.generation != generation or signal.state != .delivering) return;
        const post = loop.validated_hot(&signal.handle) catch return;
        if (post.get_state() != .active or post.get_kind() != .signal) return;
    }
    if (signal.generation != generation or signal.state != .delivering) return;
    const post = loop.validated_hot(&signal.handle) catch return;
    if (post.get_state() != .active or post.get_kind() != .signal) return;
    switch (Backend.rearm(loop, &signal.native, token)) {
        .progress => {
            signal.state = .armed;
            signal.rearm_pending = false;
            signal.rearm_attempts = 0;
        },
        .failure => |failure| switch (failure.kind) {
            error.QueueFull, error.Busy => {
                signal.state = .armed;
                signal.rearm_pending = true;
                signal.rearm_attempts = 1;
            },
            else => try deliver_failure_event(Loop, Backend, loop, signal, generation, failure),
        },
    }
}

pub fn deliver_ready(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    io: std.Io,
) errors.Error!void {
    _ = io;
    if (loop.active_kind_count(.signal) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_state() != .active) continue;
        if (snapshot.get_kind() != .signal) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const signal: *Signal = parent_signal(h);
        if (signal.state != .ready) continue;
        try deliver_one(Loop, Backend, loop, signal);
    }
}
