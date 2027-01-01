//! Loop-side filesystem event watcher lifecycle and completion delivery.
//!
//! Path preparation runs on the caller-supplied bounded executor and touches
//! only caller-owned watcher storage. Backend registration runs on the loop in
//! the completion phase. Native readiness arrives during the poll phase and is
//! only marked pending; translation and callbacks run in the completions phase.
//! Cancellation and close drain reuse backend pending-cancel accounting plus
//! bounded retry before each poll.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_fs_event = @import("../platform/fs_event.zig");
const fs_event_mod = @import("../filesystem/fs_event.zig");
const token_mod = @import("fs_event_driver/token.zig");
pub const token_codec = token_mod;

const FsEvent = fs_event_mod.FsEvent;
const Event = platform_fs_event.Event;
const StopOutcome = platform_fs_event.StopOutcome;

const max_rearm_attempts: u32 = 8;

fn clear_state(event: *FsEvent) void {
    event.token = 0;
    event.generation = token_mod.next_generation(event.generation);
    event.path = &.{};
    event.buffer = &.{};
    event.options = .{};
    event.state = .idle;
    event.native = .{};
    event.rearm_pending = false;
    event.rearm_attempts = 0;
    event.cancel_retry = false;
    event.stop_requested = false;
    event.pending_result_code = 0;
    event.pending_flags = 0;
    event.pending_failure = null;
}

fn unexpected(err: errors.Error) noreturn {
    std.debug.assert(false);
    std.debug.panic("unexpected fs_event lifecycle error: {s}", .{@errorName(err)});
}

fn deactivate_if_active(comptime Loop: type, loop: *Loop, event: *FsEvent) errors.Error!void {
    const hot = loop.validated_hot(&event.handle) catch return;
    if (hot.get_state() == .active) try loop.handle_deactivate(&event.handle);
}

fn finish_start_op(comptime Loop: type, loop: *Loop, event: *FsEvent) void {
    loop.handle_finish_op(&event.handle) catch |err| {
        // A pending start op is always bound to an active or closing handle.
        unexpected(err);
    };
}

fn complete_start_failure(
    comptime Loop: type,
    loop: *Loop,
    event: *FsEvent,
    generation: u32,
    failure: errors.Failure,
) void {
    finish_start_op(Loop, loop, event);
    const hot = loop.validated_hot(&event.handle) catch null;
    if (hot) |record| {
        if (event.generation == generation and event.state == .preparing and record.get_state() == .active) {
            event.state = .delivering;
            event.last_event = .{ .path = event.path, .result = .{ .failure = failure } };
            if (event.callback) |callback| callback(event);
            if (event.generation == generation and event.state == .delivering) {
                clear_state(event);
                deactivate_if_active(Loop, loop, event) catch |err| {
                    // Deactivation only runs on an active handle with no pending op.
                    unexpected(err);
                };
            }
            return;
        }
    }
    clear_state(event);
    deactivate_if_active(Loop, loop, event) catch |err| {
        // Deactivation only runs on an active handle with no pending op.
        unexpected(err);
    };
}

fn StartWorker(comptime Loop: type, comptime Backend: type) type {
    return struct {
        fn run(work: *work_mod.Work) errors.Result {
            _ = Loop;
            const event: *FsEvent = @alignCast(@fieldParentPtr("start_work", work));
            return platform_fs_event.prepare(
                Backend,
                &event.native,
                event.path,
                event.options,
                event.buffer,
            );
        }
    };
}

fn StartComplete(comptime Loop: type) type {
    return struct {
        fn run(work: *work_mod.Work) void {
            const loop_ptr = work.userdata orelse {
                std.debug.assert(false);
                return;
            };
            const loop: *Loop = @ptrCast(@alignCast(loop_ptr));
            complete_start(Loop, loop, work);
        }
    };
}

fn complete_start(comptime Loop: type, loop: *Loop, work: *work_mod.Work) void {
    const Backend = @TypeOf(loop.backend);
    const event: *FsEvent = @alignCast(@fieldParentPtr("start_work", work));
    const generation = event.generation;
    const hot_before = loop.validated_hot(&event.handle) catch return;
    const stopping = event.stop_requested or hot_before.get_state() == .closing;
    var failure: ?errors.Failure = null;
    if (stopping) {
        platform_fs_event.discard(Backend, &event.native);
    } else {
        switch (work.result()) {
            .progress => switch (platform_fs_event.start(
                Backend,
                &loop.backend,
                &event.native,
                event.token,
                event.buffer,
            )) {
                .progress => {},
                .failure => |value| {
                    platform_fs_event.discard(Backend, &event.native);
                    failure = value;
                },
            },
            .failure => |value| {
                platform_fs_event.discard(Backend, &event.native);
                failure = value;
            },
        }
    }

    if (failure) |value| {
        complete_start_failure(Loop, loop, event, generation, value);
        return;
    }
    finish_start_op(Loop, loop, event);
    if (stopping) {
        clear_state(event);
        deactivate_if_active(Loop, loop, event) catch |err| {
            // Deactivation only runs on an active handle with no pending op.
            unexpected(err);
        };
        return;
    }
    event.state = .armed;
    event.rearm_pending = false;
    event.rearm_attempts = 0;
    event.cancel_retry = false;
}

fn begin_stop(
    comptime Loop: type,
    loop: *Loop,
    event: *FsEvent,
    completed: bool,
) errors.Error!StopOutcome {
    const Backend = @TypeOf(loop.backend);
    const outcome = try platform_fs_event.stop(
        Backend,
        &loop.backend,
        &event.native,
        event.token,
        completed,
    );
    switch (outcome) {
        .stopped => clear_state(event),
        .cancelling => {
            event.state = .cancelling;
            event.cancel_retry = false;
            event.rearm_pending = false;
            event.rearm_attempts = 0;
            event.stop_requested = false;
        },
        .cancel_retry => {
            event.state = .cancelling;
            event.cancel_retry = true;
            event.rearm_pending = false;
            event.rearm_attempts = 0;
            event.stop_requested = false;
        },
    }
    return outcome;
}

fn schedule_failure(
    comptime Loop: type,
    loop: *Loop,
    event: *FsEvent,
    failure: errors.Failure,
) void {
    const Backend = @TypeOf(loop.backend);
    _ = platform_fs_event.stop(
        Backend,
        &loop.backend,
        &event.native,
        event.token,
        true,
    ) catch StopOutcome.stopped; // Best-effort: failing watcher state is cleared after delivery.
    event.pending_failure = failure;
    event.rearm_pending = false;
    event.rearm_attempts = 0;
    event.cancel_retry = false;
    event.stop_requested = false;
    event.state = .ready;
}

pub fn start(
    comptime Loop: type,
    loop: *Loop,
    event: *FsEvent,
    executor: *executor_mod.ExecutorType(Loop),
    path: []const u8,
    buffer: []u8,
    options: fs_event_mod.Options,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    if (executor.loop != loop) return error.InvalidArgument;
    const hot = try loop.validated_hot(&event.handle);
    if (hot.get_kind() != .fs_event) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle => {},
        .active => return error.Busy,
    }
    if (event.state != .idle) return error.Busy;
    if (event.callback == null) return error.InvalidArgument;
    try platform_fs_event.validate_path(path);
    try platform_fs_event.validate_options(options);
    try platform_fs_event.validate_buffer_for(Backend, buffer);
    try platform_fs_event.validate_backend(Backend, &loop.backend);

    const generation = token_mod.next_generation(event.generation);
    const token = token_mod.encode(event.handle.slot.index, generation);
    event.generation = generation;
    event.token = token;
    event.path = path;
    event.buffer = buffer;
    event.options = options;
    event.last_event = .{};
    event.native = .{};
    event.rearm_pending = false;
    event.rearm_attempts = 0;
    event.cancel_retry = false;
    event.stop_requested = false;
    event.pending_result_code = 0;
    event.pending_flags = 0;
    event.pending_failure = null;

    try loop.handle_activate(&event.handle);
    loop.handle_begin_op(&event.handle) catch |err| {
        loop.handle_deactivate(&event.handle) catch |cleanup_err| {
            // Activation and begin_op just succeeded on an active idle handle.
            unexpected(cleanup_err);
        };
        clear_state(event);
        return err;
    };
    event.state = .preparing;
    const Worker = StartWorker(Loop, Backend);
    const Complete = StartComplete(Loop);
    event.start_work.init_in_place(Worker.run, Complete.run, loop);
    executor.submit(&event.start_work) catch |err| {
        loop.handle_finish_op(&event.handle) catch |cleanup_err| {
            // The pending op was just begun for this start submission.
            unexpected(cleanup_err);
        };
        loop.handle_deactivate(&event.handle) catch |cleanup_err| {
            // The handle remains active until this rejected submission rolls back.
            unexpected(cleanup_err);
        };
        clear_state(event);
        return err;
    };
}

pub fn stop(comptime Loop: type, loop: *Loop, event: *FsEvent) errors.Error!void {
    const hot = try loop.validated_hot(&event.handle);
    if (hot.get_kind() != .fs_event) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    if (event.state == .preparing) {
        event.stop_requested = true;
        _ = event.start_work.try_cancel_atomic();
        return;
    }
    if (event.state == .idle) {
        if (hot.get_state() == .active) try loop.handle_deactivate(&event.handle);
        return;
    }
    if (event.state == .cancelling) return;
    const completed = event.state == .ready or event.state == .delivering;
    const outcome = try begin_stop(Loop, loop, event, completed);
    if (outcome == .stopped and hot.get_state() == .active) {
        try loop.handle_deactivate(&event.handle);
    }
}

pub fn prepare_close(comptime Loop: type, loop: *Loop, h: *handle.Handle) errors.Error!void {
    const event: *FsEvent = @alignCast(@fieldParentPtr("handle", h));
    if (event.state == .preparing) {
        event.stop_requested = true;
        _ = event.start_work.try_cancel_atomic();
        return;
    }
    if (event.state == .idle or event.state == .cancelling) return;
    const completed = event.state == .ready or event.state == .delivering;
    _ = try begin_stop(Loop, loop, event, completed);
}

pub fn retry_pending(comptime Loop: type, loop: *Loop) errors.Error!void {
    if (loop.active_kind_count(.fs_event) == 0 and loop.closing_kind_count(.fs_event) == 0) return;
    const Backend = @TypeOf(loop.backend);
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_kind() != .fs_event) continue;
        const hot_state = snapshot.get_state();
        if (hot_state != .active and hot_state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const event: *FsEvent = @alignCast(@fieldParentPtr("handle", h));
        if (event.state == .cancelling and event.cancel_retry) {
            const outcome = platform_fs_event.retry_cancel(
                Backend,
                &loop.backend,
                &event.native,
                event.token,
            ) catch |err| switch (err) {
                error.QueueFull => {
                    event.cancel_retry = true;
                    continue;
                },
                else => return err,
            };
            switch (outcome) {
                .stopped => {
                    clear_state(event);
                    try deactivate_if_active(Loop, loop, event);
                },
                .cancelling => event.cancel_retry = false,
                .cancel_retry => event.cancel_retry = true,
            }
            continue;
        }
        if (event.state == .armed and event.rearm_pending) {
            const hot = loop.validated_hot(&event.handle) catch continue;
            if (hot.get_state() != .active) {
                event.rearm_pending = false;
                continue;
            }
            switch (platform_fs_event.rearm(
                Backend,
                &loop.backend,
                &event.native,
                event.token,
                event.buffer,
            )) {
                .progress => {
                    event.rearm_pending = false;
                    event.rearm_attempts = 0;
                },
                .failure => |failure| switch (failure.kind) {
                    error.QueueFull, error.Busy => {
                        event.rearm_attempts +|= 1;
                        if (event.rearm_attempts >= max_rearm_attempts) {
                            schedule_failure(Loop, loop, event, .{ .kind = error.Busy });
                        }
                    },
                    else => schedule_failure(Loop, loop, event, failure),
                },
            }
        }
    }
}

pub fn has_pending_work(comptime Loop: type, loop: *const Loop) bool {
    if (loop.active_kind_count(.fs_event) == 0 and loop.closing_kind_count(.fs_event) == 0) return false;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .fs_event) continue;
        const state = hot.get_state();
        if (state != .active and state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const event: *const FsEvent = @alignCast(@fieldParentPtr("handle", h));
        if (event.pending_failure != null) return true;
        if (event.state == .ready) return true;
        if (event.state == .armed and event.rearm_pending) return true;
        if (event.state == .cancelling and event.cancel_retry) return true;
    }
    return false;
}

pub fn close_pending_count(comptime Loop: type, loop: *const Loop) u32 {
    if (loop.closing_kind_count(.fs_event) == 0) return 0;
    var count: u32 = 0;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .fs_event) continue;
        if (hot.get_state() != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const event: *const FsEvent = @alignCast(@fieldParentPtr("handle", h));
        if (event.state == .cancelling) count += 1;
    }
    return count;
}

pub fn process_events(
    comptime Loop: type,
    loop: *Loop,
    events: []const @TypeOf(loop.backend).Event,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    if (comptime !@hasDecl(Backend.Event, "get_flags")) return;
    if (loop.active_kind_count(.fs_event) == 0 and loop.closing_kind_count(.fs_event) == 0) return;
    for (events) |event| {
        const info = token_mod.decode(event.token) orelse continue;
        const index: usize = @intCast(info.index);
        if (index >= loop.handle_ptrs.len) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const hot = loop.validated_hot(h) catch continue;
        if (hot.get_kind() != .fs_event) continue;
        const fs_event: *FsEvent = @alignCast(@fieldParentPtr("handle", h));
        if (fs_event.token != event.token or fs_event.generation != info.generation) continue;
        if (fs_event.state == .cancelling) {
            // Any completion ends the pending cancel, including a success race.
            platform_fs_event.finish_stop(Backend, &loop.backend, &fs_event.native, fs_event.token);
            clear_state(fs_event);
            if (hot.get_state() == .active) try loop.handle_deactivate(&fs_event.handle);
            continue;
        }
        if (hot.get_state() != .active) continue;
        if (fs_event.state != .armed) continue;
        fs_event.state = .ready;
        fs_event.pending_result_code = event.result_code;
        fs_event.pending_flags = event.reserved;
    }
}

fn deliver_failure_event(
    comptime Loop: type,
    loop: *Loop,
    event: *FsEvent,
    generation: u32,
    failure: errors.Failure,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    if (event.generation != generation or event.state != .delivering) return;
    _ = platform_fs_event.stop(
        Backend,
        &loop.backend,
        &event.native,
        event.token,
        true,
    ) catch StopOutcome.stopped; // Best-effort: failing watcher state is cleared after delivery.
    event.last_event = .{ .path = event.path, .result = .{ .failure = failure } };
    if (event.callback) |callback| callback(event);
    if (event.generation != generation or event.state != .delivering) return;
    clear_state(event);
    try deactivate_if_active(Loop, loop, event);
}

fn finish_terminal(comptime Loop: type, loop: *Loop, event: *FsEvent) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const outcome = try platform_fs_event.stop(
        Backend,
        &loop.backend,
        &event.native,
        event.token,
        true,
    );
    std.debug.assert(outcome == .stopped);
    clear_state(event);
    try deactivate_if_active(Loop, loop, event);
}

fn deliver_one(comptime Loop: type, loop: *Loop, event: *FsEvent) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const hot = loop.validated_hot(&event.handle) catch return;
    if (hot.get_state() != .active or hot.get_kind() != .fs_event) return;
    const generation = event.generation;
    const token = event.token;
    event.state = .delivering;

    if (event.pending_failure) |failure| {
        event.pending_failure = null;
        event.last_event = .{ .path = event.path, .result = .{ .failure = failure } };
        if (event.callback) |callback| callback(event);
        if (event.generation == generation and event.state == .delivering) {
            clear_state(event);
            try deactivate_if_active(Loop, loop, event);
        }
        return;
    }

    const pending_code = event.pending_result_code;
    const pending_flags = event.pending_flags;
    platform_fs_event.begin_delivery(
        Backend,
        &loop.backend,
        &event.native,
        token,
        pending_code,
        pending_flags,
    );
    while (event.state == .delivering) {
        var event_out: Event = .{};
        switch (platform_fs_event.next_event(
            Backend,
            &loop.backend,
            &event.native,
            token,
            pending_code,
            pending_flags,
            event.buffer,
            event.name_buffer[0..],
            &event_out,
        )) {
            .none => break,
            .failure => |failure| {
                try deliver_failure_event(Loop, loop, event, generation, failure);
                return;
            },
            .event => {},
        }
        event.last_event = event_out;
        if (event.callback) |callback| callback(event);
        if (event.generation != generation or event.state != .delivering) return;
        const post = loop.validated_hot(&event.handle) catch return;
        if (post.get_state() != .active or post.get_kind() != .fs_event) return;
        if (platform_fs_event.is_terminal(Backend, &event.native)) {
            try finish_terminal(Loop, loop, event);
            return;
        }
    }
    if (event.generation != generation or event.state != .delivering) return;
    const post = loop.validated_hot(&event.handle) catch return;
    if (post.get_state() != .active or post.get_kind() != .fs_event) return;
    switch (platform_fs_event.rearm(
        Backend,
        &loop.backend,
        &event.native,
        token,
        event.buffer,
    )) {
        .progress => {
            event.state = .armed;
            event.rearm_pending = false;
            event.rearm_attempts = 0;
        },
        .failure => |failure| switch (failure.kind) {
            error.QueueFull, error.Busy => {
                event.state = .armed;
                event.rearm_pending = true;
                event.rearm_attempts = 1;
            },
            else => try deliver_failure_event(Loop, loop, event, generation, failure),
        },
    }
}

pub fn deliver_ready(comptime Loop: type, loop: *Loop, io: std.Io) errors.Error!void {
    _ = io;
    if (loop.active_kind_count(.fs_event) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_state() != .active) continue;
        if (snapshot.get_kind() != .fs_event) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const event: *FsEvent = @alignCast(@fieldParentPtr("handle", h));
        if (event.state != .ready) continue;
        try deliver_one(Loop, loop, event);
    }
}
