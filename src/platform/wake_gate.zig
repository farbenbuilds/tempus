//! Cache-line-isolated wake coordination for loop backends.
//!
//! `WakeGate` is a three-state producer/loop handshake: producers perform a
//! `.seq_cst` swap in `notify`; the loop thread owns `.sleeping` entry, exit,
//! and nonblocking consume transitions. Pure transition functions model every
//! state/event pair so tests can prove the table without atomics, while the
//! atomic record wraps exactly those transitions in one isolated cache line.

const std = @import("std");

const cache_line = std.atomic.cache_line;

/// Portable producer counter width: 64-bit where usize is 64-bit, 32-bit on
/// 32-bit targets so no 64-bit atomics are required.
pub const AtomicCounter = if (@sizeOf(usize) >= 8) u64 else u32;

/// Wake handshake states shared by producers and the loop thread.
pub const State = enum(u8) {
    awake = 0,
    notified = 1,
    sleeping = 2,
};

/// Pure result of a producer notification from one state.
pub const NotifyOutcome = struct {
    next: State,
    wake_required: bool,
};

/// Pure result of a loop attempt to enter a blocking wait from one state.
pub const SleepOutcome = struct {
    next: State,
    may_block: bool,
    reentrant: bool,
};

/// Pure result of leaving a blocking wait from one state.
pub const ExitSleepOutcome = struct {
    next: State,
    valid: bool,
};

/// Pure result of a nonblocking pending-notification consume from one state.
pub const ConsumeAwakeOutcome = struct {
    next: State,
    consumed: bool,
};

/// Producer notification transition. An awake notify still marks notified so
/// the loop cannot sleep past it; only a sleeping notify requires an OS wake.
pub fn transition_notify(state: State) NotifyOutcome {
    return switch (state) {
        .awake => .{ .next = .notified, .wake_required = false },
        .notified => .{ .next = .notified, .wake_required = false },
        .sleeping => .{ .next = .notified, .wake_required = true },
    };
}

/// Loop blocking-wait entry transition. A pending notification is consumed
/// back to awake so the loop downgrades to a nonblocking timeout of zero.
pub fn transition_enter_sleep(state: State) SleepOutcome {
    return switch (state) {
        .awake => .{ .next = .sleeping, .may_block = true, .reentrant = false },
        .notified => .{ .next = .awake, .may_block = false, .reentrant = false },
        .sleeping => .{ .next = .sleeping, .may_block = false, .reentrant = true },
    };
}

/// Loop blocking-wait exit transition. Sleeping returns to awake while an
/// unobserved notification stays notified so error and defer exits never erase
/// a pending wake; awake means exit was called without a matching sleep entry.
pub fn transition_exit_sleep(state: State) ExitSleepOutcome {
    return switch (state) {
        .awake => .{ .next = .awake, .valid = false },
        .notified => .{ .next = .notified, .valid = true },
        .sleeping => .{ .next = .awake, .valid = true },
    };
}

/// Loop nonblocking consume transition. Only notified reports consumption and
/// clears back to awake; awake is a zero-RMW fast path and sleeping is invalid.
pub fn transition_consume_awake(state: State) ConsumeAwakeOutcome {
    return switch (state) {
        .awake => .{ .next = .awake, .consumed = false },
        .notified => .{ .next = .awake, .consumed = true },
        .sleeping => .{ .next = .sleeping, .consumed = false },
    };
}

fn state_word(state: State) u32 {
    return @intCast(@backingInt(state));
}

fn state_from_word(raw: u32) State {
    std.debug.assert(raw <= @backingInt(State.sleeping));
    return @fromBackingInt(@as(u8, @truncate(raw)));
}

/// Full-cache-line-isolated wake handshake record.
///
/// False sharing between producers and loop-thread state is eliminated by the
/// full cache-line size and alignment; concurrent producers still share this
/// one state line (true sharing), which is minimized to one word. The state
/// field carries the alignment so auto-layout cannot place a neighbor field
/// on the same cache line.
pub const WakeGate = struct {
    state: std.atomic.Value(u32) align(cache_line) = .init(@as(u32, @backingInt(State.awake))),
    padding: [cache_line - @sizeOf(std.atomic.Value(u32))]u8 = @splat(0),

    /// Producer notification from any thread; returns true only when the loop
    /// was observed sleeping and the caller must issue an OS wake syscall.
    ///
    /// This MUST stay a `.seq_cst` RMW swap and never a read-only load. The
    /// swap is both the publication point and the Store-Load barrier:
    /// - x86_64 lowers it to `lock xchg` (full fence), so the producer's data
    ///   store cannot sit in the store buffer past the state update and the
    ///   loop cannot read stale data after observing `.notified`.
    /// - aarch64 lowers it to a `seq_cst` RMW loop (`ldaxr`/`stlxr` or LSE
    ///   `swpal` with acquire/release semantics), which participates in the
    ///   single total order S of `seq_cst` operations.
    /// - riscv64 lowers it to `amoswap.w.aqrl` (aq+rl bits), which likewise
    ///   orders prior stores before the swap and later loads after it.
    ///
    /// Lost-wakeup proof: the loop's sleep-entry CAS is also `.seq_cst` on this
    /// same word, so the producer swap and loop CAS are totally ordered in the
    /// modification order. If the swap precedes the CAS, the CAS observes
    /// `.notified` and downgrades to a nonblocking poll; if the CAS precedes
    /// the swap, the swap observes `.sleeping` and returns true so the caller
    /// wakes the loop. Neither side can reorder a store after the RMW into a
    /// stale read on the other side, which closes the classic Store-Load
    /// lost-wakeup window.
    pub fn notify(self: *WakeGate) bool {
        const previous_raw = self.state.swap(state_word(.notified), .seq_cst);
        const outcome = transition_notify(state_from_word(previous_raw));
        std.debug.assert(outcome.next == .notified);
        return outcome.wake_required;
    }

    /// Loop-thread entry into a blocking wait; returns false when the loop
    /// must not block and instead runs a nonblocking poll with timeout zero.
    ///
    /// Both transitions stay `.seq_cst`; the failed `.notified` load acquires
    /// the producer's publication so the completion phase after `poll(0)` sees
    /// every published write. Only the loop thread leaves `.notified`, so the
    /// consume CAS must succeed.
    pub fn enter_sleep(self: *WakeGate) bool {
        const previous = self.state.cmpxchgStrong(
            state_word(.awake),
            state_word(.sleeping),
            .seq_cst,
            .seq_cst,
        );
        const observed_raw = previous orelse return true;
        const observed = state_from_word(observed_raw);
        const outcome = transition_enter_sleep(observed);
        std.debug.assert(!outcome.reentrant);
        std.debug.assert(!outcome.may_block);
        std.debug.assert(outcome.next == .awake);
        const consumed = self.state.cmpxchgStrong(
            state_word(.notified),
            state_word(.awake),
            .seq_cst,
            .seq_cst,
        );
        std.debug.assert(consumed == null);
        return false;
    }

    /// Loop-thread exit after a blocking wait returns, including error paths
    /// through `defer`. Only `.sleeping` becomes `.awake`; an unobserved
    /// `.notified` is preserved. Loading first keeps the wake-observed path off
    /// a failing `.seq_cst` CAS while the `.seq_cst` load or failed CAS still
    /// acquires the producer's publication before the completion phase runs.
    pub fn exit_sleep(self: *WakeGate) void {
        self.exit_sleep_impl(false);
    }

    inline fn exit_sleep_impl(self: *WakeGate, comptime inject_cas_race: bool) void {
        const observed_raw = self.state.load(.seq_cst);
        const observed = state_from_word(observed_raw);
        std.debug.assert(observed != .awake);
        const outcome = transition_exit_sleep(observed);
        std.debug.assert(outcome.valid);
        if (observed == .notified) return;
        if (comptime inject_cas_race) {
            // Test-only interleaving: a producer notifies after the load but
            // before the sleeping-to-awake CAS, forcing the failed-CAS branch.
            const notified = self.notify();
            std.debug.assert(notified);
        }
        const previous = self.state.cmpxchgStrong(
            state_word(.sleeping),
            state_word(.awake),
            .seq_cst,
            .seq_cst,
        );
        if (previous) |raw| {
            const actual = state_from_word(raw);
            std.debug.assert(actual == .notified);
            const raced = transition_exit_sleep(actual);
            std.debug.assert(raced.valid);
            std.debug.assert(raced.next == .notified);
        } else if (comptime inject_cas_race) {
            std.debug.assert(false);
        }
    }

    /// Test-only deterministic race seam for the failed `.seq_cst` exit CAS.
    pub fn exit_sleep_cas_race_for_test(self: *WakeGate) void {
        self.exit_sleep_impl(true);
    }

    /// Loop-thread nonblocking consume during `poll(0)`. The awake fast path
    /// performs only a load; a pending notification is cleared with a
    /// `.seq_cst` CAS that can never overwrite `.sleeping`.
    pub fn consume_awake(self: *WakeGate) bool {
        if (self.state.load(.seq_cst) == state_word(.awake)) return false;
        const previous = self.state.cmpxchgStrong(
            state_word(.notified),
            state_word(.awake),
            .seq_cst,
            .seq_cst,
        );
        if (previous == null) return true;
        const observed = state_from_word(previous.?);
        std.debug.assert(observed != .sleeping);
        const outcome = transition_consume_awake(observed);
        std.debug.assert(!outcome.consumed);
        return false;
    }

    /// Diagnostics helper for tests: true while the loop state is `.sleeping`.
    pub fn is_sleeping_for_test(self: *const WakeGate) bool {
        return self.current_state() == .sleeping;
    }

    /// Diagnostics helper for tests: current state observed with acquire order.
    pub fn current_state(self: *const WakeGate) State {
        return state_from_word(self.state.load(.acquire));
    }
};

/// Full-cache-line-isolated producer wake metrics, separate from the gate,
/// loop hot state, and loop-thread `BackendCounters`.
pub const WakeMetrics = struct {
    wake_calls: std.atomic.Value(AtomicCounter) align(cache_line) = .init(0),
    wake_syscalls: std.atomic.Value(AtomicCounter) = .init(0),
    padding: [cache_line - 2 * @sizeOf(std.atomic.Value(AtomicCounter))]u8 = @splat(0),

    /// Counts one backend wake request presented, including gate suppression.
    pub fn record_call(self: *WakeMetrics) void {
        _ = self.wake_calls.fetchAdd(1, .monotonic);
    }

    /// Counts `count` actual OS wake or drain syscalls issued by the backend.
    pub fn record_syscalls(self: *WakeMetrics, count: AtomicCounter) void {
        if (count == 0) return;
        _ = self.wake_syscalls.fetchAdd(count, .monotonic);
    }

    /// Reads cumulative wake requests merged with acquire ordering.
    pub fn load_calls(self: *const WakeMetrics) u64 {
        return @intCast(self.wake_calls.load(.acquire));
    }

    /// Reads cumulative OS wake syscalls merged with acquire ordering.
    pub fn load_syscalls(self: *const WakeMetrics) u64 {
        return @intCast(self.wake_syscalls.load(.acquire));
    }
};

/// Full-cache-line-isolated async wake hint for `Loop`.
///
/// The hint is written by async senders on other threads and read by the loop
/// thread, so isolating it prevents false sharing with loop hot fields.
pub const WakeHint = struct {
    pending: std.atomic.Value(bool) align(cache_line) = .init(false),
    padding: [cache_line - @sizeOf(std.atomic.Value(bool))]u8 = @splat(0),

    /// Publishes a pending async notification with release ordering.
    pub fn set(self: *WakeHint) void {
        self.store(true, .release);
    }

    /// Clears a drained async notification with release ordering.
    pub fn clear(self: *WakeHint) void {
        self.store(false, .release);
    }

    /// Acquires the pending async notification flag.
    pub fn is_set(self: *const WakeHint) bool {
        return self.load(.acquire);
    }

    /// Forwards an explicit atomic load for existing call sites and tests.
    pub fn load(self: *const WakeHint, comptime order: std.builtin.AtomicOrder) bool {
        return self.pending.load(order);
    }

    /// Forwards an explicit atomic store for existing call sites and tests.
    pub fn store(self: *WakeHint, value: bool, comptime order: std.builtin.AtomicOrder) void {
        self.pending.store(value, order);
    }
};

comptime {
    std.debug.assert(@sizeOf(WakeGate) == cache_line);
    std.debug.assert(@alignOf(WakeGate) == cache_line);
    std.debug.assert(@sizeOf(WakeMetrics) == cache_line);
    std.debug.assert(@alignOf(WakeMetrics) == cache_line);
    std.debug.assert(@sizeOf(WakeHint) == cache_line);
    std.debug.assert(@alignOf(WakeHint) == cache_line);
}
