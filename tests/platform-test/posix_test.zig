const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const is_kqueue_target = platform.is_kqueue and @sizeOf(usize) >= 8;

const kqueue = if (is_kqueue_target) platform.kqueue else struct {};

const accept_budget: usize = 100_000;

const recv_budget: usize = 4096;

fn expect_errno(errno: std.posix.E, expected: tempus.Error) !void {
    try std.testing.expectEqual(expected, posix.map_errno(errno));
}

const ReadyEventBackend = struct {
    pub const Event = contract.ReadyEvent;

    ready: [4]contract.ReadyEvent = @splat(.{}),
    len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!ReadyEventBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *ReadyEventBackend) void {
        self.len = 0;
    }

    pub fn poll(self: *ReadyEventBackend, timeout_ns: ?u64) error{OutOfMemory}![]const Event {
        _ = timeout_ns;
        return self.ready[0..self.len];
    }

    pub fn wake(self: *ReadyEventBackend) void {
        _ = self;
    }
};

fn wait_fd(fd: posix.Fd, events: i16) !void {
    var fds = [_]std.posix.pollfd{.{
        .fd = fd.raw(),
        .events = events,
        .revents = 0,
    }};
    const ready = try std.posix.poll(&fds, 1000);
    if (ready == 0) return error.PollTimedOut;
}

fn accept_with_budget(listener: posix.Fd) !posix.Fd {
    var attempt: usize = 0;
    while (attempt < accept_budget) : (attempt += 1) {
        try wait_fd(listener, std.posix.POLL.IN);
        const peer = posix.Runtime.accept_nonblocking(listener) catch |err| {
            if (err != error.WouldBlock) return err;
            continue;
        };
        return peer;
    }
    return error.AcceptTimedOut;
}

fn runtime_clock() !void {
    const clock: posix.MonotonicClock = .{};
    const first = clock.now();
    const second = clock.now();
    try std.testing.expect(first > 0);
    try std.testing.expect(second >= first);
}

fn runtime_pipe_roundtrip() !void {
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    try std.testing.expect(pair[0].is_valid());
    try std.testing.expect(pair[1].is_valid());
    try std.testing.expect(pair[0].raw() >= 0);

    var buffer: [16]u8 = @splat(0);
    const empty = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expect(empty == .would_block);

    const written = try posix.Runtime.write_nonblocking(pair[1], "tempus");
    try std.testing.expectEqual(@as(usize, 6), written.progress);
    const read = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expectEqual(@as(usize, 6), read.progress);
    try std.testing.expectEqualStrings("tempus", buffer[0..6]);

    try posix.Runtime.set_nonblocking(pair[1]);
    try posix.Runtime.set_cloexec(pair[0]);
    const duplicate = try posix.Runtime.dup_cloexec(pair[1]);
    defer support.close_fd_quiet(duplicate);
    const second_write = try posix.Runtime.write_nonblocking(duplicate, "!");
    try std.testing.expectEqual(@as(usize, 1), second_write.progress);
    const second_read = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expectEqual(@as(usize, 1), second_read.progress);
    try std.testing.expectEqual(@as(u8, '!'), buffer[0]);
}

fn runtime_invalid_fds() !void {
    const invalid = posix.Fd.invalid;
    var buffer: [4]u8 = @splat(0);
    var address: std.posix.sockaddr.in = .{ .port = 0, .addr = 0 };
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.set_nonblocking(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.set_cloexec(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.close_fd(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.dup_cloexec(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.read_nonblocking(invalid, &buffer));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.write_nonblocking(invalid, &buffer));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.recv_nonblocking(invalid, &buffer));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.send_nonblocking(invalid, &buffer));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.listen(invalid, 1));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.accept_nonblocking(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.bind_ephemeral_loopback(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.getsockname(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.get_socket_error(invalid));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.shutdown_socket(invalid, .both));
    try std.testing.expectError(error.InvalidArgument, posix.Runtime.connect_nonblocking(invalid, &address));
}

fn runtime_tcp_loopback() !void {
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 8);
    const bound = try posix.Runtime.getsockname(listener);
    try std.testing.expect(std.mem.bigToNative(u16, bound.port) != 0);

    const client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(client);
    const outcome = try posix.Runtime.connect_nonblocking(client, &bound);
    try std.testing.expect(outcome == .connected or outcome == .in_progress);

    const peer = try accept_with_budget(listener);
    defer support.close_fd_quiet(peer);
    try std.testing.expectEqual(@as(i32, 0), try posix.Runtime.get_socket_error(client));

    const sent = try posix.Runtime.send_nonblocking(client, "ping");
    try std.testing.expectEqual(@as(usize, 4), sent.progress);
    var buffer: [8]u8 = @splat(0);
    var received: ?usize = null;
    var attempt: usize = 0;
    while (attempt < recv_budget and received == null) : (attempt += 1) {
        try wait_fd(peer, std.posix.POLL.IN);
        switch (try posix.Runtime.recv_nonblocking(peer, &buffer)) {
            .progress => |amount| received = amount,
            .would_block => continue,
            .end_of_stream => return error.UnexpectedEndOfStream,
        }
    }
    try std.testing.expectEqual(@as(?usize, 4), received);
    try std.testing.expectEqualStrings("ping", buffer[0..4]);

    try posix.Runtime.shutdown_socket(client, .write);
    try std.testing.expectEqual(@as(i32, 0), try posix.Runtime.get_socket_error(peer));
    const peer_name = try posix.Runtime.getsockname(peer);
    try std.testing.expect(std.mem.bigToNative(u16, peer_name.port) != 0);
}

fn runtime_sigpipe_safe_send() !void {
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 8);
    const bound = try posix.Runtime.getsockname(listener);

    const client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(client);
    _ = try posix.Runtime.connect_nonblocking(client, &bound);
    {
        const peer = try accept_with_budget(listener);
        support.close_fd_quiet(peer);
    }

    // Without SIGPIPE suppression the first send after the peer closes kills
    // the process instead of returning a typed error.
    var buffer: [8]u8 = @splat(0);
    var attempt: usize = 0;
    while (attempt < recv_budget) : (attempt += 1) {
        try wait_fd(client, std.posix.POLL.IN);
        _ = posix.Runtime.recv_nonblocking(client, &buffer) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionReset => {},
            else => return err,
        };

        const sent = posix.Runtime.send_nonblocking(client, "x") catch |err| switch (err) {
            error.BrokenPipe, error.ConnectionReset => return,
            else => return err,
        };
        switch (sent) {
            .progress, .would_block => {},
            .end_of_stream => return error.UnexpectedEndOfStream,
        }
    }
    return error.ExpectedBrokenPipe;
}

test "Platform contract: fixed layouts, packing, and helpers hold" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(contract.Interest));
    try std.testing.expectEqual(@as(u8, 0), @backingInt(contract.Interest{}));
    const interest: contract.Interest = .{
        .readable = true,
        .writable = true,
        .oneshot = true,
        .error_event = true,
        .hangup = true,
        .rdhup = true,
    };
    try std.testing.expectEqual(@as(u8, 0b0011_1111), @backingInt(interest));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(contract.ReadyEvent));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(contract.ReadyEvent));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(contract.ReadyEvent, "token"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(contract.ReadyEvent, "interest"));
    try std.testing.expectEqual(@as(usize, 9), @offsetOf(contract.ReadyEvent, "flags"));
    try std.testing.expectEqual(@as(usize, 10), @offsetOf(contract.ReadyEvent, "reserved"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(contract.ReadyEvent, "result_code"));
    var ready: contract.ReadyEvent = .{ .token = 0x0102_0304_0506_0708 };
    try std.testing.expectEqual(@as(u8, 0), ready.interest);
    ready.set_interest(interest);
    try std.testing.expectEqual(interest, ready.get_interest());
    try std.testing.expectEqual(@as(u8, 0b0011_1111), ready.interest);

    try std.testing.expectEqual(@as(usize, 2), @sizeOf(contract.RingCapabilities));
    const baseline: contract.RingCapabilities = .{
        .poll_add = true,
        .timeout = true,
        .async_cancel = true,
        .accept = true,
        .connect = true,
        .send_recv = true,
        .read_write = true,
    };
    try std.testing.expect(baseline.has_baseline());
    try std.testing.expectEqual(@as(u16, 0x007f), contract.RingCapabilities.baseline_mask);
    try std.testing.expectEqual(contract.RingCapabilities.baseline_mask, @backingInt(baseline));
    var missing = baseline;
    missing.timeout = false;
    try std.testing.expect(!missing.has_baseline());
    const optional_only: contract.RingCapabilities = .{ .multishot_accept = true, .provided_buffers = true };
    try std.testing.expect(!optional_only.has_baseline());

    try std.testing.expectEqual(@as(u8, 0), @backingInt(contract.BackendKind.io_uring));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(contract.BackendKind.fake));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(contract.LinuxBackendPreference.force_epoll));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(contract.RingSetupStatus.unexpected));
}

test "Platform contract: Linux backend decision matrix has no forced fallback" {
    const full: contract.RingCapabilities = .{
        .poll_add = true,
        .timeout = true,
        .async_cancel = true,
        .accept = true,
        .connect = true,
        .send_recv = true,
        .read_write = true,
    };

    const partial: contract.RingCapabilities = .{ .poll_add = true };
    try std.testing.expectEqual(
        contract.BackendKind.epoll,
        try contract.decide_linux_backend(.force_epoll, .unexpected, partial),
    );
    try std.testing.expectEqual(
        contract.BackendKind.epoll,
        try contract.decide_linux_backend(.force_epoll, .resource_exhausted, full),
    );
    try std.testing.expectEqual(
        contract.BackendKind.io_uring,
        try contract.decide_linux_backend(.auto, .ready, full),
    );
    try std.testing.expectEqual(
        contract.BackendKind.epoll,
        try contract.decide_linux_backend(.auto, .ready, partial),
    );
    const fallback_statuses = [_]contract.RingSetupStatus{ .unavailable, .blocked, .missing_baseline };
    for (fallback_statuses) |status| {
        try std.testing.expectEqual(
            contract.BackendKind.epoll,
            try contract.decide_linux_backend(.auto, status, full),
        );
    }
    try std.testing.expectError(
        error.OutOfMemory,
        contract.decide_linux_backend(.auto, .resource_exhausted, full),
    );
    try std.testing.expectError(
        error.Os,
        contract.decide_linux_backend(.auto, .unexpected, full),
    );
    try std.testing.expectEqual(
        contract.BackendKind.io_uring,
        try contract.decide_linux_backend(.force_io_uring, .ready, full),
    );
    try std.testing.expectError(
        error.NotSupported,
        contract.decide_linux_backend(.force_io_uring, .ready, partial),
    );
    try std.testing.expectError(
        error.NotSupported,
        contract.decide_linux_backend(.force_io_uring, .unavailable, full),
    );
    try std.testing.expectError(
        error.NotSupported,
        contract.decide_linux_backend(.force_io_uring, .missing_baseline, full),
    );
    try std.testing.expectError(
        error.AccessDenied,
        contract.decide_linux_backend(.force_io_uring, .blocked, full),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        contract.decide_linux_backend(.force_io_uring, .resource_exhausted, full),
    );
    try std.testing.expectError(
        error.Os,
        contract.decide_linux_backend(.force_io_uring, .unexpected, full),
    );
}

test "Platform contract: user data packs fields and rejects invalid tags" {
    const tags = [_]contract.UserDataTag{ .wake, .timeout, .oneshot, .cancel, .multishot };
    for (tags, 0..) |tag, index| {
        const raw = contract.UserData.encode(@intCast(index + 1), @intCast(index + 7), tag);
        const decoded = contract.UserData.decode(raw) orelse return error.ExpectedDecoded;
        try std.testing.expectEqual(@as(u24, @intCast(index + 1)), decoded.index);
        try std.testing.expectEqual(@as(u32, @intCast(index + 7)), decoded.generation);
        try std.testing.expectEqual(tag, decoded.tag);
    }

    const boundaries = contract.UserData.encode(
        std.math.maxInt(u24),
        std.math.maxInt(u32),
        .multishot,
    );
    try std.testing.expectEqual(@as(u64, 0x04ff_ffff_ffff_ffff), boundaries);
    const decoded = contract.UserData.decode(boundaries) orelse return error.ExpectedDecoded;
    try std.testing.expectEqual(@as(u24, std.math.maxInt(u24)), decoded.index);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), decoded.generation);
    try std.testing.expectEqual(contract.UserDataTag.multishot, decoded.tag);
    try std.testing.expectEqual(@as(?contract.UserData.Decoded, null), contract.UserData.decode(@as(u64, 5) << 56));
    try std.testing.expectEqual(@as(?contract.UserData.Decoded, null), contract.UserData.decode(std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(u8, 0), @backingInt(contract.UserDataTag.wake));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(contract.UserDataTag.cancel));
}

test "Platform contract: validate_backend accepts Fake and ReadyEvent backends" {
    contract.validate_backend(support.FakeBackend);
    contract.validate_backend(ReadyEventBackend);
}

test "Platform posix: path, timeout, and fd helpers are pure and bounded" {
    try std.testing.expectEqual(@as(usize, 4096), posix.max_path_len);
    try std.testing.expectError(error.InvalidArgument, posix.validate_path(""));
    var exact: [posix.max_path_len]u8 = @splat('a');
    try posix.validate_path(&exact);
    var too_long: [posix.max_path_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidArgument, posix.validate_path(&too_long));
    try std.testing.expectError(error.InvalidArgument, posix.validate_path("a\x00b"));

    try std.testing.expectEqual(@as(i32, -1), posix.timeout_ns_to_poll_ms(null));
    try std.testing.expectEqual(@as(i32, 0), posix.timeout_ns_to_poll_ms(0));
    try std.testing.expectEqual(@as(i32, 1), posix.timeout_ns_to_poll_ms(1));
    try std.testing.expectEqual(@as(i32, 1), posix.timeout_ns_to_poll_ms(999_999));
    try std.testing.expectEqual(@as(i32, 1), posix.timeout_ns_to_poll_ms(1_000_000));
    try std.testing.expectEqual(@as(i32, 2), posix.timeout_ns_to_poll_ms(1_000_001));
    const max_ms: u64 = @intCast(std.math.maxInt(i32));
    try std.testing.expectEqual(std.math.maxInt(i32), posix.timeout_ns_to_poll_ms(max_ms * 1_000_000));
    try std.testing.expectEqual(std.math.maxInt(i32), posix.timeout_ns_to_poll_ms(max_ms * 1_000_000 + 1));
    try std.testing.expectEqual(std.math.maxInt(i32), posix.timeout_ns_to_poll_ms(std.math.maxInt(u64)));

    const invalid = posix.Fd.invalid;
    try std.testing.expectEqual(@as(i32, -1), posix.Fd.invalid_value);
    try std.testing.expectEqual(@as(i32, -1), invalid.raw());
    try std.testing.expect(!invalid.is_valid());
    const valid: posix.Fd = .{ .value = 0 };
    try std.testing.expect(valid.is_valid());
    try std.testing.expectEqual(@as(i32, 0), valid.raw());
}

test "Platform posix: errno mapping preserves taxonomy and raw codes" {
    try expect_errno(.AGAIN, error.WouldBlock);
    try expect_errno(.INTR, error.Interrupted);
    try expect_errno(.PIPE, error.BrokenPipe);
    try expect_errno(.CONNREFUSED, error.ConnectionRefused);
    try expect_errno(.CONNRESET, error.ConnectionReset);
    try expect_errno(.TIMEDOUT, error.Timeout);
    try expect_errno(.CANCELED, error.Canceled);
    try expect_errno(.ACCES, error.AccessDenied);
    try expect_errno(.PERM, error.AccessDenied);
    try expect_errno(.NOENT, error.NotFound);
    try expect_errno(.EXIST, error.AlreadyExists);
    try expect_errno(.INVAL, error.InvalidArgument);
    try expect_errno(.NOMEM, error.OutOfMemory);
    try expect_errno(.OPNOTSUPP, error.NotSupported);
    try expect_errno(.SUCCESS, error.Os);
    if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
        try expect_errno(std.posix.E.WOULDBLOCK, error.WouldBlock);
    }
    if (comptime @hasField(std.posix.E, "NOTSUP")) {
        try expect_errno(std.posix.E.NOTSUP, error.NotSupported);
    }

    const again_raw: tempus.RawOsCode = .{
        .domain = .posix,
        .value = @intCast(@backingInt(std.posix.E.AGAIN)),
    };
    try std.testing.expectEqual(error.WouldBlock, posix.map_posix_raw(again_raw));
    try std.testing.expectEqual(error.Os, posix.map_posix_raw(.{ .domain = .windows, .value = again_raw.value }));
    try std.testing.expectEqual(error.Os, posix.map_posix_raw(.{}));
    try std.testing.expectEqual(error.Os, posix.map_posix_raw(.{ .domain = .posix, .value = 99_999 }));
    try std.testing.expectEqual(error.Os, posix.map_posix_raw(.{ .domain = .posix, .value = 0xffff_ffff }));

    const failure_cases = [_]struct { errno: std.posix.E, expected: tempus.Error }{
        .{ .errno = .AGAIN, .expected = error.WouldBlock },
        .{ .errno = .INTR, .expected = error.Interrupted },
        .{ .errno = .PIPE, .expected = error.BrokenPipe },
        .{ .errno = .CONNREFUSED, .expected = error.ConnectionRefused },
        .{ .errno = .TIMEDOUT, .expected = error.Timeout },
        .{ .errno = .ACCES, .expected = error.AccessDenied },
    };
    for (failure_cases) |case| {
        const failure = posix.failure_from_errno(case.errno);
        try std.testing.expectEqual(case.expected, failure.kind);
        try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
        try std.testing.expectEqual(@as(u32, @intCast(@backingInt(case.errno))), failure.os.value);
    }
}

test "Platform posix: MonotonicClock is gated to POSIX" {
    if (comptime posix.is_posix) {
        try std.testing.expect(posix.MonotonicClock != void);
    } else {
        try std.testing.expect(posix.MonotonicClock == void);
    }
}

test "Platform posix: target flags match compile-time target" {
    try std.testing.expectEqual(builtin.target.os.tag == .linux, platform.is_linux);
    try std.testing.expectEqual(builtin.target.os.tag == .macos, platform.is_macos);
    try std.testing.expectEqual(builtin.target.os.tag == .windows, platform.is_windows);
    try std.testing.expectEqual(posix.is_posix, platform.is_posix);
}

test "Platform posix: unsupported runtime returns NotSupported on non-POSIX targets" {
    if (comptime !posix.is_posix) {
        try std.testing.expectError(error.NotSupported, posix.Runtime.pipe_nonblocking());
        try std.testing.expectError(error.NotSupported, posix.Runtime.socket_nonblocking(0, 0, 0));
        try std.testing.expectError(error.NotSupported, posix.Runtime.close_fd(.invalid));
        var buffer: [1]u8 = @splat(0);
        try std.testing.expectError(error.NotSupported, posix.Runtime.read_nonblocking(.invalid, &buffer));
    }
}

test "Platform posix: runtime clock, pipe, dup, and invalid fd contracts" {
    if (comptime posix.is_posix) {
        try runtime_clock();
        try runtime_pipe_roundtrip();
        try runtime_invalid_fds();
    }
}

test "Platform posix: runtime loopback TCP connect, accept, send, and recv" {
    if (comptime posix.is_posix) {
        try runtime_tcp_loopback();
    }
}

test "Platform posix: send_nonblocking suppresses SIGPIPE on closed peers" {
    if (comptime posix.is_posix) {
        try runtime_sigpipe_safe_send();
    }
}

test "Platform signatures: POSIX option helpers take concrete option names" {
    comptime {
        std.debug.assert(@TypeOf(posix.set_socket_bool_failure) ==
            fn (posix.Fd, u32, bool) tempus.Error!?tempus.Failure);
        std.debug.assert(@TypeOf(posix.UnsupportedRuntime.set_socket_bool_failure) ==
            fn (posix.Fd, u32, bool) tempus.Error!?tempus.Failure);
    }
}

fn kqueue_change_count_bounds() !void {
    try std.testing.expectEqual(@as(c_int, 0), try kqueue.types.checked_change_count(0));
    const max_count: usize = @intCast(std.math.maxInt(c_int));
    try std.testing.expectEqual(
        @as(c_int, std.math.maxInt(c_int)),
        try kqueue.types.checked_change_count(max_count),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        kqueue.types.checked_change_count(max_count + 1),
    );
}

fn kqueue_timespec_boundaries() !void {
    const ns_per_s = std.time.ns_per_s;
    const max_ns = std.math.maxInt(u64);
    const saturated = kqueue.types.split_timeout_ns(max_ns, 5);
    try std.testing.expectEqual(@as(u64, 5), saturated.sec);
    try std.testing.expectEqual(@as(u64, ns_per_s - 1), saturated.nsec);
    const exact_second = kqueue.types.split_timeout_ns(5 * ns_per_s + ns_per_s - 1, 5);
    try std.testing.expectEqual(@as(u64, 5), exact_second.sec);
    try std.testing.expectEqual(@as(u64, ns_per_s - 1), exact_second.nsec);
    const over = kqueue.types.split_timeout_ns(6 * ns_per_s, 5);
    try std.testing.expectEqual(@as(u64, 5), over.sec);
    try std.testing.expectEqual(@as(u64, ns_per_s - 1), over.nsec);
    const second_type = @TypeOf(@as(std.c.timespec, undefined).sec);
    const max_seconds: u64 = @intCast(std.math.maxInt(second_type));
    const expected = kqueue.types.split_timeout_ns(max_ns, max_seconds);
    const actual = kqueue.types.timespec_from_ns(max_ns);
    try std.testing.expectEqual(@as(@TypeOf(actual.sec), @intCast(expected.sec)), actual.sec);
    try std.testing.expectEqual(@as(@TypeOf(actual.nsec), @intCast(expected.nsec)), actual.nsec);
}

test "Platform kqueue types: apply_changes count rejects c_int overflow" {
    if (comptime is_kqueue_target) try kqueue_change_count_bounds();
}

test "Platform kqueue types: timespec_from_ns saturates and handles max u64" {
    if (comptime is_kqueue_target) try kqueue_timespec_boundaries();
}
