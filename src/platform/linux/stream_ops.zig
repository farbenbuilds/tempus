//! Linux stream submit, watch, rearm, cancel, and finish helper bodies.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const io_uring = @import("../io_uring.zig");
const io_uring_state = @import("../io_uring/state.zig");
const io_uring_datagram = @import("../io_uring/datagram.zig");
const posix = @import("../posix.zig");
const socket_mod = @import("../socket.zig");
const pipe_mod = @import("../pipe.zig");

pub const StreamWait = struct {
    token: u64 = 0,
    fd: posix.Fd = .invalid,
};

fn find_stream_wait(comptime Self: type, self: *Self, token: u64) ?*StreamWait {
    for (self.stream_waits) |*wait| {
        if (wait.token == token) return wait;
    }
    return null;
}

fn find_free_stream_wait(comptime Self: type, self: *Self) ?*StreamWait {
    for (self.stream_waits) |*wait| {
        if (wait.token == 0) return wait;
    }
    return null;
}

fn find_poll_slot(backend: *io_uring.IoUringBackend, token: u64) ?io_uring_state.OpId {
    for (backend.state.oneshots, 0..) |slot, index| {
        if (slot.get_state() == .unused or slot.token != token) continue;
        if (slot.op_kind != @backingInt(io_uring_state.OpKind.poll_add)) continue;
        if (slot.get_state() == .cancel_requested or slot.get_flags().discard_completion) continue;
        return .{ .index = @intCast(index), .generation = slot.generation };
    }
    return null;
}

fn discard_poll(backend: *io_uring.IoUringBackend, token: u64) errors.Error!void {
    const id = find_poll_slot(backend, token) orelse return;
    const slot = &backend.state.oneshots[@intCast(id.index)];
    var flags = slot.get_flags();
    flags.discard_completion = true;
    slot.set_flags(flags);
    backend.cancel_oneshot(id) catch |err| {
        flags.discard_completion = false;
        slot.set_flags(flags);
        return err;
    };
}

pub fn stream_submit_accept(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    state: *socket_mod.AcceptState,
    token: u64,
) errors.Error!void {
    _ = state;
    if (!sock.is_valid()) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().accept) return error.NotSupported;
            const flags: u32 = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
            _ = try backend.submit_accept(sock.fd, null, null, flags, token);
        },
        .epoll => return error.NotSupported,
    }
}

pub fn stream_submit_connect(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    address: *const anyopaque,
    address_len: u32,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid() or address_len == 0) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().connect) return error.NotSupported;
            const server: *const std.posix.sockaddr = @ptrCast(@alignCast(address));
            const len: std.posix.socklen_t = @intCast(address_len);
            _ = try backend.submit_connect(sock.fd, server, len, token);
        },
        .epoll => return error.NotSupported,
    }
}

pub fn stream_submit_send(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    buf: []const u8,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid()) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().send_recv) return error.NotSupported;
            _ = try backend.submit_send(sock.fd, buf, 0, token);
        },
        .epoll => return error.NotSupported,
    }
}

pub fn stream_submit_recv(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    buf: []u8,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid()) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().send_recv) return error.NotSupported;
            _ = try backend.submit_recv(sock.fd, buf, 0, token);
        },
        .epoll => return error.NotSupported,
    }
}

pub fn stream_submit_sendmsg(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    state: *socket_mod.DatagramSendState,
    buf: []const u8,
    token: u64,
) errors.Error!void {
    _ = buf;
    if (!sock.is_valid()) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().sendmsg) return error.NotSupported;
            _ = try io_uring_datagram.submit_sendmsg(
                backend,
                sock.fd,
                &state.msg_const,
                socket_mod.datagram_send_flags(),
                token,
            );
        },
        .epoll => return error.NotSupported,
    }
}

pub fn stream_submit_recvmsg(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    state: *socket_mod.DatagramRecvState,
    buf: []const u8,
    token: u64,
) errors.Error!contract.DatagramSubmitOutcome {
    _ = buf;
    if (!sock.is_valid()) return error.InvalidArgument;
    switch (self.impl) {
        .io_uring => |*backend| {
            if (!backend.capabilities().recvmsg) return error.NotSupported;
            _ = try io_uring_datagram.submit_recvmsg(
                backend,
                sock.fd,
                &state.msg,
                socket_mod.datagram_recv_flags(),
                token,
            );
            return .pending;
        },
        .epoll => return error.NotSupported,
    }
}

fn stream_watch_fd(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    interest: contract.Interest,
    token: u64,
) errors.Error!void {
    switch (self.impl) {
        .epoll => |*backend| {
            if (interest.oneshot) {
                _ = try backend.register_fd(fd, interest, token);
                return;
            }
            _ = try backend.register_stream_fd(fd, interest, token);
        },
        .io_uring => |*backend| {
            if (find_stream_wait(Self, self, token) != null) return error.AlreadyExists;
            const wait = find_free_stream_wait(Self, self) orelse return error.QueueFull;
            _ = try backend.submit_poll_add(fd, interest, token);
            wait.* = .{ .token = token, .fd = fd };
        },
    }
}

pub fn stream_watch(
    comptime Self: type,
    self: *Self,
    sock: *socket_mod.Socket,
    interest: contract.Interest,
    token: u64,
) errors.Error!void {
    if (!sock.is_valid()) return error.InvalidArgument;
    return stream_watch_fd(Self, self, sock.fd, interest, token);
}

pub fn stream_watch_pipe(
    comptime Self: type,
    self: *Self,
    pipe: *pipe_mod.Handle,
    interest: contract.Interest,
    token: u64,
) errors.Error!void {
    if (!pipe.is_valid()) return error.InvalidArgument;
    return stream_watch_fd(Self, self, pipe.posix_fd(), interest, token);
}

pub fn stream_rearm(
    comptime Self: type,
    self: *Self,
    token: u64,
    interest: contract.Interest,
) errors.Error!void {
    var failure: ?errors.Failure = null;
    return stream_rearm_failure(Self, self, token, interest, &failure);
}

pub fn stream_rearm_failure(
    comptime Self: type,
    self: *Self,
    token: u64,
    interest: contract.Interest,
    failure: *?errors.Failure,
) errors.Error!void {
    switch (self.impl) {
        .epoll => |*backend| {
            backend.faults.last_failure = null;
            backend.rearm_token(token, interest) catch |err| {
                failure.* = backend.faults.last_failure;
                return err;
            };
        },
        .io_uring => |*backend| {
            const wait = find_stream_wait(Self, self, token) orelse return error.InvalidArgument;
            try discard_poll(backend, token);
            _ = try backend.submit_poll_add(wait.fd, interest, token);
        },
    }
}

pub fn stream_cancel(comptime Self: type, self: *Self, token: u64) errors.Error!void {
    return self.cancel_token(token);
}

pub fn stream_finish(comptime Self: type, self: *Self, token: u64) errors.Error!void {
    var failure: ?errors.Failure = null;
    return stream_finish_failure(Self, self, token, &failure);
}

pub fn stream_finish_failure(
    comptime Self: type,
    self: *Self,
    token: u64,
    failure: *?errors.Failure,
) errors.Error!void {
    switch (self.impl) {
        .epoll => |*backend| {
            backend.faults.last_failure = null;
            backend.finish_token_strict(token) catch |err| {
                failure.* = backend.faults.last_failure;
                return err;
            };
        },
        .io_uring => |*backend| {
            if ((token & contract.TokenNamespace.wait_flag) == 0) return;
            const wait = find_stream_wait(Self, self, token) orelse return error.InvalidArgument;
            try discard_poll(backend, token);
            wait.* = .{};
        },
    }
}

pub fn stream_force_finish(comptime Self: type, self: *Self, token: u64) void {
    switch (self.impl) {
        .epoll => |*backend| backend.finish_token_force(token),
        .io_uring => {},
    }
}
