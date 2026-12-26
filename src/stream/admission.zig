//! Race-aware stream admission helpers shared by read, write, and shutdown.
//!
//! A cross-thread `loop.cancel_request` can win between submit and
//! activate/enqueue. When it does, the cancel path owns the single terminal
//! callback and the synchronous stream admission must succeed rather than roll
//! back the already-completing request or report a second failure.

const std = @import("std");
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

pub const Admission = enum { admitted, completion_owned };

pub const Transition = enum { activate, enqueue };

pub fn completion_owned(req: *request.Request) bool {
    const ctrl = req.load_control_atomic();
    if (ctrl.flags.cancel_requested or ctrl.cancel_outcome == .accepted) return true;
    return switch (ctrl.state) {
        .completing, .callback => true,
        else => false,
    };
}

/// Resolves a rejected admission. Returns true when a concurrent cancel,
/// completion, or published cancellation owns the single callback; false means
/// the request returned to idle and the caller reports rejection.
pub fn resolve_failure(
    comptime Loop: type,
    stream: anytype,
    req: *request.Request,
    rejection: errors.Error,
) errors.Error!bool {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts * 8) : (attempts += 1) {
        switch (loop_ops.rollback_started_request(Loop, stream.loop, req)) {
            .rolled_back, .not_in_flight => return false,
            .completion_owned => return true,
            .busy => {
                const outcome = stream.loop.cancel_request(stream.io, req) catch continue;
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
/// retries; a winning cross-thread cancel hands the single terminal callback to
/// the cancel path instead of reporting a second failure.
pub fn advance(
    comptime Loop: type,
    stream: anytype,
    req: *request.Request,
    kind: Transition,
    comptime rollback_on_error: bool,
) errors.Error!Admission {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const result = switch (kind) {
            .activate => stream.loop.activate_request(req),
            .enqueue => stream.loop.enqueue_request(req),
        };
        result catch |err| switch (err) {
            error.Canceled => {
                if (completion_owned(req)) return .completion_owned;
                continue;
            },
            error.Busy => continue,
            else => {
                if (!rollback_on_error) return err;
                if (try resolve_failure(Loop, stream, req, err)) return .completion_owned;
                return err;
            },
        };
        return .admitted;
    }
    if (!rollback_on_error) return error.Busy;
    if (try resolve_failure(Loop, stream, req, error.Busy)) return .completion_owned;
    return error.Busy;
}

/// Binds the stream handle and submits a caller-owned request wrapper.
fn submit(stream: anytype, req: anytype) errors.Error!void {
    req.request.handle = &stream.handle;
    try stream.loop.submit_request(&req.request);
}

/// Shared submit/activate/start sequence with operation hooks for state
/// preparation, admission rollback, and transport start failure settlement.
pub fn activate(
    comptime Loop: type,
    stream: anytype,
    req: anytype,
    comptime Hooks: type,
    ctx: anytype,
) errors.Error!Admission {
    try Hooks.prepare(stream, req, ctx);
    try submit(stream, req);
    if (@hasDecl(Hooks, "before_advance")) Hooks.before_advance(stream, req, ctx, .activate);
    const outcome = advance(Loop, stream, &req.request, .activate, true) catch |err| {
        if (@hasDecl(Hooks, "reverted")) Hooks.reverted(stream, req, ctx, .activate);
        return err;
    };
    if (@hasDecl(Hooks, "admitted")) Hooks.admitted(stream, req, ctx, .activate);
    if (outcome == .completion_owned) return outcome;
    if (@hasDecl(Hooks, "starting")) Hooks.starting(stream, req, ctx);
    Hooks.start(stream, req, ctx) catch |start_err| {
        if (@hasDecl(Hooks, "start_failed")) Hooks.start_failed(stream, req, ctx);
        const owned = resolve_failure(Loop, stream, &req.request, start_err) catch |rollback_err| {
            if (@hasDecl(Hooks, "reverted")) Hooks.reverted(stream, req, ctx, .activate);
            return rollback_err;
        };
        if (owned) return .completion_owned;
        if (@hasDecl(Hooks, "reverted")) Hooks.reverted(stream, req, ctx, .activate);
        return start_err;
    };
    return outcome;
}

/// Shared submit/enqueue sequence with operation hooks for state preparation
/// and admission rollback while another request is active.
pub fn enqueue(
    comptime Loop: type,
    stream: anytype,
    req: anytype,
    comptime Hooks: type,
    ctx: anytype,
) errors.Error!Admission {
    try Hooks.prepare(stream, req, ctx);
    try submit(stream, req);
    if (@hasDecl(Hooks, "before_advance")) Hooks.before_advance(stream, req, ctx, .enqueue);
    const outcome = advance(Loop, stream, &req.request, .enqueue, true) catch |err| {
        if (@hasDecl(Hooks, "reverted")) Hooks.reverted(stream, req, ctx, .enqueue);
        return err;
    };
    if (@hasDecl(Hooks, "admitted")) Hooks.admitted(stream, req, ctx, .enqueue);
    return outcome;
}

/// Escapes a queued request whose activation stayed contended: settle it with
/// an accepted cancellation rather than spinning or leaking the request.
pub fn settle_stuck_queued(stream: anytype, req: *request.Request) bool {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const outcome = stream.loop.cancel_request(stream.io, req) catch continue;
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
pub fn cancel_queued(stream: anytype, req: *request.Request) errors.Error!void {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const outcome = try stream.loop.cancel_request(stream.io, req);
        switch (outcome) {
            .accepted, .already_completed => return,
            .busy => continue,
            .not_submitted, .none => return error.InvalidArgument,
        }
    }
    return error.Busy;
}
