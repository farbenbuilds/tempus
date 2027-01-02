//! Deterministic epoll control-failure injection and raw-error capture for tests.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");

/// Test-only fault counters; zero remaining disables injection.
pub const Faults = struct {
    rearm_remaining: u32 = 0,
    rearm_errno: std.posix.E = .IO,
    finish_remaining: u32 = 0,
    finish_errno: std.posix.E = .IO,
    last_failure: ?errors.Failure = null,
};

pub fn take_rearm(backend: anytype) bool {
    if (backend.faults.rearm_remaining == 0) return false;
    backend.faults.rearm_remaining -= 1;
    backend.faults.last_failure = posix.failure_from_errno(backend.faults.rearm_errno);
    return true;
}

pub fn take_finish(backend: anytype) bool {
    if (backend.faults.finish_remaining == 0) return false;
    backend.faults.finish_remaining -= 1;
    backend.faults.last_failure = posix.failure_from_errno(backend.faults.finish_errno);
    return true;
}

pub fn map_errno(backend: anytype, errno: std.posix.E) errors.Error {
    const failure = posix.failure_from_errno(errno);
    backend.faults.last_failure = failure;
    return failure.kind;
}

pub fn finish_token_force(backend: anytype, token: u64, registered_state: u8) void {
    for (backend.slots) |*slot| {
        if (slot.state != registered_state or slot.token != token) continue;
        const generation = contract.RegistrationId.next_generation(slot.generation);
        slot.* = .{
            .token = 0,
            .generation = generation,
            .fd = -1,
            .interest = 0,
            .state = 0,
            .edge = false,
            .reserved = 0,
        };
        std.debug.assert(backend.active_registrations > 0);
        backend.active_registrations -= 1;
        return;
    }
}
