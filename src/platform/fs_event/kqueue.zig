//! BSD and macOS kqueue vnode filesystem-event watcher.
//!
//! Each watcher owns one opened vnode descriptor registered directly with the
//! loop kqueue backend using EVFILT.VNODE and persistent EV_CLEAR notification.
//! No private polling loop or nested kqueue descriptor is involved.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const kqueue_types = @import("../kqueue/types.zig");
const types = @import("types.zig");

const c = std.c;
const EventFlags = types.EventFlags;
const Options = types.Options;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{
    .file = true,
    .directory = true,
    .recursive = false,
    .child_names = false,
};

pub const State = struct {
    watch_fd: posix.Fd = .invalid,
    path: []const u8 = &.{},
    registration: contract.RegistrationId = .invalid,
    delivered: bool = false,
    pending_flags: EventFlags = .{},
    pending_result_code: i32 = 0,
};

pub fn min_buffer_len() usize {
    return 1;
}

pub fn validate_options(options: Options) errors.Error!void {
    if (options.recursive) return error.NotSupported;
}

pub fn validate_buffer(buffer: []const u8) errors.Error!void {
    if (buffer.len < min_buffer_len()) return error.BufferTooSmall;
}

fn close_fd_quiet(fd: posix.Fd) void {
    if (!fd.is_valid()) return;
    posix.Runtime.close_fd(fd) catch {
        // Best-effort teardown: the descriptor is invalidated and not reused.
    };
}

fn cleanup_state(state: *State) void {
    const watch_fd = state.watch_fd;
    state.* = .{};
    close_fd_quiet(watch_fd);
}

fn token_in_use(backend: anytype, token: u64) bool {
    for (backend.slots) |slot| {
        if (slot.state == kqueue_types.slot_registered and slot.token == token) return true;
    }
    return false;
}

fn fd_in_use(backend: anytype, fd: i32) bool {
    for (backend.slots) |slot| {
        if (slot.state == kqueue_types.slot_registered and slot.fd == fd) return true;
    }
    return false;
}

fn add_vnode_filter_failure(
    backend: anytype,
    fd: i32,
    udata: usize,
    failure: *?errors.Failure,
) errors.Error!void {
    failure.* = null;
    if ((backend.config.test_fail_filter_bits & kqueue_types.vnode_filter_bit) != 0) return error.Os;
    const changes = [1]kqueue_types.Change{kqueue_types.make_change(
        @intCast(fd),
        c.EVFILT.VNODE,
        c.EV.ADD | c.EV.CLEAR,
        @intCast(kqueue_types.vnode_notes),
        udata,
    )};
    try kqueue_types.apply_changes_failure(backend.kq_fd, changes[0..], failure);
}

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

    var open_flags: std.c.O = .{ .CLOEXEC = true, .NONBLOCK = true };
    if (@hasField(std.c.O, "EVTONLY")) {
        open_flags.EVTONLY = true;
    } else {
        open_flags.ACCMODE = .RDONLY;
    }
    const watch_raw = std.c.open(path_z, open_flags);
    if (watch_raw < 0) {
        return .{ .failure = posix.failure_from_errno(std.posix.errno(watch_raw)) };
    }
    const watch_fd: posix.Fd = .{ .value = @intCast(watch_raw) };
    state.* = .{ .watch_fd = watch_fd, .path = path };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn start(
    backend: anytype,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    _ = buffer;
    const watch_fd = state.watch_fd;
    if (!watch_fd.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    if (token_in_use(backend, token)) return .{ .failure = .{ .kind = error.AlreadyExists } };
    if (fd_in_use(backend, watch_fd.raw())) return .{ .failure = .{ .kind = error.AlreadyExists } };
    if (backend.active_registrations >= backend.slots.len) {
        return .{ .failure = .{ .kind = error.QueueFull } };
    }
    var slot_index: usize = 0;
    while (slot_index < backend.slots.len) : (slot_index += 1) {
        if (backend.slots[slot_index].state == kqueue_types.slot_unused) break;
    }
    if (slot_index >= backend.slots.len) return .{ .failure = .{ .kind = error.QueueFull } };
    const slot = &backend.slots[slot_index];
    const generation = contract.RegistrationId.next_generation(slot.generation);
    const udata = kqueue_types.encode_udata(@intCast(slot_index), generation) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    slot.generation = generation;
    var failure: ?errors.Failure = null;
    add_vnode_filter_failure(backend, watch_fd.raw(), udata, &failure) catch |err| {
        // Best-effort filter cleanup after a failed add; the watcher is rejected.
        kqueue_types.delete_filter(backend.kq_fd, watch_fd.raw(), c.EVFILT.VNODE) catch {};
        return .{ .failure = failure orelse errors.Failure{ .kind = err } };
    };
    slot.* = .{
        .token = token,
        .generation = generation,
        .fd = watch_fd.raw(),
        .interest = @backingInt(contract.Interest{ .readable = true }),
        .filters = kqueue_types.vnode_filter_bit,
        .state = kqueue_types.slot_registered,
        .flags = 0,
    };
    backend.active_registrations += 1;
    state.registration = .{ .index = @intCast(slot_index), .generation = generation };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn discard(state: *State) void {
    cleanup_state(state);
}

pub fn stop(
    backend: anytype,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    _ = token;
    _ = completed;
    if (!state.watch_fd.is_valid()) return .stopped;
    if (state.registration.is_valid()) {
        try backend.unregister_fd(state.registration);
    }
    cleanup_state(state);
    return .stopped;
}

pub fn retry_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    _ = token;
    if (state.registration.is_valid()) {
        backend.unregister_fd(state.registration) catch |err| switch (err) {
            error.InvalidArgument => {},
            else => return err,
        };
    }
    cleanup_state(state);
    return .stopped;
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
    _ = backend;
    _ = token;
    _ = buffer;
    if (!state.watch_fd.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    return .{ .progress = .{ .amount = 0 } };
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
    state.delivered = false;
    state.pending_result_code = pending_result_code;
    state.pending_flags = @fromBackingInt(@truncate(pending_flags));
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
    _ = buffer;
    _ = name_buffer;
    if (state.delivered or !state.watch_fd.is_valid()) return .none;
    state.delivered = true;
    if (state.pending_result_code < 0) {
        const code: u32 = @intCast(-@as(i64, state.pending_result_code));
        const raw_os: errors.RawOsCode = .{ .domain = .posix, .value = code };
        event_out.* = .{
            .path = state.path,
            .result = .{ .failure = .{
                .kind = posix.map_posix_raw(raw_os),
                .os = raw_os,
            } },
        };
        return .event;
    }
    event_out.* = .{
        .flags = state.pending_flags,
        .path = state.path,
    };
    return .event;
}
