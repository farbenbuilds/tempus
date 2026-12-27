//! Pure process-global startup state machine used before Winsock calls.
//!
//! The caller owns the atomic state and supplies the OS startup effect, so
//! contention, failure, and retry are deterministic and can be tested without
//! mutating process-wide OS state.

const std = @import("std");
const errors = @import("../../core/error.zig");

pub const uninitialized: u32 = 0;
pub const starting: u32 = 1;
pub const ready: u32 = 2;
pub const default_attempt_budget: usize = 1_000_000;

/// Returns the unsigned magnitude of a signed OS code without overflowing.
pub fn magnitude(value: i32) u32 {
    const widened: i64 = value;
    return @intCast(if (widened < 0) -widened else widened);
}

/// Runs one bounded startup attempt without recursion.
///
/// `failure` must be caller-private scratch storage; concurrent callers sharing
/// it would race because every call clears it on entry and the caller that wins
/// startup writes a failed start's captured failure into it. On success or Busy
/// the output is null, and on failure the state returns to `uninitialized` so a
/// later call may retry. Acquire loads pair with release stores to publish
/// `ready` and `uninitialized`; the starter's acq_rel compare-exchange only
/// claims initialization, and the release store of `ready` publishes startup effects.
pub fn ensure_with_budget(
    state: *std.atomic.Value(u32),
    failure: *?errors.Failure,
    comptime start: fn (*?errors.Failure) errors.Error!void,
    budget: usize,
) errors.Error!void {
    failure.* = null;
    var attempts: usize = 0;
    while (attempts < budget) : (attempts += 1) {
        switch (state.load(.acquire)) {
            ready => return,
            starting => {
                std.atomic.spinLoopHint();
            },
            uninitialized => {
                if (state.cmpxchgStrong(uninitialized, starting, .acq_rel, .acquire) != null) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                start(failure) catch |err| {
                    state.store(uninitialized, .release);
                    return err;
                };
                state.store(ready, .release);
                return;
            },
            else => {
                std.debug.assert(false);
                return error.Os;
            },
        }
    }
    return error.Busy;
}

/// Default-budget wrapper around ensure_with_budget; `failure` stays caller-private.
pub fn ensure(
    state: *std.atomic.Value(u32),
    failure: *?errors.Failure,
    comptime start: fn (*?errors.Failure) errors.Error!void,
) errors.Error!void {
    return ensure_with_budget(state, failure, start, default_attempt_budget);
}
