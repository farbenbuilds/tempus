//! Native process platform facade and compile-time target dispatch.
//!
//! Linux uses pidfd readiness with WNOHANG reap, kqueue targets use EVFILT_PROC
//! NOTE_EXIT, Windows uses CreateProcessW and a stoppable bounded wait, and
//! remaining POSIX targets use the bounded executor wait fallback. Deterministic
//! loop backends may provide `process_*` hooks on the loop backend type.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const types = @import("process/types.zig");

pub const State = types.State;
pub const NativeId = types.NativeId;
pub const ExitStatus = types.ExitStatus;
pub const StopOutcome = types.StopOutcome;
pub const WaitFlags = types.WaitFlags;
pub const max_argv = types.max_argv;
pub const max_executable_len = types.max_executable_len;
pub const max_argument_len = types.max_argument_len;

const is_windows = builtin.target.os.tag == .windows;
const is_linux = builtin.target.os.tag == .linux;
const is_kqueue: bool = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const is_posix: bool = switch (builtin.target.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos, .haiku => true,
    else => false,
};

const linux_native = if (is_linux) @import("process/linux.zig") else struct {};
const kqueue_native = if (is_kqueue) @import("process/kqueue.zig") else struct {};
const windows_native = if (is_windows) @import("process/windows.zig") else struct {};
const posix_native = if (is_posix and !is_linux and !is_kqueue) @import("process/posix.zig") else struct {};
const posix_shared = if (is_posix) @import("process/posix.zig") else struct {};

fn unsupported_result() errors.Result {
    return .{ .failure = .{ .kind = error.NotSupported } };
}

pub fn validate_backend(comptime Backend: type, backend: *Backend) errors.Error!void {
    if (comptime @hasDecl(Backend, "process_validate")) return backend.process_validate();
    if (comptime is_linux) return linux_native.validate_backend(backend);
    if (comptime is_kqueue) return kqueue_native.validate_backend(backend);
    if (comptime is_windows) return windows_native.validate_backend(backend);
    if (comptime is_posix) return;
    return error.NotSupported;
}

pub fn validate_spawn(
    executable: []const u8,
    argv: []const []const u8,
    scratch: []const u8,
) errors.Error!void {
    if (comptime is_linux) return posix_shared.validate_spawn(executable, argv, scratch);
    if (comptime is_kqueue) return posix_shared.validate_spawn(executable, argv, scratch);
    if (comptime is_windows) return windows_native.validate_spawn(executable, argv, scratch);
    if (comptime is_posix) return posix_native.validate_spawn(executable, argv, scratch);
    return error.NotSupported;
}

pub fn spawn(
    state: *State,
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Result {
    if (comptime is_linux) return linux_native.spawn(state, executable, argv, scratch);
    if (comptime is_kqueue) return kqueue_native.spawn(state, executable, argv, scratch);
    if (comptime is_windows) return windows_native.spawn(state, executable, argv, scratch);
    if (comptime is_posix) {
        state.* = .{};
        const result = posix_native.spawn_raw(state, executable, argv, scratch);
        switch (result) {
            .failure => return result,
            .progress => {
                state.worker_wait = true;
                return result;
            },
        }
    }
    return unsupported_result();
}

pub fn adopt(
    state: *State,
    id: NativeId,
    scratch: []u8,
) errors.Result {
    _ = scratch;
    if (comptime is_linux) return linux_native.adopt(state, id);
    if (comptime is_kqueue) return kqueue_native.adopt(state, id);
    if (comptime is_windows) return windows_native.adopt(state, id);
    if (comptime is_posix) {
        state.* = .{};
        const result = posix_native.adopt(state, id);
        switch (result) {
            .failure => return result,
            .progress => {
                state.worker_wait = true;
                return result;
            },
        }
    }
    return unsupported_result();
}

pub fn needs_worker_wait(state: *const State) bool {
    if (comptime is_linux) return linux_native.needs_worker_wait(state);
    if (comptime is_kqueue) return kqueue_native.needs_worker_wait(state);
    if (comptime is_windows) return windows_native.needs_worker_wait(state);
    if (comptime is_posix) return state.worker_wait or state.early_exit;
    return true;
}

pub fn arm(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_arm")) return backend.process_arm(state, token, ctx);
    if (comptime is_linux) return linux_native.arm(backend, state, token, ctx);
    if (comptime is_kqueue) return kqueue_native.arm(backend, state, token, ctx);
    if (comptime is_windows) return windows_native.arm(backend, state, token, ctx);
    if (comptime is_posix) return .{ .progress = .{ .amount = 0 } };
    return unsupported_result();
}

pub fn stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    completed: bool,
    ctx: ?*anyopaque,
) errors.Error!StopOutcome {
    if (comptime @hasDecl(Backend, "process_stop")) return backend.process_stop(state, token, completed, ctx);
    if (comptime is_linux) return linux_native.stop(backend, state, token, completed, ctx);
    if (comptime is_kqueue) return kqueue_native.stop(backend, state, token, completed, ctx);
    if (comptime is_windows) return windows_native.stop(backend, state, token, completed, ctx);
    if (comptime is_posix) return .stopped;
    return error.NotSupported;
}

pub fn retry_cancel(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    ctx: ?*anyopaque,
) errors.Error!StopOutcome {
    if (comptime @hasDecl(Backend, "process_retry_cancel")) return backend.process_retry_cancel(state, token, ctx);
    if (comptime is_linux) return linux_native.retry_cancel(backend, state, token, ctx);
    if (comptime is_kqueue) return kqueue_native.retry_cancel(backend, state, token, ctx);
    if (comptime is_windows) return windows_native.retry_cancel(backend, state, token, ctx);
    if (comptime is_posix) return .stopped;
    return error.NotSupported;
}

pub fn finish_stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    ctx: ?*anyopaque,
) void {
    if (comptime @hasDecl(Backend, "process_finish_stop")) return backend.process_finish_stop(state, token, ctx);
    if (comptime is_linux) return linux_native.finish_stop(backend, state, token, ctx);
    if (comptime is_kqueue) return kqueue_native.finish_stop(backend, state, token, ctx);
    if (comptime is_windows) return windows_native.finish_stop(backend, state, token, ctx);
}

pub fn reap(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    wait_result: ?errors.Result,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_reap")) return backend.process_reap(state, wait_result, ctx);
    if (comptime is_linux) return linux_native.reap(state, wait_result, ctx);
    if (comptime is_kqueue) return kqueue_native.reap(state, wait_result, ctx);
    if (comptime is_windows) return windows_native.reap(state, wait_result, ctx);
    if (comptime is_posix) return posix_native.reap_posix(state, wait_result);
    return unsupported_result();
}

pub fn relinquish(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    ctx: ?*anyopaque,
) void {
    if (comptime @hasDecl(Backend, "process_relinquish")) return backend.process_relinquish(state, ctx);
    if (comptime is_linux) return linux_native.relinquish(state);
    if (comptime is_kqueue) return kqueue_native.relinquish(state);
    if (comptime is_windows) return windows_native.relinquish(state);
    if (comptime is_posix) return posix_native.discard_posix(state);
    state.* = .{};
}

pub fn kill(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    signal: ?u32,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_kill")) return backend.process_kill(state, signal, ctx);
    if (comptime is_linux) return linux_native.kill(state, signal, ctx);
    if (comptime is_kqueue) return kqueue_native.kill(state, signal, ctx);
    if (comptime is_windows) return windows_native.kill(state, signal, ctx);
    if (comptime is_posix) return posix_native.kill_raw(state, signal);
    return unsupported_result();
}

pub fn terminate(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_terminate")) return backend.process_terminate(state, ctx);
    if (comptime is_linux) return linux_native.terminate(state, ctx);
    if (comptime is_kqueue) return kqueue_native.terminate(state, ctx);
    if (comptime is_windows) return windows_native.terminate(state, ctx);
    if (comptime is_posix) return posix_native.terminate_raw(state);
    return unsupported_result();
}

pub fn wait(
    comptime Backend: type,
    state: *State,
    flags: *const WaitFlags,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_wait")) return Backend.process_wait(state, flags, ctx);
    if (comptime is_linux) return linux_native.wait(state, flags, ctx);
    if (comptime is_kqueue) return kqueue_native.wait(state, flags, ctx);
    if (comptime is_windows) return windows_native.wait(state, flags, ctx);
    if (comptime is_posix) return posix_native.wait_worker(state, flags);
    return unsupported_result();
}

pub fn discard(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    ctx: ?*anyopaque,
) void {
    if (comptime @hasDecl(Backend, "process_discard")) return backend.process_discard(state, ctx);
    if (comptime is_linux) return linux_native.discard(state);
    if (comptime is_kqueue) return kqueue_native.discard(state);
    if (comptime is_windows) return windows_native.discard(state);
    if (comptime is_posix) return posix_native.discard_posix(state);
    state.* = .{};
}

pub fn event_result(
    comptime Backend: type,
    backend: *Backend,
    event: Backend.Event,
    ctx: ?*anyopaque,
) errors.Result {
    if (comptime @hasDecl(Backend, "process_event_result")) return backend.process_event_result(event, ctx);
    if (comptime @hasDecl(Backend, "event_result")) return backend.event_result(event);
    if (comptime @hasField(@TypeOf(event), "result_code")) {
        if (event.result_code >= 0) return .{ .progress = .{ .amount = 0 } };
        const magnitude: u32 = @intCast(-@as(i64, event.result_code));
        return .{ .failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = magnitude } } };
    }
    return .{ .progress = .{ .amount = 0 } };
}

pub fn decode_exit(
    comptime Backend: type,
    backend: *Backend,
    result: errors.Result,
    ctx: ?*anyopaque,
) ExitStatus {
    if (comptime @hasDecl(Backend, "process_decode_exit")) return backend.process_decode_exit(result, ctx);
    if (comptime is_linux) return linux_native.decode_exit(result);
    if (comptime is_kqueue) return kqueue_native.decode_exit(result);
    if (comptime is_windows) return windows_native.decode_exit(result);
    if (comptime is_posix) return posix_native.decode_exit(result);
    return .{};
}

/// Classification for kqueue exit-registration attach misses; raw POSIX ESRCH only.
pub fn is_registration_miss(failure_value: errors.Failure) bool {
    if (comptime is_kqueue) return kqueue_native.is_registration_miss(failure_value);
    return false;
}

/// Bounded WNOHANG cleanup when an exit-registration attach races child exit.
pub fn reap_registration_miss(state: *State) bool {
    if (comptime is_posix) return posix_shared.reap_registration_miss(state);
    return false;
}

/// Test-only pure guard for the exclusive child-reaping precondition.
pub fn sigchld_allows_exclusive_reap(default_handler: bool, nocldwait: bool) errors.Error!void {
    if (comptime is_posix) return posix_shared.sigchld_allows_exclusive_reap(default_handler, nocldwait);
    return;
}

comptime {
    std.debug.assert(@sizeOf(State) <= 128);
}
