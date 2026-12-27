//! Race-aware filesystem admission helpers.
//!
//! A cross-thread `loop.cancel_request` can win between direct submit and
//! activation. When it does, the cancel path owns the single terminal callback
//! and admission reports completion ownership instead of rejecting a request
//! with a callback already pending.

const std = @import("std");
const errors = @import("../core/error.zig");
const request = @import("../core/request.zig");
const loop_ops = @import("../loop/ops.zig");

pub const Outcome = enum { admitted, completion_owned };

pub const BeforeAdvance = *const fn (?*anyopaque, *request.Request) void;

pub fn completion_owned(req: *request.Request) bool {
    const ctrl = req.load_control_atomic();
    if (ctrl.flags.cancel_requested or ctrl.cancel_outcome == .accepted) return true;
    return switch (ctrl.state) {
        .completing, .callback => true,
        else => false,
    };
}

/// Resolves a failed direct admission. Returns true when a concurrent cancel
/// or completion owns the single callback; false means the request was rolled
/// back to idle and the caller reports the rejection.
pub fn resolve_failure(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
    rejection: errors.Error,
) errors.Error!bool {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts * 8) : (attempts += 1) {
        switch (loop_ops.rollback_started_request(Loop, loop, req)) {
            .rolled_back, .not_in_flight => return false,
            .completion_owned => return true,
            .busy => {
                const outcome = loop.cancel_request(io, req) catch continue;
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

/// Activates a submitted direct request with bounded retries. A winning cancel
/// reports completion ownership and leaves the callback queued once.
pub fn advance_activate(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
) errors.Error!Outcome {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const result = loop.activate_request(req);
        result catch |err| switch (err) {
            error.Canceled => {
                if (completion_owned(req)) return .completion_owned;
                continue;
            },
            error.Busy => continue,
            else => {
                if (try resolve_failure(Loop, loop, io, req, err)) return .completion_owned;
                return err;
            },
        };
        return .admitted;
    }
    if (try resolve_failure(Loop, loop, io, req, error.Busy)) return .completion_owned;
    return error.Busy;
}

/// Submits and activates a direct request, optionally observing the window
/// between submit and activation for deterministic race tests.
pub fn submit_and_activate(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
    before_advance: ?BeforeAdvance,
    context: ?*anyopaque,
) errors.Error!Outcome {
    try loop.submit_request(req);
    if (before_advance) |hook| hook(context, req);
    return advance_activate(Loop, loop, io, req);
}
