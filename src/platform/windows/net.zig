//! Winsock socket operations and extension function lookup via ws2_32.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const winsock_startup = @import("winsock_startup.zig");
const sys = @import("sys.zig");

const Err = errors.Error;

pub const af_inet: i32 = 2;
pub const sock_stream: i32 = 1;
pub const sock_dgram: i32 = 2;
pub const ipproto_tcp: i32 = 6;
pub const ipproto_udp: i32 = 17;
pub const sd_send: i32 = 1;
pub const sol_socket: i32 = 0xffff;
pub const so_reuse_address: i32 = 0x0004;
pub const so_broadcast: i32 = 0x0020;
pub const so_update_accept_context: i32 = 0x700b;
pub const so_update_connect_context: i32 = 0x7010;
pub const wsa_flag_overlapped: u32 = 1;

pub const SockAddrIn = extern struct {
    family: u16 = @intCast(af_inet),
    port: u16 = 0,
    addr: u32 = 0,
    zero: [8]u8 = @splat(0),
};

pub const Wsadata = extern struct {
    data: [512]u8 align(8) = @splat(0),
};

extern "ws2_32" fn WSAStartup(version: u16, data: *Wsadata) callconv(.winapi) i32;
extern "ws2_32" fn WSASocketW(
    af: i32,
    socket_type: i32,
    protocol: i32,
    protocol_info: ?*anyopaque,
    group: u32,
    flags: u32,
) callconv(.winapi) usize;
extern "ws2_32" fn bind(socket: usize, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn listen(socket: usize, backlog: i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(socket: usize, name: *SockAddrIn, namelen: *i32) callconv(.winapi) i32;
extern "ws2_32" fn setsockopt(
    socket: usize,
    level: i32,
    optname: i32,
    optval: ?*const anyopaque,
    optlen: i32,
) callconv(.winapi) i32;
extern "ws2_32" fn shutdown(socket: usize, how: i32) callconv(.winapi) i32;
extern "ws2_32" fn WSAIoctl(
    socket: usize,
    ioctl_code: u32,
    in_buffer: ?*anyopaque,
    in_length: u32,
    out_buffer: ?*anyopaque,
    out_length: u32,
    bytes_returned: ?*u32,
    overlapped: ?*sys.Overlapped,
    completion_routine: ?*anyopaque,
) callconv(.winapi) i32;

pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

pub const wsaid_acceptex: Guid = .{
    .data1 = 0xb5367df1,
    .data2 = 0xcbac,
    .data3 = 0x11cf,
    .data4 = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 },
};

pub const wsaid_connectex: Guid = .{
    .data1 = 0x25a207b9,
    .data2 = 0xddf3,
    .data3 = 0x4660,
    .data4 = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
};

pub const sio_get_extension_function_pointer: u32 = 0xc800_0006;

pub const AcceptExFn = *const fn (
    listen_socket: usize,
    accept_socket: usize,
    output_buffer: *anyopaque,
    receive_data_length: u32,
    local_address_length: u32,
    remote_address_length: u32,
    bytes_received: ?*u32,
    overlapped: ?*sys.Overlapped,
) callconv(.winapi) i32;

pub const ConnectExFn = *const fn (
    socket: usize,
    name: *const SockAddrIn,
    namelen: i32,
    send_buffer: ?*anyopaque,
    send_data_length: u32,
    bytes_sent: ?*u32,
    overlapped: ?*sys.Overlapped,
) callconv(.winapi) i32;

fn load_extension(socket: usize, comptime Fn: type, guid: *const Guid) Err!Fn {
    var fn_pointer: ?*anyopaque = null;
    var bytes: u32 = 0;
    const rc = WSAIoctl(
        socket,
        sio_get_extension_function_pointer,
        @ptrCast(@constCast(guid)),
        @intCast(@sizeOf(Guid)),
        @ptrCast(&fn_pointer),
        @intCast(@sizeOf(?*anyopaque)),
        &bytes,
        null,
        null,
    );
    if (rc != 0) return sys.map_error(sys.get_wsa_last_error());
    const raw = fn_pointer orelse return error.NotSupported;
    return @ptrCast(@alignCast(raw));
}

pub fn load_accept_extension(socket: sys.Socket) Err!AcceptExFn {
    if (!socket.is_valid()) return error.InvalidArgument;
    return load_extension(socket.raw(), AcceptExFn, &wsaid_acceptex);
}

pub fn load_connect_extension(socket: sys.Socket) Err!ConnectExFn {
    if (!socket.is_valid()) return error.InvalidArgument;
    return load_extension(socket.raw(), ConnectExFn, &wsaid_connectex);
}

/// Process-wide Winsock startup state shared by Windows callers.
///
/// Lifetime: initialized with the module and never returns to uninitialized
/// after a successful startup. Ordering: 0 means uninitialized, 1 means one
/// thread is inside WSAStartup, and 2 means ready. The 0->1 compare-exchange is
/// acq_rel, success publishes 2 with release for acquire loads, and failure
/// publishes 0 with release before returning the captured raw failure so a
/// later call can retry. Contenders spin within one bounded iterative budget;
/// no recursive retry occurs.
var winsock_state = std.atomic.Value(u32).init(winsock_startup.uninitialized);

fn start_winsock(failure: *?errors.Failure) Err!void {
    var data: Wsadata = .{};
    const startup = WSAStartup(0x0202, &data);
    if (startup == 0) return;
    const code = winsock_startup.magnitude(startup);
    const raw_failure = sys.failure_from_code(code);
    failure.* = raw_failure;
    return raw_failure.kind;
}

fn ensure_winsock_failure(failure: *?errors.Failure) Err!void {
    return winsock_startup.ensure(&winsock_state, failure, start_winsock);
}

fn ensure_winsock() Err!void {
    var ignored: ?errors.Failure = null;
    return ensure_winsock_failure(&ignored);
}

pub fn socket_create() Err!sys.Socket {
    try ensure_winsock();
    const raw = WSASocketW(af_inet, sock_stream, ipproto_tcp, null, 0, wsa_flag_overlapped);
    if (raw == sys.Socket.invalid_raw or raw == 0) return sys.map_error(sys.get_wsa_last_error());
    return sys.Socket.from_raw(raw);
}

pub fn datagram_socket_create_failure(failure: *?errors.Failure) Err!sys.Socket {
    failure.* = null;
    try ensure_winsock_failure(failure);
    const raw = WSASocketW(af_inet, sock_dgram, ipproto_udp, null, 0, wsa_flag_overlapped);
    if (raw == sys.Socket.invalid_raw or raw == 0) {
        const raw_failure = sys.failure_from_code(sys.get_wsa_last_error());
        failure.* = raw_failure;
        return raw_failure.kind;
    }
    return sys.Socket.from_raw(raw);
}

pub fn datagram_socket_create() Err!sys.Socket {
    var ignored: ?errors.Failure = null;
    return datagram_socket_create_failure(&ignored);
}

pub fn datagram_set_option_failure(
    socket: sys.Socket,
    optname: i32,
    enable: bool,
    failure: *?errors.Failure,
) Err!void {
    failure.* = null;
    if (!socket.is_valid()) return error.InvalidArgument;
    var value: i32 = @intFromBool(enable);
    if (setsockopt(
        socket.raw(),
        sol_socket,
        optname,
        @ptrCast(&value),
        @intCast(@sizeOf(i32)),
    ) != 0) {
        const raw_failure = sys.failure_from_code(sys.get_wsa_last_error());
        failure.* = raw_failure;
        return raw_failure.kind;
    }
}

pub fn datagram_set_option(socket: sys.Socket, optname: i32, enable: bool) Err!void {
    var ignored: ?errors.Failure = null;
    return datagram_set_option_failure(socket, optname, enable, &ignored);
}

pub fn socket_sendto(
    socket: sys.Socket,
    wsabuf: *sys.Wsabuf,
    address: *const anyopaque,
    address_len: u32,
    overlapped: *sys.Overlapped,
) Err!void {
    if (!socket.is_valid() or address_len != @sizeOf(SockAddrIn)) return error.InvalidArgument;
    overlapped.* = .{};
    const rc = sys.WSASendTo(
        socket.raw(),
        @ptrCast(wsabuf),
        1,
        null,
        0,
        address,
        @intCast(address_len),
        overlapped,
        null,
    );
    if (rc == 0) return;
    const code = sys.get_wsa_last_error();
    if (code == sys.error_io_pending) return;
    return sys.map_error(code);
}

pub fn socket_recvfrom(
    socket: sys.Socket,
    wsabuf: *sys.Wsabuf,
    from: *anyopaque,
    from_len: *i32,
    flags: *u32,
    overlapped: *sys.Overlapped,
) Err!contract.DatagramSubmitOutcome {
    if (!socket.is_valid()) return error.InvalidArgument;
    overlapped.* = .{};
    const rc = sys.WSARecvFrom(
        socket.raw(),
        @ptrCast(wsabuf),
        1,
        null,
        @ptrCast(flags),
        from,
        from_len,
        overlapped,
        null,
    );
    if (rc == 0) return .pending;
    const code = sys.get_wsa_last_error();
    if (code == sys.error_io_pending) return .pending;
    if (code == sys.wsa_error_msgsize) return .immediate_truncated;
    return sys.map_error(code);
}

pub fn socket_bind_failure(
    socket: sys.Socket,
    address: *const SockAddrIn,
    failure: *?errors.Failure,
) Err!void {
    failure.* = null;
    if (!socket.is_valid()) return error.InvalidArgument;
    if (bind(socket.raw(), address, @intCast(@sizeOf(SockAddrIn))) != 0) {
        const raw_failure = sys.failure_from_code(sys.get_wsa_last_error());
        failure.* = raw_failure;
        return raw_failure.kind;
    }
}

pub fn socket_bind(socket: sys.Socket, address: *const SockAddrIn) Err!void {
    var ignored: ?errors.Failure = null;
    return socket_bind_failure(socket, address, &ignored);
}

pub fn socket_listen(socket: sys.Socket, backlog: u32) Err!void {
    if (!socket.is_valid()) return error.InvalidArgument;
    if (backlog > std.math.maxInt(i32)) return error.InvalidArgument;
    if (listen(socket.raw(), @intCast(backlog)) != 0) {
        return sys.map_error(sys.get_wsa_last_error());
    }
}

pub fn socket_local_address_failure(
    socket: sys.Socket,
    failure: *?errors.Failure,
) Err!SockAddrIn {
    failure.* = null;
    if (!socket.is_valid()) return error.InvalidArgument;
    var address: SockAddrIn = .{};
    var len: i32 = @intCast(@sizeOf(SockAddrIn));
    if (getsockname(socket.raw(), &address, &len) != 0) {
        const raw_failure = sys.failure_from_code(sys.get_wsa_last_error());
        failure.* = raw_failure;
        return raw_failure.kind;
    }
    return address;
}

pub fn socket_local_address(socket: sys.Socket) Err!SockAddrIn {
    var ignored: ?errors.Failure = null;
    return socket_local_address_failure(socket, &ignored);
}

pub fn socket_shutdown(socket: sys.Socket, how: i32) Err!?errors.Failure {
    if (!socket.is_valid()) return error.InvalidArgument;
    if (shutdown(socket.raw(), how) == 0) return null;
    return sys.failure_from_code(sys.get_wsa_last_error());
}

pub fn socket_set_accept_context(socket: sys.Socket, listener: sys.Socket) Err!void {
    if (!socket.is_valid() or !listener.is_valid()) return error.InvalidArgument;
    const listener_raw = listener.raw();
    const ok = setsockopt(
        socket.raw(),
        sol_socket,
        so_update_accept_context,
        @ptrCast(&listener_raw),
        @intCast(@sizeOf(usize)),
    );
    if (ok != 0) return sys.map_error(sys.get_wsa_last_error());
}

pub fn socket_set_connect_context(socket: sys.Socket) Err!void {
    if (!socket.is_valid()) return error.InvalidArgument;
    const ok = setsockopt(
        socket.raw(),
        sol_socket,
        so_update_connect_context,
        null,
        0,
    );
    if (ok != 0) return sys.map_error(sys.get_wsa_last_error());
}

pub fn socket_accept(
    accept_ex: AcceptExFn,
    socket: sys.Socket,
    accepted: sys.Socket,
    buffer: *anyopaque,
    overlapped: *sys.Overlapped,
) Err!void {
    if (!socket.is_valid() or !accepted.is_valid()) return error.InvalidArgument;
    const rc = accept_ex(
        socket.raw(),
        accepted.raw(),
        buffer,
        0,
        @sizeOf(SockAddrIn) + 16,
        @sizeOf(SockAddrIn) + 16,
        null,
        overlapped,
    );
    if (rc != 0) return;
    const code = sys.get_wsa_last_error();
    if (code == sys.error_io_pending) return;
    return sys.map_error(code);
}

pub fn socket_connect(
    connect_ex: ConnectExFn,
    socket: sys.Socket,
    address: *const SockAddrIn,
    overlapped: *sys.Overlapped,
) Err!void {
    if (!socket.is_valid()) return error.InvalidArgument;
    const rc = connect_ex(
        socket.raw(),
        address,
        @intCast(@sizeOf(SockAddrIn)),
        null,
        0,
        null,
        overlapped,
    );
    if (rc != 0) return;
    const code = sys.get_wsa_last_error();
    if (code == sys.error_io_pending) return;
    return if (code == sys.error_operation_aborted) error.Canceled else sys.map_error(code);
}
