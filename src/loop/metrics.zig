//! Zero-allocation hot-path counters for loop, timer, and backend metrics.
//!
//! Every counter is a plain value field stored beside its owning state. The
//! loop-thread counters need no synchronization; cross-thread wake counters
//! live as atomics in the backend and are merged only when a snapshot is read.

const std = @import("std");

/// Backend operation and syscall counters collected after backend setup.
///
/// `wake_calls` counts backend wake requests presented on every backend,
/// including wake-gate-suppressed calls. `wake_syscalls` counts actual OS wake
/// and drain syscall attempts admitted by the wake gate, excluding suppressed
/// calls: on Linux, epoll eventfd writes (including EINTR retries) and drain
/// reads, io_uring gated eventfd writes, and io_uring poll-add fallback drain
/// reads; the io_uring in-ring wake read drains the eventfd without a separate
/// drain syscall. On kqueue, `wake_syscalls` counts `EVFILT_USER`
/// `NOTE_TRIGGER` `kevent` attempts including `EINTR` retries. On IOCP,
/// `wake_syscalls` counts `PostQueuedCompletionStatus` calls.
///
/// On Linux epoll and io_uring, `poll_syscalls` counts poll wait/submit
/// syscalls, and `syscalls` totals all OS syscalls issued after setup:
/// poll/submit/reap calls, epoll_ctl calls, and wake writes and drain reads. On
/// epoll, `register_calls`, `update_calls`, `unregister_calls`, `cancel_calls`,
/// and `finish_calls` each correspond to one epoll_ctl call; on io_uring, cancel
/// SQEs are counted through `submit_syscalls`.
///
/// On kqueue, `poll_calls` counts `poll()` entries, `poll_syscalls` counts
/// `kevent` wait and cancel-snapshot calls issued from `poll()` and
/// `flush_ready()`, and `ready_events` counts delivered ready events; filter
/// add/delete `kevent` change calls are outside this counter scope, and
/// `syscalls` equals `poll_syscalls + wake_syscalls`. On IOCP, `poll_calls`
/// counts `poll()` entries, `poll_syscalls` counts
/// `GetQueuedCompletionStatusEx` calls, and `ready_events` counts delivered
/// ready events; `syscalls` equals `poll_syscalls + wake_syscalls`, and other
/// IOCP calls are outside this counter scope.
pub const BackendCounters = struct {
    poll_calls: u64 = 0,
    poll_syscalls: u64 = 0,
    ready_events: u64 = 0,
    wake_calls: u64 = 0,
    wake_syscalls: u64 = 0,
    submit_syscalls: u64 = 0,
    reap_syscalls: u64 = 0,
    register_calls: u64 = 0,
    update_calls: u64 = 0,
    unregister_calls: u64 = 0,
    cancel_calls: u64 = 0,
    finish_calls: u64 = 0,
    deferred_cancels: u64 = 0,
    sqes_submitted: u64 = 0,
    syscalls: u64 = 0,

    /// Subtracts earlier cumulative counters; asserts monotonic non-decrease.
    pub fn delta(self: BackendCounters, earlier: BackendCounters) BackendCounters {
        std.debug.assert(self.poll_calls >= earlier.poll_calls);
        std.debug.assert(self.poll_syscalls >= earlier.poll_syscalls);
        std.debug.assert(self.ready_events >= earlier.ready_events);
        std.debug.assert(self.wake_calls >= earlier.wake_calls);
        std.debug.assert(self.wake_syscalls >= earlier.wake_syscalls);
        std.debug.assert(self.submit_syscalls >= earlier.submit_syscalls);
        std.debug.assert(self.reap_syscalls >= earlier.reap_syscalls);
        std.debug.assert(self.register_calls >= earlier.register_calls);
        std.debug.assert(self.update_calls >= earlier.update_calls);
        std.debug.assert(self.unregister_calls >= earlier.unregister_calls);
        std.debug.assert(self.cancel_calls >= earlier.cancel_calls);
        std.debug.assert(self.finish_calls >= earlier.finish_calls);
        std.debug.assert(self.deferred_cancels >= earlier.deferred_cancels);
        std.debug.assert(self.sqes_submitted >= earlier.sqes_submitted);
        std.debug.assert(self.syscalls >= earlier.syscalls);
        return .{
            .poll_calls = self.poll_calls - earlier.poll_calls,
            .poll_syscalls = self.poll_syscalls - earlier.poll_syscalls,
            .ready_events = self.ready_events - earlier.ready_events,
            .wake_calls = self.wake_calls - earlier.wake_calls,
            .wake_syscalls = self.wake_syscalls - earlier.wake_syscalls,
            .submit_syscalls = self.submit_syscalls - earlier.submit_syscalls,
            .reap_syscalls = self.reap_syscalls - earlier.reap_syscalls,
            .register_calls = self.register_calls - earlier.register_calls,
            .update_calls = self.update_calls - earlier.update_calls,
            .unregister_calls = self.unregister_calls - earlier.unregister_calls,
            .cancel_calls = self.cancel_calls - earlier.cancel_calls,
            .finish_calls = self.finish_calls - earlier.finish_calls,
            .deferred_cancels = self.deferred_cancels - earlier.deferred_cancels,
            .sqes_submitted = self.sqes_submitted - earlier.sqes_submitted,
            .syscalls = self.syscalls - earlier.syscalls,
        };
    }
};

/// Timer heap counters with exact sift swap steps and observed peaks.
pub const TimerCounters = struct {
    arms: u64 = 0,
    rearms: u64 = 0,
    disarms: u64 = 0,
    pops: u64 = 0,
    immediate_arms: u64 = 0,
    sift_up_steps: u64 = 0,
    sift_down_steps: u64 = 0,
    max_sift_up: u32 = 0,
    max_sift_down: u32 = 0,

    /// Subtracts earlier cumulative counters and peak increases.
    pub fn delta(self: TimerCounters, earlier: TimerCounters) TimerCounters {
        std.debug.assert(self.arms >= earlier.arms);
        std.debug.assert(self.rearms >= earlier.rearms);
        std.debug.assert(self.disarms >= earlier.disarms);
        std.debug.assert(self.pops >= earlier.pops);
        std.debug.assert(self.immediate_arms >= earlier.immediate_arms);
        std.debug.assert(self.sift_up_steps >= earlier.sift_up_steps);
        std.debug.assert(self.sift_down_steps >= earlier.sift_down_steps);
        std.debug.assert(self.max_sift_up >= earlier.max_sift_up);
        std.debug.assert(self.max_sift_down >= earlier.max_sift_down);
        return .{
            .arms = self.arms - earlier.arms,
            .rearms = self.rearms - earlier.rearms,
            .disarms = self.disarms - earlier.disarms,
            .pops = self.pops - earlier.pops,
            .immediate_arms = self.immediate_arms - earlier.immediate_arms,
            .sift_up_steps = self.sift_up_steps - earlier.sift_up_steps,
            .sift_down_steps = self.sift_down_steps - earlier.sift_down_steps,
            .max_sift_up = self.max_sift_up - earlier.max_sift_up,
            .max_sift_down = self.max_sift_down - earlier.max_sift_down,
        };
    }
};

/// Loop iteration, phase-batch, and retained-storage counters.
pub const LoopCounters = struct {
    iterations: u64 = 0,
    polls: u64 = 0,
    ready_events: u64 = 0,
    timer_batches: u64 = 0,
    timers_fired: u64 = 0,
    completion_batches: u64 = 0,
    completions_delivered: u64 = 0,
    close_batches: u64 = 0,
    close_callbacks: u64 = 0,
    retained_events_peak: u32 = 0,
    retained_completions_peak: u32 = 0,
    max_timer_batch: u32 = 0,
    max_completion_batch: u32 = 0,
    max_ready_batch: u32 = 0,
    max_close_batch: u32 = 0,

    /// Subtracts earlier cumulative counters and peak increases.
    pub fn delta(self: LoopCounters, earlier: LoopCounters) LoopCounters {
        std.debug.assert(self.iterations >= earlier.iterations);
        std.debug.assert(self.polls >= earlier.polls);
        std.debug.assert(self.ready_events >= earlier.ready_events);
        std.debug.assert(self.timer_batches >= earlier.timer_batches);
        std.debug.assert(self.timers_fired >= earlier.timers_fired);
        std.debug.assert(self.completion_batches >= earlier.completion_batches);
        std.debug.assert(self.completions_delivered >= earlier.completions_delivered);
        std.debug.assert(self.close_batches >= earlier.close_batches);
        std.debug.assert(self.close_callbacks >= earlier.close_callbacks);
        std.debug.assert(self.retained_events_peak >= earlier.retained_events_peak);
        std.debug.assert(self.retained_completions_peak >= earlier.retained_completions_peak);
        std.debug.assert(self.max_timer_batch >= earlier.max_timer_batch);
        std.debug.assert(self.max_completion_batch >= earlier.max_completion_batch);
        std.debug.assert(self.max_ready_batch >= earlier.max_ready_batch);
        std.debug.assert(self.max_close_batch >= earlier.max_close_batch);
        return .{
            .iterations = self.iterations - earlier.iterations,
            .polls = self.polls - earlier.polls,
            .ready_events = self.ready_events - earlier.ready_events,
            .timer_batches = self.timer_batches - earlier.timer_batches,
            .timers_fired = self.timers_fired - earlier.timers_fired,
            .completion_batches = self.completion_batches - earlier.completion_batches,
            .completions_delivered = self.completions_delivered - earlier.completions_delivered,
            .close_batches = self.close_batches - earlier.close_batches,
            .close_callbacks = self.close_callbacks - earlier.close_callbacks,
            .retained_events_peak = self.retained_events_peak - earlier.retained_events_peak,
            .retained_completions_peak = self.retained_completions_peak -
                earlier.retained_completions_peak,
            .max_timer_batch = self.max_timer_batch - earlier.max_timer_batch,
            .max_completion_batch = self.max_completion_batch - earlier.max_completion_batch,
            .max_ready_batch = self.max_ready_batch - earlier.max_ready_batch,
            .max_close_batch = self.max_close_batch - earlier.max_close_batch,
        };
    }
};

/// Combined loop, timer, and backend counters captured on demand.
pub const Snapshot = struct {
    loop: LoopCounters = .{},
    timer: TimerCounters = .{},
    backend: BackendCounters = .{},

    /// Subtracts earlier snapshots component by component.
    pub fn delta(self: Snapshot, earlier: Snapshot) Snapshot {
        return .{
            .loop = self.loop.delta(earlier.loop),
            .timer = self.timer.delta(earlier.timer),
            .backend = self.backend.delta(earlier.backend),
        };
    }
};
