//! Native filesystem-event platform facade and compile-time dispatch.
//!
//! Real backends use the selected target watcher; deterministic test backends
//! provide `fs_event_*` hooks and are dispatched before native selection.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const types = @import("fs_event/types.zig");

pub const EventFlags = types.EventFlags;
pub const Options = types.Options;
pub const Capabilities = types.Capabilities;
pub const Event = types.Event;
pub const StopOutcome = types.StopOutcome;
pub const NextOutcome = types.NextOutcome;
pub const max_name_len = types.max_name_len;

const is_linux = builtin.target.os.tag == .linux;
const is_windows = builtin.target.os.tag == .windows;
const is_kqueue: bool = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const linux_native = if (is_linux) @import("fs_event/linux.zig") else struct {};
const kqueue_native = if (is_kqueue) @import("fs_event/kqueue.zig") else struct {};
const windows_native = if (is_windows) @import("fs_event/windows.zig") else struct {};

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

pub fn min_buffer_len() usize {
    if (comptime is_linux) return linux_native.min_buffer_len();
    if (comptime is_kqueue) return kqueue_native.min_buffer_len();
    if (comptime is_windows) return windows_native.min_buffer_len();
    return 1;
}

pub fn validate_path(path: []const u8) errors.Error!void {
    return types.validate_path(path);
}

pub fn validate_options(options: Options) errors.Error!void {
    if (options.recursive and !capabilities().recursive) return error.NotSupported;
}

pub fn validate_buffer(buffer: []const u8) errors.Error!void {
    if (buffer.len < min_buffer_len()) return error.BufferTooSmall;
}

fn native_supported(comptime Backend: type) bool {
    if (comptime is_linux) return @hasDecl(Backend, "as_epoll");
    if (comptime is_kqueue) return @hasField(Backend, "kq_fd");
    if (comptime is_windows) return @hasField(Backend, "port");
    return false;
}

fn fail(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

/// Rejects an unsupported backend before a watcher is accepted.
pub fn validate_backend(comptime Backend: type, backend: *Backend) errors.Error!void {
    if (comptime @hasDecl(Backend, "fs_event_validate")) return backend.fs_event_validate();
    if (comptime native_supported(Backend)) return;
    return error.NotSupported;
}

/// Applies backend-specific buffer rules before submission.
pub fn validate_buffer_for(comptime Backend: type, buffer: []const u8) errors.Error!void {
    if (comptime @hasDecl(Backend, "fs_event_start")) return validate_buffer(buffer);
    if (comptime is_linux and native_supported(Backend)) return linux_native.validate_buffer(buffer);
    if (comptime is_kqueue and native_supported(Backend)) return kqueue_native.validate_buffer(buffer);
    if (comptime is_windows and native_supported(Backend)) return windows_native.validate_buffer(buffer);
    return error.NotSupported;
}

/// Worker-side path preparation; touches only caller-owned watcher state.
pub fn prepare(
    comptime Backend: type,
    state: *State,
    path: []const u8,
    options: Options,
    buffer: []u8,
) errors.Result {
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.prepare(state, path, options, buffer);
    }
    if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.prepare(state, path, options, buffer);
    }
    if (comptime is_windows and native_supported(Backend)) {
        return windows_native.prepare(state, path, options, buffer);
    }
    if (comptime @hasDecl(Backend, "fs_event_start")) {
        return .{ .progress = .{ .amount = 0 } };
    }
    return fail(error.NotSupported);
}

/// Loop-side registration after path preparation.
pub fn start(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    if (comptime @hasDecl(Backend, "fs_event_start")) {
        return backend.fs_event_start(state, token, buffer);
    } else if (comptime is_linux and native_supported(Backend)) {
        return linux_native.start(backend, state, token, buffer);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.start(backend, state, token, buffer);
    } else if (comptime is_windows and native_supported(Backend)) {
        return windows_native.start(backend, state, token, buffer);
    } else {
        return fail(error.NotSupported);
    }
}

/// Releases worker-prepared resources when registration never completes.
pub fn discard(comptime Backend: type, state: *State) void {
    if (comptime is_linux and native_supported(Backend)) {
        linux_native.discard(state);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        kqueue_native.discard(state);
    } else if (comptime is_windows and native_supported(Backend)) {
        windows_native.discard(state);
    }
}

/// Reports a terminal native event such as Linux inotify auto-removal.
pub fn is_terminal(comptime Backend: type, state: *const State) bool {
    if (comptime is_linux and native_supported(Backend)) {
        return linux_native.is_terminal(state);
    }
    return false;
}

pub fn stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    if (comptime @hasDecl(Backend, "fs_event_stop")) {
        return backend.fs_event_stop(state, token, completed);
    } else if (comptime is_linux and native_supported(Backend)) {
        return linux_native.stop(backend, state, token, completed);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.stop(backend, state, token, completed);
    } else if (comptime is_windows and native_supported(Backend)) {
        return windows_native.stop(backend, state, token, completed);
    } else {
        return error.NotSupported;
    }
}

pub fn retry_cancel(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    if (comptime @hasDecl(Backend, "fs_event_retry_cancel")) {
        return backend.fs_event_retry_cancel(state, token);
    } else if (comptime is_linux and native_supported(Backend)) {
        return linux_native.retry_cancel(backend, state, token);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.retry_cancel(backend, state, token);
    } else if (comptime is_windows and native_supported(Backend)) {
        return windows_native.retry_cancel(backend, state, token);
    } else {
        return error.NotSupported;
    }
}

pub fn finish_stop(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
) void {
    if (comptime @hasDecl(Backend, "fs_event_finish_stop")) {
        backend.fs_event_finish_stop(state, token);
    } else if (comptime is_linux and native_supported(Backend)) {
        linux_native.finish_stop(backend, state, token);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        kqueue_native.finish_stop(backend, state, token);
    } else if (comptime is_windows and native_supported(Backend)) {
        windows_native.finish_stop(backend, state, token);
    }
}

pub fn rearm(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    if (comptime @hasDecl(Backend, "fs_event_rearm")) {
        return backend.fs_event_rearm(state, token, buffer);
    } else if (comptime is_linux and native_supported(Backend)) {
        return linux_native.rearm(backend, state, token, buffer);
    } else if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.rearm(backend, state, token, buffer);
    } else if (comptime is_windows and native_supported(Backend)) {
        return windows_native.rearm(backend, state, token, buffer);
    } else {
        return fail(error.NotSupported);
    }
}

pub fn begin_delivery(
    comptime Backend: type,
    backend: *Backend,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
) void {
    if (comptime @hasDecl(Backend, "fs_event_begin_delivery")) {
        backend.fs_event_begin_delivery(state, token, pending_result_code, pending_flags);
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
    buffer: []u8,
    name_buffer: []u8,
    event_out: *Event,
) NextOutcome {
    if (comptime @hasDecl(Backend, "fs_event_next")) {
        return backend.fs_event_next(
            state,
            token,
            pending_result_code,
            pending_flags,
            buffer,
            name_buffer,
            event_out,
        );
    } else if (comptime is_linux and native_supported(Backend)) {
        return linux_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            buffer,
            name_buffer,
            event_out,
        );
    } else if (comptime is_kqueue and native_supported(Backend)) {
        return kqueue_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            buffer,
            name_buffer,
            event_out,
        );
    } else if (comptime is_windows and native_supported(Backend)) {
        return windows_native.next_event(
            backend,
            state,
            token,
            pending_result_code,
            pending_flags,
            buffer,
            name_buffer,
            event_out,
        );
    } else {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }
}

comptime {
    std.debug.assert(@sizeOf(Event) > 0);
}
