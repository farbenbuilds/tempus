//! Generic caller-owned work request built on the loop request lifecycle.
//!
//! A Work embeds its Request first so completion delivery can recover the
//! parent through one private trampoline. `execute` runs on a worker through a
//! caller-supplied executor and never invokes the loop callback; the loop
//! thread runs the user callback during completion delivery.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");

/// Lifecycle states shared with the embedded request single source of truth.
pub const State = request.State;

/// Cancellation outcomes shared with the embedded request single source of truth.
pub const CancelOutcome = request.CancelOutcome;

/// Blocking work body executed off the loop thread; never calls the callback.
pub const WorkFn = *const fn (*Work) errors.Result;

/// Loop-thread completion callback invoked once after the work finishes.
pub const Callback = *const fn (*Work) void;

/// Caller-owned generic work request with a stable address while in flight.
///
/// The embedded request must stay first so `@fieldParentPtr` recovery from
/// completion delivery is layout-safe. The caller must not free or reuse a Work
/// inside its own callback; the loop returns it to idle after the callback
/// returns, and submitting it while in flight is rejected with error.Busy.
pub const Work = struct {
    request: request.Request = .{},
    work_fn: ?WorkFn = null,
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,

    /// Initializes a standalone work request and clears any prior lifecycle state.
    pub fn init_in_place(
        self: *Work,
        work_fn: WorkFn,
        callback: Callback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.request.init_in_place(dispatch_callback, userdata);
        self.work_fn = work_fn;
        self.callback = callback;
        self.userdata = userdata;
        std.debug.assert(self.state() == .idle);
        std.debug.assert(self.request.callback == dispatch_callback);
        std.debug.assert(self.request.userdata == userdata);
    }

    /// Initializes a work request bound to a registered handle for close drain.
    pub fn init_in_place_on_handle(
        self: *Work,
        h: *handle.Handle,
        work_fn: WorkFn,
        callback: Callback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.request.init_in_place_on_handle(h, dispatch_callback, userdata);
        self.work_fn = work_fn;
        self.callback = callback;
        self.userdata = userdata;
        std.debug.assert(self.state() == .idle);
        std.debug.assert(self.request.callback == dispatch_callback);
        std.debug.assert(self.request.handle == h);
        std.debug.assert(self.request.userdata == userdata);
    }

    /// Rejects a Work whose callbacks or embedded trampoline were altered.
    pub fn validate(self: *const Work) errors.Error!void {
        if (self.work_fn == null) return error.InvalidArgument;
        if (self.callback == null) return error.InvalidArgument;
        if (self.request.callback != dispatch_callback) return error.InvalidArgument;
    }

    /// Rejects a Work that is already in flight or has invalid callbacks.
    pub fn validate_submission(self: *const Work) errors.Error!void {
        try self.validate();
        if (self.state() != .idle) return error.Busy;
    }

    /// Atomic; loop code and cancelers may both read it.
    pub fn state(self: *const Work) State {
        return self.request.load_control_atomic().state;
    }

    pub fn cancel_outcome(self: *const Work) CancelOutcome {
        return self.request.load_control_atomic().cancel_outcome;
    }

    pub fn is_in_flight(self: *const Work) bool {
        return self.state() != .idle;
    }

    pub fn is_canceled(self: *const Work) bool {
        return self.cancel_outcome() == .accepted;
    }

    /// Loop-thread-only accessor for the result stored before completion.
    pub fn result(self: *const Work) errors.Result {
        return self.request.result;
    }

    /// Loop-thread-only progress accessor after completion settlement.
    pub fn progress(self: *const Work) ?errors.Progress {
        return switch (self.request.result) {
            .progress => |value| value,
            .failure => null,
        };
    }

    /// Loop-thread-only failure accessor after completion settlement.
    pub fn failure(self: *const Work) ?errors.Failure {
        return switch (self.request.result) {
            .progress => null,
            .failure => |value| value,
        };
    }

    /// Loop-side submitted or queued to active transition under compare-and-swap.
    pub fn try_activate_atomic(self: *Work) errors.Error!request.Control {
        std.debug.assert(self.work_fn != null);
        std.debug.assert(self.callback != null);
        const ctrl = try self.request.try_activate_atomic();
        std.debug.assert(ctrl.state == .active);
        return ctrl;
    }

    /// Cross-thread cancellation delegated to the embedded request.
    pub fn try_cancel_atomic(self: *Work) request.CancelTransition {
        return self.request.try_cancel_atomic();
    }

    /// Worker-side entry point; never invokes the loop callback or loop state.
    pub fn execute(self: *Work) errors.Result {
        std.debug.assert(self.state() == .active);
        std.debug.assert(self.work_fn != null);
        return self.work_fn.?(self);
    }
};

fn dispatch_request(req: *request.Request) void {
    const work: *Work = @fieldParentPtr("request", req);
    std.debug.assert(work.state() == .callback);
    const cb = work.callback orelse {
        std.debug.assert(false);
        return;
    };
    cb(work);
}

const dispatch_callback: request.Callback = dispatch_request;

/// Pure transition starting one idle work submission.
pub fn transition_submit_work(hot: request.HotRecord, sequence: u64) errors.Error!request.Transition {
    return request.transition_submit(hot, sequence);
}

/// Pure transition moving submitted or queued work into active execution.
pub fn transition_begin_work(hot: request.HotRecord) errors.Error!request.Transition {
    return request.transition_activate(hot);
}

/// Pure transition marking active work finished before completion posting.
pub fn transition_finish_work(hot: request.HotRecord) errors.Error!request.Transition {
    return request.transition_post_completion(hot);
}

/// Pure cancellation transition for every lifecycle state.
pub fn transition_cancel_work(hot: request.HotRecord) request.CancelTransition {
    return request.transition_cancel(hot);
}

/// Result recorded for a submission settled by an accepted cancel.
pub fn canceled_result() errors.Result {
    return .{ .failure = .{ .kind = error.Canceled } };
}

comptime {
    std.debug.assert(@offsetOf(Work, "request") == 0);
    std.debug.assert(@alignOf(Work) >= @alignOf(request.Request));
    std.debug.assert(@sizeOf(Work) >= @sizeOf(request.Request));
    std.debug.assert(@offsetOf(Work, "work_fn") >= @sizeOf(request.Request));
}
