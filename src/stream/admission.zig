//! Race-aware stream admission helpers shared by read, write, and shutdown.
//!
//! A cross-thread `loop.cancel_request` can win between submit and
//! activate/enqueue. When it does, the cancel path owns the single terminal
//! callback and the synchronous stream admission must succeed rather than roll
//! back the already-completing request or report a second failure.

const errors = @import("../core/error.zig");
const request = @import("../core/request.zig");
const loop_ops = @import("../loop/ops.zig");

/// Caller-configured stream admission bounds.
pub const Config = struct {
    write_queue_max: u32 = 16,

    /// Rejects a zero write queue bound.
    pub fn validate(self: Config) errors.Error!void {
        if (self.write_queue_max == 0) return error.InvalidArgument;
    }
};

/// Disposition reported by a transport for an active cancellation request.
pub const CancelDisposition = enum(u8) {
    accepted = 0,
    busy = 1,
};

/// Stream lifecycle visible to callers.
pub const State = enum(u8) {
    open = 0,
    closing = 1,
    closed = 2,
};

/// Admission outcome: either the request is admitted or a concurrent cancel
/// owns its single terminal callback.
pub const Outcome = enum { admitted, completion_owned };

pub const Transition = enum { activate, enqueue };

pub fn completion_owned(req: *request.Request) bool {
    const ctrl = req.load_control_atomic();
    if (ctrl.flags.cancel_requested or ctrl.cancel_outcome == .accepted) return true;
    return switch (ctrl.state) {
        .completing, .callback => true,
        else => false,
    };
}

pub fn disposition_to_outcome(disposition: CancelDisposition) request.CancelOutcome {
    return switch (disposition) {
        .accepted => .accepted,
        .busy => .busy,
    };
}

/// Builds a typed failure result with no raw OS code.
pub fn failure_result(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

/// Race-aware admission helpers scoped to one loop and host type. Hosts expose
/// `loop`, `io`, and `handle` fields; typed request, hook, and context
/// parameters keep call sites explicit without structural contract validators.
pub fn Admission(comptime Loop: type, comptime Host: type) type {
    return struct {
        /// Resolves a rejected admission. Returns true when a concurrent cancel,
        /// completion, or published cancellation owns the single callback; false
        /// means the request returned to idle and the caller reports rejection.
        pub fn resolve_failure(
            host: *Host,
            req: *request.Request,
            rejection: errors.Error,
        ) errors.Error!bool {
            var attempts: usize = 0;
            while (attempts < request.max_cancel_cas_attempts * 8) : (attempts += 1) {
                switch (loop_ops.rollback_started_request(Loop, host.loop, req)) {
                    .rolled_back, .not_in_flight => return false,
                    .completion_owned => return true,
                    .busy => {
                        const outcome = host.loop.cancel_request(host.io, req) catch continue;
                        switch (outcome) {
                            .accepted, .already_completed => return true,
                            .busy => continue,
                            .not_submitted, .none => return rejection,
                        }
                    },
                }
            }
            return rejection;
        }

        /// One race-aware submit/activate/enqueue helper. Bounded CAS contention
        /// retries; a winning cross-thread cancel hands the single terminal
        /// callback to the cancel path instead of reporting a second failure.
        pub fn advance(
            host: *Host,
            req: *request.Request,
            kind: Transition,
            comptime rollback_on_error: bool,
        ) errors.Error!Outcome {
            var attempts: usize = 0;
            while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
                const result = switch (kind) {
                    .activate => host.loop.activate_request(req),
                    .enqueue => host.loop.enqueue_request(req),
                };
                result catch |err| switch (err) {
                    error.Canceled => {
                        if (completion_owned(req)) return .completion_owned;
                        continue;
                    },
                    error.Busy => continue,
                    else => {
                        if (!rollback_on_error) return err;
                        if (try resolve_failure(host, req, err)) return .completion_owned;
                        return err;
                    },
                };
                return .admitted;
            }
            if (!rollback_on_error) return error.Busy;
            if (try resolve_failure(host, req, error.Busy)) return .completion_owned;
            return error.Busy;
        }

        /// Binds the host handle and submits a caller-owned request wrapper.
        fn submit(comptime Request: type, host: *Host, req: *Request) errors.Error!void {
            req.request.handle = &host.handle;
            try host.loop.submit_request(&req.request);
        }

        /// Shared submit/activate/start sequence with operation hooks for state
        /// preparation, admission rollback, and transport start failure settlement.
        pub fn activate(
            comptime Request: type,
            comptime Hooks: type,
            comptime Context: type,
            host: *Host,
            req: *Request,
            ctx: Context,
        ) errors.Error!Outcome {
            try Hooks.prepare(host, req, ctx);
            try submit(Request, host, req);
            if (@hasDecl(Hooks, "before_advance")) Hooks.before_advance(host, req, ctx, .activate);
            const outcome = advance(host, &req.request, .activate, true) catch |err| {
                if (@hasDecl(Hooks, "reverted")) Hooks.reverted(host, req, ctx, .activate);
                return err;
            };
            if (@hasDecl(Hooks, "admitted")) Hooks.admitted(host, req, ctx, .activate);
            if (outcome == .completion_owned) return outcome;
            if (@hasDecl(Hooks, "starting")) Hooks.starting(host, req, ctx);
            Hooks.start(host, req, ctx) catch |start_err| {
                if (@hasDecl(Hooks, "start_failed")) Hooks.start_failed(host, req, ctx);
                const owned = resolve_failure(host, &req.request, start_err) catch |rollback_err| {
                    if (@hasDecl(Hooks, "reverted")) Hooks.reverted(host, req, ctx, .activate);
                    return rollback_err;
                };
                if (owned) return .completion_owned;
                if (@hasDecl(Hooks, "reverted")) Hooks.reverted(host, req, ctx, .activate);
                return start_err;
            };
            return outcome;
        }

        /// Shared submit/enqueue sequence with operation hooks for state preparation
        /// and admission rollback while another request is active.
        pub fn enqueue(
            comptime Request: type,
            comptime Hooks: type,
            comptime Context: type,
            host: *Host,
            req: *Request,
            ctx: Context,
        ) errors.Error!Outcome {
            try Hooks.prepare(host, req, ctx);
            try submit(Request, host, req);
            if (@hasDecl(Hooks, "before_advance")) Hooks.before_advance(host, req, ctx, .enqueue);
            const outcome = advance(host, &req.request, .enqueue, true) catch |err| {
                if (@hasDecl(Hooks, "reverted")) Hooks.reverted(host, req, ctx, .enqueue);
                return err;
            };
            if (@hasDecl(Hooks, "admitted")) Hooks.admitted(host, req, ctx, .enqueue);
            return outcome;
        }

        /// Escapes a queued request whose activation stayed contended: settle it with
        /// an accepted cancellation rather than spinning or leaking the request.
        pub fn settle_stuck_queued(host: *Host, req: *request.Request) bool {
            var attempts: usize = 0;
            while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
                const outcome = host.loop.cancel_request(host.io, req) catch continue;
                switch (outcome) {
                    .accepted, .already_completed => return true,
                    .busy => continue,
                    .not_submitted, .none => return false,
                }
            }
            return false;
        }

        /// Bounded retry for queued close cancellation against CAS contention. Returns
        /// typed errors without mutating stream state or queue links.
        pub fn cancel_queued(host: *Host, req: *request.Request) errors.Error!void {
            var attempts: usize = 0;
            while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
                const outcome = try host.loop.cancel_request(host.io, req);
                switch (outcome) {
                    .accepted, .already_completed => return,
                    .busy => continue,
                    .not_submitted, .none => return error.InvalidArgument,
                }
            }
            return error.Busy;
        }
    };
}
