const std = @import("std");
const tempus = @import("tempus");

const platform = tempus.platform;
const posix = platform.posix;

/// Connected nonblocking loopback pair for readiness stream tests.
pub const Pair = struct {
    client: tempus.TcpSocket,
    peer: tempus.TcpSocket,

    pub fn close(self: *Pair) void {
        self.client.close();
        self.peer.close();
    }
};

fn closeQuiet(fd: posix.Fd) void {
    posix.Runtime.close_fd(fd) catch {};
}

pub fn open() !Pair {
    if (comptime platform.is_posix) {
        const listener_fd = try posix.Runtime.socket_nonblocking(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM,
            0,
        );
        defer closeQuiet(listener_fd);
        try posix.Runtime.bind_ephemeral_loopback(listener_fd);
        try posix.Runtime.listen(listener_fd, 4);
        const address = try posix.Runtime.getsockname(listener_fd);

        const client_fd = try posix.Runtime.socket_nonblocking(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM,
            0,
        );
        errdefer closeQuiet(client_fd);
        _ = try posix.Runtime.connect_nonblocking(client_fd, &address);

        var peer_fd: ?posix.Fd = null;
        var attempts: usize = 0;
        while (attempts < 200 and peer_fd == null) : (attempts += 1) {
            var poll_fd = [_]std.posix.pollfd{.{
                .fd = listener_fd.raw(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try std.posix.poll(&poll_fd, 5);
            if (ready == 0) continue;
            peer_fd = posix.Runtime.accept_nonblocking(listener_fd) catch |err| switch (err) {
                error.WouldBlock => null,
                else => return err,
            };
        }
        const accepted = peer_fd orelse return error.ExpectedAcceptedSocket;
        errdefer closeQuiet(accepted);

        return .{
            .client = try tempus.TcpSocket.from_raw(@intCast(client_fd.value)),
            .peer = try tempus.TcpSocket.from_raw(@intCast(accepted.value)),
        };
    } else {
        return error.NotSupported;
    }
}
