//! Overlapped WSARecvFrom/WSASendTo slot binding for UDP.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const socket_mod = @import("../socket.zig");
const sys = @import("sys.zig");

const IocpBackend = @import("../windows.zig").IocpBackend;

pub fn stream_submit_sendmsg(
    self: *IocpBackend,
    sock: *socket_mod.Socket,
    state: *socket_mod.DatagramSendState,
    buf: []const u8,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid() or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
    const slot = try self.reserve_slot(token, .socket_send_to, sock.raw());
    sys.bind_socket(self.port, &sock.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    socket_mod.submit_overlapped_datagram_send(sock, state, @ptrCast(&slot.overlapped)) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
}

pub fn stream_submit_recvmsg(
    self: *IocpBackend,
    sock: *socket_mod.Socket,
    state: *socket_mod.DatagramRecvState,
    buf: []const u8,
    token: u64,
) errors.Error!contract.DatagramSubmitOutcome {
    if (!sock.is_valid() or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
    const slot = try self.reserve_slot(token, .socket_recv_from, sock.raw());
    slot.datagram_len = @intCast(buf.len);
    sys.bind_socket(self.port, &sock.bound) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    const outcome = socket_mod.submit_overlapped_datagram_recv(
        sock,
        state,
        @ptrCast(&slot.overlapped),
    ) catch |err| {
        self.rollback_slot(slot);
        return err;
    };
    if (outcome == .immediate_truncated) {
        // WSARecvFrom reported WSAEMSGSIZE synchronously, so no completion
        // packet will arrive; release the IOCP slot and let the driver
        // deliver the truncated result from the request-owned recv state.
        self.rollback_slot(slot);
        return .immediate_truncated;
    }
    return .pending;
}
