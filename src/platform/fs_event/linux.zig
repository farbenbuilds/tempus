//! Linux inotify filesystem-event watcher over epoll or io_uring readiness.
//!
//! Each watcher owns one nonblocking inotify descriptor and borrows caller
//! storage for raw records, paths, and the event buffer until stop or close.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const types = @import("types.zig");

const linux = std.os.linux;
const EventFlags = types.EventFlags;
const Options = types.Options;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{
    .file = true,
    .directory = true,
    .recursive = false,
    .child_names = true,
};

pub const State = struct {
    fd: posix.Fd = .invalid,
    wd: i32 = -1,
    path: []const u8 = &.{},
    registration: contract.RegistrationId = .invalid,
    persistent: bool = false,
    watching: bool = false,
    read_loaded: bool = false,
    read_len: usize = 0,
    read_offset: usize = 0,
    pending_revoked: bool = false,
    revoked_delivered: bool = false,
};

const record_name_max: usize = 256;

pub fn min_buffer_len() usize {
    return @sizeOf(linux.inotify_event) + record_name_max;
}

pub fn validate_options(options: Options) errors.Error!void {
    if (options.recursive) return error.NotSupported;
}

pub fn validate_buffer(buffer: []const u8) errors.Error!void {
    if (buffer.len < min_buffer_len()) return error.BufferTooSmall;
}

fn close_internal(fd: linux.fd_t) void {
    std.debug.assert(fd >= 0);
    const rc = linux.close(fd);
    const errno = linux.errno(rc);
    std.debug.assert(errno == .SUCCESS or errno == .INTR);
}

fn cleanup_state(state: *State) void {
    const fd = state.fd;
    state.* = .{};
    if (fd.is_valid()) close_internal(fd.raw());
}

const watch_mask: u32 = @intCast(linux.IN.ATTRIB | linux.IN.CREATE | linux.IN.DELETE |
    linux.IN.MODIFY | linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF | linux.IN.CLOSE_WRITE);

pub fn prepare(
    state: *State,
    path: []const u8,
    options: Options,
    buffer: []u8,
) errors.Result {
    validate_options(options) catch |err| return .{ .failure = .{ .kind = err } };
    validate_buffer(buffer) catch |err| return .{ .failure = .{ .kind = err } };
    state.* = .{};

    var path_buf: [posix.max_path_len + 1]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&path_buf[0]);

    const init_flags: u32 = @intCast(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
    const raw_fd = linux.inotify_init1(init_flags);
    const fd_errno = linux.errno(raw_fd);
    if (fd_errno != .SUCCESS) return .{ .failure = posix.failure_from_errno(fd_errno) };
    const fd: linux.fd_t = @intCast(raw_fd);

    const raw_wd = linux.inotify_add_watch(fd, path_z, watch_mask);
    const wd_errno = linux.errno(raw_wd);
    if (wd_errno != .SUCCESS) {
        close_internal(fd);
        return .{ .failure = posix.failure_from_errno(wd_errno) };
    }
    const wd: i32 = @intCast(raw_wd);

    state.* = .{
        .fd = .{ .value = fd },
        .wd = wd,
        .path = path,
    };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn start(
    backend: anytype,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    _ = buffer;
    if (!state.fd.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    if (backend.poll_observer_fd_supported()) {
        const epoll_backend = backend.as_epoll() orelse return .{ .failure = .{ .kind = error.NotSupported } };
        var failure: ?errors.Failure = null;
        const id = epoll_backend.register_fd_failure(
            state.fd,
            .{ .readable = true },
            token,
            &failure,
        ) catch |err| {
            return .{ .failure = failure orelse errors.Failure{ .kind = err } };
        };
        state.registration = id;
        state.persistent = true;
        state.watching = true;
        return .{ .progress = .{ .amount = 0 } };
    }
    backend.watch_fd(state.fd, .{ .readable = true }, token) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    state.watching = true;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn discard(state: *State) void {
    cleanup_state(state);
}

fn begin_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    backend.cancel_token(token) catch |err| switch (err) {
        error.InvalidArgument => {
            cleanup_state(state);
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
            backend.unregister_fd(state.registration) catch |err| return err;
        }
        cleanup_state(state);
        return .stopped;
    }
    if (state.revoked_delivered or !state.watching or completed) {
        cleanup_state(state);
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
    return begin_cancel(backend, state, token);
}

pub fn finish_stop(
    backend: anytype,
    state: *State,
    token: u64,
) void {
    _ = backend;
    _ = token;
    cleanup_state(state);
}

pub fn rearm(
    backend: anytype,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    _ = buffer;
    if (!state.fd.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    if (state.revoked_delivered) return .{ .progress = .{ .amount = 0 } };
    if (state.persistent) return .{ .progress = .{ .amount = 0 } };
    backend.watch_fd(state.fd, .{ .readable = true }, token) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    state.watching = true;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn is_terminal(state: *const State) bool {
    return state.revoked_delivered;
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
    state.read_loaded = false;
    state.read_len = 0;
    state.read_offset = 0;
}

const mapped_mask: u32 = @intCast(linux.IN.ATTRIB | linux.IN.CREATE | linux.IN.DELETE |
    linux.IN.DELETE_SELF | linux.IN.MODIFY | linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.MOVE_SELF |
    linux.IN.Q_OVERFLOW);

fn map_mask(mask: u32) EventFlags {
    var flags: EventFlags = .{};
    if ((mask & linux.IN.CREATE) != 0) flags.create = true;
    if ((mask & (linux.IN.DELETE | linux.IN.DELETE_SELF)) != 0) flags.delete = true;
    if ((mask & (linux.IN.MODIFY | linux.IN.CLOSE_WRITE)) != 0) flags.modify = true;
    if ((mask & (linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.MOVE_SELF)) != 0) flags.rename = true;
    if ((mask & linux.IN.ATTRIB) != 0) flags.attrib = true;
    if ((mask & linux.IN.Q_OVERFLOW) != 0) flags.overflow = true;
    return flags;
}

const terminal_mask: u32 = @intCast(linux.IN.IGNORED | linux.IN.UNMOUNT);

fn emit_revoked(state: *State, event_out: *types.Event) types.NextOutcome {
    state.pending_revoked = false;
    state.revoked_delivered = true;
    event_out.* = .{
        .flags = .{ .revoked = true },
        .path = state.path,
    };
    return .event;
}

pub fn next_event(
    backend: anytype,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
    buffer: []u8,
    name_buffer: []u8,
    event_out: *types.Event,
) types.NextOutcome {
    _ = backend;
    _ = token;
    _ = pending_result_code;
    _ = pending_flags;
    _ = name_buffer;
    if (!state.fd.is_valid()) return .none;
    if (state.pending_revoked) return emit_revoked(state, event_out);
    if (state.revoked_delivered) return .none;
    if (!state.read_loaded) {
        state.read_loaded = true;
        const raw = linux.read(state.fd.raw(), buffer.ptr, buffer.len);
        const errno = linux.errno(raw);
        if (errno == .AGAIN) return .none;
        if (errno != .SUCCESS) return .{ .failure = posix.failure_from_errno(errno) };
        if (raw == 0) return .none;
        state.read_len = @intCast(raw);
        state.read_offset = 0;
    }
    while (state.read_offset < state.read_len) {
        const slice = buffer[state.read_offset..state.read_len];
        if (slice.len < @sizeOf(linux.inotify_event)) {
            return .{ .failure = .{ .kind = error.Os } };
        }
        const wd_bits = std.mem.readInt(u32, slice[0..4], .little);
        const wd: i32 = @bitCast(wd_bits);
        const mask = std.mem.readInt(u32, slice[4..8], .little);
        const name_len: usize = std.mem.readInt(u32, slice[12..16], .little);
        const record_len = @sizeOf(linux.inotify_event) + name_len;
        if (record_len > slice.len) return .{ .failure = .{ .kind = error.Os } };
        const name_field = slice[@sizeOf(linux.inotify_event)..record_len];
        const name_len_trimmed = std.mem.indexOfScalar(u8, name_field, 0) orelse name_field.len;
        const name = name_field[0..name_len_trimmed];
        state.read_offset += record_len;
        const terminal = (mask & terminal_mask) != 0;
        if (terminal) state.pending_revoked = true;
        const mapped_bits = mask & mapped_mask;
        if (mapped_bits == 0) {
            if (terminal) return emit_revoked(state, event_out);
            continue;
        }
        var flags = map_mask(mapped_bits);
        if ((mapped_bits & linux.IN.Q_OVERFLOW) != 0 or wd < 0) flags.overflow = true;
        event_out.* = .{
            .flags = flags,
            .path = if (name.len > 0) name else state.path,
        };
        return .event;
    }
    return .none;
}
