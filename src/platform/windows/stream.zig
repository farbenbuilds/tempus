//! Windows IOCP stream submission helpers for TCP sockets and named pipes.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const socket_mod = @import("../socket.zig");
const pipe_mod = @import("../pipe.zig");
const sys = @import("sys.zig");
const windows = @import("../windows.zig");

pub fn supports_direct(_: *const windows.IocpBackend) bool {
    // IOCP has no descriptor readiness path; direct stream submissions
    // probe AcceptEx/ConnectEx before associating a wrapper with the port.
    return true;
}

pub fn submit_accept(
    self: *windows.IocpBackend,
    listener: *socket_mod.Socket,
    state: *socket_mod.AcceptState,
    token: u64,
) errors.Error!void {
    try socket_mod.validate_overlapped_accept(listener, state);
    const fail_extension = (self.config.test_fail_extension_bits &
        windows.test_extension_accept_bit) != 0;
    const accept_ex = try socket_mod.probe_overlapped_accept(listener, fail_extension);
    const slot = try self.reserve_slot(token, .socket_accept, listener.raw());
    sys.bind_socket(self.port, &listener.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    socket_mod.submit_overlapped_accept(
        listener,
        state,
        accept_ex,
        @ptrCast(&slot.overlapped),
    ) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
}

pub fn submit_connect(
    self: *windows.IocpBackend,
    sock: *socket_mod.Socket,
    address: *const anyopaque,
    address_len: u32,
    token: u64,
) errors.Error!void {
    try socket_mod.validate_overlapped_connect(sock, address_len);
    const fail_extension = (self.config.test_fail_extension_bits &
        windows.test_extension_connect_bit) != 0;
    const connect_ex = try socket_mod.probe_overlapped_connect(sock, fail_extension);
    const slot = try self.reserve_slot(token, .socket_connect, sock.raw());
    socket_mod.bind_connect_ephemeral(sock) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    sys.bind_socket(self.port, &sock.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    socket_mod.submit_overlapped_connect(
        sock,
        address,
        address_len,
        connect_ex,
        @ptrCast(&slot.overlapped),
    ) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
}

pub fn submit_send(
    self: *windows.IocpBackend,
    sock: *socket_mod.Socket,
    buf: []const u8,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
    const slot = try self.reserve_slot(token, .socket_send, sock.raw());
    sys.bind_socket(self.port, &sock.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    sys.submit_socket_send(sock.bound.socket, buf, &slot.overlapped) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
}

pub fn submit_recv(
    self: *windows.IocpBackend,
    sock: *socket_mod.Socket,
    buf: []u8,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
    const slot = try self.reserve_slot(token, .socket_recv, sock.raw());
    sys.bind_socket(self.port, &sock.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    sys.submit_socket_recv(sock.bound.socket, buf, &slot.overlapped) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
}

pub fn submit_pipe_read(
    self: *windows.IocpBackend,
    pipe: *pipe_mod.Handle,
    buf: []u8,
    token: u64,
) errors.Error!void {
    if (!pipe.is_valid()) return error.InvalidArgument;
    if (!pipe.kind.supports_async_stream()) return error.NotSupported;
    return self.submit_read(&pipe.bound, buf, 0, token);
}

pub fn submit_pipe_write(
    self: *windows.IocpBackend,
    pipe: *pipe_mod.Handle,
    buf: []const u8,
    token: u64,
) errors.Error!void {
    if (!pipe.is_valid()) return error.InvalidArgument;
    if (!pipe.kind.supports_async_stream()) return error.NotSupported;
    return self.submit_write(&pipe.bound, buf, 0, token);
}

pub fn watch_pipe(
    _: *windows.IocpBackend,
    _: *pipe_mod.Handle,
    _: contract.Interest,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}
