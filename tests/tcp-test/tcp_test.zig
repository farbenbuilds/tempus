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

fn initLoop(loop: *Loop, force_epoll: bool) !void {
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

fn handleClosed(handle: *tempus.Handle) bool {
    return !handle.slot.is_valid();
}

fn expectFailure(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

fn expectProgress(result: Result, amount: u64) !void {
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

    fn onConnect(req: *ConnectRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.connect_calls += 1;
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn onAccept(req: *AcceptRequest) void {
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
                    onClose,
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

    fn onClientWrite(req: *Stream.WriteRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.client_write_ok = true,
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn onServerRead(req: *Stream.ReadRequest) void {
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

    fn onServerWrite(req: *Stream.WriteRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.server_write_ok = true,
            .failure => |failure| self.accept_error = failure.kind,
        }
    }

    fn onClientRead(req: *Stream.ReadRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.client_read_result = req.result();
    }

    fn onShutdown(req: *Stream.ShutdownRequest) void {
        const self: *Basic = @ptrCast(@alignCast(req.userdata.?));
        self.shutdown_calls += 1;
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.shutdown_error = failure.kind,
        }
    }

    fn onClose(h: *tempus.Handle) void {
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

fn basicSessionReady(ctx: *Basic) bool {
    return ctx.accept_error != null or ctx.connect_error != null or
        (ctx.accept_took_socket and ctx.client.is_connected());
}

fn basicWriteDone(ctx: *Basic) bool {
    return ctx.client_write_ok or ctx.connect_error != null or ctx.accept_error != null;
}

fn basicPingPongDone(ctx: *Basic) bool {
    return ctx.client_read_result != null or ctx.accept_error != null or ctx.connect_error != null;
}

fn basicShutdownDone(ctx: *Basic) bool {
    return (ctx.shutdown_calls >= 1 and ctx.server_read_len >= 2) or
        ctx.accept_error != null or ctx.connect_error != null or ctx.shutdown_error != null;
}

fn basicCloseDone(ctx: *Basic) bool {
    return ctx.listener_close_calls >= 1 and ctx.client_close_calls >= 1 and
        ctx.server_close_calls >= 1;
}

fn basicScenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try initLoop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var ctx: Basic = .{ .loop = &loop };
    try ctx.listener.init_in_place(&loop, io, .{}, Basic.onClose, &ctx);
    try ctx.listener.listen(Endpoint.loopback(0), 8);
    const bound = try ctx.listener.local_endpoint();
    try std.testing.expect(bound.port != 0);

    ctx.accept_req.init_in_place(Basic.onAccept, &ctx);
    ctx.server_read_req.init_in_place(Basic.onServerRead, &ctx);
    ctx.server_read2_req.init_in_place(Basic.onServerRead, &ctx);
    ctx.server_write_req.init_in_place(Basic.onServerWrite, &ctx);
    ctx.server_read_req.init_in_place(Basic.onServerRead, &ctx);
    ctx.client_write_req.init_in_place(Basic.onClientWrite, &ctx);
    ctx.client_read_req.init_in_place(Basic.onClientRead, &ctx);
    ctx.client_shutdown_req.init_in_place(Basic.onShutdown, &ctx);
    try ctx.listener.accept(&ctx.accept_req);

    try ctx.client.init_in_place(&loop, io, .{}, Basic.onClose, &ctx);
    try ctx.client.start(false);
    ctx.connect_req.init_in_place(Basic.onConnect, &ctx);
    try ctx.client.connect(&ctx.connect_req, bound);

    try wait(&loop, Basic, &ctx, basicSessionReady);
    try std.testing.expect(ctx.connect_error == null);
    try std.testing.expect(ctx.accept_error == null);
    try std.testing.expect(ctx.accept_took_socket);
    try std.testing.expect(ctx.client.is_connected());

    try ctx.client.write(&ctx.client_write_req, "ping");
    try wait(&loop, Basic, &ctx, basicWriteDone);
    try std.testing.expect(ctx.client_write_ok);

    try ctx.client.read(&ctx.client_read_req, &ctx.client_buf);
    try wait(&loop, Basic, &ctx, basicPingPongDone);
    try std.testing.expect(ctx.server_read_len == 1);
    try expectProgress(ctx.server_read_results[0], 4);
    try std.testing.expectEqualStrings("ping", ctx.server_buf[0..4]);
    try std.testing.expect(ctx.server_write_ok);
    const client_result = ctx.client_read_result orelse return error.ExpectedClientRead;
    try expectProgress(client_result, 4);
    try std.testing.expectEqualStrings("pong", ctx.client_buf[0..4]);

    try ctx.client.shutdown(&ctx.client_shutdown_req);
    try wait(&loop, Basic, &ctx, basicShutdownDone);
    try std.testing.expect(ctx.shutdown_error == null);
    try std.testing.expect(ctx.server_read_len == 2);
    const eof_failure = try expectFailure(ctx.server_read_results[1], error.EndOfStream);
    try std.testing.expectEqual(tempus.OsDomain.none, eof_failure.os.domain);

    try ctx.client.close();
    try ctx.server.close();
    try ctx.listener.close();
    try wait(&loop, Basic, &ctx, basicCloseDone);
    try std.testing.expectEqual(@as(usize, 1), ctx.client_close_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.listener_close_calls);
    try std.testing.expect(!ctx.client_socket_valid_at_close);
    try std.testing.expect(!ctx.server_socket_valid_at_close);
    try std.testing.expect(!ctx.listener_socket_valid_at_close);
    try std.testing.expect(!loop.alive());
}

test "TCP: loopback listen, accept, connect, read, write, shutdown, EOF, close drain" {
    if (comptime Loop != void) try basicScenario(false);
}

test "TCP: forced epoll readiness fallback performs loopback stream lifecycle" {
    if (comptime platform.is_linux) try basicScenario(true);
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

    fn onAccept(req: *AcceptRequest) void {
        const tag: *QueueTag = @ptrCast(@alignCast(req.userdata.?));
        tag.ctx.calls[tag.index] += 1;
        tag.ctx.results[tag.index] = req.result();
        if (req.result() == .progress) req.close_socket();
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *QueueCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn queueCancelDone(ctx: *QueueCtx) bool {
    return ctx.calls[0] >= 1 and ctx.calls[1] >= 1;
}

fn queueCloseDone(ctx: *QueueCtx) bool {
    return ctx.close_calls >= 1;
}

test "TCP: bounded accept queue returns QueueFull without loss and cancels queued and active" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try initLoop(&loop, false);
    defer loop.deinit(gpa);

    var ctx: QueueCtx = .{ .loop = &loop };
    try ctx.listener.init_in_place(&loop, io, .{ .accept_queue_max = 2 }, QueueCtx.onClose, &ctx);
    try ctx.listener.listen(Endpoint.loopback(0), 8);

    var tags: [3]QueueTag = .{
        .{ .ctx = &ctx, .index = 0 },
        .{ .ctx = &ctx, .index = 1 },
        .{ .ctx = &ctx, .index = 2 },
    };
    var reqs: [3]AcceptRequest = undefined;
    reqs[0].init_in_place(QueueCtx.onAccept, &tags[0]);
    reqs[1].init_in_place(QueueCtx.onAccept, &tags[1]);
    reqs[2].init_in_place(QueueCtx.onAccept, &tags[2]);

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
    try wait(&loop, QueueCtx, &ctx, queueCancelDone);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls[2]);
    _ = try expectFailure(ctx.results[0].?, error.Canceled);
    _ = try expectFailure(ctx.results[1].?, error.Canceled);

    try ctx.listener.close();
    try wait(&loop, QueueCtx, &ctx, queueCloseDone);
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

    fn onConnect(req: *ConnectRequest) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(req.userdata.?));
        self.connect_done = true;
        if (req.result() == .failure) self.record('E');
    }

    fn onRead(req: *Stream.ReadRequest) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
        self.read_result = req.result();
        self.record('R');
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *CloseDrainCtx = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.client.core.handle)) {
            self.close_calls += 1;
            self.socket_valid_at_close = self.client.core.transport.socket.is_valid();
            self.record('C');
        }
    }

    fn onListenerClose(h: *tempus.Handle) void {
        _ = h;
    }
};

fn closeDrainConnectDone(ctx: *CloseDrainCtx) bool {
    return ctx.connect_done;
}

fn closeDrainReadCloseDone(ctx: *CloseDrainCtx) bool {
    return ctx.read_calls >= 1 and ctx.close_calls >= 1;
}

test "TCP: close drains an active read with Canceled and closes descriptor once" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try initLoop(&loop, false);
    defer loop.deinit(gpa);

    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, CloseDrainCtx.onListenerClose, null);
    try listener.listen(Endpoint.loopback(0), 8);
    const bound = try listener.local_endpoint();

    var client: Stream = undefined;
    var ctx: CloseDrainCtx = .{ .loop = &loop, .client = &client, .listener = &listener };
    try client.init_in_place(&loop, io, .{}, CloseDrainCtx.onClose, &ctx);
    try client.start(false);
    var connect_req: ConnectRequest = undefined;
    connect_req.init_in_place(CloseDrainCtx.onConnect, &ctx);
    try client.connect(&connect_req, bound);
    try wait(&loop, CloseDrainCtx, &ctx, closeDrainConnectDone);
    try std.testing.expect(client.is_connected());

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(CloseDrainCtx.onRead, &ctx);
    var buffer: [8]u8 = @splat(0);
    try client.read(&read_req, &buffer);
    try client.close();
    try wait(&loop, CloseDrainCtx, &ctx, closeDrainReadCloseDone);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    const failure = try expectFailure(ctx.read_result.?, error.Canceled);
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
    try wait(&loop, tempus.Handle, &listener.handle, handleClosed);
    try std.testing.expect(!loop.alive());
}

const ConnectCancelCtx = struct {
    loop: *Loop,
    client: *Stream,
    calls: usize = 0,
    result: ?Result = null,
    close_calls: usize = 0,
    listener_close_calls: usize = 0,

    fn onConnect(req: *ConnectRequest) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }

    fn onListenerClose(h: *tempus.Handle) void {
        const self: *ConnectCancelCtx = @ptrCast(@alignCast(h.userdata.?));
        self.listener_close_calls += 1;
    }
};

fn connectCancelDone(ctx: *ConnectCancelCtx) bool {
    return ctx.calls >= 1;
}

fn connectCancelCloseDone(ctx: *ConnectCancelCtx) bool {
    return ctx.close_calls >= 1 and ctx.listener_close_calls >= 1;
}

test "TCP: active connect cancellation settles once with a consistent state" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try initLoop(&loop, false);
    defer loop.deinit(gpa);

    var client: Stream = undefined;
    var ctx: ConnectCancelCtx = .{ .loop = &loop, .client = &client };
    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, ConnectCancelCtx.onListenerClose, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);
    const bound = try listener.local_endpoint();

    try client.init_in_place(&loop, io, .{}, ConnectCancelCtx.onClose, &ctx);
    try client.start(false);
    var req: ConnectRequest = undefined;
    req.init_in_place(ConnectCancelCtx.onConnect, &ctx);
    try client.connect(&req, bound);
    const outcome = try client.cancel(&req.request);
    try std.testing.expect(
        outcome == .accepted or outcome == .busy or outcome == .already_completed,
    );
    try wait(&loop, ConnectCancelCtx, &ctx, connectCancelDone);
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
    try wait(&loop, ConnectCancelCtx, &ctx, connectCancelCloseDone);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}
