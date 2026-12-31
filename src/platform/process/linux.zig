//! Linux process lifecycle using pidfd readiness plus WNOHANG reaping.
//!
//! pidfd_open runs on the spawn/adopt path after SIGCHLD preconditions are
//! validated so an immediately exited child stays a zombie until this handle
//! reaps it; pidfd readiness is registered with epoll persistently or io_uring
//! one-shot poll, and reaping is nonblocking WNOHANG in the completion phase.
//! Kernels or sandboxes without pidfd fall back to bounded executor waits.

const std = @import("std");
const errors = @import("../../core/error.zig");
const posix_native = @import("posix.zig");
const types = @import("types.zig");

const linux = std.os.linux;
const posix = @import("../posix.zig");

fn failure(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

fn failure_raw(errno: std.posix.E) errors.Failure {
    return posix.failure_from_errno(errno);
}

fn pidfd_fallback_available(errno: std.posix.E) bool {
    return errno == .NOSYS or errno == .PERM;
}

fn open_pidfd(state: *types.State) ?errors.Failure {
    if (state.pid <= 0) return .{ .kind = error.InvalidArgument };
    const raw = linux.pidfd_open(state.pid, 0);
    const errno = linux.errno(raw);
    if (errno == .SUCCESS) {
        state.fd = @intCast(raw);
        state.worker_wait = false;
        return null;
    }
    if (pidfd_fallback_available(errno)) {
        state.worker_wait = true;
        state.fd = -1;
        return null;
    }
    return failure_raw(errno);
}

pub fn validate_backend(_: anytype) errors.Error!void {
    return;
}

pub fn spawn(
    state: *types.State,
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Result {
    state.* = .{};
    const result = posix_native.spawn_raw(state, executable, argv, scratch);
    switch (result) {
        .failure => return result,
        .progress => {},
    }
    if (open_pidfd(state)) |value| {
        posix_native.abort_spawned_child(state);
        return .{ .failure = value };
    }
    return result;
}

pub fn adopt(state: *types.State, id: types.NativeId) errors.Result {
    state.* = .{};
    const result = posix_native.adopt(state, id);
    switch (result) {
        .failure => return result,
        .progress => {},
    }
    if (state.early_exit) return result;
    if (open_pidfd(state)) |value| {
        state.* = .{};
        return .{ .failure = value };
    }
    return result;
}

pub fn needs_worker_wait(state: *const types.State) bool {
    return state.worker_wait or state.early_exit;
}

pub fn arm(
    backend: anytype,
    state: *types.State,
    token: u64,
    _: ?*anyopaque,
) errors.Result {
    if (comptime !@hasDecl(@TypeOf(backend.*), "watch_fd")) {
        if (state.fd >= 0 or state.worker_wait) {
            // No native process readiness methods on this loop backend.
            return .{ .progress = .{ .amount = 0 } };
        }
        return .{ .failure = failure(error.NotSupported) };
    }
    if (state.worker_wait or state.early_exit or state.fd < 0) return .{ .progress = .{ .amount = 0 } };
    const fd: posix.Fd = .{ .value = state.fd };
    if (comptime @hasDecl(@TypeOf(backend.*), "poll_observer_fd_supported")) {
        if (backend.poll_observer_fd_supported()) {
            const epoll_backend = backend.as_epoll() orelse {
                return .{ .failure = failure(error.NotSupported) };
            };
            var pending: ?errors.Failure = null;
            const id = epoll_backend.register_fd_failure(
                fd,
                .{ .readable = true },
                token,
                &pending,
            ) catch |err| {
                return .{ .failure = pending orelse failure(err) };
            };
            state.registration = id;
            state.persistent = true;
            state.watching = true;
            state.token = token;
            return .{ .progress = .{ .amount = 0 } };
        }
    }
    backend.watch_fd(fd, .{ .readable = true }, token) catch |err| {
        return .{ .failure = failure(err) };
    };
    state.persistent = false;
    state.watching = true;
    state.token = token;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn stop(
    backend: anytype,
    state: *types.State,
    token: u64,
    completed: bool,
    _: ?*anyopaque,
) errors.Error!types.StopOutcome {
    if (comptime !@hasDecl(@TypeOf(backend.*), "unregister_fd")) {
        posix_native.close_pidfd_quiet(state);
        state.watching = false;
        state.token = 0;
        return .stopped;
    }
    if (state.early_exit or state.worker_wait or state.fd < 0) {
        posix_native.close_pidfd_quiet(state);
        state.watching = false;
        state.token = 0;
        return .stopped;
    }
    if (state.persistent) {
        if (state.registration.is_valid()) {
            backend.unregister_fd(state.registration) catch |err| return err;
            state.registration = .invalid;
        }
        posix_native.close_pidfd_quiet(state);
        state.persistent = false;
        state.watching = false;
        state.token = 0;
        return .stopped;
    }
    if (!state.watching or completed or token == 0) {
        posix_native.close_pidfd_quiet(state);
        state.watching = false;
        state.token = 0;
        return .stopped;
    }
    return begin_cancel(backend, state, token);
}

fn begin_cancel(backend: anytype, state: *types.State, token: u64) errors.Error!types.StopOutcome {
    if (comptime !@hasDecl(@TypeOf(backend.*), "cancel_token")) {
        posix_native.close_pidfd_quiet(state);
        state.watching = false;
        state.token = 0;
        return .stopped;
    }
    backend.cancel_token(token) catch |err| switch (err) {
        error.InvalidArgument => {
            posix_native.close_pidfd_quiet(state);
            state.watching = false;
            state.token = 0;
            return .stopped;
        },
        error.Busy => return .cancelling,
        error.QueueFull => return .cancel_retry,
        else => return err,
    };
    state.watching = false;
    return .cancelling;
}

pub fn retry_cancel(
    backend: anytype,
    state: *types.State,
    token: u64,
    _: ?*anyopaque,
) errors.Error!types.StopOutcome {
    if (state.fd < 0 or state.worker_wait or state.early_exit) return .stopped;
    return begin_cancel(backend, state, token);
}

pub fn finish_stop(
    _: anytype,
    state: *types.State,
    _: u64,
    _: ?*anyopaque,
) void {
    posix_native.close_pidfd_quiet(state);
    state.watching = false;
    state.token = 0;
    state.registration = .invalid;
    state.persistent = false;
}

pub fn reap(state: *types.State, wait_result: ?errors.Result, _: ?*anyopaque) errors.Result {
    return posix_native.reap_posix(state, wait_result);
}

pub fn kill(state: *types.State, signal: ?u32, _: ?*anyopaque) errors.Result {
    if (state.reaped or state.early_exit) {
        return .{ .failure = failure(error.InvalidArgument) };
    }
    const raw_signal: u32 = signal orelse @as(u32, @intCast(@backingInt(std.c.SIG.KILL)));
    if (raw_signal == 0 or raw_signal > 64) return .{ .failure = failure(error.InvalidArgument) };
    if (state.fd >= 0) {
        const SignalInt = @TypeOf(@backingInt(linux.SIG.KILL));
        const sig = std.enums.fromInt(linux.SIG, @as(SignalInt, @intCast(raw_signal))) orelse {
            return .{ .failure = failure(error.InvalidArgument) };
        };
        const rc = linux.pidfd_send_signal(state.fd, sig, null, 0);
        const errno = linux.errno(rc);
        if (errno == .SUCCESS) return .{ .progress = .{ .amount = 0 } };
        if (errno == .NOSYS) {
            // Fall through to guarded pid signal only while this child is unreaped.
        } else if (errno == .SRCH) {
            return .{ .failure = .{
                .kind = error.NotFound,
                .os = .{ .domain = .posix, .value = @intCast(@backingInt(errno)) },
            } };
        } else {
            return .{ .failure = failure_raw(errno) };
        }
    }
    if (state.worker_wait and state.pid > 0 and !state.reaped) {
        return posix_native.kill_raw(state, signal);
    }
    return .{ .failure = failure(error.InvalidArgument) };
}

pub fn terminate(state: *types.State, ctx: ?*anyopaque) errors.Result {
    return kill(state, null, ctx);
}

pub fn wait(
    state: *types.State,
    flags: *const types.WaitFlags,
    _: ?*anyopaque,
) errors.Result {
    return posix_native.wait_worker(state, flags);
}

pub fn discard(state: *types.State) void {
    posix_native.discard_posix(state);
}

pub fn relinquish(state: *types.State) void {
    posix_native.close_pidfd_quiet(state);
    state.* = .{};
}

pub fn decode_exit(result: errors.Result) types.ExitStatus {
    return posix_native.decode_exit(result);
}
