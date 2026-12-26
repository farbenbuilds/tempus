const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeBackend = fake.FakeStreamBackend;
const FakeLoop = tempus.LoopType(FakeBackend, *support.Clock);
const FakeStream = tempus.tcp.StreamType(FakeLoop);
const FakeListener = tempus.tcp.ListenerType(FakeLoop);
const Result = tempus.Result;

fn initLoop(loop: *FakeLoop, clock: *support.Clock, backend: FakeBackend) !void {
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

fn drainPeer(peer: posix.Fd) !void {
    var scratch: [8192]u8 = @splat(0);
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const outcome = try posix.Runtime.recv_nonblocking(peer, &scratch);
        switch (outcome) {
            .progress => continue,
            .would_block, .end_of_stream => return,
        }
    }
    return error.ExpectedWouldBlock;
}

fn fillClientSendBuffer(fd: posix.Fd) !void {
    const fill: [4096]u8 = @splat('x');
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const outcome = try posix.Runtime.send_nonblocking(fd, &fill);
        switch (outcome) {
            .progress => continue,
            .would_block => return,
            .end_of_stream => return error.ExpectedWouldBlock,
        }
    }
    return error.ExpectedWouldBlock;
}

const WriteCtx = struct {
    calls: usize = 0,
    result: ?Result = null,
    close_calls: usize = 0,

    fn onWrite(req: *FakeStream.WriteRequest) void {
        const self: *WriteCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *WriteCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Stream fallback: per-kind capability gap falls back to readiness without replay" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    try fillClientSendBuffer(pair.client.fd);

    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ true, true, false, true },
        .legacy_supports_direct = true,
    };
    try initLoop(&loop, &clock, backend);
    var stream: FakeStream = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            stream.close() catch {};
            pump(&loop, 8) catch {};
        }
        loop.deinit(gpa);
    }

    var ctx: WriteCtx = .{};
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, WriteCtx.onClose, &ctx);
    pair.client = .invalid;
    try stream.start(false);

    var req: FakeStream.WriteRequest = undefined;
    req.init_in_place(WriteCtx.onWrite, &ctx);
    const payload = "ping";
    try stream.write(&req, payload);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const wait_token = loop.backend.last_watch_token;
    try std.testing.expect(wait_token != 0);

    try drainPeer(pair.peer.fd);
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
    const read_outcome = try posix.Runtime.recv_nonblocking(pair.peer.fd, &received);
    switch (read_outcome) {
        .progress => |amount| try std.testing.expectEqual(@as(usize, 4), amount),
        .would_block, .end_of_stream => return error.ExpectedWrittenBytes,
    }
    try std.testing.expectEqualStrings(payload, &received);

    // A stale readiness token after teardown must not produce another callback.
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

    fn onAccept(req: *tempus.TcpAcceptRequest) void {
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

    fn onClose(h: *tempus.Handle) void {
        const self: *AcceptCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Stream fallback: accept readiness fallback accepts exactly once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ false, true, true, true },
        .legacy_supports_direct = true,
    };
    try initLoop(&loop, &clock, backend);
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            listener.close() catch {};
            pump(&loop, 8) catch {};
        }
        loop.deinit(gpa);
    }

    var ctx: AcceptCtx = .{};
    try listener.init_in_place(&loop, io, .{}, AcceptCtx.onClose, &ctx);
    try listener.listen(tempus.TcpEndpoint.loopback(0), 8);
    defer listener.socket.close();
    const endpoint = try listener.local_endpoint();

    var req: tempus.TcpAcceptRequest = undefined;
    req.init_in_place(AcceptCtx.onAccept, &ctx);
    try listener.accept(&req);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    const wait_token = loop.backend.last_watch_token;

    var client = try tempus.TcpSocket.create();
    defer client.close();
    const outcome = try client.connect_start(endpoint);
    try std.testing.expect(outcome == .in_progress or outcome == .connected);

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
        .direct_ops = .{ false, true, true, true },
        .legacy_supports_direct = true,
    };
    try initLoop(&loop, &clock, backend);
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            listener.close() catch {};
            pump(&loop, 8) catch {};
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptCtx = .{};
    try listener.init_in_place(&loop, io, .{}, AcceptCtx.onClose, &ctx);
    try listener.listen(tempus.TcpEndpoint.loopback(0), 8);
    const endpoint = try listener.local_endpoint();

    var client = try tempus.TcpSocket.create();
    defer client.close();
    const outcome = try client.connect_start(endpoint);
    try std.testing.expect(outcome == .in_progress or outcome == .connected);

    var poll_fds = [_]std.posix.pollfd{.{
        .fd = listener.socket.fd.raw(),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&poll_fds, 1000));

    var req: tempus.TcpAcceptRequest = undefined;
    req.init_in_place(AcceptCtx.onAccept, &ctx);
    try listener.accept(&req);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    var pending_accepts: usize = 0;
    for (loop.stream_ops.slots) |slot| {
        if (slot.state == .pending_complete) pending_accepts += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), pending_accepts);

    var scratch: [1]u8 = @splat(0);
    switch (try client.recv_now(&scratch)) {
        .would_block => {},
        else => return error.ExpectedWouldBlock,
    }

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try listener.cancel(&req.request),
    );
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const result = ctx.result orelse return error.ExpectedAcceptCompletion;
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
        .progress => return error.ExpectedAcceptCanceled,
    }
    switch (try client.recv_now(&scratch)) {
        .end_of_stream => {},
        .would_block => return error.AcceptedDescriptorLeaked,
        else => return error.UnexpectedClientRead,
    }
}
