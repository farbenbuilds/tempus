//! Shared signal kinds, watcher events, and bounded platform outcomes.

const std = @import("std");
const errors = @import("../../core/error.zig");

/// Portable signal watcher kinds mapped by each platform to native signals.
pub const Kind = enum(u8) {
    interrupt = 0,
    terminate = 1,
    hangup = 2,
    quit = 3,
    user1 = 4,
    user2 = 5,
    child = 6,
    console_break = 7,
    console_close = 8,
    console_logoff = 9,
    console_shutdown = 10,

    pub fn is_posix_kind(self: Kind) bool {
        return switch (self) {
            .interrupt, .terminate, .hangup, .quit, .user1, .user2, .child => true,
            .console_break, .console_close, .console_logoff, .console_shutdown => false,
        };
    }
};

/// Delivery scope: platform default, thread-directed, or process-wide opt-in.
pub const Scope = enum(u8) {
    auto = 0,
    thread = 1,
    process = 2,
};

/// Watcher plan: automatic native selection, native-only, or bounded executor.
pub const Plan = enum(u8) {
    auto = 0,
    native = 1,
    executor = 2,
};

/// Explicit watcher plan and delivery scope chosen before acceptance.
/// Callers must quiesce signal senders across start and teardown. `.auto`
/// selects the platform default: thread scope on Linux, process scope on
/// kqueue and Windows console watchers.
pub const Options = struct {
    scope: Scope = .auto,
    plan: Plan = .auto,
};

/// Saturating atomic increment used by edge-triggered pending signal counters.
pub fn saturating_increment(counter: *std.atomic.Value(u32), limit: u32) void {
    var current = counter.load(.monotonic);
    // Lock-free CAS retry on one word; each iteration observes progress or retries.
    while (current < limit) {
        const next = current + 1;
        current = counter.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
    }
}

/// One watcher event; failures preserve the typed kind and raw OS code.
pub const Event = struct {
    kind: Kind = .interrupt,
    count: u32 = 0,
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
};

/// Explicit per-target signal watcher capabilities.
pub const Capabilities = struct {
    native: bool = false,
    console: bool = false,
    fallback: bool = false,
};

/// Result of starting a watcher stop or cancellation attempt.
pub const StopOutcome = enum(u8) {
    stopped = 0,
    cancelling = 1,
    cancel_retry = 2,
};

/// One delivery step: no event, one event in event_out, or a raw failure.
pub const NextOutcome = union(enum) {
    none,
    event,
    failure: errors.Failure,
};

comptime {
    std.debug.assert(@sizeOf(Kind) == 1);
    std.debug.assert(@sizeOf(StopOutcome) == 1);
    std.debug.assert(@sizeOf(Capabilities) == 3);
    std.debug.assert(@sizeOf(Options) == 2);
}
