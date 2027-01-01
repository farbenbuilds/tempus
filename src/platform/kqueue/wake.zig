//! Kqueue wake-gate helpers: gated EVFILT_USER trigger, wait transitions, and metrics.
//!
//! The kqueue `EV_CLEAR` USER event and the gate state are independent: issuing
//! a trigger only happens after the gate reports `.sleeping`, and kernel event
//! retrieval never mutates the gate outside the loop-thread poll transitions.

const std = @import("std");
const errors = @import("../../core/error.zig");
const metrics_mod = @import("../../loop/metrics.zig");
const kqueue = @import("../kqueue.zig");
const types = @import("types.zig");

const c = std.c;

const wake_retry_max: usize = 8;

/// Issues one `EVFILT_USER` `NOTE_TRIGGER` change after the gate observed sleep.
/// Counts every `kevent` attempt, including bounded `EINTR` retries. Retries
/// are capped at `wake_retry_max` (8) attempts, matching the epoll and io_uring
/// bounded-retry conventions; exhausting the cap on repeated `EINTR` returns
/// without panicking, while any non-`INTR` failure asserts false.
pub fn trigger(backend: *kqueue.KqueueBackend) void {
    const changes = [1]types.Change{types.make_change(0, c.EVFILT.USER, 0, c.NOTE.TRIGGER, 0)};
    var dummy = [1]types.Change{std.mem.zeroes(types.Change)};
    var attempt: usize = 0;
    while (attempt < wake_retry_max) : (attempt += 1) {
        backend.wake_metrics.record_syscalls(1);
        const rc = c.kevent(backend.kq_fd.raw(), changes[0..].ptr, 1, dummy[0..].ptr, 0, null);
        if (rc >= 0) return;
        const errno = std.posix.errno(rc);
        if (errno == .INTR) continue;
        // The owned kqueue descriptor remains valid while polling; a failed trigger is a bug.
        std.debug.assert(false);
        return;
    }
    // Bounded retries exhausted on repeated EINTR; return without panicking.
}

/// Counts and issues one kqueue wait/snapshot `kevent` call.
pub fn wait_counted(
    backend: *kqueue.KqueueBackend,
    max_events: usize,
    timeout_ns: ?u64,
) errors.Error!usize {
    backend.counters.poll_syscalls += 1;
    backend.counters.syscalls += 1;
    return types.wait_raw(backend.kq_fd, backend.raw_events, max_events, timeout_ns);
}

/// Runs one poll wait with gate sleep entry, nonblocking downgrade, and exit on error.
pub fn poll_wait(
    backend: *kqueue.KqueueBackend,
    max_events: usize,
    effective_ns: ?u64,
) errors.Error!usize {
    const is_blocking = if (effective_ns) |ns| ns > 0 else true;
    if (!is_blocking) {
        const raw_count = try wait_counted(backend, max_events, 0);
        _ = backend.wake_gate.consume_awake();
        return raw_count;
    }
    if (backend.wake_gate.enter_sleep()) {
        // Preserve a pending notification only on a wait error.
        errdefer backend.wake_gate.exit_sleep();
        const raw_count = try wait_counted(backend, max_events, effective_ns);
        backend.wake_gate.exit_sleep();
        _ = backend.wake_gate.consume_awake();
        return raw_count;
    }
    // A pending notification downgrades the blocking wait to zero.
    return wait_counted(backend, max_events, 0);
}

/// Merges loop-thread counters with cross-thread gate-admitted trigger atomics.
pub fn metrics(backend: *const kqueue.KqueueBackend) metrics_mod.BackendCounters {
    var result = backend.counters;
    const wake_syscalls = backend.wake_metrics.load_syscalls();
    result.wake_calls += backend.wake_metrics.load_calls();
    result.wake_syscalls += wake_syscalls;
    result.syscalls += wake_syscalls;
    return result;
}
