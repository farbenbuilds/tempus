//! Native Windows declarations, wrappers, error mapping, and clock.
//!
//! Only kernel32 and ws2_32 system interfaces are declared here; no C header or
//! third-party library is used. HANDLE and SOCKET wrappers stay distinct types.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const winsock_startup = @import("winsock_startup.zig");

pub const windows = std.os.windows;
pub const Err = errors.Error;

pub const error_file_not_found: u32 = 2;
pub const error_path_not_found: u32 = 3;
pub const error_access_denied: u32 = 5;
pub const error_invalid_handle: u32 = 6;
pub const error_not_enough_memory: u32 = 8;
pub const error_outofmemory: u32 = 14;
pub const error_handle_eof: u32 = 38;
pub const error_file_exists: u32 = 80;
pub const error_invalid_parameter: u32 = 87;
pub const error_broken_pipe: u32 = 109;
pub const error_already_exists: u32 = 183;
pub const error_no_data: u32 = 232;
pub const error_operation_aborted: u32 = 995;
pub const error_io_pending: u32 = 997;
pub const error_not_found: u32 = 1168;
pub const error_timeout: u32 = 1460;
pub const error_no_data_detected: u32 = 1104;

pub const wsa_error_intr: u32 = 10004;
pub const wsa_error_connection_reset: u32 = 10054;
pub const wsa_error_connection_refused: u32 = 10061;
pub const wsa_error_timed_out: u32 = 10060;
pub const wsa_error_msgsize: u32 = 10040;
pub const max_transfer_len: usize = std.math.maxInt(i32); // ReadyEvent.result_code is i32.

/// Win32 OVERLAPPED with the native pointer-sized prefix and offset union.
pub const Overlapped = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?*anyopaque = null,
};

/// OVERLAPPED_ENTRY returned by GetQueuedCompletionStatusEx.
pub const OverlappedEntry = extern struct {
    completion_key: usize = 0,
    overlapped: ?*Overlapped = null,
    internal: usize = 0,
    bytes_transferred: windows.DWORD = 0,
};

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(Overlapped) == 32);
        std.debug.assert(@offsetOf(Overlapped, "Internal") == 0);
        std.debug.assert(@offsetOf(Overlapped, "InternalHigh") == 8);
        std.debug.assert(@offsetOf(Overlapped, "Offset") == 16);
        std.debug.assert(@offsetOf(Overlapped, "OffsetHigh") == 20);
        std.debug.assert(@offsetOf(Overlapped, "hEvent") == 24);
        std.debug.assert(@sizeOf(OverlappedEntry) == 32);
        std.debug.assert(@offsetOf(OverlappedEntry, "completion_key") == 0);
        std.debug.assert(@offsetOf(OverlappedEntry, "overlapped") == 8);
        std.debug.assert(@offsetOf(OverlappedEntry, "internal") == 16);
        std.debug.assert(@offsetOf(OverlappedEntry, "bytes_transferred") == 24);
    } else {
        std.debug.assert(@sizeOf(Overlapped) == 20);
        std.debug.assert(@sizeOf(OverlappedEntry) == 16);
    }
}

/// Owned Win32 HANDLE distinct from a Winsock SOCKET.
pub const Handle = struct {
    raw_value: windows.HANDLE = windows.INVALID_HANDLE_VALUE,

    pub const invalid: Handle = .{};

    pub fn from_raw(value: windows.HANDLE) Handle {
        return .{ .raw_value = value };
    }

    pub fn raw(self: Handle) windows.HANDLE {
        return self.raw_value;
    }

    pub fn is_valid(self: Handle) bool {
        return self.raw_value != windows.INVALID_HANDLE_VALUE and @intFromPtr(self.raw_value) != 0;
    }

    pub fn completion_key(self: Handle) usize {
        return @intFromPtr(self.raw_value);
    }
};

/// Winsock SOCKET value wrapped separately from a Win32 HANDLE.
pub const Socket = struct {
    raw_value: usize = invalid_raw,

    pub const invalid_raw: usize = std.math.maxInt(usize);

    pub const invalid: Socket = .{};

    pub fn from_raw(value: usize) Socket {
        return .{ .raw_value = value };
    }

    pub fn raw(self: Socket) usize {
        return self.raw_value;
    }

    pub fn is_valid(self: Socket) bool {
        return self.raw_value != invalid_raw and self.raw_value != 0;
    }

    pub fn completion_key(self: Socket) usize {
        return self.raw_value;
    }
};

pub const Wsabuf = extern struct {
    len: u32,
    buf: [*]u8,
};

extern "kernel32" fn CreateIoCompletionPort(
    file_handle: windows.HANDLE,
    existing_completion_port: ?windows.HANDLE,
    completion_key: usize,
    concurrent_threads: windows.DWORD,
) callconv(.winapi) ?windows.HANDLE;

extern "kernel32" fn GetQueuedCompletionStatusEx(
    completion_port: windows.HANDLE,
    entries: [*]OverlappedEntry,
    entry_count: windows.DWORD,
    removed: *windows.DWORD,
    timeout_ms: windows.DWORD,
    alertable: windows.BOOL,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn PostQueuedCompletionStatus(
    completion_port: windows.HANDLE,
    bytes_transferred: windows.DWORD,
    completion_key: usize,
    overlapped: ?*Overlapped,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CancelIoEx(handle: windows.HANDLE, overlapped: ?*Overlapped) callconv(.winapi) windows.BOOL;

extern "kernel32" fn ReadFile(
    handle: windows.HANDLE,
    buffer: [*]u8,
    bytes_to_read: windows.DWORD,
    bytes_read: ?*windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn WriteFile(
    handle: windows.HANDLE,
    buffer: [*]const u8,
    bytes_to_write: windows.DWORD,
    bytes_written: ?*windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetOverlappedResult(
    handle: windows.HANDLE,
    overlapped: *Overlapped,
    bytes_transferred: *windows.DWORD,
    wait: windows.BOOL,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetLastError() callconv(.winapi) windows.DWORD;

extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;

extern "ws2_32" fn WSARecv(
    socket: usize,
    buffers: [*]Wsabuf,
    buffer_count: windows.DWORD,
    bytes_received: ?*windows.DWORD,
    flags: *windows.DWORD,
    overlapped: ?*Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) i32;

pub extern "ws2_32" fn WSARecvFrom(
    socket: usize,
    buffers: [*]Wsabuf,
    buffer_count: windows.DWORD,
    bytes_received: ?*windows.DWORD,
    flags: *windows.DWORD,
    from: ?*anyopaque,
    fromlen: ?*i32,
    overlapped: ?*Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) i32;

pub extern "ws2_32" fn WSASendTo(
    socket: usize,
    buffers: [*]Wsabuf,
    buffer_count: windows.DWORD,
    bytes_sent: ?*windows.DWORD,
    flags: windows.DWORD,
    to: ?*const anyopaque,
    tolen: i32,
    overlapped: ?*Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) i32;

extern "ws2_32" fn WSASend(
    socket: usize,
    buffers: [*]Wsabuf,
    buffer_count: windows.DWORD,
    bytes_sent: ?*windows.DWORD,
    flags: windows.DWORD,
    overlapped: ?*Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) i32;

extern "ws2_32" fn closesocket(socket: usize) callconv(.winapi) i32;

extern "ws2_32" fn WSAGetOverlappedResult(
    socket: usize,
    overlapped: *Overlapped,
    bytes_transferred: *windows.DWORD,
    wait: windows.BOOL,
    flags: *windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

extern "kernel32" fn QueryPerformanceCounter(counter: *windows.LARGE_INTEGER) callconv(.winapi) windows.BOOL;

extern "kernel32" fn QueryPerformanceFrequency(frequency: *windows.LARGE_INTEGER) callconv(.winapi) windows.BOOL;

pub fn get_last_error() u32 {
    return GetLastError();
}
pub fn get_wsa_last_error() u32 {
    return winsock_startup.magnitude(WSAGetLastError());
}
pub fn create_completion_port() Err!windows.HANDLE {
    const port = CreateIoCompletionPort(windows.INVALID_HANDLE_VALUE, null, 0, 1) orelse {
        return map_error(get_last_error());
    };
    return port;
}

/// Caller-owned completion-port association record for one wrapper lifetime.
///
/// Every bind asks the OS again so a reused raw handle is freshly associated;
/// ERROR_INVALID_PARAMETER succeeds only when this record already proved the
/// exact raw handle, port, and key tuple. A wrapper is valid only until its
/// wrapped handle or socket is closed; never reuse a wrapper across handle
/// lifetimes, even when Windows recycles the same raw value. Construct a fresh
/// BoundHandle or BoundSocket for each lifetime.
pub const Binding = struct {
    raw_handle: usize = 0,
    port: windows.HANDLE = windows.INVALID_HANDLE_VALUE,
    key: usize = 0,
    bound: bool = false,

    pub fn clear(self: *Binding) void {
        self.* = .{};
    }

    pub fn bind(self: *Binding, raw_handle: windows.HANDLE, port: windows.HANDLE, key: usize) Err!void {
        if (raw_handle == windows.INVALID_HANDLE_VALUE or @intFromPtr(raw_handle) == 0) {
            return error.InvalidArgument;
        }
        if (port == windows.INVALID_HANDLE_VALUE or @intFromPtr(port) == 0) {
            return error.InvalidArgument;
        }
        const raw_value = @intFromPtr(raw_handle);
        if (CreateIoCompletionPort(raw_handle, port, key, 0) != null) {
            self.* = .{ .raw_handle = raw_value, .port = port, .key = key, .bound = true };
            return;
        }
        const code = get_last_error();
        if (code == error_invalid_parameter) {
            if (self.bound and self.raw_handle == raw_value and self.port == port and self.key == key) {
                return;
            }
            return error.Busy;
        }
        return map_error(code);
    }
};

/// Caller-owned HANDLE wrapper with an explicit completion-port association.
/// Its lifetime ends when the wrapped handle closes; use one fresh wrapper per
/// handle lifetime.
pub const BoundHandle = struct {
    handle: Handle,
    binding: Binding = .{},

    pub fn init(handle: Handle) BoundHandle {
        return .{ .handle = handle };
    }

    pub fn is_valid(self: BoundHandle) bool {
        return self.handle.is_valid();
    }

    pub fn raw(self: BoundHandle) windows.HANDLE {
        return self.handle.raw();
    }

    pub fn clear_binding(self: *BoundHandle) void {
        self.binding.clear();
    }

    pub fn bind(self: *BoundHandle, port: windows.HANDLE) Err!void {
        if (!self.handle.is_valid()) return error.InvalidArgument;
        try self.binding.bind(self.handle.raw(), port, self.handle.completion_key());
    }

    /// Closes the owned handle and ends this wrapper lifetime.
    pub fn close(self: *BoundHandle) Err!void {
        const handle = self.handle;
        self.* = .{ .handle = .invalid };
        if (!handle.is_valid()) return;
        if (!CloseHandle(handle.raw()).toBool()) return map_error(get_last_error());
    }
};

/// Caller-owned SOCKET wrapper with an explicit completion-port association.
/// Its lifetime ends when the wrapped socket closes; use one fresh wrapper per
/// socket lifetime.
pub const BoundSocket = struct {
    socket: Socket,
    binding: Binding = .{},

    pub fn init(socket: Socket) BoundSocket {
        return .{ .socket = socket };
    }

    pub fn is_valid(self: BoundSocket) bool {
        return self.socket.is_valid();
    }

    pub fn raw(self: BoundSocket) usize {
        return self.socket.raw();
    }

    pub fn clear_binding(self: *BoundSocket) void {
        self.binding.clear();
    }

    pub fn bind(self: *BoundSocket, port: windows.HANDLE) Err!void {
        if (!self.socket.is_valid()) return error.InvalidArgument;
        const raw_handle: windows.HANDLE = @ptrFromInt(self.socket.raw());
        try self.binding.bind(raw_handle, port, self.socket.completion_key());
    }

    /// Closes the owned socket and ends this wrapper lifetime.
    pub fn close(self: *BoundSocket) Err!void {
        const socket = self.socket;
        self.* = .{ .socket = .invalid };
        if (!socket.is_valid()) return;
        if (closesocket(socket.raw()) != 0) return map_error(get_wsa_last_error());
    }
};

pub fn bind_handle(port: windows.HANDLE, handle: *BoundHandle) Err!void {
    return handle.bind(port);
}

pub fn bind_socket(port: windows.HANDLE, socket: *BoundSocket) Err!void {
    return socket.bind(port);
}

pub fn post_wake(port: windows.HANDLE) void {
    const ok = PostQueuedCompletionStatus(port, 0, std.math.maxInt(usize), null);
    // The owned completion port stays valid while polling; a failed post is a bug.
    std.debug.assert(ok.toBool());
}

pub fn checked_poll_entry_count(entries_len: usize) Err!windows.DWORD {
    if (entries_len == 0 or entries_len > @as(usize, std.math.maxInt(windows.DWORD))) return error.InvalidArgument;
    return @intCast(entries_len);
}
pub fn poll_entries(
    port: windows.HANDLE,
    entries: []OverlappedEntry,
    timeout_ns: ?u64,
) Err!usize {
    const entry_count = try checked_poll_entry_count(entries.len);
    const timeout_ms: windows.DWORD = if (timeout_ns) |ns|
        @intCast(posix_timeout_ms(ns))
    else
        std.math.maxInt(windows.DWORD);
    var removed: windows.DWORD = 0;
    const ok = GetQueuedCompletionStatusEx(
        port,
        entries.ptr,
        entry_count,
        &removed,
        timeout_ms,
        windows.BOOL.FALSE,
    );
    if (ok.toBool()) {
        std.debug.assert(removed <= entry_count);
        return @intCast(removed);
    }
    const code = get_last_error();
    if (code == 258) return 0;
    return map_error(code);
}

fn posix_timeout_ms(timeout_ns: u64) u32 {
    if (timeout_ns == 0) return 0;
    const quotient = timeout_ns / 1_000_000;
    const remainder = timeout_ns % 1_000_000;
    const rounded = quotient + @intFromBool(remainder != 0);
    const max_ms: u64 = @intCast(std.math.maxInt(i32));
    if (rounded > max_ms) return @intCast(std.math.maxInt(i32));
    return @intCast(rounded);
}

pub const HandleSubmitOutcome = union(enum) {
    pending,
    failure: u32,
};

fn handle_submit_outcome(ok: windows.BOOL) HandleSubmitOutcome {
    if (ok.toBool()) return .pending;
    const code = get_last_error();
    if (code == error_io_pending) return .pending;
    return .{ .failure = code };
}

pub fn submit_read(handle: Handle, buf: []u8, offset: u64, overlapped: *Overlapped) Err!HandleSubmitOutcome {
    if (!handle.is_valid() or buf.len == 0 or buf.len > max_transfer_len) return error.InvalidArgument;
    overlapped.* = .{ .Offset = @truncate(offset), .OffsetHigh = @truncate(offset >> 32) };
    const ok = ReadFile(handle.raw(), buf.ptr, @intCast(buf.len), null, overlapped);
    return handle_submit_outcome(ok);
}

pub fn submit_write(handle: Handle, buf: []const u8, offset: u64, overlapped: *Overlapped) Err!HandleSubmitOutcome {
    if (!handle.is_valid() or buf.len == 0 or buf.len > max_transfer_len) return error.InvalidArgument;
    overlapped.* = .{ .Offset = @truncate(offset), .OffsetHigh = @truncate(offset >> 32) };
    const ok = WriteFile(handle.raw(), buf.ptr, @intCast(buf.len), null, overlapped);
    return handle_submit_outcome(ok);
}

pub fn submit_socket_recv(socket: Socket, buf: []u8, overlapped: *Overlapped) Err!void {
    if (!socket.is_valid() or buf.len == 0) return error.InvalidArgument;
    if (buf.len > max_transfer_len) return error.InvalidArgument;
    overlapped.* = .{};
    var wsabuf: Wsabuf = .{ .len = @intCast(buf.len), .buf = buf.ptr };
    var flags: windows.DWORD = 0;
    const rc = WSARecv(socket.raw(), @ptrCast(&wsabuf), 1, null, &flags, overlapped, null);
    if (rc == 0) return;
    const code = get_wsa_last_error();
    if (code == error_io_pending) return;
    return map_error(code);
}

pub fn submit_socket_send(socket: Socket, buf: []const u8, overlapped: *Overlapped) Err!void {
    if (!socket.is_valid() or buf.len == 0) return error.InvalidArgument;
    if (buf.len > max_transfer_len) return error.InvalidArgument;
    overlapped.* = .{};
    var wsabuf: Wsabuf = .{ .len = @intCast(buf.len), .buf = @constCast(buf.ptr) };
    const rc = WSASend(socket.raw(), @ptrCast(&wsabuf), 1, null, 0, overlapped, null);
    if (rc == 0) return;
    const code = get_wsa_last_error();
    if (code == error_io_pending) return;
    return map_error(code);
}

pub fn cancel_io(handle: windows.HANDLE, overlapped: *Overlapped) u32 {
    if (CancelIoEx(handle, overlapped).toBool()) return 0;
    return get_last_error();
}

pub fn handle_result(handle: windows.HANDLE, overlapped: *Overlapped) i32 {
    var bytes: windows.DWORD = 0;
    if (GetOverlappedResult(handle, overlapped, &bytes, windows.BOOL.FALSE).toBool()) {
        return @intCast(bytes);
    }
    const code = get_last_error();
    return -@as(i32, @intCast(code));
}

pub fn socket_result(socket: Socket, overlapped: *Overlapped) i32 {
    var bytes: windows.DWORD = 0;
    var flags: windows.DWORD = 0;
    if (WSAGetOverlappedResult(socket.raw(), overlapped, &bytes, windows.BOOL.FALSE, &flags).toBool()) {
        return @intCast(bytes);
    }
    const code = get_wsa_last_error();
    return -@as(i32, @intCast(code));
}

pub const DatagramCompletion = struct {
    value: i32,
    truncated: bool = false,
};

/// Maps a datagram receive completion, treating WSAEMSGSIZE as truncation.
pub fn socket_result_datagram_recv(
    socket: Socket,
    overlapped: *Overlapped,
    buffer_len: u32,
) DatagramCompletion {
    std.debug.assert(@as(usize, buffer_len) <= max_transfer_len);
    var bytes: windows.DWORD = 0;
    var flags: windows.DWORD = 0;
    if (WSAGetOverlappedResult(socket.raw(), overlapped, &bytes, windows.BOOL.FALSE, &flags).toBool()) {
        return .{ .value = @intCast(bytes) };
    }
    const code = get_wsa_last_error();
    if (code == wsa_error_msgsize) {
        return .{ .value = @intCast(buffer_len), .truncated = true };
    }
    return .{ .value = -@as(i32, @intCast(code)) };
}

pub const ErrorDirection = enum { neutral, read, write };

pub fn map_error_for(code: u32, direction: ErrorDirection) Err {
    if (direction == .write) {
        switch (code) {
            error_broken_pipe, error_no_data, error_no_data_detected => return error.BrokenPipe,
            else => {},
        }
    }
    return switch (code) {
        error_file_not_found, error_path_not_found => error.NotFound,
        error_access_denied => error.AccessDenied,
        error_invalid_handle, error_invalid_parameter => error.InvalidArgument,
        error_not_enough_memory, error_outofmemory => error.OutOfMemory,
        error_handle_eof, error_broken_pipe, error_no_data, error_no_data_detected => error.EndOfStream,
        error_file_exists, error_already_exists => error.AlreadyExists,
        error_operation_aborted => error.Canceled,
        wsa_error_intr => error.Interrupted,
        error_timeout, wsa_error_timed_out => error.Timeout,
        wsa_error_connection_reset => error.ConnectionReset,
        wsa_error_connection_refused => error.ConnectionRefused,
        wsa_error_msgsize => error.Os,
        else => error.Os,
    };
}

pub fn map_error(code: u32) Err {
    return map_error_for(code, .neutral);
}
pub fn failure_from_code_for(code: u32, direction: ErrorDirection) errors.Failure {
    return .{ .kind = map_error_for(code, direction), .os = .{ .domain = .windows, .value = code } };
}
pub fn failure_from_code(code: u32) errors.Failure {
    return failure_from_code_for(code, .neutral);
}
pub fn event_result_for_direction(event: contract.ReadyEvent, direction: ErrorDirection) errors.Result {
    if (event.get_flags().canceled) {
        const raw: u32 = if (event.result_code < 0)
            @intCast(-@as(i64, event.result_code))
        else
            error_operation_aborted;
        return .{ .failure = .{
            .kind = error.Canceled,
            .os = .{ .domain = .windows, .value = raw },
        } };
    }
    if (event.result_code >= 0) {
        return .{ .progress = .{ .amount = @intCast(event.result_code) } };
    }
    const code: u32 = @intCast(-@as(i64, event.result_code));
    return .{ .failure = failure_from_code_for(code, direction) };
}
pub fn event_result(event: contract.ReadyEvent) errors.Result {
    return event_result_for_direction(event, .neutral);
}

/// QueryPerformanceCounter monotonic clock in nanoseconds.
pub const MonotonicClock = struct {
    frequency: u64 = 0,

    pub fn init() Err!MonotonicClock {
        var frequency: windows.LARGE_INTEGER = 0;
        if (!QueryPerformanceFrequency(&frequency).toBool() or frequency <= 0) return error.Os;
        return .{ .frequency = @intCast(frequency) };
    }

    pub fn now(self: *const MonotonicClock) u64 {
        std.debug.assert(self.frequency > 0);
        var counter: windows.LARGE_INTEGER = 0;
        const ok = QueryPerformanceCounter(&counter).toBool();
        std.debug.assert(ok and counter >= 0);
        const ticks: u64 = @intCast(counter);
        const ns: u128 = (@as(u128, ticks) * std.time.ns_per_s) / self.frequency;
        const clamped = @min(ns, std.math.maxInt(u64));
        return @intCast(clamped);
    }
};
