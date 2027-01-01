//! Process lifecycle transitions, completion delivery, and loop hooks.
//!
//! All callbacks run on the loop thread in the completion phase. Spawn-owned
//! children use bounded cancel/close cleanup and retain a recoverable
//! `CleanupRecord` with native ownership on exhaustion; adopted processes
//! relinquish their watch without kill or implicit reap on stop, while
//! successful POSIX adoption reaps normal exit exclusively.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_process = @import("../platform/process.zig");
const handle_mod = @import("handle.zig");
const token_mod = @import("../loop/process_driver/token.zig");

const Process = handle_mod.Process;
const ExitStatus = handle_mod.ExitStatus;
const CancelOutcome = handle_mod.CancelOutcome;

const delivery = @import("delivery.zig");
pub const relinquish_process = delivery.relinquish_process;
pub const submit_wait = delivery.submit_wait;

fn failure(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

pub fn unexpected(_: errors.Error) noreturn {
    std.debug.assert(false);
    @trap();
}

pub fn backend_of(comptime Loop: type) type {
    return @TypeOf(@as(Loop, undefined).backend);
}

pub fn discard_process(comptime Loop: type, loop: *Loop, process: *Process) void {
    platform_process.discard(backend_of(Loop), &loop.backend, &process.native, process.seam_data);
}

pub fn deactivate_if_active(comptime Loop: type, loop: *Loop, process: *Process) errors.Error!void {
    const hot = loop.validated_hot(&process.handle) catch return;
    if (hot.get_state() == .active) try loop.handle_deactivate(&process.handle);
}

fn finish_spawn_op(comptime Loop: type, loop: *Loop, process: *Process) void {
    loop.handle_finish_op(&process.handle) catch |err| unexpected(err);
}

fn pid_from_native(state: *const platform_process.State) u32 {
    if (state.process_id != 0) return state.process_id;
    if (state.pid > 0) return @intCast(state.pid);
    return 0;
}

pub fn complete_spawn(comptime Loop: type, loop: *Loop, process: *Process, result: errors.Result) void {
    const hot = loop.validated_hot(&process.handle) catch {
        handle_mod.clear_runtime(process);
        return;
    };
    const hot_state = hot.get_state();
    const closing = process.stop_requested or hot_state == .closing;
    const Backend = backend_of(Loop);

    if (closing) {
        if (result == .failure) {
            handle_mod.clear_runtime(process);
            finish_spawn_op(Loop, loop, process);
            return;
        }
        process.pid_value = pid_from_native(&process.native);
        process.has_pid = true;
        delivery.begin_terminate_cleanup(Loop, loop, Backend, process);
        finish_spawn_op(Loop, loop, process);
        return;
    }
    if (result == .failure) {
        finish_spawn_op(Loop, loop, process);
        delivery.deliver_exit_or_failure(Loop, loop, process, result, .{});
        return;
    }
    process.pid_value = pid_from_native(&process.native);
    process.has_pid = true;
    if (process.native.early_exit) {
        process.state = .ready;
        finish_spawn_op(Loop, loop, process);
        return;
    }
    if (delivery.needs_worker_wait(process)) {
        process.state = .watching;
        finish_spawn_op(Loop, loop, process);
        delivery.submit_wait_with_fallback(Loop, loop, process);
        return;
    }
    const arm_result = platform_process.arm(Backend, &loop.backend, &process.native, process.token, process.seam_data);
    switch (arm_result) {
        .progress => {
            finish_spawn_op(Loop, loop, process);
            if (process.native.early_exit) {
                process.state = .ready;
            } else if (process.native.worker_wait or delivery.needs_worker_wait(process)) {
                process.state = .watching;
                delivery.submit_wait_with_fallback(Loop, loop, process);
            } else {
                process.state = .watching;
            }
        },
        .failure => |value| {
            process.pending_failure = value;
            process.flags.stop.store(true, .release);
            process.state = .cancelling;
            finish_spawn_op(Loop, loop, process);
            if (!process.native.reaped and !process.native.early_exit and
                !delivery.request_terminate(Loop, loop, process))
            {
                process.cleanup_pending = true;
                process.cleanup_attempts = 0;
                return;
            }
            process.native.worker_wait = true;
            delivery.submit_wait_with_fallback(Loop, loop, process);
        },
    }
}

pub fn cancel_adopted(comptime Loop: type, loop: *Loop, process: *Process) CancelOutcome {
    if (process.native.worker_wait) {
        process.cancel_requested = true;
        process.flags.cancel.store(true, .release);
        return .accepted;
    }
    const outcome = platform_process.stop(
        backend_of(Loop),
        &loop.backend,
        &process.native,
        process.token,
        false,
        process.seam_data,
    ) catch return .busy;
    process.cancel_requested = true;
    switch (outcome) {
        .stopped => {
            relinquish_process(Loop, loop, process);
            process.state = .ready;
            process.no_reap_ready = true;
            process.pending_cancel = true;
        },
        .cancelling => {
            process.state = .cancelling;
            process.cancel_retry = false;
            process.pending_cancel = true;
        },
        .cancel_retry => {
            process.state = .cancelling;
            process.cancel_retry = true;
            process.pending_cancel = true;
        },
    }
    return .accepted;
}

pub fn prepare_close(comptime Loop: type, loop: *Loop, h: *handle.Handle) errors.Error!void {
    const process: *Process = handle_mod.from_handle(h);
    if (process.state == .idle) return;
    process.stop_requested = true;
    const Backend = backend_of(Loop);
    switch (process.state) {
        .idle => {},
        .spawning => {
            _ = process.spawn_work.try_cancel_atomic();
        },
        .watching => {
            process.flags.stop.store(true, .release);
            if (process.adopted) {
                if (process.native.worker_wait) return;
                const outcome = try platform_process.stop(
                    Backend,
                    &loop.backend,
                    &process.native,
                    process.token,
                    false,
                    process.seam_data,
                );
                switch (outcome) {
                    .stopped => {
                        relinquish_process(Loop, loop, process);
                        handle_mod.clear_runtime(process);
                    },
                    .cancelling => {
                        process.state = .cancelling;
                        process.cancel_retry = false;
                        process.pending_cancel = false;
                    },
                    .cancel_retry => {
                        process.state = .cancelling;
                        process.cancel_retry = true;
                        process.pending_cancel = false;
                    },
                }
                return;
            }
            const terminated = delivery.request_terminate(Loop, loop, process);
            if (!terminated and !process.native.reaped and !process.native.early_exit) {
                if (!process.wait_active) {
                    delivery.cleanup_registration(Loop, loop, process, true) catch |err| {
                        process.last_failure = failure(err);
                    };
                    process.cleanup_pending = true;
                    process.cleanup_attempts = 0;
                    process.state = .cancelling;
                }
            } else if (terminated and process.native.early_exit) {
                process.state = .ready;
            }
        },
        .ready, .delivering, .cancelling => {},
    }
}

pub fn retry_pending(comptime Loop: type, loop: *Loop) errors.Error!void {
    if (loop.active_kind_count(.process) == 0 and loop.closing_kind_count(.process) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_kind() != .process) continue;
        const hot_state = snapshot.get_state();
        if (hot_state != .active and hot_state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const process: *Process = handle_mod.from_handle(h);
        const Backend = backend_of(Loop);
        const hot = loop.validated_hot(&process.handle) catch continue;
        const closing = process.stop_requested or hot.get_state() == .closing;
        if (process.cancel_retry and process.state == .cancelling) {
            const outcome = platform_process.retry_cancel(
                Backend,
                &loop.backend,
                &process.native,
                process.token,
                process.seam_data,
            ) catch |err| switch (err) {
                error.QueueFull => {
                    process.cancel_retry = true;
                    continue;
                },
                else => return err,
            };
            switch (outcome) {
                .stopped => {
                    process.cancel_retry = false;
                    relinquish_process(Loop, loop, process);
                    if (closing) {
                        handle_mod.clear_runtime(process);
                    } else if (process.pending_cancel and process.adopted) {
                        process.state = .ready;
                        process.no_reap_ready = true;
                    } else {
                        handle_mod.clear_runtime(process);
                    }
                },
                .cancelling => process.cancel_retry = false,
                .cancel_retry => process.cancel_retry = true,
            }
            continue;
        }
        if (process.cleanup_pending) continue;
        if (process.wait_submit_pending and (process.state == .watching or process.state == .cancelling)) {
            const raw_executor = process.executor orelse continue;
            const executor: *executor_mod.ExecutorType(Loop) = @ptrCast(@alignCast(raw_executor));
            submit_wait(Loop, loop, executor, process) catch |err| switch (err) {
                error.ConcurrencyUnavailable => continue,
                else => {
                    if (!closing and !process.cancel_requested and process.pending_failure == null) {
                        process.pending_failure = failure(error.Canceled);
                    }
                    delivery.settle_unadmitted_wait(Loop, loop, process, err);
                },
            };
        }
    }
}

pub fn process_events(
    comptime Loop: type,
    loop: *Loop,
    events: []const @TypeOf(loop.backend).Event,
) errors.Error!void {
    if (loop.active_kind_count(.process) == 0 and loop.closing_kind_count(.process) == 0) return;
    for (events) |event| {
        const info = token_mod.decode(event.token) orelse continue;
        const index: usize = @intCast(info.index);
        if (index >= loop.handle_ptrs.len) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const hot = loop.validated_hot(h) catch continue;
        if (hot.get_kind() != .process) continue;
        const process: *Process = handle_mod.from_handle(h);
        if (process.token != event.token or process.generation != info.generation) continue;
        if (process.cleanup_pending) continue;
        if (process.state == .cancelling and process.adopted) {
            platform_process.finish_stop(
                backend_of(Loop),
                &loop.backend,
                &process.native,
                process.token,
                process.seam_data,
            );
            relinquish_process(Loop, loop, process);
            if (hot.get_state() == .closing or process.stop_requested) {
                handle_mod.clear_runtime(process);
            } else if (process.pending_cancel) {
                process.state = .ready;
                process.no_reap_ready = true;
            } else {
                handle_mod.clear_runtime(process);
            }
            continue;
        }
        const watchable = process.state == .watching or
            (process.state == .cancelling and !process.adopted);
        if (!watchable) continue;
        if (process.native.worker_wait) continue;
        const event_result = platform_process.event_result(
            backend_of(Loop),
            &loop.backend,
            event,
            process.seam_data,
        );
        if (event_result == .failure) process.pending_failure = event_result.failure;
        process.state = .ready;
    }
}

pub fn deliver_ready(comptime Loop: type, loop: *Loop, io: std.Io) errors.Error!void {
    _ = io;
    if (loop.active_kind_count(.process) == 0 and loop.closing_kind_count(.process) == 0) return;
    const capacity = loop.handle_hot.len;
    var index: usize = 0;
    while (index < capacity) : (index += 1) {
        const snapshot = loop.handle_hot[index];
        if (!snapshot.is_registered() or snapshot.get_kind() != .process) continue;
        const hot_state = snapshot.get_state();
        if (hot_state != .active and hot_state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const process: *Process = handle_mod.from_handle(h);
        if (process.state != .ready and !process.cleanup_pending) continue;
        try deliver_ready_one(Loop, loop, process);
    }
}

fn deliver_ready_one(comptime Loop: type, loop: *Loop, process: *Process) errors.Error!void {
    const hot = loop.validated_hot(&process.handle) catch return;
    if (hot.get_kind() != .process) return;
    const hot_state = hot.get_state();
    if (hot_state != .active and hot_state != .closing) return;
    const Backend = backend_of(Loop);
    if (process.cleanup_pending) {
        delivery.advance_cleanup(Loop, loop, process);
        return;
    }
    if (process.no_reap_ready) {
        process.no_reap_ready = false;
        if (process.stop_requested or hot_state == .closing) {
            handle_mod.clear_runtime(process);
            return;
        }
        delivery.deliver_canceled(Loop, loop, process, .{});
        return;
    }
    if (process.pending_failure) |pending| {
        if (process.adopted) {
            const closing_now = process.stop_requested or hot_state == .closing;
            process.pending_failure = null;
            delivery.cleanup_registration(Loop, loop, process, true) catch |err| {
                process.last_failure = failure(err);
            };
            relinquish_process(Loop, loop, process);
            if (closing_now) {
                handle_mod.clear_runtime(process);
                return;
            }
            delivery.deliver_exit_or_failure(Loop, loop, process, .{ .failure = pending }, .{});
            return;
        }
        const terminated = delivery.request_terminate(Loop, loop, process);
        process.flags.stop.store(true, .release);
        delivery.cleanup_registration(Loop, loop, process, true) catch |err| {
            process.last_failure = failure(err);
        };
        if (!terminated and !process.native.reaped and !process.native.early_exit) {
            process.cleanup_pending = true;
            process.cleanup_attempts = 0;
            process.state = .cancelling;
            return;
        }
        process.native.worker_wait = true;
        process.state = .cancelling;
        delivery.submit_wait_with_fallback(Loop, loop, process);
        return;
    }
    const result = platform_process.reap(Backend, &loop.backend, &process.native, null, process.seam_data);
    if (result == .failure and result.failure.kind == error.WouldBlock) {
        if (!process.terminate_sent and (process.stop_requested or process.cancel_requested or hot_state == .closing)) {
            if (!delivery.request_terminate(Loop, loop, process)) {
                delivery.cleanup_registration(Loop, loop, process, true) catch |err| {
                    if (process.pending_failure == null) process.pending_failure = failure(err);
                };
                process.cleanup_pending = true;
                process.cleanup_attempts = 0;
                process.state = .cancelling;
            }
        }
        return;
    }
    delivery.cleanup_registration(Loop, loop, process, true) catch |err| {
        if (process.pending_failure == null) process.pending_failure = failure(err);
    };
    platform_process.discard(Backend, &loop.backend, &process.native, process.seam_data);
    if (process.stop_requested or hot_state == .closing) {
        handle_mod.clear_runtime(process);
        return;
    }
    if (process.cancel_requested) {
        const exit = if (result == .progress)
            platform_process.decode_exit(Backend, &loop.backend, result, process.seam_data)
        else
            ExitStatus{};
        delivery.deliver_canceled(Loop, loop, process, exit);
        return;
    }
    if (process.pending_failure) |pending| {
        process.pending_failure = null;
        delivery.deliver_exit_or_failure(Loop, loop, process, .{ .failure = pending }, .{});
        return;
    }
    if (result == .failure) {
        delivery.deliver_exit_or_failure(Loop, loop, process, result, .{});
        return;
    }
    const exit = platform_process.decode_exit(Backend, &loop.backend, result, process.seam_data);
    delivery.deliver_exit_or_failure(Loop, loop, process, .{ .progress = .{ .amount = 0 } }, exit);
}

pub fn has_pending_work(comptime Loop: type, loop: *const Loop) bool {
    if (loop.active_kind_count(.process) == 0 and loop.closing_kind_count(.process) == 0) return false;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .process) continue;
        const state = hot.get_state();
        if (state != .active and state != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const process: *const Process = handle_mod.from_handle(h);
        if (process.state == .ready) return true;
        if (process.cancel_retry or process.wait_submit_pending or process.cleanup_pending) return true;
    }
    return false;
}

pub fn close_pending_count(comptime Loop: type, loop: *const Loop) u32 {
    if (loop.closing_kind_count(.process) == 0) return 0;
    var count: u32 = 0;
    for (loop.handle_hot, 0..) |hot, index| {
        if (!hot.is_registered() or hot.get_kind() != .process) continue;
        if (hot.get_state() != .closing) continue;
        const h = loop.handle_ptrs[index] orelse continue;
        const process: *const Process = handle_mod.from_handle(h);
        if (process.state != .idle) count += 1;
    }
    return count;
}
