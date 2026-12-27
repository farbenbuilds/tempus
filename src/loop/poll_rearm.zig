//! Poll rearm retry, rollback, and backend capability helpers.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const observers = @import("observers.zig");
const contract = @import("../platform/contract.zig");
const loop_ops = @import("ops.zig");

pub fn has_persistent_methods(comptime Backend: type) bool {
    return @hasDecl(Backend, "register_fd") and @hasDecl(Backend, "update_fd") and
        @hasDecl(Backend, "unregister_fd");
}

pub fn has_one_shot_methods(comptime Backend: type) bool {
    return @hasDecl(Backend, "watch_fd") and @hasDecl(Backend, "cancel_token");
}

pub fn uses_persistent(comptime Backend: type, backend: *const Backend) bool {
    if (comptime has_persistent_methods(Backend)) {
        if (comptime @hasDecl(Backend, "poll_observer_fd_supported")) {
            return backend.poll_observer_fd_supported();
        }
        return true;
    }
    return false;
}

pub fn armed_interest(interest: contract.Interest) contract.Interest {
    var armed = interest;
    armed.oneshot = true;
    return armed;
}

pub fn validate_interest(interest: contract.Interest) errors.Error!void {
    if (!interest.readable and !interest.writable) return error.InvalidArgument;
}

pub fn retry_rearms(
    comptime Loop: type,
    loop: *Loop,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    const persistent = uses_persistent(Backend, &loop.backend);
    for (loop.poll_registry.slots) |*slot| {
        if (slot.handle == null or slot.state != .delivered) continue;
        const h = slot.handle orelse continue;
        const hot = loop.validated_hot(h) catch {
            loop.poll_registry.invalidate(slot);
            continue;
        };
        if (hot.get_state() != .active or hot.get_kind() != .poll) continue;
        const p: *observers.Poll = @fieldParentPtr("handle", h);
        try rearm_or_retry(Backend, Loop, loop, h, slot, p, persistent);
    }
}

const max_rearm_attempts: u32 = 8;

pub fn rearm_or_retry(
    comptime Backend: type,
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    p: *observers.Poll,
    persistent: bool,
) errors.Error!void {
    rearm_slot(Backend, Loop, loop, slot, p, persistent) catch |err| {
        slot.rearm_attempts +|= 1;
        if ((err == error.QueueFull or err == error.Busy) and slot.rearm_attempts < max_rearm_attempts) {
            return;
        }
        rollback_poll_slot(Backend, Loop, loop, h, slot, persistent);
        return err;
    };
    slot.rearm_attempts = 0;
}

fn rollback_poll_slot(
    comptime Backend: type,
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    persistent: bool,
) void {
    // Validate deactivation before touching backend or registry state; Busy
    // leaves the slot and registration recoverable for a later retry. Stale
    // snapshots after close are best-effort skipped.
    const hot = loop.validated_hot(h) catch return;
    var transition: ?handle.Transition = null;
    if (hot.get_state() == .active and hot.get_kind() == .poll) {
        transition = handle.transition_deactivate(hot.*) catch return;
    }
    if (comptime has_persistent_methods(Backend)) {
        if (persistent and slot.registration.is_valid()) {
            Backend.unregister_fd(&loop.backend, slot.registration) catch return;
        }
    }
    loop.poll_registry.invalidate(slot);
    if (transition) |tr| loop.apply_handle_transition(h, tr);
}

pub fn rearm_slot(
    comptime Backend: type,
    comptime Loop: type,
    loop: *Loop,
    slot: *observers.PollRegistry(loop_ops.Driver(Backend).Fd).Slot,
    p: *observers.Poll,
    persistent: bool,
) errors.Error!void {
    _ = p;
    try validate_interest(slot.interest);
    if (comptime has_persistent_methods(Backend)) {
        if (persistent) {
            if (!slot.registration.is_valid()) return error.InvalidArgument;
            try Backend.update_fd(&loop.backend, slot.registration, armed_interest(slot.interest));
            slot.state = .armed;
            slot.rearm_attempts = 0;
            return;
        }
    }
    if (comptime has_one_shot_methods(Backend)) {
        const fd = slot.fd orelse return error.InvalidArgument;
        try Backend.watch_fd(&loop.backend, fd, armed_interest(slot.interest), slot.token);
        slot.state = .armed;
        slot.registration = .invalid;
        slot.rearm_attempts = 0;
        return;
    }
    return error.NotSupported;
}
