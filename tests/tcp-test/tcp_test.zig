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
const Stream = if (Loop == void) void else tempus.tcp.StreamType(Loop);
const Listener = if (Loop == void) void else tempus.tcp.ListenerType(Loop);
const Endpoint = tempus.TcpEndpoint;
const Socket = tempus.TcpSocket;
const AcceptRequest = tempus.TcpAcceptRequest;
const ConnectRequest = tempus.TcpConnectRequest;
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

fn handle_closed(handle: *tempus.Handle) bool {
    return !handle.slot.is_valid();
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

fn expect_progress(result: Result, amount: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(amount, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

const Basic = struct {
    loop: *Loop,
    listener: Listener = undefined,
    client: Stream = undefined,
    server: Stream = undefined,
    accept_req: AcceptRequest = undefined,
    connect_req: ConnectRequest = undefined,
    server_read_req: Stream.ReadRequest = undefined,
    server_read2_req: Stream.ReadRequest = undefined,
    server_write_req: Stream.WriteRequest = undefined,
    client_write_req: Stream.WriteRequest = undefined,
    client_read_req: Stream.ReadRequest = undefined,
    client_shutdown_req: Stream.ShutdownRequest = undefined,
    client_buf: [8]u8 = @splat(0),
    server_buf: [8]u8 = @splat(0),
    server_buf2: [8]u8 = @splat(0),
    connect_error: ?tempus.Error = null,
    accept_error: ?tempus.Error = null,
    server_read_len: usize = 0,
    server_read_results: [2]Result = @splat(.{ .progress = .{ .amount = 0 } }),
    server_write_ok: bool = false,
    client_write_ok: bool = false,
    client_read_result: ?Result = null,
    shutdown_error: ?tempus.Error = null,
    listener_close_calls: usize = 0,
    client_close_calls: usize = 0,
    server_close_calls: usize = 0,
    listener_socket_valid_at_close: bool = true,
    client_socket_valid_at_close: bool = true,
    server_socket_valid_at_close: bool = true,
    accept_took_socket: bool = false,
    connect_calls: usize = 0,
    shutdown_calls: usize = 0,

    fn on_connect(req: *ConnectRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.connect_calls += 1;
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn on_accept(req: *AcceptRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => {
                var sock = req.take_socket() catch |err| {
                    self.accept_error = err;
                    return;
                };
                self.accept_took_socket = true;
                self.server.init_adopted_in_place(
                    self.loop,
                    io,
                    sock,
                    .{},
                    on_close,
                    self,
                ) catch |err| {
                    self.accept_error = err;
                    sock.close();
                    return;
                };
                self.server.start(true) catch |err| {
                    self.accept_error = err;
                    return;
                };
                self.server.read(&self.server_read_req, &self.server_buf) catch |err| {
                    self.accept_error = err;
                };
            },
            .failure => |failure| self.accept_error = failure.kind,
        }
    }

    fn on_client_write(req: *Stream.WriteRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.client_write_ok = true,
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn on_server_read(req: *Stream.ReadRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        const index = self.server_read_len;
        self.server_read_results[index] = req.result();
        self.server_read_len += 1;
        if (index == 0) {
            switch (req.result()) {
                .progress => {
                    self.server.write(&self.server_write_req, "pong") catch |err| {
                        self.accept_error = err;
                    };
                },
                .failure => |failure| self.accept_error = failure.kind,
            }
            self.server.read(&self.server_read2_req, &self.server_buf2) catch |err| {
                self.accept_error = err;
            };
        }
    }

    fn on_server_write(req: *Stream.WriteRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.server_write_ok = true,
            .failure => |failure| self.accept_error = failure.kind,
        }
    }

    fn on_client_read(req: *Stream.ReadRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.client_read_result = req.result();
    }

    fn on_shutdown(req: *Stream.ShutdownRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.shutdown_calls += 1;
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.shutdown_error = failure.kind,
        }
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *Basic = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.listener.handle)) {
            self.listener_close_calls += 1;
            self.listener_socket_valid_at_close = self.listener.socket.is_valid();
        } else if (@intFromPtr(h) == @intFromPtr(&self.client.core.handle)) {
            self.client_close_calls += 1;
            self.client_socket_valid_at_close = self.client.core.transport.socket.is_valid();
        } else if (@intFromPtr(h) == @intFromPtr(&self.server.core.handle)) {
            self.server_close_calls += 1;
            self.server_socket_valid_at_close = self.server.core.transport.socket.is_valid();
        } else {
            std.debug.assert(false);
        }
    }
};

fn basic_session_ready(ctx: *Basic) bool {
    return ctx.accept_error != null or ctx.connect_error != null or
        (ctx.accept_took_socket and ctx.client.is_connected());
}

fn basic_write_done(ctx: *Basic) bool {
    return ctx.client_write_ok or ctx.connect_error != null or ctx.accept_error != null;
}

fn basic_ping_pong_done(ctx: *Basic) bool {
    return ctx.client_read_result != null or ctx.accept_error != null or ctx.connect_error != null;
}

fn basic_shutdown_done(ctx: *Basic) bool {
    return (ctx.shutdown_calls >= 1 and ctx.server_read_len >= 2) or
        ctx.accept_error != null or ctx.connect_error != null or ctx.shutdown_error != null;
}

fn basic_close_done(ctx: *Basic) bool {
    return ctx.listener_close_calls >= 1 and ctx.client_close_calls >= 1 and
        ctx.server_close_calls >= 1;
}

fn basic_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var ctx: Basic = .{ .loop = &loop };
    try ctx.listener.init_in_place(&loop, io, .{}, Basic.on_close, &ctx);
    try ctx.listener.listen(Endpoint.loopback(0), 8);
    const bound = try ctx.listener.local_endpoint();
    try std.testing.expect(bound.port != 0);

    ctx.accept_req.init_in_place(Basic.on_accept, &ctx);
    ctx.server_read_req.init_in_place(Basic.on_server_read, &ctx);
    ctx.server_read2_req.init_in_place(Basic.on_server_read, &ctx);
    ctx.server_write_req.init_in_place(Basic.on_server_write, &ctx);
    ctx.server_read_req.init_in_place(Basic.on_server_read, &ctx);
    ctx.client_write_req.init_in_place(Basic.on_client_write, &ctx);
    ctx.client_read_req.init_in_place(Basic.on_client_read, &ctx);
    ctx.client_shutdown_req.init_in_place(Basic.on_shutdown, &ctx);
    try ctx.listener.accept(&ctx.accept_req);

    try ctx.client.init_in_place(&loop, io, .{}, Basic.on_close, &ctx);
    try ctx.client.start(false);
    ctx.connect_req.init_in_place(Basic.on_connect, &ctx);
    try ctx.client.connect(&ctx.connect_req, bound);

    try wait(&loop, Basic, &ctx, basic_session_ready);
    try std.testing.expect(ctx.connect_error == null);
    try std.testing.expect(ctx.accept_error == null);
    try std.testing.expect(ctx.accept_took_socket);
    try std.testing.expect(ctx.client.is_connected());

    try ctx.client.write(&ctx.client_write_req, "ping");
    try wait(&loop, Basic, &ctx, basic_write_done);
    try std.testing.expect(ctx.client_write_ok);

    try ctx.client.read(&ctx.client_read_req, &ctx.client_buf);
    try wait(&loop, Basic, &ctx, basic_ping_pong_done);
    try std.testing.expect(ctx.server_read_len == 1);
    try expect_progress(ctx.server_read_results[0], 4);
    try std.testing.expectEqualStrings("ping", ctx.server_buf[0..4]);
    try std.testing.expect(ctx.server_write_ok);
    const client_result = ctx.client_read_result orelse return error.ExpectedClientRead;
    try expect_progress(client_result, 4);
    try std.testing.expectEqualStrings("pong", ctx.client_buf[0..4]);

    try ctx.client.shutdown(&ctx.client_shutdown_req);
    try wait(&loop, Basic, &ctx, basic_shutdown_done);
    try std.testing.expect(ctx.shutdown_error == null);
    try std.testing.expect(ctx.server_read_len == 2);
    const eof_failure = try expect_failure(ctx.server_read_results[1], error.EndOfStream);
    try std.testing.expectEqual(tempus.OsDomain.none, eof_failure.os.domain);

    try ctx.client.close();
    try ctx.server.close();
    try ctx.listener.close();
    try wait(&loop, Basic, &ctx, basic_close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.client_close_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.listener_close_calls);
    try std.testing.expect(!ctx.client_socket_valid_at_close);
    try std.testing.expect(!ctx.server_socket_valid_at_close);
    try std.testing.expect(!ctx.listener_socket_valid_at_close);
    try std.testing.expect(!loop.alive());
}

test "TCP: loopback listen, accept, connect, read, write, shutdown, EOF, close drain" {
    if (comptime Loop != void) try basic_scenario(false);
}

test "TCP: forced epoll readiness fallback performs loopback stream lifecycle" {
    if (comptime platform.is_linux) try basic_scenario(true);
}

const QueueTag = struct {
    ctx: *QueueCtx,
    index: usize,
};

const QueueCtx = struct {
    loop: *Loop,
    listener: Listener = undefined,
    results: [3]?Result = .{ null, null, null },
    calls: [3]usize = .{ 0, 0, 0 },
    close_calls: usize = 0,

    fn on_accept(req: *AcceptRequest) void {
        const tag: *QueueTag = @ptrCast(@alignCast(req.userdata.?));
        tag.ctx.calls[tag.index] += 1;
        tag.ctx.results[tag.index] = req.result();
        if (req.result() == .progress) req.close_socket();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *QueueCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn queue_cancel_done(ctx: *QueueCtx) bool {
    return ctx.calls[0] >= 1 and ctx.calls[1] >= 1;
}

fn queue_close_done(ctx: *QueueCtx) bool {
    return ctx.close_calls >= 1;
}

test "TCP: bounded accept queue returns QueueFull without loss and cancels queued and active" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var ctx: QueueCtx = .{ .loop = &loop };
    try ctx.listener.init_in_place(&loop, io, .{ .accept_queue_max = 2 }, QueueCtx.on_close, &ctx);
    try ctx.listener.listen(Endpoint.loopback(0), 8);

    var tags: [3]QueueTag = .{
        .{ .ctx = &ctx, .index = 0 },
        .{ .ctx = &ctx, .index = 1 },
        .{ .ctx = &ctx, .index = 2 },
    };
    var reqs: [3]AcceptRequest = undefined;
    reqs[0].init_in_place(QueueCtx.on_accept, &tags[0]);
    reqs[1].init_in_place(QueueCtx.on_accept, &tags[1]);
    reqs[2].init_in_place(QueueCtx.on_accept, &tags[2]);

    try ctx.listener.accept(&reqs[0]);
    try ctx.listener.accept(&reqs[1]);
    try std.testing.expectError(error.QueueFull, ctx.listener.accept(&reqs[2]));
    try std.testing.expectEqual(tempus.RequestState.idle, reqs[2].request.load_control_atomic().state);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try ctx.listener.cancel(&reqs[1].request),
    );
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try ctx.listener.cancel(&reqs[0].request),
    );
    try wait(&loop, QueueCtx, &ctx, queue_cancel_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls[2]);
    _ = try expect_failure(ctx.results[0].?, error.Canceled);
    _ = try expect_failure(ctx.results[1].?, error.Canceled);

    try ctx.listener.close();
    try wait(&loop, QueueCtx, &ctx, queue_close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}

const CloseDrainCtx = struct {
    loop: *Loop,
    client: *Stream,
    listener: *Listener,
    read_result: ?Result = null,
    read_calls: usize = 0,
    close_calls: usize = 0,
    socket_valid_at_close: bool = true,
    connect_done: bool = false,
    order: [4]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *CloseDrainCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_connect(req: *ConnectRequest) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(req.userdata.?));
        self.connect_done = true;
        if (req.result() == .failure) self.record('E');
    }

    fn on_read(req: *Stream.ReadRequest) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
        self.read_result = req.result();
        self.record('R');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.client.core.handle)) {
            self.close_calls += 1;
            self.socket_valid_at_close = self.client.core.transport.socket.is_valid();
            self.record('C');
        }
    }

    fn on_listener_close(h: *tempus.Handle) void {
        _ = h;
    }
};

fn close_drain_connect_done(ctx: *CloseDrainCtx) bool {
    return ctx.connect_done;
}

fn close_drain_read_close_done(ctx: *CloseDrainCtx) bool {
    return ctx.read_calls >= 1 and ctx.close_calls >= 1;
}

test "TCP: close drains an active read with Canceled and closes descriptor once" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, CloseDrainCtx.on_listener_close, null);
    try listener.listen(Endpoint.loopback(0), 8);
    const bound = try listener.local_endpoint();

    var client: Stream = undefined;
    var ctx: CloseDrainCtx = .{ .loop = &loop, .client = &client, .listener = &listener };
    try client.init_in_place(&loop, io, .{}, CloseDrainCtx.on_close, &ctx);
    try client.start(false);
    var connect_req: ConnectRequest = undefined;
    connect_req.init_in_place(CloseDrainCtx.on_connect, &ctx);
    try client.connect(&connect_req, bound);
    try wait(&loop, CloseDrainCtx, &ctx, close_drain_connect_done);
    try std.testing.expect(client.is_connected());

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(CloseDrainCtx.on_read, &ctx);
    var buffer: [8]u8 = @splat(0);
    try client.read(&read_req, &buffer);
    try client.close();
    try wait(&loop, CloseDrainCtx, &ctx, close_drain_read_close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    const failure = try expect_failure(ctx.read_result.?, error.Canceled);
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
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expectEqualStrings("RC", ctx.order[0..ctx.order_len]);

    try listener.close();
    try wait(&loop, tempus.Handle, &listener.handle, handle_closed);
    try std.testing.expect(!loop.alive());
}

const ConnectCancelCtx = struct {
    loop: *Loop,
    client: *Stream,
    calls: usize = 0,
    result: ?Result = null,
    close_calls: usize = 0,
    listener_close_calls: usize = 0,

    fn on_connect(req: *ConnectRequest) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }

    fn on_listener_close(h: *tempus.Handle) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(h.userdata.?));
        self.listener_close_calls += 1;
    }
};

fn connect_cancel_done(ctx: *ConnectCancelCtx) bool {
    return ctx.calls >= 1;
}

fn connect_cancel_close_done(ctx: *ConnectCancelCtx) bool {
    return ctx.close_calls >= 1 and ctx.listener_close_calls >= 1;
}

test "TCP: active connect cancellation settles once with a consistent state" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var client: Stream = undefined;
    var ctx: ConnectCancelCtx = .{ .loop = &loop, .client = &client };
    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, ConnectCancelCtx.on_listener_close, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);
    const bound = try listener.local_endpoint();

    try client.init_in_place(&loop, io, .{}, ConnectCancelCtx.on_close, &ctx);
    try client.start(false);
    var req: ConnectRequest = undefined;
    req.init_in_place(ConnectCancelCtx.on_connect, &ctx);
    try client.connect(&req, bound);
    const outcome = try client.cancel(&req.request);
    try std.testing.expect(
        outcome == .accepted or outcome == .busy or outcome == .already_completed,
    );
    try wait(&loop, ConnectCancelCtx, &ctx, connect_cancel_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedConnectCompletion;
    switch (result) {
        .progress => try std.testing.expect(client.is_connected()),
        .failure => |failure| {
            try std.testing.expect(failure.kind == error.Canceled or failure.kind == error.Os or
                failure.kind == error.ConnectionRefused);
            try std.testing.expect(!client.is_connected());
            try std.testing.expect(!client.core.transport.socket.is_valid());
        },
    }
    try client.close();
    try listener.close();
    try wait(&loop, ConnectCancelCtx, &ctx, connect_cancel_close_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}
