//! Platform socket wrapper for TCP streams/listeners and UDP datagrams.
//!
//! POSIX sockets are nonblocking descriptors and Windows sockets keep their
//! caller-owned BoundSocket completion-port wrapper stable for overlapped I/O.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const posix_net = @import("posix/net.zig");

pub const is_windows: bool = builtin.target.os.tag == .windows;
const windows_sys = if (is_windows) @import("windows/sys.zig") else struct {};
const windows_net = if (is_windows) @import("windows/net.zig") else struct {};

pub const ConnectOutcome = union(enum) {
    connected,
    in_progress,
    failure: errors.Failure,
};

pub const ConnectCheck = union(enum) {
    connected,
    failure: errors.Failure,
};

pub const AcceptOutcome = union(enum) {
    accepted_raw: usize,
    would_block,
    failure: errors.Failure,
};

pub const IoOutcome = union(enum) {
    progress: usize,
    end_of_stream,
    would_block,
    failure: errors.Failure,
};

pub const datagram = @import("datagram.zig");
pub const DatagramResult = datagram.DatagramResult;
pub const DatagramSendOutcome = datagram.DatagramSendOutcome;
pub const DatagramRecvOutcome = datagram.DatagramRecvOutcome;
pub const PosixSendDatagramState = datagram.PosixSendDatagramState;
pub const PosixRecvDatagramState = datagram.PosixRecvDatagramState;
pub const WindowsSendDatagramState = datagram.WindowsSendDatagramState;
pub const WindowsRecvDatagramState = datagram.WindowsRecvDatagramState;
pub const DatagramSendState = datagram.DatagramSendState;
pub const DatagramRecvState = datagram.DatagramRecvState;
pub const datagram_send_flags = datagram.datagram_send_flags;
pub const datagram_recv_flags = datagram.datagram_recv_flags;
pub const validate_datagram_endpoint = datagram.validate_datagram_endpoint;
pub const validate_datagram_buffer_len = datagram.validate_datagram_buffer_len;
pub const prepare_datagram_send = datagram.prepare_datagram_send;
pub const prepare_datagram_recv = datagram.prepare_datagram_recv;
pub const finish_datagram_recv = datagram.finish_datagram_recv;

pub const Socket = if (is_windows) WindowsSocket else PosixSocket;
pub const AcceptState = if (is_windows) WindowsAcceptState else PosixAcceptState;

pub const PosixAcceptState = struct {};

pub const WindowsAcceptState = struct {
    accepted: WindowsSocket = .invalid,
    buffer: [128]u8 align(8) = @splat(0),
};

fn posix_address(endpoint: contract.Endpoint) std.posix.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, endpoint.port),
        .addr = std.mem.nativeToBig(u32, endpoint.addr),
    };
}

pub const PosixSocket = struct {
    fd: posix.Fd = .invalid,

    pub const invalid: PosixSocket = .{};

    pub fn is_valid(self: PosixSocket) bool {
        return self.fd.is_valid();
    }

    pub fn raw(self: PosixSocket) usize {
        if (!self.fd.is_valid()) return 0;
        return @intCast(self.fd.value);
    }

    pub fn create() errors.Error!PosixSocket {
        const fd = try posix.Runtime.socket_nonblocking(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM,
            0,
        );
        return .{ .fd = fd };
    }

    pub fn from_raw(raw_value: usize) errors.Error!PosixSocket {
        if (raw_value > @as(usize, std.math.maxInt(i32))) return error.InvalidArgument;
        const value: i32 = @intCast(raw_value);
        if (value < 0) return error.InvalidArgument;
        const socket: PosixSocket = .{ .fd = .{ .value = value } };
        try socket.configure();
        return socket;
    }

    pub fn configure(self: PosixSocket) errors.Error!void {
        if (try posix.configure_socket_failure(self.fd)) |failure| return failure.kind;
    }

    pub fn take_raw(self: *PosixSocket) usize {
        const result = self.raw();
        self.fd = .invalid;
        return result;
    }

    pub fn close(self: *PosixSocket) void {
        const fd = self.fd;
        self.fd = .invalid;
        if (!fd.is_valid()) return;
        posix.Runtime.close_fd(fd) catch {};
    }

    pub fn bind_endpoint_failure(
        self: *PosixSocket,
        endpoint: contract.Endpoint,
        failure: *?errors.Failure,
    ) errors.Error!void {
        return datagram.posix_datagram_bind(self.fd, endpoint, failure);
    }

    pub fn bind_endpoint(self: *PosixSocket, endpoint: contract.Endpoint) errors.Error!void {
        var ignored: ?errors.Failure = null;
        return self.bind_endpoint_failure(endpoint, &ignored);
    }

    pub fn bind_any_ephemeral(self: *PosixSocket) errors.Error!void {
        return self.bind_endpoint(contract.Endpoint.any(0));
    }

    pub fn listen(self: *PosixSocket, backlog: u32) errors.Error!void {
        return posix.Runtime.listen(self.fd, backlog);
    }

    pub fn local_endpoint_failure(
        self: *PosixSocket,
        failure: *?errors.Failure,
    ) errors.Error!contract.Endpoint {
        return datagram.posix_datagram_local_endpoint(self.fd, failure);
    }

    pub fn local_endpoint(self: *PosixSocket) errors.Error!contract.Endpoint {
        var ignored: ?errors.Failure = null;
        return self.local_endpoint_failure(&ignored);
    }

    pub fn shutdown_write(self: *PosixSocket) errors.Error!?errors.Failure {
        return posix_net.shutdown_result(self.fd, .write);
    }

    pub fn finish_connect(_: *PosixSocket) errors.Error!void {}

    pub fn connect_start(self: *PosixSocket, endpoint: contract.Endpoint) errors.Error!ConnectOutcome {
        var address = posix_address(endpoint);
        return switch (try posix_net.connect_start(self.fd, &address)) {
            .connected => .connected,
            .in_progress => .in_progress,
            .failure => |failure| .{ .failure = failure },
        };
    }

    pub fn connect_check(self: *PosixSocket) errors.Error!ConnectCheck {
        const value = try posix.Runtime.get_socket_error(self.fd);
        if (value == 0) return .connected;
        const raw_value: u32 = @intCast(value);
        if (std.enums.fromInt(std.posix.E, value)) |errno| {
            return .{ .failure = posix.failure_from_errno(errno) };
        }
        return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = raw_value },
        } };
    }

    pub fn accept_now(self: *PosixSocket) errors.Error!AcceptOutcome {
        switch (try posix_net.accept_result(self.fd)) {
            .accepted => |peer| return .{ .accepted_raw = @intCast(peer.value) },
            .would_block => return .would_block,
            .failure => |failure| return .{ .failure = failure },
        }
    }

    pub fn send_now(self: *PosixSocket, buf: []const u8) errors.Error!IoOutcome {
        switch (try posix_net.send_result(self.fd, buf)) {
            .progress => |amount| return .{ .progress = amount },
            .end_of_stream => return .{ .progress = 0 },
            .would_block => return .would_block,
            .failure => |failure| return .{ .failure = failure },
        }
    }

    pub fn recv_now(self: *PosixSocket, buf: []u8) errors.Error!IoOutcome {
        switch (try posix_net.recv_result(self.fd, buf)) {
            .progress => |amount| return .{ .progress = amount },
            .end_of_stream => return .end_of_stream,
            .would_block => return .would_block,
            .failure => |failure| return .{ .failure = failure },
        }
    }

    pub fn create_datagram_failure(failure: *?errors.Failure) errors.Error!PosixSocket {
        return .{ .fd = try datagram.posix_datagram_create(failure) };
    }

    pub fn create_datagram() errors.Error!PosixSocket {
        var ignored: ?errors.Failure = null;
        return create_datagram_failure(&ignored);
    }

    pub fn configure_datagram_failure(
        self: *PosixSocket,
        reuse_address: bool,
        broadcast: bool,
        failure: *?errors.Failure,
    ) errors.Error!void {
        return datagram.posix_datagram_configure(self.fd, reuse_address, broadcast, failure);
    }

    pub fn configure_datagram(
        self: *PosixSocket,
        reuse_address: bool,
        broadcast: bool,
    ) errors.Error!void {
        var ignored: ?errors.Failure = null;
        return self.configure_datagram_failure(reuse_address, broadcast, &ignored);
    }

    pub fn send_datagram_now(
        self: *PosixSocket,
        state: *DatagramSendState,
        buffer: []const u8,
    ) errors.Error!DatagramSendOutcome {
        _ = buffer;
        if (!self.fd.is_valid()) return error.InvalidArgument;
        const state_ptr: *PosixSendDatagramState = state;
        switch (try posix_net.sendmsg_datagram(self.fd, &state_ptr.msg_const, datagram_send_flags())) {
            .progress => |amount| return .{ .progress = amount },
            .would_block => return .would_block,
            .failure => |failure| return .{ .failure = failure },
        }
    }

    pub fn recv_datagram_now(
        self: *PosixSocket,
        state: *DatagramRecvState,
        buffer: []u8,
    ) errors.Error!DatagramRecvOutcome {
        if (!self.fd.is_valid()) return error.InvalidArgument;
        const state_ptr: *PosixRecvDatagramState = state;
        switch (try posix_net.recvmsg_datagram(self.fd, &state_ptr.msg, datagram_recv_flags())) {
            .progress => |raw_len| {
                const info = try finish_datagram_recv(state, buffer.len, raw_len, false);
                return .{ .progress = info };
            },
            .would_block => return .would_block,
            .failure => |failure| return .{ .failure = failure },
        }
    }
};

pub const WindowsSocket = struct {
    bound: if (is_windows) windows_sys.BoundSocket else void =
        if (is_windows) .{ .socket = .invalid } else {},
    bound_once: bool = false,

    pub const invalid: WindowsSocket = .{};

    pub fn is_valid(self: WindowsSocket) bool {
        if (comptime !is_windows) return false;
        if (comptime !is_windows) unreachable;
        return self.bound.is_valid();
    }

    pub fn raw(self: WindowsSocket) usize {
        if (comptime !is_windows) return 0;
        return self.bound.raw();
    }

    pub fn create() errors.Error!WindowsSocket {
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        const socket = try windows_net.socket_create();
        return .{ .bound = windows_sys.BoundSocket.init(socket) };
    }

    pub fn from_raw(raw_value: usize) errors.Error!WindowsSocket {
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        const sys = windows_sys;
        if (raw_value == 0 or raw_value == sys.Socket.invalid_raw) return error.InvalidArgument;
        return .{ .bound = sys.BoundSocket.init(sys.Socket.from_raw(raw_value)) };
    }

    pub fn configure(_: WindowsSocket) errors.Error!void {}

    pub fn take_raw(self: *WindowsSocket) usize {
        if (comptime !is_windows) return 0;
        if (comptime !is_windows) unreachable;
        const result = self.bound.raw();
        self.bound = .{ .socket = .invalid };
        self.bound_once = false;
        return result;
    }

    pub fn close(self: *WindowsSocket) void {
        if (comptime !is_windows) {
            self.* = .invalid;
            return;
        }
        if (comptime !is_windows) unreachable;
        if (self.bound.is_valid()) self.bound.close() catch {};
        self.bound = .{ .socket = .invalid };
        self.bound_once = false;
    }

    pub fn bind_endpoint_failure(
        self: *WindowsSocket,
        endpoint: contract.Endpoint,
        failure: *?errors.Failure,
    ) errors.Error!void {
        failure.* = null;
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        try datagram.windows_datagram.bind(self.bound.socket, endpoint, failure);
        self.bound_once = true;
    }

    pub fn bind_endpoint(self: *WindowsSocket, endpoint: contract.Endpoint) errors.Error!void {
        var ignored: ?errors.Failure = null;
        return self.bind_endpoint_failure(endpoint, &ignored);
    }

    pub fn bind_any_ephemeral(self: *WindowsSocket) errors.Error!void {
        return self.bind_endpoint(contract.Endpoint.any(0));
    }

    pub fn listen(self: *WindowsSocket, backlog: u32) errors.Error!void {
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        try windows_net.socket_listen(self.bound.socket, backlog);
    }

    pub fn local_endpoint_failure(
        self: *WindowsSocket,
        failure: *?errors.Failure,
    ) errors.Error!contract.Endpoint {
        failure.* = null;
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        return datagram.windows_datagram.local_endpoint(self.bound.socket, failure);
    }

    pub fn local_endpoint(self: *WindowsSocket) errors.Error!contract.Endpoint {
        var ignored: ?errors.Failure = null;
        return self.local_endpoint_failure(&ignored);
    }

    pub fn shutdown_write(self: *WindowsSocket) errors.Error!?errors.Failure {
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        return windows_net.socket_shutdown(self.bound.socket, windows_net.sd_send);
    }

    pub fn finish_connect(self: *WindowsSocket) errors.Error!void {
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        try windows_net.socket_set_connect_context(self.bound.socket);
    }

    pub fn connect_start(_: *WindowsSocket, _: contract.Endpoint) errors.Error!ConnectOutcome {
        return error.NotSupported;
    }

    pub fn connect_check(_: *WindowsSocket) errors.Error!ConnectCheck {
        return error.NotSupported;
    }

    pub fn accept_now(_: *WindowsSocket) errors.Error!AcceptOutcome {
        return error.NotSupported;
    }

    pub fn send_now(_: *WindowsSocket, _: []const u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn recv_now(_: *WindowsSocket, _: []u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn create_datagram_failure(failure: *?errors.Failure) errors.Error!WindowsSocket {
        failure.* = null;
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        const socket = try datagram.windows_datagram.create(failure);
        return .{ .bound = windows_sys.BoundSocket.init(socket) };
    }

    pub fn create_datagram() errors.Error!WindowsSocket {
        var ignored: ?errors.Failure = null;
        return create_datagram_failure(&ignored);
    }

    pub fn configure_datagram_failure(
        self: *WindowsSocket,
        reuse_address: bool,
        broadcast: bool,
        failure: *?errors.Failure,
    ) errors.Error!void {
        failure.* = null;
        if (comptime !is_windows) return error.NotSupported;
        if (comptime !is_windows) unreachable;
        return datagram.windows_datagram.configure(self.bound.socket, reuse_address, broadcast, failure);
    }

    pub fn configure_datagram(
        self: *WindowsSocket,
        reuse_address: bool,
        broadcast: bool,
    ) errors.Error!void {
        var ignored: ?errors.Failure = null;
        return self.configure_datagram_failure(reuse_address, broadcast, &ignored);
    }

    pub fn send_datagram_now(
        _: *WindowsSocket,
        _: *DatagramSendState,
        _: []const u8,
    ) errors.Error!DatagramSendOutcome {
        return error.NotSupported;
    }

    pub fn recv_datagram_now(
        _: *WindowsSocket,
        _: *DatagramRecvState,
        _: []u8,
    ) errors.Error!DatagramRecvOutcome {
        return error.NotSupported;
    }
};

pub fn submit_overlapped_datagram_send(
    socket: *Socket,
    state: *DatagramSendState,
    overlapped: *anyopaque,
) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    const sock = socket.bound.socket;
    const ov: *windows_sys.Overlapped = @ptrCast(@alignCast(overlapped));
    try windows_net.socket_sendto(sock, &state.wsabuf, &state.address, state.address_len, ov);
}

pub fn submit_overlapped_datagram_recv(
    socket: *Socket,
    state: *DatagramRecvState,
    overlapped: *anyopaque,
) errors.Error!contract.DatagramSubmitOutcome {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    const sock = socket.bound.socket;
    const ov: *windows_sys.Overlapped = @ptrCast(@alignCast(overlapped));
    return windows_net.socket_recvfrom(
        sock,
        &state.wsabuf,
        @ptrCast(&state.address),
        &state.source_len,
        &state.flags,
        ov,
    );
}

pub fn encode_endpoint(storage: *[16]u8, endpoint: contract.Endpoint) u32 {
    if (comptime is_windows) {
        const native: *windows_net.SockAddrIn = @ptrCast(@alignCast(storage));
        native.* = .{
            .port = std.mem.nativeToBig(u16, endpoint.port),
            .addr = std.mem.nativeToBig(u32, endpoint.addr),
        };
        return @intCast(@sizeOf(windows_net.SockAddrIn));
    } else {
        const native: *std.posix.sockaddr.in = @ptrCast(@alignCast(storage));
        native.* = posix_address(endpoint);
        return @intCast(@sizeOf(std.posix.sockaddr.in));
    }
}

pub fn prepare_accept(state: *AcceptState) errors.Error!void {
    if (comptime is_windows) {
        if (state.accepted.is_valid()) return error.Busy;
        state.accepted = try WindowsSocket.create();
    }
}

pub fn cleanup_accept(state: *AcceptState) void {
    if (comptime is_windows) state.accepted.close();
}

pub fn take_accepted(state: *AcceptState, listener: *Socket) errors.Error!usize {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    try windows_net.socket_set_accept_context(state.accepted.bound.socket, listener.bound.socket);
    return state.accepted.take_raw();
}

pub const AcceptPlan = if (is_windows) windows_net.AcceptExFn else void;
pub const ConnectPlan = if (is_windows) windows_net.ConnectExFn else void;

/// Request-owned encoded connect endpoint storage for stable overlapping submits.
pub const ConnectAddressState = struct {
    bytes: [16]u8 align(datagram.endpoint_address_align) = @splat(0),
    len: u32 = 0,
};

pub fn prepare_connect_endpoint(state: *ConnectAddressState, endpoint: contract.Endpoint) void {
    state.bytes = @splat(0);
    state.len = encode_endpoint(&state.bytes, endpoint);
}

pub fn validate_overlapped_accept(listener: *Socket, state: *AcceptState) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    if (!listener.is_valid()) return error.InvalidArgument;
    if (!state.accepted.is_valid()) return error.InvalidArgument;
}

pub fn probe_overlapped_accept(listener: *Socket, fail_extension: bool) errors.Error!AcceptPlan {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    if (fail_extension) return error.NotSupported;
    return windows_net.load_accept_extension(listener.bound.socket);
}

pub fn submit_overlapped_accept(
    listener: *Socket,
    state: *AcceptState,
    plan: AcceptPlan,
    overlapped: *anyopaque,
) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    try validate_overlapped_accept(listener, state);
    const raw_overlapped: *windows_sys.Overlapped = @ptrCast(@alignCast(overlapped));
    try windows_net.socket_accept(
        plan,
        listener.bound.socket,
        state.accepted.bound.socket,
        @ptrCast(&state.buffer),
        raw_overlapped,
    );
}

pub fn validate_overlapped_connect(socket: *Socket, address_len: u32) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    if (!socket.is_valid()) return error.InvalidArgument;
    if (address_len != @sizeOf(windows_net.SockAddrIn)) return error.InvalidArgument;
}

pub fn probe_overlapped_connect(socket: *Socket, fail_extension: bool) errors.Error!ConnectPlan {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    if (fail_extension) return error.NotSupported;
    return windows_net.load_connect_extension(socket.bound.socket);
}

pub fn bind_connect_ephemeral(socket: *Socket) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    if (!socket.bound_once) try socket.bind_any_ephemeral();
}

pub fn submit_overlapped_connect(
    socket: *Socket,
    address: *const anyopaque,
    address_len: u32,
    plan: ConnectPlan,
    overlapped: *anyopaque,
) errors.Error!void {
    if (comptime !is_windows) return error.NotSupported;
    if (comptime !is_windows) unreachable;
    try validate_overlapped_connect(socket, address_len);
    if (!socket.bound_once) try socket.bind_any_ephemeral();
    const native: *const windows_net.SockAddrIn = @ptrCast(@alignCast(address));
    const raw_overlapped: *windows_sys.Overlapped = @ptrCast(@alignCast(overlapped));
    try windows_net.socket_connect(plan, socket.bound.socket, native, raw_overlapped);
}
