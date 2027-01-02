//! Thread-safe async notification handle with coalesced wakes.
//!
//! send() is the documented cross-thread entry point. A single atomic state word
//! carries the lifecycle state, the number of senders currently touching the
//! handle, and a finishing handshake bit for close drains. The pending flag
//! coalesces repeated sends so only the first one issues a backend wake.
//! CAS retry loops are lock-free and unbounded: each failure observes a
//! successful concurrent state or count transition, and no fixed attempt cap
//! drops notifications or misreports the actual lifecycle state.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");

const root = @import("root");

/// ABI marker required in the diagnostic root's `tempus_profile` namespace.
pub const diagnostic_profile_abi: u32 = 1;

fn is_diagnostic_profile_candidate(comptime candidate: anytype) bool {
    const Candidate: type = switch (@typeInfo(@TypeOf(candidate))) {
        .type => candidate,
        else => return false,
    };
    if (@typeInfo(Candidate) != .@"struct") return false;
    if (!@hasDecl(Candidate, "tempus_diagnostic_profile_abi")) return false;
    const abi = Candidate.tempus_diagnostic_profile_abi;
    if (@TypeOf(abi) != u32) return false;
    if (abi != diagnostic_profile_abi) return false;
    inline for (.{
        "init",
        "reset",
        "begin_send",
        "mark_send",
        "end_send",
        "begin_phase_scan",
        "mark_phase",
    }) |name| {
        if (!@hasDecl(Candidate, name)) return false;
    }
    return true;
}

/// Explicit compile-time guard for diagnostic roots. A root binding named
/// `tempus_profile` is ignored unless it exposes the diagnostic ABI marker and
/// complete hook surface; absent or unrelated declarations keep hooks disabled.
pub fn diagnostic_profile_enabled(comptime candidate_root: type) bool {
    if (!@hasDecl(candidate_root, "tempus_profile")) return false;
    return is_diagnostic_profile_candidate(candidate_root.tempus_profile);
}

const profile_enabled = diagnostic_profile_enabled(root);
/// True only when a diagnostic executable root declares the guarded profile.
pub const profiling_enabled = profile_enabled;
pub const Profile = if (profile_enabled) root.tempus_profile else struct {};

pub const Callback = *const fn (*Async) void;

pub const WakeFn = *const fn (?*anyopaque) void;

pub const State = enum(u3) {
    idle = 0,
    active = 1,
    stopping = 2,
    closing = 3,
    closed = 4,
};

pub const state_shift: u5 = 29;

pub const finishing_bit: u32 = 1 << 28;

pub const sender_mask: u32 = finishing_bit - 1;

const initial_state_word: u32 = @as(u32, @backingInt(State.idle)) << state_shift;

fn pack(state: State, senders: u32) u32 {
    std.debug.assert(senders <= sender_mask);
    return (@as(u32, @backingInt(state)) << state_shift) | senders;
}

fn unpack_state(word: u32) State {
    const raw: u3 = @truncate(word >> state_shift);
    return @fromBackingInt(raw);
}

fn unpack_senders(word: u32) u32 {
    return word & sender_mask;
}

fn unpack_finishing(word: u32) bool {
    return (word & finishing_bit) != 0;
}

/// Caller-owned async handle with a stable address while registered.
pub const Async = struct {
    handle: handle.Handle = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    state_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(initial_state_word),
    wake_context: ?*anyopaque = null,
    wake_fn: ?WakeFn = null,
    close_op_held: bool = false,

    /// Initializes a caller-owned async handle; keep it at a stable address
    /// until its once-only close callback runs.
    pub fn init_in_place(
        self: *Async,
        callback: Callback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place(.async, close_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
        std.debug.assert(self.state() == .idle);
        std.debug.assert(!self.is_pending());
    }

    pub const Snapshot = struct {
        state: State,
        senders: u32,
        finishing: bool,

        pub fn close_progress(self: Snapshot) bool {
            return self.state == .closing and (self.senders == 0 or self.finishing);
        }

        pub fn close_ready(self: Snapshot) bool {
            return self.state == .closing and self.senders == 0 and !self.finishing;
        }
    };

    /// Single atomic load of lifecycle state, sender count, and finishing bit.
    pub fn snapshot(self: *const Async) Snapshot {
        const word = self.state_word.load(.acquire);
        return .{
            .state = unpack_state(word),
            .senders = unpack_senders(word),
            .finishing = unpack_finishing(word),
        };
    }

    /// Callable from any thread.
    pub fn state(self: *const Async) State {
        return self.snapshot().state;
    }

    /// Callable from any thread.
    pub fn sender_count(self: *const Async) u32 {
        return self.snapshot().senders;
    }

    /// Callable from any thread.
    pub fn is_finishing(self: *const Async) bool {
        return self.snapshot().finishing;
    }

    /// Callable from any thread.
    pub fn is_pending(self: *const Async) bool {
        return self.pending.load(.acquire);
    }

    /// Thread-safe send; coalesces repeated calls until the loop claims a turn.
    ///
    /// Lock-free CAS retries continue until an observed state transition or a
    /// successful sender increment; no notification is dropped on contention.
    pub fn send(self: *Async) errors.Error!void {
        if (comptime profile_enabled) Profile.begin_send();
        defer if (comptime profile_enabled) Profile.end_send();
        // Lock-free retry: each failed CAS observes another sender's progress.
        while (true) {
            const word = self.state_word.load(.acquire);
            switch (unpack_state(word)) {
                .active => {},
                .idle, .stopping => return error.Busy,
                .closing, .closed => return error.Closing,
            }
            const senders = unpack_senders(word);
            if (senders == sender_mask) return error.QueueFull;
            if (self.state_word.cmpxchgStrong(word, word + 1, .acq_rel, .acquire) != null) continue;

            if (comptime profile_enabled) Profile.mark_send(.cas);
            defer self.end_send();
            if (self.pending.swap(true, .acq_rel)) {
                if (comptime profile_enabled) Profile.mark_send(.pending);
                return;
            }
            if (comptime profile_enabled) Profile.mark_send(.pending);
            const wake_fn = self.wake_fn orelse {
                self.pending.store(false, .release);
                return error.Busy;
            };
            wake_fn(self.wake_context);
            if (comptime profile_enabled) Profile.mark_send(.wake);
            return;
        }
    }

    const EndSend = enum { retry, done };

    fn end_send(self: *Async) void {
        // Lock-free retry: each failed CAS observes a concurrent lifecycle change.
        while (true) {
            const word = self.state_word.load(.acquire);
            const senders = unpack_senders(word);
            std.debug.assert(senders > 0);
            const lifecycle = unpack_state(word);
            const finishing = unpack_finishing(word);
            if (lifecycle != .active) self.pending.store(false, .release);
            switch (self.finish_send_transition(word, lifecycle, senders, finishing)) {
                .done => return,
                .retry => {},
            }
        }
    }

    fn finish_send_transition(
        self: *Async,
        word: u32,
        lifecycle: State,
        senders: u32,
        finishing: bool,
    ) EndSend {
        if (lifecycle == .closing) return self.finish_closing_send(word, senders, finishing);
        if (lifecycle == .stopping and senders == 1) {
            return cas_send_end(self.state_word.cmpxchgStrong(word, pack(.idle, 0), .acq_rel, .acquire));
        }
        return cas_send_end(self.state_word.cmpxchgStrong(word, word - 1, .acq_rel, .acquire));
    }

    fn finish_closing_send(self: *Async, word: u32, senders: u32, finishing: bool) EndSend {
        if (senders != 1) {
            return cas_send_end(self.state_word.cmpxchgStrong(word, word - 1, .acq_rel, .acquire));
        }
        if (!finishing) {
            const announced = word | finishing_bit;
            if (self.state_word.cmpxchgStrong(word, announced, .acq_rel, .acquire) != null) return .retry;
            // The finish bit makes close progress runnable while the wake tells
            // a blocked loop to observe it; the next CAS clears count and finish
            // together without a post-decrement pointer touch.
            if (self.wake_fn) |wake_fn| wake_fn(self.wake_context);
            return .retry;
        }
        return cas_send_end(self.state_word.cmpxchgStrong(word, pack(.closing, 0), .acq_rel, .acquire));
    }

    fn cas_send_end(observed: ?u32) EndSend {
        return if (observed == null) .done else .retry;
    }

    /// Loop-thread activation; idempotent when already active.
    pub fn activate(self: *Async, wake_fn: WakeFn, wake_context: ?*anyopaque) errors.Error!void {
        // Lock-free retry: only a concurrent send or close can change the word.
        while (true) {
            const word = self.state_word.load(.acquire);
            switch (unpack_state(word)) {
                .active => return,
                .closing, .closed => return error.Closing,
                .idle, .stopping => {},
            }
            if (unpack_senders(word) != 0 or unpack_finishing(word)) return error.Busy;
            self.wake_fn = wake_fn;
            self.wake_context = wake_context;
            self.pending.store(false, .release);
            if (self.state_word.cmpxchgStrong(word, pack(.active, 0), .acq_rel, .acquire) == null) return;
        }
    }

    /// Loop-thread deactivation; busy while senders are still in flight.
    pub fn deactivate(self: *Async) errors.Error!void {
        // Lock-free retry: each failed CAS observes sender drain or close.
        while (true) {
            const word = self.state_word.load(.acquire);
            switch (unpack_state(word)) {
                .idle => {
                    self.pending.store(false, .release);
                    return;
                },
                .stopping => {
                    if (unpack_senders(word) != 0 or unpack_finishing(word)) return error.Busy;
                    self.pending.store(false, .release);
                    return;
                },
                .closing, .closed => return error.Closing,
                .active => {},
            }
            if (unpack_senders(word) != 0 or unpack_finishing(word)) return error.Busy;
            if (self.state_word.cmpxchgStrong(word, pack(.idle, 0), .acq_rel, .acquire) == null) {
                self.pending.store(false, .release);
                return;
            }
        }
    }

    pub const CloseStart = struct {
        had_senders: bool,
        previous: State,
    };

    /// Loop-thread close start; rejects sends and reports in-flight senders.
    pub fn begin_close(self: *Async) errors.Error!CloseStart {
        // Lock-free retry: each failed CAS observes a sender or close progress.
        while (true) {
            const word = self.state_word.load(.acquire);
            const previous = unpack_state(word);
            switch (previous) {
                .closing, .closed => return error.Closing,
                .idle, .active, .stopping => {},
            }
            const senders = unpack_senders(word);
            const next = pack(.closing, senders);
            if (self.state_word.cmpxchgStrong(word, next, .acq_rel, .acquire) == null) {
                self.pending.store(false, .release);
                return .{ .had_senders = senders != 0, .previous = previous };
            }
        }
    }

    /// Roll back begin_close when handle reservation fails before close starts.
    pub fn abort_close(self: *Async, previous: State) void {
        // Lock-free retry: only another closing transition can change the word.
        while (true) {
            const word = self.state_word.load(.acquire);
            if (unpack_state(word) != .closing) return;
            const senders = unpack_senders(word);
            const next = pack(previous, senders);
            if (self.state_word.cmpxchgStrong(word, next, .acq_rel, .acquire) == null) return;
        }
    }

    /// Loop-thread close completion state update after senders have drained.
    pub fn mark_closed(self: *Async) void {
        const word = self.state_word.load(.acquire);
        std.debug.assert(unpack_state(word) == .closing);
        std.debug.assert(unpack_senders(word) == 0);
        std.debug.assert(!unpack_finishing(word));
        self.state_word.store(pack(.closed, 0), .release);
    }

    /// Rolls back loop-thread activation after a failed start without dropping
    /// in-flight senders; leaves the handle stopping when senders remain.
    pub fn abort_start(self: *Async) void {
        // Lock-free retry: each failed CAS observes sender or lifecycle progress.
        while (true) {
            const word = self.state_word.load(.acquire);
            if (unpack_state(word) != .active) return;
            const senders = unpack_senders(word);
            const next_state: State = if (senders == 0) .idle else .stopping;
            if (self.state_word.cmpxchgStrong(word, pack(next_state, senders), .acq_rel, .acquire) == null) {
                if (senders == 0) self.pending.store(false, .release);
                return;
            }
        }
    }
};

comptime {
    std.debug.assert(@offsetOf(Async, "handle") == 0);
    std.debug.assert(initial_state_word == 0);
    std.debug.assert(sender_mask == 0x0fff_ffff);
    std.debug.assert(finishing_bit == 0x1000_0000);
}
