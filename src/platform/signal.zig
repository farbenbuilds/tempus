//! Native signal-watcher platform facade and compile-time dispatch.
//!
//! Real targets use Linux signalfd, kqueue EVFILT.SIGNAL, or the Windows
//! console handler registry. Loop backends or deterministic seams declaring
//! `signal_*` hooks are dispatched before native selection.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const types = @import("signal/types.zig");

pub const Kind = types.Kind;
pub const Scope = types.Scope;
pub const Plan = types.Plan;
pub const Options = types.Options;
pub const Event = types.Event;
pub const Capabilities = types.Capabilities;
pub const StopOutcome = types.StopOutcome;
pub const NextOutcome = types.NextOutcome;
pub const WakeFn = *const fn (?*anyopaque) void;

const is_linux = builtin.target.os.tag == .linux;
const is_windows = builtin.target.os.tag == .windows;
const is_kqueue: bool = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const linux_native = if (is_linux) @import("signal/linux.zig") else struct {};
const kqueue_native = if (is_kqueue) @import("signal/kqueue.zig") else struct {};
const windows_native = if (is_windows) @import("signal/windows.zig") else struct {};
const fallback_linux = if (is_linux) @import("signal/fallback.zig") else struct {};
pub const linux_owner = if (is_linux) @import("signal/linux_owner.zig") else struct {};

const facade = @This();

pub const State = if (is_linux)
    linux_native.State
else if (is_kqueue)
    kqueue_native.State
else if (is_windows)
    windows_native.State
else
    struct {};

pub fn capabilities() Capabilities {
    if (comptime is_linux) return linux_native.capabilities;
    if (comptime is_kqueue) return kqueue_native.capabilities;
    if (comptime is_windows) return windows_native.capabilities;
    return .{};
}

pub fn executor_fallback_supported() bool {
    return is_linux;
}

pub fn effective_scope(options: Options) Scope {
    if (options.scope != .auto) return options.scope;
    return if (is_linux) .thread else .process;
}

pub fn resolve_plan(kind: Kind, options: Options) errors.Error!Plan {
    const scope = effective_scope(options);
    if (comptime is_linux) {
        switch (options.plan) {
            .executor => {
                if (scope != .process) return error.NotSupported;
                _ = try fallback_linux.validate_kind(kind);
                try fallback_linux.require_process_blocked(kind);
                return .executor;
            },
            .native => {
                if (scope == .process) {
                    _ = try fallback_linux.validate_kind(kind);
                    try fallback_linux.require_process_blocked(kind);
                }
                return .native;
            },
            .auto => {
                if (scope == .process) {
                    _ = try fallback_linux.validate_kind(kind);
                    try fallback_linux.require_process_blocked(kind);
                    if (!fallback_linux.signalfd_available(kind)) return .executor;
                }
                return .native;
            },
        }
    }
    if (options.scope == .thread) return error.NotSupported;
    if (options.plan == .executor) return error.NotSupported;
    return .native;
}

pub fn fallback_claim(kind: Kind) errors.Error!void {
    if (comptime is_linux) return linux_owner.claim(kind);
    return error.NotSupported;
}

pub fn fallback_release(kind: Kind) void {
    if (comptime is_linux) linux_owner.release(kind);
}

pub fn fallback_drain(kind: Kind) void {
    if (comptime is_linux) fallback_linux.drain_pending(kind);
}

pub const FallbackWait = union(enum) {
    signal,
    timeout,
    failure: errors.Failure,
};

pub fn fallback_wait_slice_ns() u64 {
    if (comptime is_linux) return fallback_linux.wait_slice_ns;
    return 0;
}

pub fn fallback_wait(kind: Kind, timeout_ns: u64) FallbackWait {
    if (comptime is_linux) {
        return switch (fallback_linux.wait_once(kind, timeout_ns)) {
            .signal => .signal,
            .timeout => .timeout,
            .failure => |failure| .{ .failure = failure },
        };
    }
    return .{ .failure = .{ .kind = error.NotSupported } };
}

fn native_supported(comptime Backend: type) bool {
    if (comptime is_linux) return @hasDecl(Backend, "as_epoll") and @hasDecl(Backend, "watch_fd");
    if (comptime is_kqueue) return @hasField(Backend, "kq_fd");
    if (comptime is_windows) return @hasField(Backend, "port");
    return false;
}

fn hooks_present(comptime Backend: type) bool {
    return @hasDecl(Backend, "signal_start");
}

fn fail(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

pub fn validate(comptime Backend: type, backend: *Backend, kind: Kind) errors.Error!void {
    if (comptime hooks_present(Backend)) return backend.signal_validate(kind);
    if (comptime is_linux and native_supported(Backend)) return linux_native.validate(kind);
    if (comptime is_kqueue and native_supported(Backend)) return kqueue_native.validate(kind);
    if (comptime is_windows and native_supported(Backend)) return windows_native.validate(kind);
    return error.NotSupported;
}

pub fn start(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    kind: Kind,
) errors.Result {
    if (comptime hooks_present(Backend)) return backend.signal_start(state, token, kind);
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.start(backend, state, token, kind);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.start(backend, state, token, kind);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.start(backend, state, token, kind);
    }
    return fail(error.NotSupported);
}

pub fn stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    if (comptime hooks_present(Backend)) return backend.signal_stop(state, token, completed);
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.stop(backend, state, token, completed);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.stop(backend, state, token, completed);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.stop(backend, state, token, completed);
    }
    return error.NotSupported;
}

pub fn retry_cancel(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    if (comptime hooks_present(Backend)) return backend.signal_retry_cancel(state, token);
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.retry_cancel(backend, state, token);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.retry_cancel(backend, state, token);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.retry_cancel(backend, state, token);
    }
    return error.NotSupported;
}

pub fn finish_stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
) void {
    if (comptime hooks_present(Backend)) {
        backend.signal_finish_stop(state, token);
    } else if (comptime is_linux and native_supported(Backend)) {
        linux_native.finish_stop(backend, state, token);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        kqueue_native.finish_stop(backend, state, token);
    } else if (comptime is_windows and native_supported(Backend)) {
        windows_native.finish_stop(backend, state, token);
    }
}

pub fn discard(comptime Backend: type, state: *State) void {
    if (comptime hooks_present(Backend)) {
        if (@hasDecl(Backend, "signal_discard")) Backend.signal_discard(state);
    } else if (comptime is_linux and native_supported(Backend)) {
        linux_native.discard(state);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        kqueue_native.discard(state);
    } else if (comptime is_windows and native_supported(Backend)) {
        windows_native.discard(state);
    }
}

pub fn rearm(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
) errors.Result {
    if (comptime hooks_present(Backend)) return backend.signal_rearm(state, token);
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.rearm(backend, state, token);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.rearm(backend, state, token);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.rearm(backend, state, token);
    }
    return fail(error.NotSupported);
}

pub fn collect_pending(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
) ?u32 {
    if (comptime hooks_present(Backend)) {
        if (@hasDecl(Backend, "signal_collect_pending")) return backend.signal_collect_pending(state);
        return null;
    }
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.collect_pending(backend, state);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.collect_pending(backend, state);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.collect_pending(backend, state);
    }
    return null;
}

pub fn begin_delivery(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
) void {
    if (comptime hooks_present(Backend)) {
        backend.signal_begin_delivery(state, token, pending_result_code, pending_flags);
    } else if (comptime is_linux and native_supported(Backend)) {
        linux_native.begin_delivery(backend, state, token, pending_result_code, pending_flags);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        kqueue_native.begin_delivery(backend, state, token, pending_result_code, pending_flags);
    } else if (comptime is_windows and native_supported(Backend)) {
        windows_native.begin_delivery(backend, state, token, pending_result_code, pending_flags);
    }
}

pub fn next_event(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
    event_out: *Event,
) NextOutcome {
    if (comptime hooks_present(Backend)) {
        return backend.signal_next(state, token, pending_result_code, pending_flags, event_out);
    }
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            event_out,
        );
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            event_out,
        );
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            event_out,
        );
    }
    return .{ .failure = .{ .kind = error.NotSupported } };
}

/// Invokes the Windows handler body directly without raising a console event.
pub fn test_deliver_console(kind: Kind) bool {
    if (comptime is_windows) return windows_native.test_deliver(kind);
    return false;
}

/// Default signal backend adapter over the loop backend and native facade.
pub fn NativeBackend(comptime Loop: type) type {
    return struct {
        pub fn validate(loop: *Loop, kind: Kind) errors.Error!void {
            return facade.validate(@TypeOf(loop.backend), &loop.backend, kind);
        }

        pub fn start(loop: *Loop, state: *State, token: u64, kind: Kind) errors.Result {
            return facade.start(@TypeOf(loop.backend), &loop.backend, state, token, kind);
        }

        pub fn stop(
            loop: *Loop,
            state: *State,
            token: u64,
            completed: bool,
        ) errors.Error!StopOutcome {
            return facade.stop(@TypeOf(loop.backend), &loop.backend, state, token, completed);
        }

        pub fn retry_cancel(
            loop: *Loop,
            state: *State,
            token: u64,
        ) errors.Error!StopOutcome {
            return facade.retry_cancel(@TypeOf(loop.backend), &loop.backend, state, token);
        }

        pub fn finish_stop(loop: *Loop, state: *State, token: u64) void {
            facade.finish_stop(@TypeOf(loop.backend), &loop.backend, state, token);
        }

        pub fn discard(loop: *Loop, state: *State) void {
            facade.discard(@TypeOf(loop.backend), state);
        }

        pub fn rearm(loop: *Loop, state: *State, token: u64) errors.Result {
            return facade.rearm(@TypeOf(loop.backend), &loop.backend, state, token);
        }

        pub fn collect_pending(loop: *Loop, state: *State) ?u32 {
            return facade.collect_pending(@TypeOf(loop.backend), &loop.backend, state);
        }

        pub fn begin_delivery(
            loop: *Loop,
            state: *State,
            token: u64,
            pending_result_code: i32,
            pending_flags: u16,
        ) void {
            facade.begin_delivery(
                @TypeOf(loop.backend),
                &loop.backend,
                state,
                token,
                pending_result_code,
                pending_flags,
            );
        }

        pub fn next_event(
            loop: *Loop,
            state: *State,
            token: u64,
            pending_result_code: i32,
            pending_flags: u16,
            event_out: *Event,
        ) NextOutcome {
            return facade.next_event(
                @TypeOf(loop.backend),
                &loop.backend,
                state,
                token,
                pending_result_code,
                pending_flags,
                event_out,
            );
        }
    };
}

comptime {
    std.debug.assert(@sizeOf(Event) > 0);
}
