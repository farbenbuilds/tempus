//! Windows ReadDirectoryChangesW filesystem-event watcher over IOCP.
//!
//! Each watcher owns one overlapped directory handle bound to the loop IOCP
//! port and issues one bounded ReadDirectoryChangesW at a time. Cancellation is
//! asynchronous: the directory handle and caller buffer stay live until the
//! matching completion packet is reaped.

const std = @import("std");
const errors = @import("../../core/error.zig");
const fs_types = @import("../fs/types.zig");
const windows_backend = @import("../windows.zig");
const sys = @import("../windows/sys.zig");
const types = @import("types.zig");

const win = std.os.windows;
const windows = win;
const EventFlags = types.EventFlags;
const Options = types.Options;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{
    .file = false,
    .directory = true,
    .recursive = true,
    .child_names = true,
};

pub const State = struct {
    bound: sys.BoundHandle = .{ .handle = .invalid },
    path: []const u8 = &.{},
    recursive: bool = false,
    notify_loaded: bool = false,
    notify_done: bool = false,
    notify_offset: usize = 0,
    notify_bytes: usize = 0,
};

const file_list_directory: u32 = 0x0000_0001;
const share_all: u32 = 0x0000_0007;
const open_existing: u32 = 3;
const file_flag_backup_semantics: u32 = 0x0200_0000;
const file_flag_overlapped: u32 = 0x4000_0000;
const invalid_file_attributes: u32 = 0xffff_ffff;
const file_attribute_directory: u32 = 0x0000_0010;
const file_notify_change: u32 = 0x0000_005f;
const error_notify_enum_dir: u32 = 1026;
const error_io_pending: u32 = 997;
const min_buffer_bytes: usize = 64;

extern "kernel32" fn CreateFileW(
    file_name: [*:0]const u16,
    desired_access: u32,
    share_mode: u32,
    security_attributes: ?*anyopaque,
    creation_disposition: u32,
    flags_and_attributes: u32,
    template_file: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;

extern "kernel32" fn GetFileAttributesW(file_name: [*:0]const u16) callconv(.winapi) u32;

extern "kernel32" fn ReadDirectoryChangesW(
    directory: windows.HANDLE,
    buffer: ?*anyopaque,
    buffer_len: u32,
    watch_subtree: windows.BOOL,
    notify_filter: u32,
    bytes_returned: ?*u32,
    overlapped: ?*sys.Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

pub fn min_buffer_len() usize {
    return min_buffer_bytes;
}

pub fn validate_options(options: Options) errors.Error!void {
    _ = options;
}

pub fn validate_buffer(buffer: []const u8) errors.Error!void {
    if (buffer.len < min_buffer_bytes) return error.BufferTooSmall;
    if (@intFromPtr(buffer.ptr) % @alignOf(u32) != 0) return error.InvalidArgument;
    if (buffer.len > sys.max_transfer_len) return error.InvalidArgument;
}

fn validate_native_buffer(buffer: []const u8) errors.Error!void {
    return validate_buffer(buffer);
}

fn release_bound(bound: *sys.BoundHandle) void {
    bound.close() catch {
        // Best-effort teardown: the directory handle is invalidated before return.
    };
}

fn issue_notify(state: *const State, slot: *windows_backend.OpSlot, buffer: []u8) ?errors.Failure {
    slot.overlapped = .{};
    const subtree: windows.BOOL = if (state.recursive) windows.BOOL.TRUE else windows.BOOL.FALSE;
    const ok = ReadDirectoryChangesW(
        state.bound.raw(),
        @ptrCast(buffer.ptr),
        @intCast(buffer.len),
        subtree,
        file_notify_change,
        null,
        &slot.overlapped,
        null,
    );
    if (ok.toBool()) return null;
    const code = sys.get_last_error();
    if (code == error_io_pending) return null;
    return sys.failure_from_code(code);
}

fn submit_notify_start(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    if (!state.bound.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    const slot = backend.reserve_slot(token, .fs_event, state.bound.handle.completion_key()) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    if (issue_notify(state, slot, buffer)) |failure| {
        backend.rollback_slot(slot);
        return .{ .failure = failure };
    }
    return .{ .progress = .{ .amount = 0 } };
}

pub fn prepare(
    state: *State,
    path: []const u8,
    options: Options,
    buffer: []u8,
) errors.Result {
    validate_options(options) catch |err| return .{ .failure = .{ .kind = err } };
    validate_native_buffer(buffer) catch |err| return .{ .failure = .{ .kind = err } };
    state.* = .{};

    var wide_buf: [fs_types.max_path_len + 1]u16 = undefined;
    const units = std.unicode.utf8ToUtf16Le(wide_buf[0..fs_types.max_path_len], path) catch {
        return .{ .failure = .{ .kind = error.InvalidArgument } };
    };
    wide_buf[units] = 0;
    const path_z: [*:0]const u16 = @ptrCast(&wide_buf[0]);

    const attributes = GetFileAttributesW(path_z);
    if (attributes == invalid_file_attributes) {
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    if ((attributes & file_attribute_directory) == 0) {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }

    const raw_handle = CreateFileW(
        path_z,
        file_list_directory,
        share_all,
        null,
        open_existing,
        file_flag_backup_semantics | file_flag_overlapped,
        null,
    );
    if (raw_handle == windows.INVALID_HANDLE_VALUE or @intFromPtr(raw_handle) == 0) {
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    state.bound = sys.BoundHandle.init(sys.Handle.from_raw(raw_handle));
    state.path = path;
    state.recursive = options.recursive;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn start(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    if (!state.bound.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    validate_native_buffer(buffer) catch |err| return .{ .failure = .{ .kind = err } };
    var failure: ?errors.Failure = null;
    state.bound.binding.bind_failure(
        state.bound.raw(),
        backend.port,
        state.bound.handle.completion_key(),
        &failure,
    ) catch |err| {
        return .{ .failure = failure orelse errors.Failure{ .kind = err } };
    };
    return submit_notify_start(backend, state, token, buffer);
}

pub fn discard(state: *State) void {
    if (state.bound.is_valid()) release_bound(&state.bound);
    state.* = .{};
}

fn cleanup_completed(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
) void {
    // Best-effort slot cleanup: the watcher is torn down and its state is cleared.
    backend.finish_token(token) catch {};
    if (state.bound.is_valid()) release_bound(&state.bound);
    state.* = .{};
}

fn begin_cancel(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    backend.cancel_token(token) catch |err| switch (err) {
        error.InvalidArgument => {
            cleanup_completed(backend, state, token);
            return .stopped;
        },
        error.Busy => return .cancelling,
        error.QueueFull => return .cancel_retry,
        else => return err,
    };
    return .cancelling;
}

pub fn stop(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    if (!state.bound.is_valid()) return .stopped;
    if (completed) {
        cleanup_completed(backend, state, token);
        return .stopped;
    }
    return begin_cancel(backend, state, token);
}

pub fn retry_cancel(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    if (!state.bound.is_valid()) return .stopped;
    return begin_cancel(backend, state, token);
}

pub fn finish_stop(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
) void {
    cleanup_completed(backend, state, token);
}

pub fn rearm(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    buffer: []u8,
) errors.Result {
    if (!state.bound.is_valid()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    validate_native_buffer(buffer) catch |err| return .{ .failure = .{ .kind = err } };
    const slot = backend.reopen_completed_slot(
        token,
        .fs_event,
        state.bound.handle.completion_key(),
    ) catch |err| return .{ .failure = .{ .kind = err } };
    if (issue_notify(state, slot, buffer)) |failure| {
        backend.restore_completed_slot(slot);
        return .{ .failure = failure };
    }
    return .{ .progress = .{ .amount = 0 } };
}

pub fn begin_delivery(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
) void {
    _ = backend;
    _ = token;
    _ = pending_flags;
    state.notify_loaded = false;
    state.notify_done = false;
    state.notify_offset = 0;
    state.notify_bytes = 0;
    if (pending_result_code >= 0) {
        state.notify_bytes = @intCast(pending_result_code);
    }
}

fn decode_utf16le_to_utf8(dest: []u8, src: []const u8) errors.Error!usize {
    if (src.len % 2 != 0) return error.InvalidArgument;
    var src_index: usize = 0;
    var out_index: usize = 0;
    while (src_index < src.len) {
        const first = std.mem.readInt(u16, src[src_index..][0..2], .little);
        src_index += 2;
        var codepoint: u21 = first;
        if (first >= 0xD800 and first <= 0xDBFF) {
            if (src_index + 2 > src.len) return error.InvalidArgument;
            const second = std.mem.readInt(u16, src[src_index..][0..2], .little);
            src_index += 2;
            if (second < 0xDC00 or second > 0xDFFF) return error.InvalidArgument;
            codepoint = 0x10000 + ((@as(u21, first - 0xD800) << 10) | (second - 0xDC00));
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            return error.InvalidArgument;
        }
        const encoded_len = std.unicode.utf8CodepointSequenceLength(codepoint) catch {
            return error.InvalidArgument;
        };
        if (out_index + encoded_len > dest.len) return error.BufferTooSmall;
        const written = std.unicode.utf8Encode(codepoint, dest[out_index..]) catch {
            return error.InvalidArgument;
        };
        out_index += written;
    }
    return out_index;
}

pub fn next_event(
    backend: *windows_backend.Backend,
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
    _ = pending_flags;
    if (!state.notify_loaded) {
        state.notify_loaded = true;
        state.notify_offset = 0;
        if (pending_result_code < 0) {
            state.notify_done = true;
            const code: u32 = @intCast(-@as(i64, pending_result_code));
            if (code == error_notify_enum_dir) {
                event_out.* = .{
                    .flags = .{ .overflow = true },
                    .path = state.path,
                };
            } else {
                event_out.* = .{
                    .path = state.path,
                    .result = .{ .failure = sys.failure_from_code(code) },
                };
            }
            return .event;
        }
        const bytes: usize = @intCast(pending_result_code);
        if (bytes > buffer.len) return .{ .failure = .{ .kind = error.Os } };
        state.notify_bytes = bytes;
    }
    if (state.notify_done or state.notify_offset >= state.notify_bytes) {
        state.notify_done = true;
        return .none;
    }
    const offset = state.notify_offset;
    if (offset + 12 > state.notify_bytes) {
        state.notify_done = true;
        event_out.* = .{ .path = state.path, .result = .{ .failure = .{ .kind = error.Os } } };
        return .event;
    }
    const header = buffer[offset .. offset + 12];
    const next_offset = std.mem.readInt(u32, header[0..4], .little);
    const action = std.mem.readInt(u32, header[4..8], .little);
    const name_len: usize = std.mem.readInt(u32, header[8..12], .little);
    const name_start = offset + 12;
    if (name_len > state.notify_bytes - name_start) {
        state.notify_done = true;
        event_out.* = .{ .path = state.path, .result = .{ .failure = .{ .kind = error.Os } } };
        return .event;
    }
    const name_end = name_start + name_len;
    const converted_len = decode_utf16le_to_utf8(name_buffer, buffer[name_start..name_end]) catch |err| {
        state.notify_done = true;
        event_out.* = .{ .path = state.path, .result = .{ .failure = .{ .kind = err } } };
        return .event;
    };
    var flags: EventFlags = .{};
    switch (action) {
        1 => flags.create = true,
        2 => flags.delete = true,
        3 => flags.modify = true,
        4, 5 => flags.rename = true,
        else => {},
    }
    if (next_offset == 0) {
        state.notify_done = true;
    } else {
        if (next_offset < 12 or next_offset % 4 != 0 or
            next_offset > state.notify_bytes - offset)
        {
            state.notify_done = true;
            event_out.* = .{ .path = state.path, .result = .{ .failure = .{ .kind = error.Os } } };
            return .event;
        }
        state.notify_offset = offset + next_offset;
    }
    event_out.* = .{
        .flags = flags,
        .path = name_buffer[0..converted_len],
    };
    return .event;
}
