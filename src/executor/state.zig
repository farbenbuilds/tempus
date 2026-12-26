//! Pure executor lifecycle, admission, and slot state transitions.
//!
//! The executor keeps all cross-thread state in atomics and delegates every
//! decision to these total functions so tests can prove admission and shutdown
//! gates without threads or wall-clock timing.

const std = @import("std");
const errors = @import("../core/error.zig");

/// Executor lifecycle states.
pub const Lifecycle = enum(u8) {
    running = 0,
    shutting_down = 1,
    stopped = 2,
};

/// Slot states shared by the loop thread and worker release path.
pub const SlotState = enum(u8) {
    free = 0,
    reserved = 1,
    dispatched = 2,
};

/// Wrapping slot generation that never reuses zero.
pub fn next_generation(current: u32) u32 {
    const next = current +% 1;
    return if (next == 0) 1 else next;
}

/// Rejects a zero concurrency bound instead of disabling the limit.
pub fn validate_config(concurrent_limit_max: u32) errors.Error!void {
    if (concurrent_limit_max == 0) return error.InvalidArgument;
}

/// Admission gate shared by executor submission and pure tests.
pub fn evaluate_admission(lifecycle: Lifecycle, active: u32, limit: u32) errors.Error!void {
    switch (lifecycle) {
        .running => {},
        .shutting_down, .stopped => return error.Closing,
    }
    if (active >= limit) return error.ConcurrencyUnavailable;
}

/// Reserves a free slot on the loop thread.
pub fn reserve_slot(slot: SlotState) errors.Error!SlotState {
    return switch (slot) {
        .free => .reserved,
        .reserved, .dispatched => error.Busy,
    };
}

/// Publishes the work pointer before a worker may observe the slot.
pub fn dispatch_slot(slot: SlotState) errors.Error!SlotState {
    return switch (slot) {
        .reserved => .dispatched,
        .free, .dispatched => error.InvalidArgument,
    };
}

/// Rolls back a reservation or a failed dispatch before any worker starts.
pub fn abort_slot(slot: SlotState) errors.Error!SlotState {
    return switch (slot) {
        .reserved, .dispatched => .free,
        .free => error.InvalidArgument,
    };
}

/// Releases a slot after a worker has published its completion.
pub fn release_slot(slot: SlotState) errors.Error!SlotState {
    return switch (slot) {
        .dispatched => .free,
        .free, .reserved => error.InvalidArgument,
    };
}

/// Begins shutdown from running, stays stopped when already stopped, and
/// rejects reentrant shutdown while draining.
pub fn begin_shutdown(lifecycle: Lifecycle) errors.Error!Lifecycle {
    return switch (lifecycle) {
        .running => .shutting_down,
        .stopped => .stopped,
        .shutting_down => error.Busy,
    };
}

/// Stops only after draining every active slot; busy while work remains.
pub fn finish_shutdown(lifecycle: Lifecycle, active: u32) errors.Error!Lifecycle {
    return switch (lifecycle) {
        .shutting_down => if (active == 0) .stopped else error.Busy,
        .running, .stopped => error.InvalidArgument,
    };
}

comptime {
    std.debug.assert(@sizeOf(Lifecycle) == 1);
    std.debug.assert(@sizeOf(SlotState) == 1);
    std.debug.assert(@backingInt(Lifecycle.running) == 0);
    std.debug.assert(@backingInt(Lifecycle.shutting_down) == 1);
    std.debug.assert(@backingInt(Lifecycle.stopped) == 2);
    std.debug.assert(@backingInt(SlotState.free) == 0);
    std.debug.assert(@backingInt(SlotState.reserved) == 1);
    std.debug.assert(@backingInt(SlotState.dispatched) == 2);
}
