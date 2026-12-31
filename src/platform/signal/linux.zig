//! Linux signalfd signal watcher over epoll or io_uring readiness.
//!
//! Each watcher owns one nonblocking signalfd. In the default thread scope it
//! blocks only its watched signal on the loop thread while armed, restores that
//! single bit on teardown, and never touches unrelated mask bits including
//! SIGPIPE; senders must target the loop thread (tgkill) for that scope. In the
//! opt-in process scope the caller must block the watched signal in every
//! thread before start and keep senders quiesced across start and teardown;
//! this module then never changes any mask. Watcher-generated pending signals
//! are drained on stop, close, and setup rollback because pre-existing pending
//! signals are rejected before acceptance. One process-wide ownership registry
//! rejects duplicate native or executor watchers for the same signal.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const fallback = @import("fallback.zig");
const linux_owner = @import("linux_owner.zig");
const types = @import("types.zig");

const linux = std.os.linux;
const Kind = types.Kind;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{ .native = true, .fallback = true };

pub const State = struct {
    fd: posix.Fd = .invalid,
    kind: Kind = .interrupt,
    sig: linux.SIG = .INT,
    added_block: bool = false,
    claimed: bool = false,
    registration: contract.RegistrationId = .invalid,
    persistent: bool = false,
    watching: bool = false,
};

const max_drain_records: usize = 64;

fn native_signal(kind: Kind) errors.Error!linux.SIG {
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
    _ = try native_signal(kind);
}

fn apply_mask(
    how: u32,
    set: ?*const linux.sigset_t,
    old: ?*linux.sigset_t,
) ?errors.Failure {
    const rc = linux.sigprocmask(how, set, old);
    const errno = linux.errno(rc);
    if (errno == .SUCCESS) return null;
    return posix.failure_from_errno(errno);
}

fn release_thread_block(sig: linux.SIG) ?errors.Failure {
    var current = linux.sigemptyset();
    if (apply_mask(linux.SIG.BLOCK, null, &current)) |failure| return failure;
    if (!linux.sigismember(&current, sig)) return null;
    linux.sigdelset(&current, sig);
    return apply_mask(linux.SIG.SETMASK, &current, null);
}

fn close_internal(fd: linux.fd_t) void {
    std.debug.assert(fd >= 0);
    const rc = linux.close(fd);
    const errno = linux.errno(rc);
    std.debug.assert(errno == .SUCCESS or errno == .INTR);
}

fn drain_pending(fd: posix.Fd) void {
    var records: usize = 0;
    while (records < max_drain_records) : (records += 1) {
        var info: linux.signalfd_siginfo = undefined;
        const bytes: [*]u8 = @ptrCast(&info);
        const raw = linux.read(fd.raw(), bytes, @sizeOf(linux.signalfd_siginfo));
        const errno = linux.errno(raw);
        if (errno == .INTR) continue;
        if (errno == .SUCCESS and raw == @sizeOf(linux.signalfd_siginfo)) continue;
        if (errno == .SUCCESS or errno == .AGAIN) return;
        if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
            if (errno == .WOULDBLOCK) return;
        }
        return;
    }
}

fn is_pending(sig: linux.SIG) ?bool {
    var pending = linux.sigemptyset();
    const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) return null;
    return linux.sigismember(&pending, sig);
}

fn rollback_fd(fd: posix.Fd, added_block: bool, sig: linux.SIG, kind: Kind) void {
    // Pre-existing pending signals were rejected before admission; any pending
    // signal now was generated during setup and is drained with senders quiesced.
    if (fd.is_valid()) {
        drain_pending(fd);
        close_internal(fd.raw());
    }
    linux_owner.release(kind);
    if (added_block) {
        fallback.consume_pending(sig);
        // Best-effort setup rollback: the original failure takes precedence.
        _ = release_thread_block(sig);
    }
}

pub fn cleanup_state(state: *State) errors.Error!void {
    const fd = state.fd;
    const added_block = state.added_block;
    const claimed = state.claimed;
    const sig = state.sig;
    const kind = state.kind;
    state.* = .{};
    if (fd.is_valid()) {
        // Pre-existing pending signals are rejected before admission, so any
        // remaining pending signal was generated while this watcher was armed.
        drain_pending(fd);
        close_internal(fd.raw());
    }
    if (claimed) linux_owner.release(kind);
    if (!added_block) return;
    if (release_thread_block(sig)) |failure| return failure.kind;
}

pub fn discard(state: *State) void {
    cleanup_state(state) catch {
        // Best-effort teardown: state is invalidated and the descriptor is closed.
    };
}

fn block_signal(sig: linux.SIG, added_block: *bool) ?errors.Failure {
    var current = linux.sigemptyset();
    if (apply_mask(linux.SIG.BLOCK, null, &current)) |failure| return failure;
    if (linux.sigismember(&current, sig)) {
        added_block.* = false;
        return null;
    }
    var block = linux.sigemptyset();
    linux.sigaddset(&block, sig);
    if (apply_mask(linux.SIG.BLOCK, &block, null)) |failure| return failure;
    added_block.* = true;
    return null;
}

pub fn start(
    backend: anytype,
    state: *State,
    token: u64,
    kind: Kind,
) errors.Result {
    const sig = native_signal(kind) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    state.* = .{};
    linux_owner.claim(kind) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    state.claimed = true;
    state.kind = kind;
    var added_block = false;
    if (block_signal(sig, &added_block)) |failure| {
        linux_owner.release(kind);
        state.* = .{};
        return .{ .failure = failure };
    }
    if (!added_block) {
        const pending = is_pending(sig) orelse {
            linux_owner.release(kind);
            state.* = .{};
            return .{ .failure = .{ .kind = error.Os } };
        };
        if (pending) {
            // A pre-existing pending signal belongs to the caller; reject
            // instead of consuming or delivering it as a new watcher event.
            linux_owner.release(kind);
            state.* = .{};
            return .{ .failure = .{ .kind = error.AlreadyExists } };
        }
    }

    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    const flags: u32 = @intCast(linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
    const raw_fd = linux.signalfd(-1, &mask, flags);
    const fd_errno = linux.errno(raw_fd);
    if (fd_errno != .SUCCESS) {
        if (added_block) {
            fallback.consume_pending(sig);
            _ = release_thread_block(sig);
        }
        linux_owner.release(kind);
        state.* = .{};
        return .{ .failure = posix.failure_from_errno(fd_errno) };
    }
    const fd: linux.fd_t = @intCast(raw_fd);
    state.fd = .{ .value = fd };
    state.kind = kind;
    state.sig = sig;
    state.added_block = added_block;

    if (backend.poll_observer_fd_supported()) {
        const epoll_backend = backend.as_epoll() orelse {
            rollback_fd(state.fd, added_block, sig, kind);
            state.* = .{};
            return .{ .failure = .{ .kind = error.NotSupported } };
        };
        var failure: ?errors.Failure = null;
        const id = epoll_backend.register_fd_failure(
            state.fd,
            .{ .readable = true },
            token,
            &failure,
        ) catch |err| {
            rollback_fd(state.fd, added_block, sig, kind);
            state.* = .{};
            return .{ .failure = failure orelse errors.Failure{ .kind = err } };
        };
        state.registration = id;
        state.persistent = true;
        state.watching = true;
        return .{ .progress = .{ .amount = 0 } };
    }
    backend.watch_fd(state.fd, .{ .readable = true }, token) catch |err| {
        rollback_fd(state.fd, added_block, sig, kind);
        state.* = .{};
        return .{ .failure = .{ .kind = err } };
    };
    state.watching = true;
    return .{ .progress = .{ .amount = 0 } };
}

fn begin_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    backend.cancel_token(token) catch |err| switch (err) {
        error.InvalidArgument => {
            try cleanup_state(state);
            return .stopped;
        },
        error.Busy => return .cancelling,
        error.QueueFull => return .cancel_retry,
        else => return err,
    };
    state.watching = false;
    return .cancelling;
}

pub fn stop(
    backend: anytype,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    if (!state.fd.is_valid()) return .stopped;
    if (state.persistent) {
        if (state.registration.is_valid()) {
            try backend.unregister_fd(state.registration);
        }
        try cleanup_state(state);
        return .stopped;
    }
    if (!state.watching or completed) {
        try cleanup_state(state);
        return .stopped;
    }
    return begin_cancel(backend, state, token);
}

pub fn retry_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    if (!state.fd.is_valid()) return .stopped;
    if (state.persistent) {
        if (state.registration.is_valid()) {
            try backend.unregister_fd(state.registration);
        }
        try cleanup_state(state);
        return .stopped;
    }
    if (!state.watching) {
        try cleanup_state(state);
        return .stopped;
    }
    return begin_cancel(backend, state, token);
}

pub fn finish_stop(
    backend: anytype,
    state: *State,
    token: u64,
) void {
    _ = backend;
    _ = token;
    cleanup_state(state) catch {
        // Best-effort cancellation teardown: state is invalidated and closed.
    };
}

pub fn rearm(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Result {
    if (!state.fd.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    if (state.persistent) return .{ .progress = .{ .amount = 0 } };
    // A one-shot readiness completion consumes the previous arming; only a
    // successful watch_fd submission leaves the watcher armed again.
    state.watching = false;
    backend.watch_fd(state.fd, .{ .readable = true }, token) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    state.watching = true;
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
    if (!state.persistent) state.watching = false;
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
    if (!state.fd.is_valid()) return .none;
    if (pending_result_code < 0) {
        const code: u32 = @intCast(-@as(i64, pending_result_code));
        const raw: errors.RawOsCode = .{ .domain = .posix, .value = code };
        return .{ .failure = .{ .kind = posix.map_posix_raw(raw), .os = raw } };
    }
    var record_count: usize = 0;
    while (record_count < max_drain_records) : (record_count += 1) {
        var info: linux.signalfd_siginfo = undefined;
        const bytes: [*]u8 = @ptrCast(&info);
        const raw = linux.read(state.fd.raw(), bytes, @sizeOf(linux.signalfd_siginfo));
        const errno = linux.errno(raw);
        if (errno == .INTR) continue;
        if (errno == .AGAIN) return .none;
        if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
            if (errno == .WOULDBLOCK) return .none;
        }
        if (errno != .SUCCESS) return .{ .failure = posix.failure_from_errno(errno) };
        if (raw != @sizeOf(linux.signalfd_siginfo)) return .{ .failure = .{ .kind = error.Os } };
        if (info.signo != @as(u32, @intCast(@backingInt(state.sig)))) {
            return .{ .failure = .{ .kind = error.Os } };
        }
        event_out.* = .{ .kind = state.kind, .count = 1 };
        return .event;
    }
    return .none;
}
