//! Process wait submission, completion delivery, and cleanup helpers.
//!
//! Wait workers execute on the caller-supplied bounded executor and callbacks
//! run only on the loop thread in the completion phase.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_process = @import("../platform/process.zig");
const handle_mod = @import("handle.zig");

const Process = handle_mod.Process;
const ExitStatus = handle_mod.ExitStatus;

fn failure(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

fn unexpected(_: errors.Error) noreturn {
    std.debug.assert(false);
    @trap();
}

fn backend_of(comptime Loop: type) type {
    return @TypeOf(@as(Loop, undefined).backend);
}

fn discard_process(comptime Loop: type, loop: *Loop, process: *Process) void {
    platform_process.discard(backend_of(Loop), &loop.backend, &process.native, process.seam_data);
}

pub fn relinquish_process(comptime Loop: type, loop: *Loop, process: *Process) void {
    platform_process.relinquish(backend_of(Loop), &loop.backend, &process.native, process.seam_data);
}

pub fn deactivate_if_active(comptime Loop: type, loop: *Loop, process: *Process) errors.Error!void {
    const hot = loop.validated_hot(&process.handle) catch return;
    if (hot.get_state() == .active) try loop.handle_deactivate(&process.handle);
}

const max_stop_retries: u32 = 3;

pub fn needs_worker_wait(process: *const Process) bool {
    if (process.wait_policy) |policy| return policy(&process.native);
    return process.native.worker_wait or process.native.early_exit;
}

fn wait_ops(comptime Loop: type) type {
    return struct {
        fn worker(work: *work_mod.Work) errors.Result {
            const process: *Process = handle_mod.from_wait_work(work);
            if (process.wait_worker) |worker_fn| return worker_fn(work);
            return platform_process.wait(backend_of(Loop), &process.native, &process.flags, process.seam_data);
        }

        fn complete(work: *work_mod.Work) void {
            const loop_ptr = work.userdata orelse {
                std.debug.assert(false);
                return;
            };
            const loop: *Loop = @ptrCast(@alignCast(loop_ptr));
            const process: *Process = handle_mod.from_wait_work(work);
            complete_wait(Loop, loop, process, work.result());
        }
    };
}

pub fn submit_wait(
    comptime Loop: type,
    loop: *Loop,
    executor: *executor_mod.ExecutorType(Loop),
    process: *Process,
) errors.Error!void {
    if (process.wait_active) return;
    process.wait_work.init_in_place(wait_ops(Loop).worker, wait_ops(Loop).complete, loop);
    process.wait_active = true;
    executor.submit(&process.wait_work) catch |err| {
        process.wait_active = false;
        return err;
    };
}

pub fn submit_wait_with_fallback(comptime Loop: type, loop: *Loop, process: *Process) void {
    const raw_executor = process.executor orelse {
        process.state = .ready;
        return;
    };
    const executor: *executor_mod.ExecutorType(Loop) = @ptrCast(@alignCast(raw_executor));
    submit_wait(Loop, loop, executor, process) catch |err| switch (err) {
        error.ConcurrencyUnavailable => {
            process.wait_submit_pending = true;
        },
        else => {
            if (!process.stop_requested and !process.cancel_requested and process.pending_failure == null) {
                process.pending_failure = failure(error.Canceled);
                process.cancel_requested = true;
            }
            settle_unadmitted_wait(Loop, loop, process, err);
        },
    };
}

pub fn settle_unadmitted_wait(
    comptime Loop: type,
    loop: *Loop,
    process: *Process,
    err: errors.Error,
) void {
    process.wait_submit_pending = false;
    const Backend = backend_of(Loop);
    if (process.adopted) {
        relinquish_process(Loop, loop, process);
        if (process.stop_requested) {
            handle_mod.clear_runtime(process);
            return;
        }
        if (process.pending_failure) |pending| {
            process.pending_failure = null;
            deliver_exit_or_failure(Loop, loop, process, .{ .failure = pending }, .{});
            return;
        }
        deliver_canceled(Loop, loop, process, .{});
        return;
    }
    const direct = platform_process.reap(Backend, &loop.backend, &process.native, null, process.seam_data);
    cleanup_registration(Loop, loop, process, true) catch |cleanup_err| {
        if (process.pending_failure == null) process.pending_failure = failure(cleanup_err);
    };
    discard_process(Loop, loop, process);
    if (process.stop_requested) {
        handle_mod.clear_runtime(process);
        return;
    }
    if (process.pending_failure) |pending| {
        process.pending_failure = null;
        deliver_exit_or_failure(Loop, loop, process, .{ .failure = pending }, .{});
        return;
    }
    if (process.cancel_requested) {
        if (direct == .failure and direct.failure.kind != error.WouldBlock and
            direct.failure.kind != error.Canceled)
        {
            deliver_exit_or_failure(Loop, loop, process, direct, .{});
            return;
        }
        const exit = if (direct == .progress)
            platform_process.decode_exit(Backend, &loop.backend, direct, process.seam_data)
        else
            ExitStatus{};
        deliver_canceled(Loop, loop, process, exit);
        return;
    }
    if (direct == .failure and direct.failure.kind != error.WouldBlock) {
        deliver_exit_or_failure(Loop, loop, process, direct, .{});
        return;
    }
    deliver_exit_or_failure(Loop, loop, process, .{ .failure = failure(err) }, .{});
}

pub fn begin_terminate_cleanup(
    comptime Loop: type,
    loop: *Loop,
    comptime Backend: type,
    process: *Process,
) void {
    _ = platform_process.terminate(Backend, &loop.backend, &process.native, process.seam_data);
    process.stop_requested = true;
    process.flags.stop.store(true, .release);
    process.state = .cancelling;
    if (needs_worker_wait(process)) {
        submit_wait_with_fallback(Loop, loop, process);
        return;
    }
    const arm_result = platform_process.arm(Backend, &loop.backend, &process.native, process.token, process.seam_data);
    switch (arm_result) {
        .progress => {},
        .failure => {
            process.native.worker_wait = true;
            submit_wait_with_fallback(Loop, loop, process);
        },
    }
}

pub fn deliver_canceled(comptime Loop: type, loop: *Loop, process: *Process, exit: ExitStatus) void {
    const generation = process.generation;
    process.last_event = .{
        .result = .{ .failure = failure(error.Canceled) },
        .exit = exit,
        .spawned = true,
    };
    process.state = .delivering;
    if (process.callback) |callback| callback(process);
    if (process.generation == generation and process.state == .delivering) {
        handle_mod.clear_runtime(process);
        deactivate_if_active(Loop, loop, process) catch |err| unexpected(err);
    }
}

pub fn deliver_exit_or_failure(
    comptime Loop: type,
    loop: *Loop,
    process: *Process,
    result: errors.Result,
    exit: ExitStatus,
) void {
    const generation = process.generation;
    process.last_event = .{ .result = result, .exit = exit, .spawned = true };
    process.state = .delivering;
    if (process.callback) |callback| callback(process);
    if (process.generation == generation and process.state == .delivering) {
        handle_mod.clear_runtime(process);
        deactivate_if_active(Loop, loop, process) catch |err| unexpected(err);
    }
}

fn complete_wait(comptime Loop: type, loop: *Loop, process: *Process, wait_result: errors.Result) void {
    process.wait_active = false;
    process.wait_submit_pending = false;
    const hot = loop.validated_hot(&process.handle) catch {
        handle_mod.clear_runtime(process);
        return;
    };
    const hot_state = hot.get_state();
    if (hot_state != .active and hot_state != .closing) return;
    const closing = process.stop_requested or hot_state == .closing;
    const Backend = backend_of(Loop);
    if (process.adopted and (closing or process.cancel_requested)) {
        relinquish_process(Loop, loop, process);
        if (closing) {
            handle_mod.clear_runtime(process);
            return;
        }
        process.pending_cancel = true;
        deliver_canceled(Loop, loop, process, .{});
        return;
    }
    const timed_out = switch (wait_result) {
        .failure => |value| value.kind == error.Timeout,
        .progress => false,
    };
    if (timed_out and (closing or process.cancel_requested)) {
        if (process.stop_attempts < max_stop_retries) {
            process.stop_attempts += 1;
            _ = platform_process.terminate(Backend, &loop.backend, &process.native, process.seam_data);
            process.state = .cancelling;
            process.wait_submit_pending = true;
            return;
        }
        // Best-effort registration cleanup after bounded timeout exhaustion.
        cleanup_registration(Loop, loop, process, true) catch |err| {
            process.last_failure = failure(err);
        };
        discard_process(Loop, loop, process);
        if (closing) {
            handle_mod.clear_runtime(process);
            return;
        }
        deliver_exit_or_failure(Loop, loop, process, wait_result, .{});
        return;
    }
    const final_result = platform_process.reap(Backend, &loop.backend, &process.native, wait_result, process.seam_data);
    cleanup_registration(Loop, loop, process, true) catch |err| {
        if (process.pending_failure == null) process.pending_failure = failure(err);
    };
    platform_process.discard(Backend, &loop.backend, &process.native, process.seam_data);
    if (closing) {
        handle_mod.clear_runtime(process);
        return;
    }
    if (final_result == .failure and final_result.failure.kind != error.Canceled) {
        if (final_result.failure.kind != error.WouldBlock) {
            deliver_exit_or_failure(Loop, loop, process, final_result, .{});
            return;
        }
    }
    if (process.cancel_requested) {
        const exit = if (final_result == .progress)
            platform_process.decode_exit(Backend, &loop.backend, final_result, process.seam_data)
        else
            ExitStatus{};
        deliver_canceled(Loop, loop, process, exit);
        return;
    }
    if (process.pending_failure) |pending| {
        process.pending_failure = null;
        deliver_exit_or_failure(Loop, loop, process, .{ .failure = pending }, .{});
        return;
    }
    if (final_result == .failure) {
        deliver_exit_or_failure(Loop, loop, process, final_result, .{});
        return;
    }
    const exit = platform_process.decode_exit(Backend, &loop.backend, final_result, process.seam_data);
    deliver_exit_or_failure(Loop, loop, process, .{ .progress = .{ .amount = 0 } }, exit);
}

pub fn cleanup_registration(comptime Loop: type, loop: *Loop, process: *Process, completed: bool) errors.Error!void {
    const outcome = try platform_process.stop(
        backend_of(Loop),
        &loop.backend,
        &process.native,
        process.token,
        completed,
        process.seam_data,
    );
    switch (outcome) {
        .stopped => {},
        .cancelling => {
            process.state = .cancelling;
            process.cancel_retry = false;
        },
        .cancel_retry => {
            process.state = .cancelling;
            process.cancel_retry = true;
        },
    }
}
