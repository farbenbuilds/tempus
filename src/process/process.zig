//! Caller-owned process lifecycle API over the loop completion phase.
//!
//! Spawn and adopt input/scratch are borrowed until completion or close.
//! Exit, spawn-failure, and cancellation callbacks run only on the loop thread
//! in the completions phase, never inline. Spawn-owned child cleanup on
//! close/cancel is bounded; on exhaustion Tempus retains native PID/HANDLE
//! ownership and the raw failure in a recoverable `CleanupRecord` instead of
//! guaranteeing termination or reap. Successful POSIX adoption takes exclusive
//! normal-exit reaping; rejected adoption preserves caller ownership, and
//! cancel/close of an adopted process relinquishes the watch without killing or
//! reaping it. Tempus allocates nothing per process.

const std = @import("std");
const errors = @import("../core/error.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_process = @import("../platform/process.zig");
const handle_mod = @import("handle.zig");
const driver = @import("driver.zig");

pub const Process = handle_mod.Process;
pub const Status = handle_mod.Status;
pub const Options = handle_mod.Options;
pub const Event = handle_mod.Event;
pub const Callback = handle_mod.Callback;
pub const NativeId = handle_mod.NativeId;
pub const ExitStatus = handle_mod.ExitStatus;
pub const CancelOutcome = handle_mod.CancelOutcome;
pub const CleanupRecord = handle_mod.CleanupRecord;

/// Result of an explicit nonblocking cleanup retry on an exhausted process.
pub const CleanupOutcome = union(enum) {
    pending,
    reaped: ExitStatus,
    failure: errors.Failure,
};

fn validate_idle(comptime Loop: type, loop: *Loop, process: *Process) errors.Error!void {
    const hot = try loop.validated_hot(&process.handle);
    if (hot.get_kind() != .process) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle => {},
        .active => return error.Busy,
    }
    if (process.state != .idle) return error.Busy;
    if (process.cleanup_exhausted) return error.Busy;
    if (process.callback == null) return error.InvalidArgument;
}

pub const NativeSeam = struct {
    pub fn validate(comptime Loop: type, loop: *Loop, ctx: ?*anyopaque) errors.Error!void {
        _ = ctx;
        return platform_process.validate_backend(driver.backend_of(Loop), &loop.backend);
    }

    pub fn validate_spawn(executable: []const u8, argv: []const []const u8, scratch: []const u8) errors.Error!void {
        return platform_process.validate_spawn(executable, argv, scratch);
    }

    pub fn spawn(
        comptime Loop: type,
        state: *platform_process.State,
        executable: []const u8,
        argv: []const []const u8,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) errors.Result {
        _ = Loop;
        _ = ctx;
        return platform_process.spawn(state, executable, argv, scratch);
    }

    pub fn adopt(
        comptime Loop: type,
        state: *platform_process.State,
        id: NativeId,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) errors.Result {
        _ = Loop;
        _ = ctx;
        return platform_process.adopt(state, id, scratch);
    }

    pub fn needs_worker_wait(state: *const platform_process.State) bool {
        return platform_process.needs_worker_wait(state);
    }

    pub fn wait(
        comptime Loop: type,
        state: *platform_process.State,
        flags: *const platform_process.WaitFlags,
        ctx: ?*anyopaque,
    ) errors.Result {
        _ = ctx;
        return platform_process.wait(driver.backend_of(Loop), state, flags, null);
    }

    pub fn kill(
        comptime Loop: type,
        loop: *Loop,
        state: *platform_process.State,
        signal: ?u32,
        ctx: ?*anyopaque,
    ) errors.Result {
        _ = ctx;
        return platform_process.kill(driver.backend_of(Loop), &loop.backend, state, signal, null);
    }

    pub fn terminate(
        comptime Loop: type,
        loop: *Loop,
        state: *platform_process.State,
        ctx: ?*anyopaque,
    ) errors.Result {
        _ = ctx;
        return platform_process.terminate(driver.backend_of(Loop), &loop.backend, state, null);
    }
};

pub fn ProcessType(comptime Loop: type) type {
    return ProcessDriver(Loop, NativeSeam);
}

pub fn ProcessTypeWith(comptime Loop: type, comptime Seam: type) type {
    return ProcessDriver(Loop, Seam);
}

pub fn ProcessDriver(comptime Loop: type, comptime Seam: type) type {
    return struct {
        const Self = @This();
        pub const Executor = executor_mod.ExecutorType(Loop);

        loop: *Loop,
        executor: *Executor,

        pub fn init_in_place(self: *Self, loop: *Loop, executor: *Executor) errors.Error!void {
            if (executor.loop != loop) return error.InvalidArgument;
            self.* = .{ .loop = loop, .executor = executor };
        }

        fn SeamWaitWorker(comptime L: type, comptime S: type) type {
            return struct {
                fn worker(work: *work_mod.Work) errors.Result {
                    const process: *Process = handle_mod.from_wait_work(work);
                    return S.wait(L, &process.native, &process.flags, process.seam_data);
                }
            };
        }

        fn SeamWaitPolicy(comptime S: type) type {
            return struct {
                fn needs(state: *const platform_process.State) bool {
                    return S.needs_worker_wait(state);
                }
            };
        }

        fn preflight_executor(executor: *Executor) errors.Error!void {
            switch (executor.lifecycle()) {
                .running => {},
                .shutting_down, .stopped => return error.Closing,
            }
            if (executor.active_count() >= executor.capacity()) return error.ConcurrencyUnavailable;
        }

        fn SpawnOps(comptime L: type, comptime S: type) type {
            return struct {
                fn worker(work: *work_mod.Work) errors.Result {
                    const process: *Process = handle_mod.from_spawn_work(work);
                    return S.spawn(
                        L,
                        &process.native,
                        process.options.executable,
                        process.options.argv,
                        process.scratch,
                        process.seam_data,
                    );
                }

                fn complete(work: *work_mod.Work) void {
                    const loop_ptr = work.userdata orelse {
                        std.debug.assert(false);
                        return;
                    };
                    const loop: *L = @ptrCast(@alignCast(loop_ptr));
                    const process: *Process = handle_mod.from_spawn_work(work);
                    driver.complete_spawn(L, loop, process, work.result());
                }
            };
        }

        pub fn spawn(self: *Self, process: *Process, options: Options, scratch: []u8) errors.Error!void {
            try validate_idle(Loop, self.loop, process);
            try Seam.validate(Loop, self.loop, process.seam_data);
            try Seam.validate_spawn(options.executable, options.argv, scratch);
            handle_mod.reset_for_start(process);
            process.options = options;
            process.scratch = scratch;
            process.adopted = false;
            process.executor = @ptrCast(self.executor);
            process.wait_worker = SeamWaitWorker(Loop, Seam).worker;
            process.wait_policy = SeamWaitPolicy(Seam).needs;
            handle_mod.reset_wait_flags(&process.flags);
            process.flags.lifecycle = &self.executor.lifecycle_state;
            try handle_mod.assign_new_token(process);
            try self.loop.handle_activate(&process.handle);
            self.loop.handle_begin_op(&process.handle) catch |err| {
                self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                handle_mod.clear_runtime(process);
                return err;
            };
            process.state = .spawning;
            const Ops = SpawnOps(Loop, Seam);
            process.spawn_work.init_in_place(Ops.worker, Ops.complete, self.loop);
            self.executor.submit(&process.spawn_work) catch |err| {
                self.loop.handle_finish_op(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                handle_mod.clear_runtime(process);
                return err;
            };
        }

        pub fn adopt(self: *Self, process: *Process, id: NativeId, scratch: []u8) errors.Error!void {
            try validate_idle(Loop, self.loop, process);
            try Seam.validate(Loop, self.loop, process.seam_data);
            try preflight_executor(self.executor);
            handle_mod.reset_for_start(process);
            process.scratch = scratch;
            process.executor = @ptrCast(self.executor);
            process.wait_worker = SeamWaitWorker(Loop, Seam).worker;
            process.wait_policy = SeamWaitPolicy(Seam).needs;
            try handle_mod.assign_new_token(process);
            try self.loop.handle_activate(&process.handle);
            const result = Seam.adopt(Loop, &process.native, id, scratch, process.seam_data);
            switch (result) {
                .failure => |value| {
                    self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                    handle_mod.clear_runtime(process);
                    process.last_failure = value;
                    return value.kind;
                },
                .progress => {},
            }
            process.adopted = true;
            process.flags.terminate_on_stop = false;
            process.flags.lifecycle = &self.executor.lifecycle_state;
            const pid_value = if (process.native.process_id != 0)
                process.native.process_id
            else if (process.native.pid > 0)
                @as(u32, @intCast(process.native.pid))
            else
                0;
            process.pid_value = pid_value;
            process.has_pid = pid_value != 0;
            if (process.native.early_exit) {
                process.state = .ready;
                return;
            }
            if (process.native.worker_wait or Seam.needs_worker_wait(&process.native)) {
                process.state = .watching;
                driver.submit_wait(Loop, self.loop, self.executor, process) catch |err| {
                    self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                    driver.relinquish_process(Loop, self.loop, process);
                    handle_mod.clear_runtime(process);
                    return err;
                };
                return;
            }
            const arm_result = platform_process.arm(
                driver.backend_of(Loop),
                &self.loop.backend,
                &process.native,
                process.token,
                process.seam_data,
            );
            switch (arm_result) {
                .progress => {
                    if (process.native.early_exit) {
                        process.state = .ready;
                        return;
                    }
                    if (process.native.worker_wait or Seam.needs_worker_wait(&process.native)) {
                        process.state = .watching;
                        driver.submit_wait(Loop, self.loop, self.executor, process) catch |err| {
                            _ = platform_process.stop(
                                driver.backend_of(Loop),
                                &self.loop.backend,
                                &process.native,
                                process.token,
                                true,
                                process.seam_data,
                            ) catch platform_process.StopOutcome.stopped;
                            self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                            driver.relinquish_process(Loop, self.loop, process);
                            handle_mod.clear_runtime(process);
                            return err;
                        };
                        return;
                    }
                    process.state = .watching;
                },
                .failure => |value| {
                    _ = platform_process.stop(
                        driver.backend_of(Loop),
                        &self.loop.backend,
                        &process.native,
                        process.token,
                        true,
                        process.seam_data,
                    ) catch platform_process.StopOutcome.stopped;
                    self.loop.handle_deactivate(&process.handle) catch |cleanup| driver.unexpected(cleanup);
                    driver.relinquish_process(Loop, self.loop, process);
                    handle_mod.clear_runtime(process);
                    process.last_failure = value;
                    return value.kind;
                },
            }
        }

        pub fn kill(self: *Self, process: *Process, signal: ?u32) errors.Error!void {
            const hot = try self.loop.validated_hot(&process.handle);
            if (hot.get_kind() != .process) return error.InvalidArgument;
            switch (hot.get_state()) {
                .closing, .closed => return error.Closing,
                .unused => return error.InvalidArgument,
                .idle, .active => {},
            }
            switch (process.state) {
                .idle => return error.InvalidArgument,
                .watching => {},
                .spawning, .ready, .delivering, .cancelling => return error.Busy,
            }
            if (process.stop_requested or process.cancel_requested) return error.Busy;
            const result = Seam.kill(Loop, self.loop, &process.native, signal, process.seam_data);
            switch (result) {
                .progress => return,
                .failure => |value| {
                    process.last_failure = value;
                    return value.kind;
                },
            }
        }

        /// Nonblocking recovery for a process whose bounded cleanup retries
        /// were exhausted. Retries termination when not yet sent and reaps with
        /// a nonblocking poll; the retained record stays live until reaped.
        pub fn retry_cleanup(self: *Self, process: *Process) errors.Error!CleanupOutcome {
            if (!process.cleanup_exhausted) return error.InvalidArgument;
            const Backend = driver.backend_of(Loop);
            if (!process.terminate_sent and !process.native.reaped and !process.native.early_exit) {
                switch (platform_process.terminate(Backend, &self.loop.backend, &process.native, process.seam_data)) {
                    .progress => process.terminate_sent = true,
                    .failure => |failure_value| {
                        process.terminate_sent = false;
                        if (failure_value.kind != error.NotFound) {
                            process.last_failure = failure_value;
                            if (process.pending_failure == null) process.pending_failure = failure_value;
                            process.cleanup_failure = failure_value;
                        }
                    },
                }
            }
            const direct = platform_process.reap(Backend, &self.loop.backend, &process.native, null, process.seam_data);
            switch (direct) {
                .progress => {
                    const exit = platform_process.decode_exit(
                        Backend,
                        &self.loop.backend,
                        direct,
                        process.seam_data,
                    );
                    platform_process.discard(Backend, &self.loop.backend, &process.native, process.seam_data);
                    process.native = .{};
                    process.terminate_sent = false;
                    process.cleanup_exhausted = false;
                    process.cleanup_failure = null;
                    return .{ .reaped = exit };
                },
                .failure => |failure_value| {
                    if (failure_value.kind == error.WouldBlock) return .pending;
                    process.cleanup_failure = failure_value;
                    process.last_failure = failure_value;
                    return .{ .failure = failure_value };
                },
            }
        }

        /// Takes the retained native PID/HANDLE record from an exhausted
        /// process and releases Tempus ownership; the caller becomes
        /// responsible for the retained OS resource and the handle is reusable.
        pub fn take_cleanup(self: *Self, process: *Process) ?CleanupRecord {
            _ = self;
            const record = process.cleanup_record() orelse return null;
            process.native = .{};
            process.terminate_sent = false;
            process.cleanup_exhausted = false;
            process.cleanup_failure = null;
            return record;
        }

        pub fn cancel(self: *Self, process: *Process) CancelOutcome {
            const loop = self.loop;
            const hot = loop.validated_hot(&process.handle) catch return .not_submitted;
            if (hot.get_kind() != .process) return .not_submitted;
            switch (hot.get_state()) {
                .closing, .closed, .unused => return .not_submitted,
                .idle, .active => {},
            }
            switch (process.state) {
                .idle => return .not_submitted,
                .spawning => {
                    const transition = process.spawn_work.try_cancel_atomic();
                    if (transition.outcome != .accepted) return transition.outcome;
                    process.cancel_requested = true;
                    return .accepted;
                },
                .watching => {
                    if (process.stop_requested) return .busy;
                    if (process.cancel_requested) return .accepted;
                    if (process.adopted) return driver.cancel_adopted(Loop, loop, process);
                    const result = Seam.terminate(Loop, loop, &process.native, process.seam_data);
                    switch (result) {
                        .progress => {},
                        .failure => |value| {
                            if (value.kind != error.NotFound) {
                                process.last_failure = value;
                                return .busy;
                            }
                        },
                    }
                    process.cancel_requested = true;
                    process.flags.cancel.store(true, .release);
                    return .accepted;
                },
                .ready, .delivering, .cancelling => return .busy,
            }
        }
    };
}

comptime {
    std.debug.assert(@offsetOf(Process, "handle") == 0);
}
