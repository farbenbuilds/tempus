//! Request lifecycle state machine with a race-free cancellation word.
//!
//! Transitions are pure: they map the hot record to its next state plus an
//! explicit effect set. Callbacks are never invoked here; the loop thread
//! executes effects after deciding the transition. State, flags, and cancel
//! outcome share one packed 32-bit control word so a cross-thread cancel can
//! update them together in a single compare-and-swap without torn writes.

const std = @import("std");
const errors = @import("error.zig");

const Handle = @import("handle.zig").Handle;

/// Lifecycle states following the documented request progression.
pub const State = enum(u8) {
    idle = 0,
    submitted = 1,
    queued = 2,
    active = 3,
    completing = 4,
    callback = 5,
};

/// Outcome of a cancellation attempt in every lifecycle state.
pub const CancelOutcome = enum(u8) {
    none = 0,
    accepted = 1,
    busy = 2,
    already_completed = 3,
    not_submitted = 4,
};

/// Packed request flags stored inside the control word.
pub const Flags = packed struct(u8) {
    cancel_requested: bool = false,
    in_completion_queue: bool = false,
    result_ready: bool = false,
    reserved: u5 = 0,
};

/// Single 32-bit control word shared between the loop thread and cancelers.
///
/// Packing state, flags, and outcome together lets try_cancel_atomic update all
/// three in one compare-and-swap with no torn intermediate combination.
pub const Control = packed struct(u32) {
    state: State = .idle,
    flags: Flags = .{},
    cancel_outcome: CancelOutcome = .none,
    reserved: u8 = 0,
};

/// Kind of work the loop thread must perform after a transition.
pub const Effect = enum(u4) {
    enqueue_completion = 0,
    invoke_callback = 1,
};

fn effect_bit(effect: Effect) u16 {
    return @as(u16, 1) << @backingInt(effect);
}

/// Bit set of loop-side effects requested by a transition.
pub const EffectSet = struct {
    bits: u16 = 0,

    pub const empty: EffectSet = .{};

    pub fn add(self: *EffectSet, effect: Effect) void {
        self.bits |= effect_bit(effect);
    }

    pub fn has(self: EffectSet, effect: Effect) bool {
        return (self.bits & effect_bit(effect)) != 0;
    }

    pub fn is_empty(self: EffectSet) bool {
        return self.bits == 0;
    }
};

/// Hot per-request record. Control is a single atomic word; generation and
/// sequence are loop-thread-owned and never touched by cross-thread cancel.
pub const HotRecord = extern struct {
    control: u32 = @backingInt(Control{}),
    generation: u32 = initial_generation,
    sequence: u64 = 0,

    pub const initial_generation: u32 = 1;

    pub fn get_control(self: HotRecord) Control {
        return @fromBackingInt(self.control);
    }

    pub fn set_control(self: *HotRecord, ctrl: Control) void {
        self.control = @backingInt(ctrl);
    }

    pub fn get_state(self: HotRecord) State {
        return self.get_control().state;
    }

    pub fn get_flags(self: HotRecord) Flags {
        return self.get_control().flags;
    }

    pub fn get_cancel_outcome(self: HotRecord) CancelOutcome {
        return self.get_control().cancel_outcome;
    }

    pub fn is_in_flight(self: HotRecord) bool {
        return self.get_state() != .idle;
    }
};

/// Next hot record plus effects and the pending-request count change.
pub const Transition = struct {
    hot: HotRecord,
    effects: EffectSet = .empty,
    pending_delta: i8 = 0,
};

/// Result of a cancellation attempt on the shared control word.
///
/// Cancellation only rewrites the control word; loop-thread-owned generation
/// and sequence are never read or modified by a cross-thread cancel.
pub const CancelTransition = struct {
    control: Control,
    effects: EffectSet = .empty,
    outcome: CancelOutcome,
};

/// Completion callback invoked on the loop thread after the request completes.
pub const Callback = *const fn (*Request) void;

/// Maximum compare-and-swap attempts before cancellation reports busy.
pub const max_cancel_cas_attempts: usize = 8;

/// Maximum compare-and-swap attempts before a queue-flag update asserts.
pub const max_flag_cas_attempts: usize = 8;

/// Caller-owned request with a stable address for its active submission.
///
/// The caller must not free or reuse a request inside its own callback: the
/// loop returns it to idle only after the callback returns. Submitting the same
/// request while it is in flight, including during its own callback, is
/// rejected with error.Busy.
pub const Request = struct {
    hot: HotRecord = .{},
    result: errors.Result = .{ .progress = .{} },
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    next: ?*Request = null,
    handle: ?*Handle = null,
    /// Owning loop for handle-less submissions; cleared on release back to idle.
    owner_loop: ?*anyopaque = null,

    /// Initializes a caller-owned request in place and clears prior lifecycle
    /// state. Keep the request at one stable address from submission until its
    /// deferred loop-thread callback returns.
    pub fn init_in_place(self: *Request, callback: Callback, userdata: ?*anyopaque) void {
        self.* = .{
            .hot = .{},
            .result = .{ .progress = .{} },
            .callback = callback,
            .userdata = userdata,
            .next = null,
            .handle = null,
            .owner_loop = null,
        };
        std.debug.assert(self.hot.generation == HotRecord.initial_generation);
    }

    /// Initializes a request bound to a registered handle so close drains it
    /// before its once-only callback and handle release.
    pub fn init_in_place_on_handle(
        self: *Request,
        h: *Handle,
        callback: Callback,
        userdata: ?*anyopaque,
    ) void {
        self.init_in_place(callback, userdata);
        self.handle = h;
    }

    /// Loop-thread snapshot of the atomic control word plus the loop-owned
    /// generation and sequence. Never read the latter two off-loop.
    pub fn hot_snapshot(self: *const Request) HotRecord {
        const ctrl = self.load_control_atomic();
        return .{
            .control = @backingInt(ctrl),
            .generation = self.hot.generation,
            .sequence = self.hot.sequence,
        };
    }

    pub fn matches_generation(self: *const Request, expected_generation: u32) bool {
        return self.hot.generation == expected_generation;
    }

    /// Acquire pairs with the release store and the acq_rel compare-and-swap so
    /// a reader that observes a control word also observes the result and flags
    /// published before that word changed.
    pub fn load_control_atomic(self: *const Request) Control {
        return @fromBackingInt(@atomicLoad(u32, &self.hot.control, .acquire));
    }

    /// Single release store for publishing a control word before concurrent
    /// cancelers can observe the request. Transitions that may race a canceler
    /// must use the compare-and-swap helpers below.
    pub fn store_control_atomic(self: *Request, ctrl: Control) void {
        @atomicStore(u32, &self.hot.control, @backingInt(ctrl), .release);
    }

    /// One compare-and-swap on the shared control word.
    ///
    /// Returns null when the word matched expected and was replaced by next.
    /// On failure returns the observed control word; the failure acquire
    /// ordering refreshes the caller's view before retrying, while acq_rel on
    /// success publishes loop writes and observes a concurrent accepted cancel.
    pub fn cmpxchg_control_atomic(self: *Request, expected: Control, next: Control) ?Control {
        const observed = @cmpxchgStrong(
            u32,
            &self.hot.control,
            @backingInt(expected),
            @backingInt(next),
            .acq_rel,
            .acquire,
        );
        if (observed) |word| return @fromBackingInt(word);
        return null;
    }

    /// Toggles in_completion_queue without overwriting concurrent cancel bits.
    /// The bounded retry is asserted: competing writers are only other atomic
    /// control updates, so exhausting the budget is an invariant violation
    /// rather than a recoverable input error.
    pub fn set_in_completion_queue_atomic(self: *Request, in_queue: bool) void {
        var attempts: usize = 0;
        while (attempts < max_flag_cas_attempts) : (attempts += 1) {
            const observed = self.load_control_atomic();
            if (observed.flags.in_completion_queue == in_queue) return;
            var next = observed;
            next.flags.in_completion_queue = in_queue;
            if (self.cmpxchg_control_atomic(observed, next) == null) return;
        }
        std.debug.assert(false);
    }

    /// Applies a pure loop-side control transition under compare-and-swap.
    ///
    /// Re-reads the control word on benign contention so concurrent flag writes
    /// are preserved. Never overwrites an accepted cancel: returns
    /// error.Canceled whenever cancel_requested or an accepted outcome is
    /// observed, and error.Busy when the bounded retry budget is exhausted.
    pub fn try_transition_control_atomic(
        self: *Request,
        comptime transition_fn: fn (Control) errors.Error!Control,
    ) errors.Error!Control {
        var attempts: usize = 0;
        while (attempts < max_flag_cas_attempts) : (attempts += 1) {
            const observed = self.load_control_atomic();
            if (observed.flags.cancel_requested or observed.cancel_outcome == .accepted) {
                return error.Canceled;
            }

            const next = try transition_fn(observed);
            const conflict = self.cmpxchg_control_atomic(observed, next) orelse return next;
            if (conflict.flags.cancel_requested or conflict.cancel_outcome == .accepted) {
                return error.Canceled;
            }
        }
        return error.Busy;
    }

    /// Loop-side submitted to queued transition under compare-and-swap.
    pub fn try_enqueue_atomic(self: *Request) errors.Error!Control {
        return self.try_transition_control_atomic(transition_enqueue_control);
    }

    /// Loop-side submitted or queued to active transition under compare-and-swap.
    pub fn try_activate_atomic(self: *Request) errors.Error!Control {
        return self.try_transition_control_atomic(transition_activate_control);
    }

    /// Loop-side active to completing transition under compare-and-swap.
    pub fn try_post_completion_atomic(self: *Request) errors.Error!Control {
        return self.try_transition_control_atomic(transition_post_completion_control);
    }

    /// Cross-thread cancellation on one atomic control word.
    ///
    /// Touches only self.hot.control; generation and sequence stay loop-owned
    /// and are never read from off-loop threads. The compare-and-swap succeeds
    /// only if the state observed by the pure cancel transition is still
    /// current, so an accepted cancel writes state, flags, and outcome together.
    /// Contention beyond the budget reports busy without mutating the request.
    pub fn try_cancel_atomic(self: *Request) CancelTransition {
        var attempts: usize = 0;
        while (attempts < max_cancel_cas_attempts) : (attempts += 1) {
            const observed = self.load_control_atomic();
            const transition = transition_cancel_control(observed);
            if (transition.outcome != .accepted) return transition;
            if (self.cmpxchg_control_atomic(observed, transition.control) == null) return transition;
        }
        return .{
            .control = self.load_control_atomic(),
            .effects = EffectSet.empty,
            .outcome = .busy,
        };
    }
};

fn with_control(hot: HotRecord, ctrl: Control) HotRecord {
    var next = hot;
    next.set_control(ctrl);
    return next;
}

/// Starts one active submission, clearing flags left by an earlier callback.
pub fn transition_submit(hot: HotRecord, sequence: u64) errors.Error!Transition {
    if (hot.get_state() != .idle) return error.Busy;

    var next = with_control(hot, .{ .state = .submitted });
    next.sequence = sequence;
    std.debug.assert(next.get_state() == .submitted);
    std.debug.assert(next.generation == hot.generation);
    return .{
        .hot = next,
        .pending_delta = 1,
    };
}

/// Pure control transition from submitted to queued.
pub fn transition_enqueue_control(ctrl: Control) errors.Error!Control {
    if (ctrl.state != .submitted) return error.InvalidArgument;

    var next = ctrl;
    next.state = .queued;
    std.debug.assert(next.state == .queued);
    return next;
}

/// Moves a validated submission into the waiting queue.
pub fn transition_enqueue(hot: HotRecord) errors.Error!Transition {
    const next = with_control(hot, try transition_enqueue_control(hot.get_control()));
    std.debug.assert(next.get_state() == .queued);
    return .{ .hot = next };
}

/// Pure control transition from submitted or queued to active.
pub fn transition_activate_control(ctrl: Control) errors.Error!Control {
    switch (ctrl.state) {
        .submitted, .queued => {},
        .idle, .active, .completing, .callback => return error.InvalidArgument,
    }

    var next = ctrl;
    next.state = .active;
    std.debug.assert(next.state == .active);
    return next;
}

/// Hands submitted or queued work to the backend or an executor task.
pub fn transition_activate(hot: HotRecord) errors.Error!Transition {
    const next = with_control(hot, try transition_activate_control(hot.get_control()));
    std.debug.assert(next.get_state() == .active);
    return .{ .hot = next };
}

/// Cancels submitted or queued work using only the shared control word.
pub fn transition_cancel_control(ctrl: Control) CancelTransition {
    switch (ctrl.state) {
        .idle => return .{ .control = ctrl, .outcome = .not_submitted },
        .submitted, .queued => {
            var next = ctrl;
            next.state = .completing;
            next.flags.cancel_requested = true;
            next.flags.result_ready = true;
            next.cancel_outcome = .accepted;
            var effects = EffectSet.empty;
            effects.add(.enqueue_completion);
            std.debug.assert(next.state == .completing);
            std.debug.assert(next.flags.cancel_requested);
            std.debug.assert(next.flags.result_ready);
            return .{ .control = next, .effects = effects, .outcome = .accepted };
        },
        .active => return .{ .control = ctrl, .outcome = .busy },
        .completing, .callback => return .{ .control = ctrl, .outcome = .already_completed },
    }
}

/// Cancels queued work; active blocking work completes normally instead.
pub fn transition_cancel(hot: HotRecord) CancelTransition {
    return transition_cancel_control(hot.get_control());
}

/// Pure control transition marking active work finished.
pub fn transition_post_completion_control(ctrl: Control) errors.Error!Control {
    switch (ctrl.state) {
        .active => std.debug.assert(!ctrl.flags.cancel_requested),
        .idle, .submitted, .queued => return error.InvalidArgument,
        .completing, .callback => return error.Busy,
    }

    var next = ctrl;
    next.state = .completing;
    next.flags.result_ready = true;
    std.debug.assert(next.state == .completing);
    std.debug.assert(next.flags.result_ready);
    return next;
}

/// Marks an active operation finished after the caller stored its result.
pub fn transition_post_completion(hot: HotRecord) errors.Error!Transition {
    const next = with_control(hot, try transition_post_completion_control(hot.get_control()));
    var effects = EffectSet.empty;
    effects.add(.enqueue_completion);
    std.debug.assert(next.get_state() == .completing);
    std.debug.assert(next.get_flags().result_ready);
    return .{ .hot = next, .effects = effects };
}

/// Enters the only transition that may run user code.
pub fn transition_enter_callback(hot: HotRecord) errors.Error!Transition {
    if (hot.get_state() != .completing) return error.InvalidArgument;
    std.debug.assert(hot.get_flags().result_ready);

    var ctrl = hot.get_control();
    ctrl.state = .callback;
    const next = with_control(hot, ctrl);
    var effects = EffectSet.empty;
    effects.add(.invoke_callback);
    std.debug.assert(next.get_state() == .callback);
    return .{ .hot = next, .effects = effects };
}

/// Returns a request to idle after its callback returns, bumping generation.
pub fn transition_finish_callback(hot: HotRecord) errors.Error!Transition {
    if (hot.get_state() != .callback) return error.InvalidArgument;
    std.debug.assert(!hot.get_flags().in_completion_queue);

    var next = with_control(hot, .{});
    next.generation = hot.generation +% 1;
    next.sequence = 0;
    std.debug.assert(next.get_state() == .idle);
    std.debug.assert(next.generation == hot.generation +% 1);
    std.debug.assert(next.sequence == 0);
    return .{ .hot = next, .pending_delta = -1 };
}

comptime {
    std.debug.assert(@sizeOf(Flags) == 1);
    std.debug.assert(@sizeOf(Control) == 4);
    std.debug.assert(@bitSizeOf(Control) == 32);
    std.debug.assert(@sizeOf(HotRecord) == 16);
    std.debug.assert(@alignOf(HotRecord) >= 4);
    std.debug.assert(@offsetOf(HotRecord, "control") == 0);
    std.debug.assert(@offsetOf(HotRecord, "generation") == 4);
    std.debug.assert(@offsetOf(HotRecord, "sequence") == 8);
}
