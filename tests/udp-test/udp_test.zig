const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const Loop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;
const UdpSocket = if (Loop == void) void else tempus.UdpSocketType(Loop);
const Endpoint = tempus.UdpEndpoint;
const SendRequest = tempus.UdpSendRequest;
const ReceiveRequest = tempus.UdpReceiveRequest;
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn init_loop(loop: *Loop, force_epoll: bool) !void {
    const config: tempus.LoopConfig = .{
        .handle_capacity_max = 32,
        .completion_capacity_max = 64,
        .stream_op_capacity_max = 32,
        .poll_event_batch_max = 64,
        .completion_batch_max = 32,
    };
    if (comptime platform.is_linux) {
        if (force_epoll) {
            try loop.init_in_place_with_backend_config(
                gpa,
                platform.posix.MonotonicClock{},
                .{ .preference = .force_epoll },
                config,
            );
            return;
        }
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, config);
    }
}

fn wait(
    loop: *Loop,
    comptime Context: type,
    context: *Context,
    comptime predicate: fn (*Context) bool,
) !void {
    return support.wait_for(Loop, loop, io, context, predicate, support.io_wait_timeout_ns);
}

fn expect_failure(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

const Guard = struct {
    data: [16]u8 = @splat(0),
    sentinel: [16]u8 = @splat(0xA5),
};

const ExchangeCtx = struct {
    loop: *Loop,
    server: *UdpSocket,
    client: *UdpSocket,
    send_calls: usize = 0,
    recv_calls: usize = 0,
    send_result: ?Result = null,
    recv_result: ?Result = null,
    source: Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,
    guard: Guard = .{},
    close_calls: usize = 0,
    server_close_calls: usize = 0,
    client_close_calls: usize = 0,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    socket_valid_at_close: bool = true,

    fn record(self: *ExchangeCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_send(req: *SendRequest) void {
        const self: *ExchangeCtx = @ptrCast(@alignCast(req.userdata.?));
        self.send_calls += 1;
        self.send_result = req.result();
        self.record('s');
    }

    fn on_recv(req: *ReceiveRequest) void {
        const self: *ExchangeCtx = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
        self.source = req.source;
        self.message_len = req.message_len;
        self.truncated = req.truncated;
        self.record('r');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *ExchangeCtx = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.server.handle)) {
            self.server_close_calls += 1;
            self.socket_valid_at_close = self.server.socket.is_valid();
            self.record('S');
        } else if (@intFromPtr(h) == @intFromPtr(&self.client.handle)) {
            self.client_close_calls += 1;
            self.record('C');
        } else {
            self.close_calls += 1;
        }
    }
};

fn exchange_done(ctx: *ExchangeCtx) bool {
    return ctx.send_calls >= 1 and ctx.recv_calls >= 1;
}

fn close_done(ctx: *ExchangeCtx) bool {
    return ctx.server_close_calls >= 1 and ctx.client_close_calls >= 1;
}

fn expect_progress(result: Result, expected: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

fn loopback_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var ctx: ExchangeCtx = .{ .loop = &loop, .server = &server, .client = &client };
    try server.init_in_place(&loop, io, .{}, ExchangeCtx.on_close, &ctx);
    try client.init_in_place(&loop, io, .{}, ExchangeCtx.on_close, &ctx);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    const server_ep = try server.local_endpoint();
    const client_ep = try client.local_endpoint();
    try std.testing.expect(server_ep.port != 0 and client_ep.port != 0);
    try std.testing.expect(server_ep.port != client_ep.port or server_ep.addr != client_ep.addr);

    var send_req: SendRequest = undefined;
    var recv_req: ReceiveRequest = undefined;

    // Exact-size datagram.
    send_req.init_in_place(ExchangeCtx.on_send, &ctx);
    recv_req.init_in_place(ExchangeCtx.on_recv, &ctx);
    try server.receive(&recv_req, &ctx.guard.data);
    try client.send(&send_req, "ping", server_ep);
    try wait(&loop, ExchangeCtx, &ctx, exchange_done);
    try expect_progress(ctx.send_result.?, 4);
    try expect_progress(ctx.recv_result.?, 4);
    try std.testing.expect(ctx.source.eql(client_ep));
    try std.testing.expectEqual(@as(u64, 4), ctx.message_len);
    try std.testing.expect(!ctx.truncated);
    try std.testing.expectEqualStrings("ping", ctx.guard.data[0..4]);
    for (ctx.guard.sentinel) |byte| try std.testing.expectEqual(@as(u8, 0xA5), byte);

    // Empty datagram is a successful zero-byte progress, not EOF.
    ctx.send_calls = 0;
    ctx.recv_calls = 0;
    ctx.send_result = null;
    ctx.recv_result = null;
    ctx.message_len = 99;
    ctx.truncated = true;
    send_req.init_in_place(ExchangeCtx.on_send, &ctx);
    recv_req.init_in_place(ExchangeCtx.on_recv, &ctx);
    try server.receive(&recv_req, &ctx.guard.data);
    try client.send(&send_req, "", server_ep);
    try wait(&loop, ExchangeCtx, &ctx, exchange_done);
    try expect_progress(ctx.send_result.?, 0);
    try expect_progress(ctx.recv_result.?, 0);
    try std.testing.expectEqual(@as(u64, 0), ctx.message_len);
    try std.testing.expect(!ctx.truncated);
    try std.testing.expect(ctx.source.eql(client_ep));
    for (ctx.guard.sentinel) |byte| try std.testing.expectEqual(@as(u8, 0xA5), byte);

    // Oversized datagram is truncated into the caller buffer without over-read.
    ctx.send_calls = 0;
    ctx.recv_calls = 0;
    ctx.send_result = null;
    ctx.recv_result = null;
    send_req.init_in_place(ExchangeCtx.on_send, &ctx);
    recv_req.init_in_place(ExchangeCtx.on_recv, &ctx);
    const oversized = "0123456789abcdefghijklmnopqrstuv";
    try server.receive(&recv_req, ctx.guard.data[0..8]);
    try client.send(&send_req, oversized, server_ep);
    try wait(&loop, ExchangeCtx, &ctx, exchange_done);
    try expect_progress(ctx.send_result.?, oversized.len);
    try expect_progress(ctx.recv_result.?, 8);
    if (comptime platform.is_linux) {
        try std.testing.expectEqual(@as(u64, oversized.len), ctx.message_len);
    } else {
        try std.testing.expectEqual(@as(u64, 8), ctx.message_len);
    }
    try std.testing.expect(ctx.truncated);
    try std.testing.expect(ctx.source.eql(client_ep));
    try std.testing.expectEqualStrings(oversized[0..8], ctx.guard.data[0..8]);
    for (ctx.guard.sentinel) |byte| try std.testing.expectEqual(@as(u8, 0xA5), byte);

    try server.close();
    try client.close();
    try wait(&loop, ExchangeCtx, &ctx, close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.client_close_calls);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expect(!loop.alive());
}

test "UDP: loopback exact, empty, oversized sentinel, source, and close" {
    if (comptime Loop != void) try loopback_scenario(false);
}

test "UDP: forced epoll readiness fallback performs loopback exchange" {
    if (comptime platform.is_linux) try loopback_scenario(true);
}

const CancelCtx = struct {
    loop: *Loop,
    server: *UdpSocket,
    client: *UdpSocket,
    recv_calls: usize = 0,
    recv_result: ?Result = null,
    server_close_calls: usize = 0,
    client_close_calls: usize = 0,
    socket_valid_at_close: bool = true,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *CancelCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_recv(req: *ReceiveRequest) void {
        const self: *CancelCtx = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
        self.record('r');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *CancelCtx = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.server.handle)) {
            self.server_close_calls += 1;
            self.socket_valid_at_close = self.server.socket.is_valid();
            self.record('S');
        } else {
            self.client_close_calls += 1;
            self.record('C');
        }
    }
};

fn recv_done(ctx: *CancelCtx) bool {
    return ctx.recv_calls >= 1;
}

fn cancel_close_done(ctx: *CancelCtx) bool {
    return ctx.server_close_calls >= 1 and ctx.client_close_calls >= 1;
}

test "UDP: active receive cancellation settles once with backend code" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var ctx: CancelCtx = .{ .loop = &loop, .server = &server, .client = &client };
    try server.init_in_place(&loop, io, .{}, CancelCtx.on_close, &ctx);
    try client.init_in_place(&loop, io, .{}, CancelCtx.on_close, &ctx);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));

    var req: ReceiveRequest = undefined;
    req.init_in_place(CancelCtx.on_recv, &ctx);
    var buf: [8]u8 = @splat(0);
    try server.receive(&req, &buf);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try server.cancel(&req.request));
    try wait(&loop, CancelCtx, &ctx, recv_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.recv_calls);
    const failure = try expect_failure(ctx.recv_result.?, error.Canceled);
    switch (loop.backend.active_kind()) {
        .epoll, .kqueue => {
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .io_uring => {
            try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 125), failure.os.value);
        },
        .iocp => {
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 995), failure.os.value);
        },
        else => {},
    }
    try std.testing.expectEqual(tempus.RequestCancelOutcome.not_submitted, try server.cancel(&req.request));

    try server.close();
    try client.close();
    try wait(&loop, CancelCtx, &ctx, cancel_close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP: close drains active receive with Canceled before close callback" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, true);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var ctx: CancelCtx = .{ .loop = &loop, .server = &server, .client = &client };
    try server.init_in_place(&loop, io, .{}, CancelCtx.on_close, &ctx);
    try client.init_in_place(&loop, io, .{}, CancelCtx.on_close, &ctx);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));

    var req: ReceiveRequest = undefined;
    req.init_in_place(CancelCtx.on_recv, &ctx);
    var buf: [8]u8 = @splat(0);
    try server.receive(&req, &buf);
    try server.close();
    try client.close();
    try wait(&loop, CancelCtx, &ctx, cancel_close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.recv_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.server_close_calls);
    _ = try expect_failure(ctx.recv_result.?, error.Canceled);
    var recv_index: ?usize = null;
    var close_index: ?usize = null;
    for (ctx.order[0..ctx.order_len], 0..) |code, index| {
        if (code == 'r') recv_index = index;
        if (code == 'S') close_index = index;
    }
    try std.testing.expect(recv_index != null and close_index != null);
    try std.testing.expect(recv_index.? < close_index.?);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expect(!loop.alive());
}

test "UDP: colliding bind captures raw OS failure and retry clears it" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var owner: UdpSocket = undefined;
    var contender: UdpSocket = undefined;
    try owner.init_in_place(&loop, io, .{}, noop_close, null);
    try contender.init_in_place(&loop, io, .{ .reuse_address = false }, noop_close, null);
    try owner.bind(Endpoint.loopback(0));
    const occupied = try owner.local_endpoint();
    try std.testing.expect(occupied.port != 0);
    try std.testing.expect(owner.last_failure() == null);
    try std.testing.expect(contender.last_failure() == null);

    try std.testing.expectError(error.Os, contender.bind(occupied));
    const failure = contender.last_failure() orelse return error.ExpectedRawFailure;
    const expected_domain: tempus.OsDomain = if (comptime platform.is_windows) .windows else .posix;
    const expected_value: u32 = if (comptime platform.is_windows)
        10048
    else
        @intCast(@backingInt(std.posix.E.ADDRINUSE));
    try std.testing.expectEqual(error.Os, failure.kind);
    try std.testing.expectEqual(expected_domain, failure.os.domain);
    try std.testing.expectEqual(expected_value, failure.os.value);
    try std.testing.expectEqual(tempus.UdpState.initial, contender.state());
    try std.testing.expect(!contender.socket.is_valid());

    // Validation must not retain the earlier raw failure or invent an OS code.
    try std.testing.expectError(error.InvalidArgument, contender.local_endpoint());
    try std.testing.expect(contender.last_failure() == null);

    // Retrying the same socket after cleanup binds a fresh ephemeral loopback port.
    try contender.bind(Endpoint.loopback(0));
    try std.testing.expect(contender.last_failure() == null);
    const retried = try contender.local_endpoint();
    try std.testing.expect(retried.port != 0);
    try std.testing.expect(retried.port != occupied.port or retried.addr != occupied.addr);

    try owner.close();
    try contender.close();
    wait_closed(&loop);
    try std.testing.expect(!loop.alive());
}

test "UDP: validation rejects invalid endpoints, bound state, and duplicate binds" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, true);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    try server.init_in_place(&loop, io, .{}, noop_close, null);
    var send_req: SendRequest = undefined;
    send_req.init_in_place(noop_send, null);
    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(noop_recv, null);
    var buf: [8]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, server.send(&send_req, "x", Endpoint.loopback(1)));
    try std.testing.expectError(error.InvalidArgument, server.receive(&recv_req, &buf));

    try server.bind(Endpoint.loopback(0));
    try std.testing.expectError(error.Busy, server.bind(Endpoint.loopback(0)));
    try std.testing.expectError(
        error.InvalidArgument,
        server.send(&send_req, "x", Endpoint.loopback(0)),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, send_req.request.load_control_atomic().state);

    try server.receive(&recv_req, &buf);
    var second: ReceiveRequest = undefined;
    second.init_in_place(noop_recv, null);
    try std.testing.expectError(error.Busy, server.receive(&second, &buf));
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try server.cancel(&recv_req.request),
    );

    const bound = try server.local_endpoint();
    var duplicate: UdpSocket = undefined;
    try duplicate.init_in_place(&loop, io, .{}, noop_close, null);
    try std.testing.expectError(error.Os, duplicate.bind(bound));
    try std.testing.expectEqual(tempus.UdpState.initial, duplicate.state());
    try std.testing.expect(!duplicate.socket.is_valid());

    try server.close();
    wait_closed(&loop);
    try std.testing.expect(!loop.alive());
}

fn noop_close(_: *tempus.Handle) void {}
fn noop_send(_: *SendRequest) void {}
fn noop_recv(_: *ReceiveRequest) void {}

fn wait_closed(loop: *Loop) void {
    var attempts: usize = 0;
    while (loop.alive() and attempts < 16) : (attempts += 1) loop.run_now(io) catch break;
}
