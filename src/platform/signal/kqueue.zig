//! BSD and macOS kqueue EVFILT.SIGNAL signal watcher.
//!
//! Each watcher registers one persistent EVFILT.SIGNAL filter on the loop
//! kqueue backend and receives one deferred event carrying the accumulated
//! signal count. Kqueue filters coexist with normal signal delivery, so the
//! registration layer installs a refcounted disposition guard for terminating
//! signals whose disposition is SIG_DFL, preserves custom handlers, leaves
//! SIGCHLD default so auto-reap is not enabled, and restores the saved action
//! exactly when the last watcher for a signal leaves.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const kqueue_signal = @import("../kqueue/signal.zig");
const types = @import("types.zig");

const c = std.c;
const Kind = types.Kind;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{ .native = true };

pub const State = struct {
    registration: contract.RegistrationId = .invalid,
    kind: Kind = .interrupt,
    delivered: bool = false,
};

fn native_sig(kind: Kind) errors.Error!c.SIG {
    return switch (kind) {
        .interrupt => .INT,
        .terminate => .TERM,
        .hangup => .HUP,
        .quit => .QUIT,
        .user1 => .USR1,
        .user2 => .USR2,
        .child => .CHLD,
        .console_break, .console_close, .console_logoff, .console_shutdown => error.NotSupported,
    };
}

pub fn validate(kind: Kind) errors.Error!void {
    _ = try native_sig(kind);
}

pub fn start(
    backend: anytype,
    state: *State,
    token: u64,
    kind: Kind,
) errors.Result {
    const sig = native_sig(kind) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    const number: i32 = @intCast(@backingInt(sig));
    state.* = .{ .kind = kind };
    var failure: ?errors.Failure = null;
    const id = kqueue_signal.register(backend, number, sig, token, &failure) catch |err| {
        state.* = .{};
        return .{ .failure = failure orelse errors.Failure{ .kind = err } };
    };
    state.registration = id;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn discard(state: *State) void {
    state.* = .{};
}

pub fn stop(
    backend: anytype,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    _ = token;
    _ = completed;
    if (!state.registration.is_valid()) {
        state.* = .{};
        return .stopped;
    }
    const id = state.registration;
    kqueue_signal.unregister(backend, id) catch |err| switch (err) {
        error.InvalidArgument => {
            state.* = .{};
            return .stopped;
        },
        error.Busy => return .cancel_retry,
        else => return err,
    };
    state.* = .{};
    return .stopped;
}

pub fn retry_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    return stop(backend, state, token, true);
}

pub fn finish_stop(
    backend: anytype,
    state: *State,
    token: u64,
) void {
    _ = token;
    if (state.registration.is_valid()) {
        kqueue_signal.unregister(backend, state.registration) catch {
            // Best-effort cancellation teardown: kqueue removal is synchronous.
        };
    }
    state.* = .{};
}

pub fn rearm(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Result {
    _ = backend;
    _ = token;
    if (!state.registration.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn collect_pending(backend: anytype, state: *State) ?u32 {
    _ = backend;
    _ = state;
    return null;
}

pub fn begin_delivery(
    backend: anytype,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
) void {
    _ = backend;
    _ = token;
    _ = pending_result_code;
    _ = pending_flags;
    state.delivered = false;
}

pub fn next_event(
    backend: anytype,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
    event_out: *types.Event,
) types.NextOutcome {
    _ = backend;
    _ = token;
    _ = pending_flags;
    if (state.delivered or !state.registration.is_valid()) return .none;
    state.delivered = true;
    if (pending_result_code < 0) {
        const code: u32 = @intCast(-@as(i64, pending_result_code));
        const raw: errors.RawOsCode = .{ .domain = .posix, .value = code };
        return .{ .failure = .{
            .kind = posix.map_posix_raw(raw),
            .os = raw,
        } };
    }

    const count: u32 = if (pending_result_code > 0) @intCast(pending_result_code) else 1;
    event_out.* = .{ .kind = state.kind, .count = count };
    return .event;
}
