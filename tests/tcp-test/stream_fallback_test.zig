const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeBackend = fake.FakeStreamBackend;
const FakeLoop = tempus.LoopType(FakeBackend, *support.Clock);
const FakeStream = tempus.tcp.StreamType(FakeLoop);
const FakeListener = tempus.tcp.ListenerType(FakeLoop);
const Result = tempus.Result;

fn init_loop(loop: *FakeLoop, clock: *support.Clock, backend: FakeBackend) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 32,
        .completion_batch_max = 16,
    });
}

fn pump(loop: *FakeLoop, steps: usize) !void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
}

fn close_adopted_stream(stream: *FakeStream, loop: *FakeLoop, started: bool) void {
    if (started or stream.core.handle.slot.is_valid()) {
        support.close_stream_quiet(stream);
        support.pump_quiet(loop, 8);
    } else {
        stream.core.transport.close(&stream.core);
    }
}

const WriteCtx = struct {
    calls: usize = 0,
    result: ?Result = null,
    close_calls: usize = 0,

    fn on_write(req: *FakeStream.WriteRequest) void {
        const self: *WriteCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *WriteCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Stream fallback: per-kind capability gap falls back to readiness without replay" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    const client_fd = pair.client.fd;

    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ true, true, false, true, true, true },
        .legacy_supports_direct = true,
    };
    try init_loop(&loop, &clock, backend);
    var stream: FakeStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, &loop, stream_started);
        loop.deinit(gpa);
    }

    var ctx: WriteCtx = .{};
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, WriteCtx.on_close, &ctx);
    stream_initialized = true;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var req: FakeStream.WriteRequest = undefined;
    req.init_in_place(WriteCtx.on_write, &ctx);
    const payload = "ping";
    try stream.write(&req, payload);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const wait_token = loop.backend.last_watch_token;
    try std.testing.expect(wait_token != 0);

    try socket_pair.drain_peer(pair.peer.fd);
    const writable = try socket_pair.wait_fd(
        io,
        client_fd,
        std.posix.POLL.OUT,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((writable & std.posix.POLL.OUT) != 0);
    try loop.backend.inject(wait_token, .{ .writable = true });
    try pump(&loop, 4);

    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedWriteCompletion;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
        .failure => return error.ExpectedWriteProgress,
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(loop.backend.finish_calls >= 1);

    var received: [4]u8 = @splat(0);
    try socket_pair.read_exact(io, pair.peer.fd, &received, socket_pair.wait_timeout_ns);
    try std.testing.expectEqualStrings(payload, &received);

    // A stale readiness token after teardown must not produce another callback.
    try loop.backend.inject(wait_token, .{ .writable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);

    try stream.close();
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
}

test "Stream fallback: anonymous backpressure pair stays blocked until peer drain" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);

    var scratch: [1]u8 = @splat(0);
    switch (try pair.client.send_now(&scratch)) {
        .would_block => {},
        else => return error.ExpectedWouldBlock,
    }
    try socket_pair.drain_peer(pair.peer.fd);
    const writable = try socket_pair.wait_fd(
        io,
        pair.client.fd,
        std.posix.POLL.OUT,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((writable & std.posix.POLL.OUT) != 0);
    switch (try pair.client.send_now(&scratch)) {
        .progress => |amount| try std.testing.expectEqual(@as(usize, 1), amount),
        else => return error.ExpectedSendProgress,
    }
}

test "Stream fallback: repeated blocked writes wait until peer drains then progress" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    const client_fd = pair.client.fd;

    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ true, true, false, true, true, true },
        .legacy_supports_direct = true,
    };
    try init_loop(&loop, &clock, backend);
    var stream: FakeStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, &loop, stream_started);
        loop.deinit(gpa);
    }

    var ctx: WriteCtx = .{};
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, WriteCtx.on_close, &ctx);
    stream_initialized = true;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var req: FakeStream.WriteRequest = undefined;
    req.init_in_place(WriteCtx.on_write, &ctx);
    const payload = "ping";
    try stream.write(&req, payload);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    const wait_token = loop.backend.last_watch_token;
    const initial = loop.backend.interest_for(wait_token) orelse
        return error.ExpectedWaitRegistration;
    try std.testing.expect(initial.writable);

    var attempt: usize = 0;
    while (attempt < 4) : (attempt += 1) {
        try loop.backend.inject(wait_token, .{ .writable = true });
        try pump(&loop, 2);
        try std.testing.expectEqual(@as(usize, 0), ctx.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
        const interest = loop.backend.interest_for(wait_token) orelse
            return error.ExpectedWaitRegistration;
        try std.testing.expect(interest.writable);
    }
    try std.testing.expect(loop.backend.rearm_calls >= 4);

    try socket_pair.drain_peer(pair.peer.fd);
    const writable = try socket_pair.wait_fd(
        io,
        client_fd,
        std.posix.POLL.OUT,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((writable & std.posix.POLL.OUT) != 0);
    try loop.backend.inject(wait_token, .{ .writable = true });
    try pump(&loop, 4);

    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedWriteCompletion;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
        .failure => return error.ExpectedWriteProgress,
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    var received: [4]u8 = @splat(0);
    try socket_pair.read_exact(io, pair.peer.fd, &received, socket_pair.wait_timeout_ns);
    try std.testing.expectEqualStrings(payload, &received);

    try loop.backend.inject(wait_token, .{ .writable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);

    try stream.close();
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
}

const AcceptCtx = struct {
    calls: usize = 0,
    result: ?Result = null,
    accepted_valid: bool = false,
    close_calls: usize = 0,

    fn on_accept(req: *tempus.TcpAcceptRequest) void {
        const self: *AcceptCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        switch (req.result()) {
            .progress => {
                var accepted = req.take_socket() catch return;
                self.accepted_valid = accepted.is_valid();
                accepted.close();
            },
            .failure => self.accepted_valid = false,
        }
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *AcceptCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Stream fallback: accept readiness fallback accepts exactly once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ false, true, true, true, true, true },
        .legacy_supports_direct = true,
    };
    try init_loop(&loop, &clock, backend);
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            support.close_listener_quiet(&listener);
            support.pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }

    var ctx: AcceptCtx = .{};
    try listener.init_in_place(&loop, io, .{}, AcceptCtx.on_close, &ctx);
    try listener.listen(tempus.TcpEndpoint.loopback(0), 8);
    defer listener.socket.close();
    const endpoint = try listener.local_endpoint();

    var req: tempus.TcpAcceptRequest = undefined;
    req.init_in_place(AcceptCtx.on_accept, &ctx);
    try listener.accept(&req);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    const wait_token = loop.backend.last_watch_token;

    var client = try tempus.TcpSocket.create();
    defer client.close();
    const outcome = try client.connect_start(endpoint);
    try std.testing.expect(outcome == .in_progress or outcome == .connected);

    const readable = try socket_pair.wait_fd(
        io,
        listener.socket.fd,
        std.posix.POLL.IN,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((readable & std.posix.POLL.IN) != 0);
    try loop.backend.inject(wait_token, .{ .readable = true });
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedAcceptCompletion;
    switch (result) {
        .progress => {},
        .failure => return error.ExpectedAcceptProgress,
    }
    try std.testing.expect(ctx.accepted_valid);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(loop.backend.finish_calls >= 1);

    try loop.backend.inject(wait_token, .{ .readable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);

    try listener.close();
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
}

test "Stream fallback: canceling ready accept in pending_complete closes accepted descriptor" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ false, true, true, true, true, true },
        .legacy_supports_direct = true,
    };
    try init_loop(&loop, &clock, backend);
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            support.close_listener_quiet(&listener);
            support.pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptCtx = .{};
    try listener.init_in_place(&loop, io, .{}, AcceptCtx.on_close, &ctx);
    try listener.listen(tempus.TcpEndpoint.loopback(0), 8);
    const endpoint = try listener.local_endpoint();

    var client = try tempus.TcpSocket.create();
    defer client.close();
    const outcome = try client.connect_start(endpoint);
    try std.testing.expect(outcome == .in_progress or outcome == .connected);

    const readable = try socket_pair.wait_fd(
        io,
        listener.socket.fd,
        std.posix.POLL.IN,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((readable & std.posix.POLL.IN) != 0);

    var req: tempus.TcpAcceptRequest = undefined;
    req.init_in_place(AcceptCtx.on_accept, &ctx);
    try listener.accept(&req);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    var pending_accepts: usize = 0;
    var accepted_raw: usize = 0;
    for (loop.stream_ops.slots) |slot| {
        if (slot.state == .pending_complete) {
            pending_accepts += 1;
            accepted_raw = slot.accepted_raw;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), pending_accepts);
    try std.testing.expect(accepted_raw != 0);

    var scratch: [1]u8 = @splat(0);
    switch (try client.recv_now(&scratch)) {
        .would_block => {},
        else => return error.ExpectedWouldBlock,
    }

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try listener.cancel(&req.request),
    );
    try socket_pair.expect_fd_closed(.{ .value = @intCast(accepted_raw) });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedAcceptCompletion;
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
        .progress => return error.ExpectedAcceptCanceled,
    }
    try socket_pair.expect_peer_eof(io, client.fd, socket_pair.wait_timeout_ns);
}
