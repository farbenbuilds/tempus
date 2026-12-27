//! Platform datagram metadata and endpoint storage for UDP.
//!
//! Native msghdr/iovec or WSABUF/sockaddr storage is owned by the caller's UDP
//! request and stays valid until the terminal completion. Endpoint decoding
//! validates the native family and length before exposing contract endpoints.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");

pub const is_windows: bool = builtin.target.os.tag == .windows;
const windows_sys = if (is_windows) @import("windows/sys.zig") else struct {};
const windows_net = if (is_windows) @import("windows/net.zig") else struct {};

/// Native endpoint storage needs only the sockaddr alignment (4 bytes); keeping
/// it at or below Request alignment preserves request-first wrapper layout on
/// 32-bit targets and avoids alignment padding.
pub const endpoint_address_align: usize = blk: {
    if (is_windows) break :blk @alignOf(windows_net.SockAddrIn);
    break :blk @alignOf(std.posix.sockaddr.in);
};

pub const DatagramResult = struct {
    copied: usize,
    message_len: u64,
    truncated: bool,
    source: contract.Endpoint,
};

pub const DatagramSendOutcome = union(enum) {
    progress: usize,
    would_block,
    failure: errors.Failure,
};

pub const DatagramRecvOutcome = union(enum) {
    progress: DatagramResult,
    would_block,
    failure: errors.Failure,
};

const empty_datagram_bytes = [_]u8{0};

fn encodeDatagramEndpoint(storage: *[16]u8, endpoint: contract.Endpoint) u32 {
    if (comptime is_windows) {
        const native: *windows_net.SockAddrIn = @ptrCast(@alignCast(storage));
        native.* = .{
            .port = std.mem.nativeToBig(u16, endpoint.port),
            .addr = std.mem.nativeToBig(u32, endpoint.addr),
        };
        return @intCast(@sizeOf(windows_net.SockAddrIn));
    } else {
        const native: *std.posix.sockaddr.in = @ptrCast(@alignCast(storage));
        native.* = .{
            .port = std.mem.nativeToBig(u16, endpoint.port),
            .addr = std.mem.nativeToBig(u32, endpoint.addr),
        };
        return @intCast(@sizeOf(std.posix.sockaddr.in));
    }
}

pub const PosixSendDatagramState = struct {
    iov_const: std.posix.iovec_const = .{
        .base = @as([*]const u8, @ptrCast(&empty_datagram_bytes)),
        .len = 0,
    },
    msg_const: std.posix.msghdr_const = undefined,
    address: [16]u8 align(endpoint_address_align) = @splat(0),
    address_len: u32 = 0,
};

pub const PosixRecvDatagramState = struct {
    iov: std.posix.iovec = .{ .base = @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes))), .len = 0 },
    msg: std.posix.msghdr = undefined,
    address: [16]u8 align(endpoint_address_align) = @splat(0),
    address_len: u32 = 0,
    source: contract.Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,
};

pub const WindowsSendDatagramState = struct {
    wsabuf: if (is_windows) windows_sys.Wsabuf else void =
        if (is_windows) .{ .len = 0, .buf = @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes))) } else {},
    address: [16]u8 align(endpoint_address_align) = @splat(0),
    address_len: u32 = 0,
};

pub const WindowsRecvDatagramState = struct {
    wsabuf: if (is_windows) windows_sys.Wsabuf else void =
        if (is_windows) .{ .len = 0, .buf = @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes))) } else {},
    address: [16]u8 align(endpoint_address_align) = @splat(0),
    address_len: u32 = 0,
    source_len: i32 = 0,
    flags: u32 = 0,
    source: contract.Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,
};

pub const DatagramSendState = if (is_windows) WindowsSendDatagramState else PosixSendDatagramState;
pub const DatagramRecvState = if (is_windows) WindowsRecvDatagramState else PosixRecvDatagramState;

fn msgTruncFlag() u32 {
    if (comptime @hasDecl(std.posix.MSG, "TRUNC")) return @intCast(std.posix.MSG.TRUNC);
    return 0;
}

fn msgNosignalFlag() u32 {
    if (comptime @hasDecl(std.posix.MSG, "NOSIGNAL")) return @intCast(std.posix.MSG.NOSIGNAL);
    return 0;
}

fn recvInputTruncSupported() bool {
    // Only Linux treats MSG_TRUNC as a recvmsg input flag that returns the
    // original datagram length; BSD/macOS report it only in output flags.
    return builtin.target.os.tag == .linux and msgTruncFlag() != 0;
}

fn recvReportsOriginalLength() bool {
    return recvInputTruncSupported();
}

pub fn datagram_send_flags() u32 {
    return msgNosignalFlag();
}

pub fn datagram_recv_flags() u32 {
    if (recvInputTruncSupported()) return msgTruncFlag();
    return 0;
}

pub fn validate_datagram_endpoint(endpoint: contract.Endpoint) errors.Error!void {
    if (endpoint.port == 0) return error.InvalidArgument;
}

pub fn validate_datagram_buffer_len(len: usize) errors.Error!void {
    if (len > std.math.maxInt(u32)) return error.InvalidArgument;
}

/// Prepares stable native sendmsg metadata in the caller-owned request state.
pub fn prepare_datagram_send(
    state: *DatagramSendState,
    buffer: []const u8,
    endpoint: contract.Endpoint,
) errors.Error!void {
    try validate_datagram_endpoint(endpoint);
    try validate_datagram_buffer_len(buffer.len);
    if (comptime is_windows) {
        state.address = @splat(0);
        state.address_len = encodeDatagramEndpoint(&state.address, endpoint);
        const ptr: [*]u8 = if (buffer.len != 0)
            @constCast(buffer.ptr)
        else
            @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes)));
        state.wsabuf = .{ .len = @intCast(buffer.len), .buf = ptr };
    } else {
        state.address = @splat(0);
        state.address_len = encodeDatagramEndpoint(&state.address, endpoint);
        const ptr: [*]const u8 = if (buffer.len != 0) buffer.ptr else @as([*]const u8, @ptrCast(&empty_datagram_bytes));
        state.iov_const = .{ .base = ptr, .len = buffer.len };
        state.msg_const = .{
            .name = @ptrCast(&state.address),
            .namelen = @intCast(state.address_len),
            .iov = @ptrCast(&state.iov_const),
            .iovlen = 1,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
    }
}

/// Prepares stable native recvmsg metadata and clears source storage.
pub fn prepare_datagram_recv(state: *DatagramRecvState, buffer: []u8) errors.Error!void {
    try validate_datagram_buffer_len(buffer.len);
    state.source = .{};
    state.message_len = 0;
    state.truncated = false;
    state.address = @splat(0);
    if (comptime is_windows) {
        state.address_len = @intCast(@sizeOf(windows_net.SockAddrIn));
        state.source_len = @intCast(@sizeOf(windows_net.SockAddrIn));
        state.flags = 0;
        const ptr: [*]u8 = if (buffer.len != 0) buffer.ptr else @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes)));
        state.wsabuf = .{ .len = @intCast(buffer.len), .buf = ptr };
    } else {
        state.address_len = @intCast(@sizeOf(std.posix.sockaddr.in));
        const ptr: [*]u8 = if (buffer.len != 0) buffer.ptr else @as([*]u8, @ptrCast(@constCast(&empty_datagram_bytes)));
        state.iov = .{ .base = ptr, .len = buffer.len };
        state.msg = .{
            .name = @ptrCast(&state.address),
            .namelen = @intCast(state.address_len),
            .iov = @ptrCast(&state.iov),
            .iovlen = 1,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
    }
}

fn decodePosixSource(state: *const PosixRecvDatagramState) errors.Error!contract.Endpoint {
    const len: usize = @intCast(state.msg.namelen);
    if (len != @sizeOf(std.posix.sockaddr.in)) return error.InvalidArgument;
    const raw: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&state.address));
    if (raw.family != std.posix.AF.INET) return error.InvalidArgument;
    return .{
        .port = std.mem.bigToNative(u16, raw.port),
        .addr = std.mem.bigToNative(u32, raw.addr),
    };
}

fn decodeWindowsSource(state: *const WindowsRecvDatagramState) errors.Error!contract.Endpoint {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    const len: usize = @intCast(state.source_len);
    if (len != @sizeOf(windows_net.SockAddrIn)) return error.InvalidArgument;
    const raw: *const windows_net.SockAddrIn = @ptrCast(@alignCast(&state.address));
    if (@as(i32, @intCast(raw.family)) != windows_net.af_inet) return error.InvalidArgument;
    return .{
        .port = std.mem.bigToNative(u16, raw.port),
        .addr = std.mem.bigToNative(u32, raw.addr),
    };
}

/// Finalizes one datagram receive into copied bytes, message length, and source.
/// Original length is reported only where the OS returns it; otherwise message
/// length is the copied bytes and truncation is still visible.
pub fn finish_datagram_recv(
    state: *DatagramRecvState,
    buffer_len: usize,
    raw_amount: usize,
    truncated_hint: bool,
) errors.Error!DatagramResult {
    if (comptime is_windows) {
        const source = try decodeWindowsSource(state);
        const copied = @min(raw_amount, buffer_len);
        const truncated = truncated_hint or raw_amount > buffer_len;
        const message_len = copied;
        state.source = source;
        state.message_len = @intCast(message_len);
        state.truncated = truncated;
        return .{
            .copied = copied,
            .message_len = @intCast(message_len),
            .truncated = truncated,
            .source = source,
        };
    } else {
        const source = try decodePosixSource(state);
        const flag_trunc = msgTruncFlag() != 0 and (state.msg.flags & msgTruncFlag()) != 0;
        const truncated = truncated_hint or flag_trunc or raw_amount > buffer_len;
        const copied = @min(raw_amount, buffer_len);
        const message_len = if (recvReportsOriginalLength()) raw_amount else copied;
        state.source = source;
        state.message_len = @intCast(message_len);
        state.truncated = truncated;
        return .{
            .copied = copied,
            .message_len = @intCast(message_len),
            .truncated = truncated,
            .source = source,
        };
    }
}
