//! Bounded executor fallback lifecycle helpers for signal watchers.
//!
//! The fallback runs one caller-owned Work per active watcher on the supplied
//! bounded executor. The worker waits in bounded sigtimedwait slices, marks a
//! pending count atomically, and wakes the loop; stop and shutdown are observed
//! only at slice boundaries, and one terminal completion settles bookkeeping.

const std = @import("std");
const errors = @import("../../core/error.zig");
const work_mod = @import("../../executor/work.zig");
const executor_mod = @import("../../executor/executor.zig");
const executor_state = @import("../../executor/state.zig");
const platform_signal = @import("../../platform/signal.zig");
const signal_types = @import("../../platform/signal/types.zig");
const signal_mod = @import("../../process/signal.zig");
const signal_driver = @import("../signal_driver.zig");

const Signal = signal_mod.Signal;

fn parent_signal(work: *work_mod.Work) *Signal {
    const raw: *align(@alignOf(work_mod.Work)) Signal = @fieldParentPtr("work", work);
    return @alignCast(raw);
}

pub fn LoopWake(comptime Loop: type) type {
    return struct {
        pub fn wake(context: ?*anyopaque) void {
            const loop: *Loop = @ptrCast(@alignCast(context.?));
            loop.wake();
        }
    };
}

fn drain_and_return(signal: *Signal, result: errors.Result) errors.Result {
    platform_signal.fallback_drain(signal.kind);
    return result;
}

pub fn worker(work: *work_mod.Work) errors.Result {
    const signal: *Signal = parent_signal(work);
    const slice_ns = platform_signal.fallback_wait_slice_ns();
    const pending_limit: u32 = @intCast(std.math.maxInt(i32));
    // Bounded by the stop flag, executor lifecycle, and each sigtimedwait slice.
    while (true) {
        if (signal.fallback_stop.load(.acquire)) {
            return drain_and_return(signal, .{ .progress = .{ .amount = 0 } });
        }
        if (signal.executor_lifecycle) |lifecycle| {
            if (lifecycle.load(.acquire) != @backingInt(executor_state.Lifecycle.running)) {
                const canceled: errors.Result = .{ .failure = .{ .kind = error.Canceled } };
                return drain_and_return(signal, canceled);
            }
        }
        switch (platform_signal.fallback_wait(signal.kind, slice_ns)) {
            .signal => {
                signal_types.saturating_increment(&signal.fallback_pending, pending_limit);
                if (signal.wake_fn) |wake| {
                    if (signal.loop_ptr) |context| wake(context);
                }
            },
            .timeout => {},
            .failure => |failure| return .{ .failure = failure },
        }
    }
}

pub fn Complete(comptime Loop: type) type {
    return struct {
        pub fn run(work: *work_mod.Work) void {
            const signal: *Signal = parent_signal(work);
            const raw = signal.loop_ptr orelse return;
            const loop: *Loop = @ptrCast(@alignCast(raw));
            complete_work(Loop, loop, signal, work);
        }
    };
}

pub fn start(
    comptime Loop: type,
    loop: *Loop,
    executor: *executor_mod.ExecutorType(Loop),
    signal: *Signal,
) errors.Error!void {
    loop.handle_begin_op(&signal.handle) catch |err| {
        loop.handle_deactivate(&signal.handle) catch |cleanup| unexpected(cleanup);
        signal_driver.clear_state(signal);
        return err;
    };
    signal.work.init_in_place(worker, Complete(Loop).run, null);
    executor.submit(&signal.work) catch |err| {
        loop.handle_finish_op(&signal.handle) catch |cleanup| unexpected(cleanup);
        loop.handle_deactivate(&signal.handle) catch |cleanup| unexpected(cleanup);
        signal_driver.clear_state(signal);
        return err;
    };
    signal.state = .armed;
}

fn complete_work(
    comptime Loop: type,
    loop: *Loop,
    signal: *Signal,
    work: *work_mod.Work,
) void {
    const generation = signal.work_generation;
    loop.handle_finish_op(&signal.handle) catch |err| unexpected(err);
    if (signal.generation != generation or signal.work_generation != generation) return;
    const hot = loop.validated_hot(&signal.handle) catch return;
    switch (work.result()) {
        .progress => {
            signal_driver.clear_state(signal);
            signal_driver.deactivate_if_active(Loop, loop, signal) catch |err| unexpected(err);
        },
        .failure => |failure| {
            if (signal.state == .cancelling or hot.get_state() == .closing) {
                signal_driver.clear_state(signal);
                signal_driver.deactivate_if_active(Loop, loop, signal) catch |err| unexpected(err);
                return;
            }
            signal.state = .delivering;
            signal.last_event = .{ .kind = signal.kind, .result = .{ .failure = failure } };
            if (signal.callback) |callback| callback(signal);
            if (signal.generation != generation) return;
            signal_driver.clear_state(signal);
            signal_driver.deactivate_if_active(Loop, loop, signal) catch |err| unexpected(err);
        },
    }
}

fn unexpected(err: errors.Error) noreturn {
    std.debug.assert(false);
    std.debug.panic("unexpected signal fallback lifecycle error: {s}", .{@errorName(err)});
}
