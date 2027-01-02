//! Loop-side async handle lifecycle, close drain, and completion-phase delivery.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const async_mod = @import("async.zig");
const snapshot = @import("snapshot.zig");

const profile_enabled = async_mod.profiling_enabled;
const Profile = async_mod.Profile;

fn Wake(comptime Loop: type) type {
    return struct {
        fn wake(context: ?*anyopaque) void {
            const loop: *Loop = @ptrCast(@alignCast(context.?));
            loop.async_wake_hint.set();
            loop.wake();
        }
    };
}

pub fn start(
    comptime Loop: type,
    loop: *Loop,
    a: *async_mod.Async,
) errors.Error!void {
    const hot = try validate_async_handle(Loop, loop, &a.handle);
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused, .idle, .active => {},
    }
    const tr = try handle.transition_activate(hot);
    try a.activate(Wake(Loop).wake, @ptrCast(loop));
    loop.apply_handle_transition(&a.handle, tr);
}

pub fn stop(
    comptime Loop: type,
    loop: *Loop,
    a: *async_mod.Async,
) errors.Error!void {
    const hot = try validate_async_handle(Loop, loop, &a.handle);
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    const tr = try handle.transition_deactivate(hot);
    try a.deactivate();
    loop.apply_handle_transition(&a.handle, tr);
}

pub fn prepare_close(
    comptime Loop: type,
    loop: *Loop,
    a: *async_mod.Async,
) errors.Error!void {
    const hot = try validate_async_handle(Loop, loop, &a.handle);
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    if (hot.pending_ops == std.math.maxInt(u32)) return error.QueueFull;
    const close = try a.begin_close();
    if (!close.had_senders) return;
    if (hot.get_state() != .active) {
        a.abort_close(close.previous);
        return error.InvalidArgument;
    }
    loop.handle_begin_op(&a.handle) catch |err| {
        a.abort_close(close.previous);
        return err;
    };
    a.close_op_held = true;
}

pub fn has_ready_closing(
    comptime Loop: type,
    loop: *const Loop,
) bool {
    if (loop.closing_kind_count(.async) == 0) return false;
    const capacity = loop.handle_hot.len;
    std.debug.assert(capacity == loop.handle_ptrs.len);
    var next = snapshot.next_closing_in_range(Loop, loop, .async, 0, capacity);
    while (next) |index| {
        const h = loop.handle_ptrs[index];
        std.debug.assert(h != null);
        const a: *const async_mod.Async = @fieldParentPtr("handle", h.?);
        if (a.close_op_held and a.snapshot().close_ready()) return true;
        next = snapshot.next_closing_in_range(Loop, loop, .async, index + 1, capacity);
    }
    return false;
}

pub fn has_closing_progress(
    comptime Loop: type,
    loop: *const Loop,
) bool {
    if (loop.closing_kind_count(.async) == 0) return false;
    const capacity = loop.handle_hot.len;
    std.debug.assert(capacity == loop.handle_ptrs.len);
    var next = snapshot.next_closing_in_range(Loop, loop, .async, 0, capacity);
    while (next) |index| {
        const h = loop.handle_ptrs[index];
        std.debug.assert(h != null);
        const a: *const async_mod.Async = @fieldParentPtr("handle", h.?);
        if (a.close_op_held and a.snapshot().close_progress()) return true;
        next = snapshot.next_closing_in_range(Loop, loop, .async, index + 1, capacity);
    }
    return false;
}

pub fn reap_closing(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    if (loop.closing_kind_count(.async) == 0) return;
    const capacity = loop.handle_hot.len;
    std.debug.assert(capacity == loop.handle_ptrs.len);
    var next = snapshot.next_closing_in_range(Loop, loop, .async, 0, capacity);
    while (next) |index| {
        const h = loop.handle_ptrs[index];
        std.debug.assert(h != null);
        const a: *async_mod.Async = @fieldParentPtr("handle", h.?);
        if (a.close_op_held and a.snapshot().close_ready()) {
            a.close_op_held = false;
            try loop.handle_finish_op(h.?);
        }
        next = snapshot.next_closing_in_range(Loop, loop, .async, index + 1, capacity);
    }
}

pub fn complete_close(a: *async_mod.Async) void {
    std.debug.assert(!a.close_op_held);
    a.mark_closed();
}

pub fn run_phase(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    const budget = loop.config.async_batch_max;
    std.debug.assert(budget > 0);
    if (loop.active_kind_count(.async) == 0) return;
    if (comptime profile_enabled) Profile.begin_phase_scan();
    loop.async_wake_hint.clear();
    if (comptime profile_enabled) Profile.mark_phase(.clear);
    const batch = loop.observer_batch[0..budget];
    const count = snapshot.take_handles(
        Loop,
        loop,
        .async,
        batch,
        &loop.async_cursor,
        budget,
        true,
    );
    if (comptime profile_enabled) Profile.mark_phase(.take);
    if (count == budget) loop.async_wake_hint.set();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const h = snapshot.resolve_active(Loop, loop, batch[index], .async) orelse {
            if (comptime profile_enabled) {
                Profile.mark_phase(.resolve);
                Profile.mark_phase(.dispatch);
            }
            continue;
        };
        if (comptime profile_enabled) Profile.mark_phase(.resolve);
        const a: *async_mod.Async = @fieldParentPtr("handle", h);
        // Recheck the atomic lifecycle state: exposed loop-thread helpers such as
        // begin_close and abort_start can change state_word before the hot record
        // transitions, and an earlier callback may invoke them on a peer handle.
        if (a.state() == .active and a.pending.swap(false, .acq_rel)) {
            if (a.callback) |callback| callback(a);
        }
        if (comptime profile_enabled) Profile.mark_phase(.dispatch);
    }
}

fn validate_async_handle(
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
) errors.Error!handle.HotRecord {
    const hot = try loop.validated_hot(h);
    if (hot.get_kind() != .async) return error.InvalidArgument;
    return hot.*;
}
