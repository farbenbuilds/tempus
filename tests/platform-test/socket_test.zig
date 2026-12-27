const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const posix = platform.posix;
const Socket = tempus.TcpSocket;
const Endpoint = tempus.TcpEndpoint;
const StreamLoop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else
    void;
const Stream = if (StreamLoop == void) void else tempus.tcp.StreamType(StreamLoop);
const io = std.testing.io;
const gpa = std.testing.allocator;

const io_budget: usize = 256;

fn sys_rc(raw: if (builtin.link_libc) isize else usize) isize {
    if (builtin.link_libc) return raw;
    return @bitCast(raw);
}

fn init_stream_loop(loop: *StreamLoop) !void {
    if (comptime platform.is_linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            posix.MonotonicClock{},
            .{ .preference = .force_epoll },
            .{},
        );
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, posix.MonotonicClock{}, .{});
    } else if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{});
    }
}

fn fcntl_get(fd: posix.Fd, cmd: i32) !usize {
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.fcntl(fd.value, cmd, @as(c_int, 0)))
    else
        sys_rc(std.posix.system.fcntl(fd.value, cmd, @as(usize, 0)));
    if (std.posix.errno(rc) != .SUCCESS) return error.FcntlFailed;
    std.debug.assert(rc >= 0);
    return @intCast(rc);
}

fn fcntl_set(fd: posix.Fd, cmd: i32, value: usize) !void {
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.fcntl(fd.value, cmd, @as(c_int, @intCast(value))))
    else
        sys_rc(std.posix.system.fcntl(fd.value, cmd, value));
    if (std.posix.errno(rc) != .SUCCESS) return error.FcntlFailed;
}

fn set_nosigpipe_value(fd: posix.Fd, value: c_int) !void {
    if (comptime @hasDecl(std.posix.SO, "NOSIGPIPE")) {
        var option = value;
        const len: std.posix.socklen_t = @intCast(@sizeOf(c_int));
        const bytes: [*]const u8 = @ptrCast(&option);
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.setsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.NOSIGPIPE,
                @ptrCast(bytes),
                len,
            ))
        else
            sys_rc(std.posix.system.setsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.NOSIGPIPE,
                bytes,
                len,
            ));
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    }
}

fn wait_fd(fd: posix.Fd, events: i16) !void {
    var fds = [_]std.posix.pollfd{.{
        .fd = fd.raw(),
        .events = events,
        .revents = 0,
    }};
    const ready = try std.posix.poll(&fds, 1000);
    if (ready == 0) return error.PollTimedOut;
}

fn accept_socket_with_budget(listener: *Socket) !Socket {
    var attempt: usize = 0;
    while (attempt < io_budget) : (attempt += 1) {
        try wait_fd(listener.fd, std.posix.POLL.IN);
        switch (try listener.accept_now()) {
            .accepted_raw => |raw| return Socket.from_raw(raw),
            .would_block => continue,
            .failure => return error.AcceptFailure,
        }
    }
    return error.AcceptTimedOut;
}

// FreeBSD returns the SO_NOSIGPIPE option bit (0x0800) instead of boolean 1,
// so the fixture checks enabled/disabled state and the returned option length.
fn expect_nosigpipe_option(fd: posix.Fd, enabled: bool) !void {
    if (comptime @hasDecl(std.posix.SO, "NOSIGPIPE")) {
        const expected_len: std.posix.socklen_t = @intCast(@sizeOf(c_int));
        var value: c_int = if (enabled) 0 else 1;
        var len: std.posix.socklen_t = expected_len;
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.getsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.NOSIGPIPE,
                @ptrCast(&value),
                &len,
            ))
        else
            sys_rc(std.posix.system.getsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.NOSIGPIPE,
                @as([*]u8, @ptrCast(&value)),
                &len,
            ));
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        try std.testing.expectEqual(expected_len, len);
        if (enabled) {
            try std.testing.expect(value != 0);
        } else {
            try std.testing.expectEqual(@as(c_int, 0), value);
        }
    }
}

fn accepted_socket_sigpipe_safe() !void {
    var listener = try Socket.create();
    defer listener.close();
    try listener.bind_any_ephemeral();
    try listener.listen(4);
    const endpoint = try listener.local_endpoint();
    try std.testing.expect(endpoint.port != 0);
    // The wildcard bind address is not a valid connect destination on FreeBSD.
    const connect_endpoint = Endpoint.loopback(endpoint.port);

    var client = try Socket.create();
    defer client.close();
    switch (try client.connect_start(connect_endpoint)) {
        .connected, .in_progress => {},
        .failure => return error.ConnectFailure,
    }

    var peer = try accept_socket_with_budget(&listener);
    defer peer.close();
    try expect_nosigpipe_option(peer.fd, true);

    client.close();
    var buffer: [8]u8 = @splat(0);
    var attempt: usize = 0;
    while (attempt < io_budget) : (attempt += 1) {
        try wait_fd(peer.fd, std.posix.POLL.IN);
        switch (try peer.recv_now(&buffer)) {
            .progress, .end_of_stream, .would_block, .failure => {},
        }
        switch (try peer.send_now("x")) {
            .progress, .would_block => continue,
            .end_of_stream => return error.UnexpectedEndOfStream,
            .failure => |failure| {
                try std.testing.expect(
                    failure.kind == error.BrokenPipe or failure.kind == error.ConnectionReset,
                );
                return;
            },
        }
    }
    return error.ExpectedBrokenPipe;
}

fn setup_failure_preserves_raw_errno() !void {
    const expected_raw: u32 = @intCast(@backingInt(std.posix.E.BADF));
    const pair = try posix.Runtime.pipe_nonblocking();
    posix.Runtime.close_fd(pair[0]) catch {};
    posix.Runtime.close_fd(pair[1]) catch {};
    const closed = pair[0];

    const nonblocking = (try posix.set_nonblocking_failure(closed)) orelse
        return error.ExpectedSetupFailure;
    try std.testing.expectEqual(error.Os, nonblocking.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, nonblocking.os.domain);
    try std.testing.expectEqual(expected_raw, nonblocking.os.value);

    const cloexec = (try posix.set_cloexec_failure(closed)) orelse
        return error.ExpectedSetupFailure;
    try std.testing.expectEqual(error.Os, cloexec.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, cloexec.os.domain);
    try std.testing.expectEqual(expected_raw, cloexec.os.value);

    if (comptime @hasDecl(std.posix.SO, "NOSIGPIPE")) {
        const nosigpipe = (try posix.set_nosigpipe_failure(closed)) orelse
            return error.ExpectedSetupFailure;
        try std.testing.expectEqual(error.Os, nosigpipe.kind);
        try std.testing.expectEqual(tempus.OsDomain.posix, nosigpipe.os.domain);
        try std.testing.expectEqual(expected_raw, nosigpipe.os.value);
    } else {
        try std.testing.expect((try posix.set_nosigpipe_failure(closed)) == null);
    }
}

fn datagram_sync_failure_capture() !void {
    const expected_raw: u32 = @intCast(@backingInt(std.posix.E.NOTSOCK));
    const sentinel: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .none, .value = 7 },
    };

    // A live pipe descriptor is a safe non-socket target that fails setup calls
    // deterministically without fabricating an invalid handle.
    const configure_pair = try posix.Runtime.pipe_nonblocking();
    defer posix.Runtime.close_fd(configure_pair[1]) catch {};
    var configure_sock: Socket = .{ .fd = configure_pair[0] };
    var failure: ?tempus.Failure = sentinel;
    try std.testing.expectError(
        error.Os,
        configure_sock.configure_datagram_failure(true, false, &failure),
    );
    const configure_failure = failure orelse return error.ExpectedRawFailure;
    try std.testing.expectEqual(error.Os, configure_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, configure_failure.os.domain);
    try std.testing.expectEqual(expected_raw, configure_failure.os.value);

    // Captured raw failure survives the caller's socket cleanup.
    configure_sock.close();
    try std.testing.expect(!configure_sock.is_valid());
    try std.testing.expectEqual(configure_failure, failure.?);

    // Broadcast configuration takes the same capture path.
    const broadcast_pair = try posix.Runtime.pipe_nonblocking();
    defer posix.Runtime.close_fd(broadcast_pair[1]) catch {};
    var broadcast_sock: Socket = .{ .fd = broadcast_pair[0] };
    failure = sentinel;
    try std.testing.expectError(
        error.Os,
        broadcast_sock.configure_datagram_failure(false, true, &failure),
    );
    try std.testing.expectEqual(configure_failure, failure.?);
    broadcast_sock.close();

    // Local-endpoint failure captures the same raw error before cleanup.
    const local_pair = try posix.Runtime.pipe_nonblocking();
    defer posix.Runtime.close_fd(local_pair[1]) catch {};
    var local_sock: Socket = .{ .fd = local_pair[0] };
    failure = sentinel;
    try std.testing.expectError(error.Os, local_sock.local_endpoint_failure(&failure));
    const local_failure = failure orelse return error.ExpectedRawFailure;
    try std.testing.expectEqual(error.Os, local_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, local_failure.os.domain);
    try std.testing.expectEqual(expected_raw, local_failure.os.value);
    local_sock.close();
}

fn datagram_failure_validation_and_success_clear() !void {
    const sentinel: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .none, .value = 7 },
    };
    var invalid_sock: Socket = .invalid;
    var failure: ?tempus.Failure = sentinel;
    try std.testing.expectError(
        error.InvalidArgument,
        invalid_sock.configure_datagram_failure(true, false, &failure),
    );
    try std.testing.expect(failure == null);
    failure = sentinel;
    try std.testing.expectError(
        error.InvalidArgument,
        invalid_sock.local_endpoint_failure(&failure),
    );
    try std.testing.expect(failure == null);

    var sock = try Socket.create_datagram();
    defer sock.close();
    failure = sentinel;
    try sock.configure_datagram_failure(true, true, &failure);
    try std.testing.expect(failure == null);
    try sock.bind_endpoint(Endpoint.loopback(0));
    failure = sentinel;
    const endpoint = try sock.local_endpoint_failure(&failure);
    try std.testing.expect(endpoint.port != 0);
    try std.testing.expectEqual(Endpoint.loopback_addr, endpoint.addr);
    try std.testing.expect(failure == null);
}

fn raw_unconfigured_socket() !posix.Fd {
    const fd = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    errdefer posix.Runtime.close_fd(fd) catch {};
    const flags = try fcntl_get(fd, std.posix.F.GETFL);
    const nonblock: usize = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try fcntl_set(fd, std.posix.F.SETFL, flags & ~nonblock);
    const fd_flags = try fcntl_get(fd, std.posix.F.GETFD);
    const cloexec: usize = @intCast(std.posix.FD_CLOEXEC);
    try fcntl_set(fd, std.posix.F.SETFD, fd_flags & ~cloexec);
    try set_nosigpipe_value(fd, 0);
    try expect_nosigpipe_option(fd, false);
    return fd;
}

fn expect_adopted_config(fd: posix.Fd) !void {
    const flags = try fcntl_get(fd, std.posix.F.GETFL);
    const nonblock: usize = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expect((flags & nonblock) != 0);
    const fd_flags = try fcntl_get(fd, std.posix.F.GETFD);
    const cloexec: usize = @intCast(std.posix.FD_CLOEXEC);
    try std.testing.expect((fd_flags & cloexec) != 0);
    try expect_nosigpipe_option(fd, true);
}

fn from_raw_configures_adopted_socket() !void {
    const fd = try raw_unconfigured_socket();
    defer posix.Runtime.close_fd(fd) catch {};
    const sock = try Socket.from_raw(@intCast(fd.value));
    try std.testing.expectEqual(fd.value, sock.fd.value);
    try expect_adopted_config(fd);
}

fn stream_adopt_configures_socket() !void {
    if (comptime StreamLoop == void) return;
    var loop: StreamLoop = undefined;
    try init_stream_loop(&loop);
    defer loop.deinit(gpa);
    const Close = struct {
        fn noop(_: *tempus.Handle) void {}
    };

    const fd_init = try raw_unconfigured_socket();
    defer posix.Runtime.close_fd(fd_init) catch {};
    const sock_init: Socket = .{ .fd = fd_init };
    var stream_init: Stream = undefined;
    try stream_init.init_adopted_in_place(&loop, io, sock_init, .{}, Close.noop, null);
    try expect_adopted_config(fd_init);

    const fd_adopt = try raw_unconfigured_socket();
    defer posix.Runtime.close_fd(fd_adopt) catch {};
    const sock_adopt: Socket = .{ .fd = fd_adopt };
    var stream_adopt: Stream = undefined;
    try stream_adopt.init_in_place(&loop, io, .{}, Close.noop, null);
    try stream_adopt.adopt(sock_adopt);
    try expect_adopted_config(fd_adopt);
    try std.testing.expect(stream_adopt.is_connected());
}

fn adopt_setup_failure_returns_typed_error() !void {
    const bad_fd: i32 = std.math.maxInt(i32);
    const raw: usize = @intCast(bad_fd);
    try std.testing.expectError(error.Os, Socket.from_raw(raw));

    if (comptime StreamLoop == void) return;
    var loop: StreamLoop = undefined;
    try init_stream_loop(&loop);
    defer loop.deinit(gpa);
    const Close = struct {
        fn noop(_: *tempus.Handle) void {}
    };
    const bad: Socket = .{ .fd = .{ .value = bad_fd } };

    var stream_init: Stream = undefined;
    try std.testing.expectError(
        error.Os,
        stream_init.init_adopted_in_place(&loop, io, bad, .{}, Close.noop, null),
    );

    var stream_adopt: Stream = undefined;
    try stream_adopt.init_in_place(&loop, io, .{}, Close.noop, null);
    try std.testing.expectError(error.Os, stream_adopt.adopt(bad));
    try std.testing.expect(!stream_adopt.is_connected());
}

fn large_backlog_returns_invalid_argument() !void {
    const too_large: u32 = @as(u32, @intCast(std.math.maxInt(i32))) + 1;
    var listener = try Socket.create();
    defer listener.close();
    try listener.bind_any_ephemeral();
    try std.testing.expectError(error.InvalidArgument, listener.listen(too_large));
    try listener.listen(8);

    if (comptime posix.is_posix) {
        const fd = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        defer posix.Runtime.close_fd(fd) catch {};
        try posix.Runtime.bind_ephemeral_loopback(fd);
        try std.testing.expectError(error.InvalidArgument, posix.Runtime.listen(fd, too_large));
        try posix.Runtime.listen(fd, 8);
    }
}

test "Platform socket: accepted socket sets SO_NOSIGPIPE and peer-close send is typed" {
    if (comptime posix.is_posix) try accepted_socket_sigpipe_safe();
}

test "Platform socket: socket option setup failures preserve raw errno" {
    if (comptime posix.is_posix) try setup_failure_preserves_raw_errno();
}

test "Platform socket: adopted from_raw descriptor sets nonblocking, CLOEXEC, and sigpipe safety" {
    if (comptime posix.is_posix) try from_raw_configures_adopted_socket();
}

test "Platform socket: StreamType adoption configures the descriptor" {
    if (comptime posix.is_posix) try stream_adopt_configures_socket();
}

test "Platform socket: adoption setup failures return typed errors" {
    if (comptime posix.is_posix) try adopt_setup_failure_returns_typed_error();
}

test "Platform socket: large backlog rejects with InvalidArgument" {
    if (comptime posix.is_posix or platform.is_windows) try large_backlog_returns_invalid_argument();
}

test "Platform socket: UDP configure and local-endpoint failures capture raw errno" {
    if (comptime posix.is_posix) try datagram_sync_failure_capture();
}

test "Platform socket: UDP failure validation and success clear captured errors" {
    if (comptime posix.is_posix or platform.is_windows) try datagram_failure_validation_and_success_clear();
}
