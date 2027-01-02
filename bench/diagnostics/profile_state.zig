//! Diagnostic-only instrumentation state enabled by declaring
//! `pub const tempus_profile = @import("profile_state.zig");` in a diagnostic
//! executable root. The root opt-in is guarded by the ABI marker and required
//! hooks in `src/loop/async.zig`; absent or unrelated root declarations leave
//! all hooks compile-time removed with zero fields or branches in normal code.
//!
//! Threading contract: `init` and `reset` run before worker threads start and
//! `snapshot` runs after they join. Counters are atomic on 64-bit targets and
//! spinlock-protected 64-bit totals on 32-bit targets, while per-thread timing
//! cursors are thread-local, so concurrent senders cannot race and counters
//! stay accurate on both word sizes. Each thread owns its own
//! `begin_send`..`end_send` sequence (no nesting) and phase hooks run only on
//! the single loop thread.

const std = @import("std");

pub const tempus_diagnostic_profile_abi: u32 = 1;

pub const SendMark = enum {
    cas,
    pending,
    wake,
    end,
};

pub const PhaseMark = enum {
    clear,
    take,
    resolve,
    dispatch,
};

pub const Snapshot = struct {
    send_count: u64,
    send_cas_ns: u64,
    send_pending_ns: u64,
    send_wake_ns: u64,
    send_end_ns: u64,
    phase_scans: u64,
    phase_clear_ns: u64,
    phase_take_ns: u64,
    phase_resolve_ns: u64,
    phase_dispatch_ns: u64,
};

const Counter = if (@sizeOf(usize) >= 8) struct {
    value: std.atomic.Value(u64) = .init(0),

    fn store_zero(self: *@This()) void {
        self.value.store(0, .release);
    }

    fn add(self: *@This(), delta: u64) void {
        _ = self.value.fetchAdd(delta, .monotonic);
    }

    fn load(self: *@This()) u64 {
        return self.value.load(.acquire);
    }
} else struct {
    value: u64 = 0,

    fn store_zero(self: *@This()) void {
        lock_fallback();
        defer unlock_fallback();
        self.value = 0;
    }

    fn add(self: *@This(), delta: u64) void {
        lock_fallback();
        defer unlock_fallback();
        self.value +%= delta;
    }

    fn load(self: *@This()) u64 {
        lock_fallback();
        defer unlock_fallback();
        return self.value;
    }
};

var fallback_lock = std.atomic.Value(u32).init(0);

fn lock_fallback() void {
    var spins: usize = 0;
    while (fallback_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        spins += 1;
        if ((spins & 1023) == 0) {
            // Best-effort yield while the holder finishes its short counter update.
            std.Thread.yield() catch {};
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn unlock_fallback() void {
    fallback_lock.store(0, .release);
}

var clock_io: std.Io = undefined;
threadlocal var send_last_ns: u64 = 0;
threadlocal var phase_last_ns: u64 = 0;

var send_count: Counter = .{};
var send_cas_ns: Counter = .{};
var send_pending_ns: Counter = .{};
var send_wake_ns: Counter = .{};
var send_end_ns: Counter = .{};
var phase_scans: Counter = .{};
var phase_clear_ns: Counter = .{};
var phase_take_ns: Counter = .{};
var phase_resolve_ns: Counter = .{};
var phase_dispatch_ns: Counter = .{};

pub fn init(io: std.Io) void {
    clock_io = io;
}

pub fn reset() void {
    send_last_ns = 0;
    phase_last_ns = 0;
    send_count.store_zero();
    send_cas_ns.store_zero();
    send_pending_ns.store_zero();
    send_wake_ns.store_zero();
    send_end_ns.store_zero();
    phase_scans.store_zero();
    phase_clear_ns.store_zero();
    phase_take_ns.store_zero();
    phase_resolve_ns.store_zero();
    phase_dispatch_ns.store_zero();
}

pub fn snapshot() Snapshot {
    return .{
        .send_count = send_count.load(),
        .send_cas_ns = send_cas_ns.load(),
        .send_pending_ns = send_pending_ns.load(),
        .send_wake_ns = send_wake_ns.load(),
        .send_end_ns = send_end_ns.load(),
        .phase_scans = phase_scans.load(),
        .phase_clear_ns = phase_clear_ns.load(),
        .phase_take_ns = phase_take_ns.load(),
        .phase_resolve_ns = phase_resolve_ns.load(),
        .phase_dispatch_ns = phase_dispatch_ns.load(),
    };
}

fn now_ns() u64 {
    const timestamp = std.Io.Clock.awake.now(clock_io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

fn elapsed_since(last_ns: *u64) u64 {
    const now = now_ns();
    const delta = if (now >= last_ns.*) now - last_ns.* else 0;
    last_ns.* = now;
    return delta;
}

fn add(counter: *Counter, delta: u64) void {
    counter.add(delta);
}

pub fn begin_send() void {
    send_last_ns = now_ns();
}

pub fn mark_send(mark: SendMark) void {
    const delta = elapsed_since(&send_last_ns);
    switch (mark) {
        .cas => add(&send_cas_ns, delta),
        .pending => add(&send_pending_ns, delta),
        .wake => add(&send_wake_ns, delta),
        .end => add(&send_end_ns, delta),
    }
}

pub fn end_send() void {
    mark_send(.end);
    add(&send_count, 1);
}

pub fn begin_phase_scan() void {
    phase_last_ns = now_ns();
    add(&phase_scans, 1);
}

pub fn mark_phase(mark: PhaseMark) void {
    const delta = elapsed_since(&phase_last_ns);
    switch (mark) {
        .clear => add(&phase_clear_ns, delta),
        .take => add(&phase_take_ns, delta),
        .resolve => add(&phase_resolve_ns, delta),
        .dispatch => add(&phase_dispatch_ns, delta),
    }
}
