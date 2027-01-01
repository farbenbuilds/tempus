//! Loop-side observer callbacks and poll registration lifecycle.
//!
//! Persistent backends (epoll, kqueue, fakes) register descriptors with one-shot
//! interest and rearm after each callback. One-shot backends (io_uring poll_add)
//! submit a fresh poll_add for each wait. Tokens carry a generation so events
//! from stopped or closed registrations are ignored without touching caller
//! memory after close drain.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const observers = @import("observers.zig");
const contract = @import("../platform/contract.zig");
const snapshot = @import("snapshot.zig");
const loop_ops = @import("ops.zig");
const poll_rearm = @import("poll_rearm.zig");

fn fd_equal(comptime Fd: type, a: Fd, b: Fd) bool {
    return std.meta.eql(a, b);
}

fn map_event_result(
    comptime Backend: type,
    backend: *const Backend,
    event: Backend.Event,
) errors.Result {
    if (comptime @hasDecl(Backend, "event_result")) {
        return Backend.event_result(backend, event);
    }
    if (event.get_flags().canceled) return .{ .failure = .{ .kind = error.Canceled } };
    if (event.result_code >= 0) {
        return .{ .progress = .{ .amount = @intCast(event.result_code) } };
    }
    const magnitude: u32 = @intCast(-@as(i64, event.result_code));
    return .{ .failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = magnitude } } };
}

pub fn run_phase(
    comptime Loop: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    cursor: *u32,
    budget: u32,
) errors.Error!void {
    std.debug.assert(budget > 0);
    const batch = loop.observer_batch[0..budget];
    const count = snapshot.take_handles(Loop, loop, kind, batch, cursor, budget, false);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const h = snapshot.resolve_active(Loop, loop, batch[index], kind) orelse continue;
        switch (kind) {
            .idle => {
                const w: *observers.Idle = @fieldParentPtr("handle", h);
                if (w.callback) |callback| callback(w);
            },
            .prepare => {
                const w: *observers.Prepare = @fieldParentPtr("handle", h);
                if (w.callback) |callback| callback(w);
            },
            .check => {
                const w: *observers.Check = @fieldParentPtr("handle", h);
                if (w.callback) |callback| callback(w);
            },
            else => std.debug.assert(false),
        }
    }
}

pub fn poll_start(
    comptime Loop: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    fd: loop_ops.Driver(@TypeOf(loop.backend)).Fd,
    interest: contract.Interest,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const hot = try loop.validated_hot(&p.handle);
    if (hot.get_kind() != kind) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    try poll_rearm.validate_interest(interest);
    const persistent = poll_rearm.uses_persistent(Backend, &loop.backend);
    if (!persistent and comptime !poll_rearm.has_one_shot_methods(Backend)) return error.NotSupported;
    if (loop.poll_registry.find_handle(&p.handle)) |slot| {
        return update_existing_poll(
            Loop,
            Backend,
            kind,
            loop,
            p,
            slot,
            hot.get_state(),
            fd,
            interest,
            persistent,
        );
    }
    return start_new_poll(Loop, Backend, kind, loop, p, fd, interest, persistent);
}

pub fn poll_update(
    comptime Loop: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    interest: contract.Interest,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const hot = try loop.validated_hot(&p.handle);
    if (hot.get_kind() != kind) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    try poll_rearm.validate_interest(interest);
    const slot = loop.poll_registry.find_handle(&p.handle) orelse return error.InvalidArgument;
    const fd = slot.fd orelse return error.Busy;
    const persistent = poll_rearm.uses_persistent(Backend, &loop.backend);
    return update_existing_poll(
        Loop,
        Backend,
        kind,
        loop,
        p,
        slot,
        hot.get_state(),
        fd,
        interest,
        persistent,
    );
}

fn update_existing_poll(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    hot_state: handle.State,
    fd: loop_ops.Driver(Backend).Fd,
    interest: contract.Interest,
    persistent: bool,
) errors.Error!void {
    const Fd = loop_ops.Driver(Backend).Fd;
    if (slot.state == .inactive or slot.state == .cancelling) return error.Busy;
    const existing_fd = slot.fd orelse return error.Busy;
    if (!fd_equal(Fd, existing_fd, fd)) return error.Busy;
    switch (slot.state) {
        .delivered => return update_delivered_poll(
            Loop,
            Backend,
            kind,
            loop,
            p,
            slot,
            hot_state,
            interest,
            persistent,
        ),
        .armed => {},
        else => return error.Busy,
    }
    if (comptime poll_rearm.has_persistent_methods(Backend)) {
        if (persistent) {
            return update_existing_persistent(
                Loop,
                Backend,
                kind,
                loop,
                p,
                slot,
                hot_state,
                interest,
            );
        }
    }
    if (comptime poll_rearm.has_one_shot_methods(Backend)) {
        return update_existing_oneshot(Loop, Backend, kind, loop, p, slot, hot_state, fd, interest);
    }
    return error.NotSupported;
}

fn update_delivered_poll(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    hot_state: handle.State,
    interest: contract.Interest,
    persistent: bool,
) errors.Error!void {
    if (hot_state == .idle) try loop.handle_activate(&p.handle);
    try poll_rearm.rearm_slot(Backend, Loop, loop, slot, interest, persistent);
    slot.interest = interest;
    p.interest = interest;
}

fn update_existing_persistent(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    hot_state: handle.State,
    interest: contract.Interest,
) errors.Error!void {
    if (!slot.registration.is_valid()) return error.Busy;
    try Backend.update_fd(&loop.backend, slot.registration, poll_rearm.armed_interest(interest));
    slot.interest = interest;
    p.interest = interest;
    if (hot_state == .idle) try loop.handle_activate(&p.handle);
}

fn update_existing_oneshot(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    hot_state: handle.State,
    fd: loop_ops.Driver(Backend).Fd,
    interest: contract.Interest,
) errors.Error!void {
    const old_token = slot.token;
    const old_interest = slot.interest;
    if (old_token != 0) {
        Backend.cancel_token(&loop.backend, old_token) catch |err| switch (err) {
            // Completed registrations leave no watch; a fresh token supersedes stale events.
            error.InvalidArgument => {},
            error.Busy, error.QueueFull => return err,
            else => return err,
        };
    }
    var next_generation = observers.next_token_generation(slot.generation);
    var next_token = observers.encode_token(p.handle.slot.index, next_generation);
    Backend.watch_fd(&loop.backend, fd, poll_rearm.armed_interest(interest), next_token) catch |update_err| {
        // Old watch canceled: fresh generation blocks stale events, and old
        // interest is preserved instead of installing rejected input.
        next_generation = observers.next_token_generation(next_generation);
        next_token = observers.encode_token(p.handle.slot.index, next_generation);
        slot.generation = next_generation;
        slot.token = next_token;
        slot.registration = .invalid;
        slot.interest = old_interest;
        slot.state = .delivered;
        slot.rearm_attempts = 0;
        p.interest = old_interest;
        if (hot_state == .idle) try loop.handle_activate(&p.handle);
        Backend.watch_fd(&loop.backend, fd, poll_rearm.armed_interest(old_interest), next_token) catch {
            return update_err; // Leave old interest and fresh token for retry_rearms.
        };
        slot.state = .armed;
        return update_err;
    };
    slot.generation = next_generation;
    slot.token = next_token;
    slot.registration = .invalid;
    slot.interest = interest;
    slot.state = .armed;
    slot.rearm_attempts = 0;
    p.interest = interest;
    if (hot_state == .idle) try loop.handle_activate(&p.handle);
}

fn start_new_poll(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    fd: loop_ops.Driver(Backend).Fd,
    interest: contract.Interest,
    persistent: bool,
) errors.Error!void {
    const slot = try loop.poll_registry.acquire(&p.handle, fd, interest);
    if (comptime poll_rearm.has_persistent_methods(Backend)) {
        if (persistent) return start_new_persistent(Loop, Backend, kind, loop, p, slot, fd, interest);
    }
    if (comptime poll_rearm.has_one_shot_methods(Backend)) {
        return start_new_oneshot(Loop, Backend, kind, loop, p, slot, fd, interest);
    }
    loop.poll_registry.discard(slot);
    return error.NotSupported;
}

fn start_new_persistent(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    fd: loop_ops.Driver(Backend).Fd,
    interest: contract.Interest,
) errors.Error!void {
    const id = Backend.register_fd(
        &loop.backend,
        fd,
        poll_rearm.armed_interest(interest),
        slot.token,
    ) catch |err| {
        loop.poll_registry.discard(slot);
        return err;
    };
    slot.registration = id;
    slot.state = .armed;
    p.interest = interest;
    loop.handle_activate(&p.handle) catch |err| {
        Backend.unregister_fd(&loop.backend, id) catch |rollback_err| {
            loop.poll_registry.discard(slot);
            return rollback_err;
        };
        loop.poll_registry.discard(slot);
        return err;
    };
}

fn start_new_oneshot(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    fd: loop_ops.Driver(Backend).Fd,
    interest: contract.Interest,
) errors.Error!void {
    Backend.watch_fd(&loop.backend, fd, poll_rearm.armed_interest(interest), slot.token) catch |err| {
        loop.poll_registry.discard(slot);
        return err;
    };
    slot.state = .armed;
    p.interest = interest;
    loop.handle_activate(&p.handle) catch |err| {
        Backend.cancel_token(&loop.backend, slot.token) catch |rollback_err| {
            loop.poll_registry.discard(slot);
            return rollback_err;
        };
        loop.poll_registry.discard(slot);
        return err;
    };
}

pub fn poll_stop(
    comptime Loop: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    p: *observers.PollHandle(kind),
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const hot = try loop.validated_hot(&p.handle);
    if (hot.get_kind() != kind) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    const tr = try handle.transition_deactivate(hot.*);
    if (loop.poll_registry.find_handle(&p.handle)) |slot| {
        try stop_slot(Backend, Loop, loop, slot);
    }
    p.interest = .{};
    loop.apply_handle_transition(&p.handle, tr);
}

fn stop_slot(
    comptime Backend: type,
    comptime Loop: type,
    loop: *Loop,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
) errors.Error!void {
    const persistent = poll_rearm.uses_persistent(Backend, &loop.backend);
    if (comptime poll_rearm.has_persistent_methods(Backend)) {
        if (persistent) {
            if (slot.registration.is_valid()) {
                try Backend.unregister_fd(&loop.backend, slot.registration);
            }
            loop.poll_registry.invalidate(slot);
            return;
        }
    }
    if (comptime poll_rearm.has_one_shot_methods(Backend)) {
        const old_token = slot.token;
        if (old_token != 0) {
            Backend.cancel_token(&loop.backend, old_token) catch |err| switch (err) {
                // InvalidArgument means the registration already completed;
                // Busy means cancellation is already in flight. The stale token
                // is invalidated below, so no callback can be delivered for it.
                error.InvalidArgument, error.Busy => {},
                error.QueueFull => return err,
                else => return err,
            };
        }
        loop.poll_registry.invalidate(slot);
        return;
    }
    return error.NotSupported;
}

pub fn prepare_close(
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const slot = loop.poll_registry.find_handle(h) orelse return;
    const persistent = poll_rearm.uses_persistent(Backend, &loop.backend);
    if (comptime poll_rearm.has_persistent_methods(Backend)) {
        if (persistent) {
            if (slot.registration.is_valid()) {
                try Backend.unregister_fd(&loop.backend, slot.registration);
            }
            loop.poll_registry.invalidate(slot);
            return;
        }
    }
    if (comptime poll_rearm.has_one_shot_methods(Backend)) {
        if (slot.state == .cancelling or slot.pending_cancel) return error.Busy;
        if (slot.state == .armed and slot.token != 0) {
            return begin_oneshot_close_cancel(Loop, Backend, loop, h, slot);
        }
        loop.poll_registry.invalidate(slot);
        return;
    }
    return error.NotSupported;
}

fn begin_oneshot_close_cancel(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    h: *handle.Handle,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
) errors.Error!void {
    try loop.handle_begin_op(h);
    slot.close_op_held = true;
    const old_generation = slot.generation;
    const old_token = slot.token;
    slot.token = 0;
    slot.generation = observers.next_token_generation(slot.generation);
    slot.state = .cancelling;
    slot.registration = .invalid;
    slot.cancel_token = old_token;
    slot.pending_cancel = true;
    slot.cancel_retry = false;
    Backend.cancel_token(&loop.backend, old_token) catch |err| switch (err) {
        error.InvalidArgument => try complete_poll_cancel(Loop, loop, slot),
        error.QueueFull => slot.cancel_retry = true,
        else => {
            try rollback_oneshot_close_start(Loop, loop, h, slot, old_generation, old_token);
            return err;
        },
    };
}

fn rollback_oneshot_close_start(
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
    slot: *observers.PollRegistry(loop_ops.Driver(@TypeOf(loop.backend)).Fd).Slot,
    old_generation: u32,
    old_token: u64,
) errors.Error!void {
    slot.close_op_held = false;
    slot.token = old_token;
    slot.generation = old_generation;
    slot.state = .armed;
    slot.cancel_token = 0;
    slot.pending_cancel = false;
    slot.cancel_retry = false;
    try loop.handle_finish_op(h);
}

fn complete_poll_cancel(
    comptime Loop: type,
    loop: *Loop,
    slot: *observers.PollRegistry(loop_ops.Driver(@TypeOf(loop.backend)).Fd).Slot,
) errors.Error!void {
    if (!slot.pending_cancel) return;
    slot.pending_cancel = false;
    slot.cancel_retry = false;
    slot.cancel_token = 0;
    if (slot.close_op_held) {
        const close_handle = slot.handle;
        slot.close_op_held = false;
        loop.poll_registry.invalidate(slot);
        if (close_handle) |h| try loop.handle_finish_op(h);
        return;
    }
    if (slot.handle == null) loop.poll_registry.invalidate(slot);
}

pub fn retry_cancels(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    if (comptime !poll_rearm.has_one_shot_methods(Backend)) return;
    if (loop.poll_registry.live_slots == 0) return;
    for (loop.poll_registry.slots) |*slot| {
        if (!slot.pending_cancel or !slot.cancel_retry or slot.cancel_token == 0) continue;
        const token = slot.cancel_token;
        Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
            error.QueueFull => continue,
            error.Busy => {
                // Cancellation is already in flight; wait for its completion event.
                slot.cancel_retry = false;
                continue;
            },
            error.InvalidArgument => {
                try complete_poll_cancel(Loop, loop, slot);
                continue;
            },
            else => return err,
        };
        slot.cancel_retry = false;
    }
}
pub fn events_supported(comptime Backend: type) bool {
    return @hasDecl(Backend.Event, "get_flags") and @hasDecl(Backend.Event, "get_interest");
}

pub fn process_events(
    comptime Loop: type,
    loop: *Loop,
    events: []const @TypeOf(loop.backend).Event,
) errors.Error!void {
    if (comptime !events_supported(@TypeOf(loop.backend))) return;
    if (loop.poll_registry.live_slots == 0) return;
    const Backend = @TypeOf(loop.backend);
    const persistent = poll_rearm.uses_persistent(Backend, &loop.backend);
    var first_error: ?errors.Error = null;
    for (events) |event| {
        process_poll_event(Loop, Backend, loop, event, persistent) catch |err| {
            if (first_error == null) first_error = err;
        };
    }
    if (first_error) |err| return err;
}

fn process_poll_event(
    comptime Loop: type,
    comptime Backend: type,
    loop: *Loop,
    event: Backend.Event,
    persistent: bool,
) errors.Error!void {
    if (loop.poll_registry.resolve_cancel_token(event.token)) |cancel_slot| {
        return complete_poll_cancel(Loop, loop, cancel_slot);
    }
    const slot = loop.poll_registry.resolve_token(event.token) orelse return;
    if (slot.last_iteration == loop.iteration_id) return;
    const h = slot.handle orelse return;
    // Stale snapshot after close is best-effort ignored before delivery.
    const hot = loop.validated_hot(h) catch return;
    if (hot.get_state() != .active or !observers.is_poll_kind(hot.get_kind())) return;
    switch (hot.get_kind()) {
        .poll => try deliver_poll_event(Loop, Backend, .poll, loop, slot, h, event, persistent),
        .fs_poll => try deliver_poll_event(Loop, Backend, .fs_poll, loop, slot, h, event, persistent),
        else => return,
    }
}

fn deliver_poll_event(
    comptime Loop: type,
    comptime Backend: type,
    comptime kind: handle.HandleKind,
    loop: *Loop,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    h: *handle.Handle,
    event: Backend.Event,
    persistent: bool,
) errors.Error!void {
    if (event.get_flags().canceled) return;
    slot.state = .delivered;
    slot.last_iteration = loop.iteration_id;
    const P = observers.PollHandle(kind);
    const p: *P = @alignCast(@fieldParentPtr("handle", h));
    p.last_event = .{
        .interest = event.get_interest(),
        .flags = event.get_flags(),
        .result = map_event_result(Backend, &loop.backend, event),
    };
    if (p.callback) |callback| callback(p);
    if (slot.handle != h or slot.state != .delivered) return;
    // The callback may have closed or unregistered the handle; skip rearm.
    const post_hot = loop.validated_hot(h) catch return;
    if (post_hot.get_state() != .active or post_hot.get_kind() != kind) return;
    try poll_rearm.rearm_or_retry(Backend, Loop, loop, h, slot, persistent);
}
