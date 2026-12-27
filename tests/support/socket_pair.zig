const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const posix = platform.posix;

pub const wait_timeout_ns: u64 = 10 * std.time.ns_per_s;

/// Connected nonblocking ephemeral pair for stream readiness tests.
pub const Pair = struct {
    client: tempus.TcpSocket,
    peer: tempus.TcpSocket,

    pub fn close(self: *Pair) void {
        self.client.close();
        self.peer.close();
    }
};

const SysResult = if (builtin.link_libc) c_int else usize;

fn sys_rc(raw: SysResult) isize {
    if (builtin.link_libc) return @intCast(raw);
    return @bitCast(raw);
}

// Local because this fixture is imported directly into the root test module,
// which cannot also import the support module root. Used by defer and setup
// errdefer cleanup, where close errors must not replace the real result.
fn close_quiet(fd: posix.Fd) void {
    posix.Runtime.close_fd(fd) catch {}; // Best-effort: cleanup preserves original result.
}

fn remaining_poll_ms(io: std.Io, deadline_ns: i96) ?i32 {
    const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
    if (now_ns >= deadline_ns) return null;
    const remaining_ns: u64 = @intCast(deadline_ns - now_ns);
    const rounded_ms = (remaining_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    const slice_ms = @min(rounded_ms, 50);
    if (slice_ms == 0) return 1;
    return @intCast(slice_ms);
}

fn deadline_from(io: std.Io, timeout_ns: u64) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(timeout_ns));
}

/// Waits for actual kernel readiness on a descriptor with a bounded deadline.
pub fn wait_fd(io: std.Io, fd: posix.Fd, events: i16, timeout_ns: u64) !i16 {
    if (!fd.is_valid()) return error.InvalidArgument;
    const deadline_ns = deadline_from(io, timeout_ns);
    // Bounded by the monotonic deadline check below.
    while (true) {
        const timeout_ms = remaining_poll_ms(io, deadline_ns) orelse return error.WaitTimeout;
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = fd.raw(),
            .events = events,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&poll_fds, timeout_ms);
        if (ready == 0) continue;
        if ((poll_fds[0].revents & std.posix.POLL.NVAL) != 0) return error.PollInvalidFd;
        return poll_fds[0].revents;
    }
}

fn send_until_blocked(fd: posix.Fd, bytes: []const u8, max_attempts: usize) !bool {
    var attempts: usize = 0;
    while (attempts < max_attempts) : (attempts += 1) {
        switch (try posix.Runtime.send_nonblocking(fd, bytes)) {
            .progress => continue,
            .would_block => return true,
            .end_of_stream => return false,
        }
    }
    return false;
}

/// Fills a client socket until even a one-byte send would block. Local
/// socketpair backpressure stays full until the peer reads instead of clearing
/// through TCP acknowledgements before a readiness write is submitted.
pub fn fill_client_send_buffer(fd: posix.Fd) !void {
    const bulk: [4096]u8 = @splat('x');
    const tail: [1]u8 = .{'x'};
    if (!try send_until_blocked(fd, &bulk, 4096)) return error.ExpectedWouldBlock;
    if (!try send_until_blocked(fd, &tail, 8192)) return error.ExpectedWouldBlock;
}

/// Drains all currently buffered peer bytes until receive would block.
pub fn drain_peer(peer: posix.Fd) !void {
    var scratch: [8192]u8 = @splat(0);
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        switch (try posix.Runtime.recv_nonblocking(peer, &scratch)) {
            .progress => continue,
            .would_block, .end_of_stream => return,
        }
    }
    return error.ExpectedWouldBlock;
}

/// Reads exactly `buffer.len` bytes from actual socket readiness within a
/// bounded deadline.
pub fn read_exact(io: std.Io, fd: posix.Fd, buffer: []u8, timeout_ns: u64) !void {
    if (!fd.is_valid()) return error.InvalidArgument;
    const deadline_ns = deadline_from(io, timeout_ns);
    var filled: usize = 0;
    while (filled < buffer.len) {
        const timeout_ms = remaining_poll_ms(io, deadline_ns) orelse return error.WaitTimeout;
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = fd.raw(),
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&poll_fds, timeout_ms);
        if (ready == 0) continue;
        if ((poll_fds[0].revents & std.posix.POLL.NVAL) != 0) return error.PollInvalidFd;
        switch (try posix.Runtime.recv_nonblocking(fd, buffer[filled..])) {
            .progress => |amount| {
                if (amount == 0) return error.UnexpectedEndOfStream;
                filled += amount;
            },
            .would_block => continue,
            .end_of_stream => return error.UnexpectedEndOfStream,
        }
    }
}

/// Waits until the peer observes orderly EOF and no unread data remains.
pub fn expect_peer_eof(io: std.Io, fd: posix.Fd, timeout_ns: u64) !void {
    if (!fd.is_valid()) return error.InvalidArgument;
    const deadline_ns = deadline_from(io, timeout_ns);
    var scratch: [1]u8 = @splat(0);
    // Bounded by the monotonic deadline check below.
    while (true) {
        const timeout_ms = remaining_poll_ms(io, deadline_ns) orelse return error.WaitTimeout;
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = fd.raw(),
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&poll_fds, timeout_ms);
        if (ready == 0) continue;
        if ((poll_fds[0].revents & std.posix.POLL.NVAL) != 0) return error.PollInvalidFd;
        switch (try posix.Runtime.recv_nonblocking(fd, &scratch)) {
            .end_of_stream => return,
            .would_block => continue,
            .progress => return error.UnexpectedPeerData,
        }
    }
}

/// Verifies a descriptor is closed directly through the OS instead of relying
/// on asynchronous loopback EOF delivery.
pub fn expect_fd_closed(fd: posix.Fd) !void {
    if (!fd.is_valid()) return error.InvalidArgument;
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.fcntl(fd.value, std.posix.F.GETFD, @as(c_int, 0)))
    else
        sys_rc(std.posix.system.fcntl(fd.value, std.posix.F.GETFD, @as(usize, 0)));
    const errno = std.posix.errno(rc);
    if (errno == .BADF) return;
    if (errno == .SUCCESS) {
        // Best-effort cleanup: already returning LeakedDescriptor; close to avoid leaking.
        posix.Runtime.close_fd(fd) catch {};
        return error.LeakedDescriptor;
    }
    return error.UnexpectedFdState;
}

/// Connected nonblocking anonymous local stream pair for deterministic POSIX
/// readiness backpressure fixtures. It creates no filesystem socket name.
pub fn open_backpressure() !Pair {
    if (comptime platform.is_posix) {
        if (comptime @TypeOf(std.posix.system.socketpair) == void) return error.NotSupported;
        var raw: [2]std.posix.fd_t = undefined;
        const rc = sys_rc(std.posix.system.socketpair(
            std.posix.AF.UNIX,
            std.posix.SOCK.STREAM,
            0,
            &raw,
        ));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return posix.map_errno(errno);
        std.debug.assert(rc >= 0);
        const first: posix.Fd = .{ .value = @intCast(raw[0]) };
        const second: posix.Fd = .{ .value = @intCast(raw[1]) };
        errdefer close_quiet(first);
        errdefer close_quiet(second);
        const client = try tempus.TcpSocket.from_raw(@intCast(first.value));
        const peer = try tempus.TcpSocket.from_raw(@intCast(second.value));
        return .{ .client = client, .peer = peer };
    } else {
        return error.NotSupported;
    }
}

pub fn open() !Pair {
    if (comptime platform.is_posix) {
        const listener_fd = try posix.Runtime.socket_nonblocking(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM,
            0,
        );
        defer close_quiet(listener_fd);
        try posix.Runtime.bind_ephemeral_loopback(listener_fd);
        try posix.Runtime.listen(listener_fd, 4);
        const address = try posix.Runtime.getsockname(listener_fd);

        const client_fd = try posix.Runtime.socket_nonblocking(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM,
            0,
        );
        errdefer close_quiet(client_fd);
        _ = try posix.Runtime.connect_nonblocking(client_fd, &address);

        const io = std.testing.io;
        const deadline_ns = deadline_from(io, wait_timeout_ns);
        var peer_fd: ?posix.Fd = null;
        // Bounded by the monotonic deadline check below.
        while (peer_fd == null) {
            const timeout_ms = remaining_poll_ms(io, deadline_ns) orelse
                return error.ExpectedAcceptedSocket;
            var poll_fd = [_]std.posix.pollfd{.{
                .fd = listener_fd.raw(),
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try std.posix.poll(&poll_fd, timeout_ms);
            if (ready == 0) continue;
            peer_fd = posix.Runtime.accept_nonblocking(listener_fd) catch |err| switch (err) {
                error.WouldBlock => null,
                else => return err,
            };
        }
        const accepted = peer_fd orelse return error.ExpectedAcceptedSocket;
        errdefer close_quiet(accepted);

        return .{
            .client = try tempus.TcpSocket.from_raw(@intCast(client_fd.value)),
            .peer = try tempus.TcpSocket.from_raw(@intCast(accepted.value)),
        };
    } else {
        return error.NotSupported;
    }
}
