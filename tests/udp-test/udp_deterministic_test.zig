const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");

const platform = tempus.platform;
const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeBackend = fake.FakeStreamBackend;
const FakeLoop = tempus.LoopType(FakeBackend, *support.Clock);
const UdpSocket = tempus.UdpSocketType(FakeLoop);
const Endpoint = tempus.UdpEndpoint;
const SendRequest = tempus.UdpSendRequest;
const ReceiveRequest = tempus.UdpReceiveRequest;
const Result = tempus.Result;

fn init_loop(loop: *FakeLoop, clock: *support.Clock, backend: FakeBackend) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .handle_capacity_max = 16,
        .completion_capacity_max = 32,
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

fn wait(loop: *FakeLoop, probe: *Probe, comptime predicate: fn (*Probe) bool) !void {
    return support.wait_for(FakeLoop, loop, io, probe, predicate, support.io_wait_timeout_ns);
}

fn inject_readable_until(
    loop: *FakeLoop,
    token: u64,
    probe: *Probe,
    comptime predicate: fn (*Probe) bool,
) !void {
    return loop.backend.inject_readable_until(
        FakeLoop,
        loop,
        io,
        token,
        probe,
        predicate,
        support.io_wait_timeout_ns,
    );
}

const Probe = struct {
    send_calls: usize = 0,
    recv_calls: usize = 0,
    close_calls: usize = 0,
    send_result: ?Result = null,
    recv_result: ?Result = null,
    source: Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    socket_valid_at_close: bool = true,

    fn record(self: *Probe, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_send(req: *SendRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.send_calls += 1;
        self.send_result = req.result();
        self.record('s');
    }

    fn on_recv(req: *ReceiveRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
        self.source = req.source;
        self.message_len = req.message_len;
        self.truncated = req.truncated;
        self.record('r');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.socket_valid_at_close = @as(*UdpSocket, @fieldParentPtr("handle", h)).socket.is_valid();
        self.record('c');
    }
};

fn send_done(probe: *Probe) bool {
    return probe.send_calls >= 1;
}

fn recv_done(probe: *Probe) bool {
    return probe.recv_calls >= 1;
}

fn close_done(probe: *Probe) bool {
    return probe.close_calls >= 1;
}

test "UDP deterministic: direct sendmsg capability uses direct SQE slot once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try sock.bind(Endpoint.loopback(0));

    var req: SendRequest = undefined;
    req.init_in_place(Probe.on_send, &probe);
    try sock.send(&req, "abc", Endpoint.loopback(9));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);
    const token = loop.backend.last_submit_token;
    try std.testing.expect(token != 0);
    try loop.backend.push(token, .{}, .{}, 3);
    try wait(&loop, &probe, send_done);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    switch (probe.send_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 3), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(u32, 1), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!probe.socket_valid_at_close);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: capability gap selects readiness and rearms without replay" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{
        .direct_ops = .{ true, true, true, true, false, false },
    });
    defer loop.deinit(gpa);

    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    try server.init_in_place(&loop, io, .{}, Probe.on_close, &server_probe);
    try client.init_in_place(&loop, io, .{}, Probe.on_close, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    const server_ep = try server.local_endpoint();
    const client_ep = try client.local_endpoint();

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &server_probe);
    var buffer: [8]u8 = @splat(0);
    try server.receive(&recv_req, &buffer);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    const wait_token = loop.backend.last_watch_token;
    try std.testing.expect(wait_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    // Repeated readiness with no queued datagram rearms one-shot wait.
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        try loop.backend.inject(wait_token, .{ .readable = true });
        try pump(&loop, 2);
        try std.testing.expectEqual(@as(usize, 0), server_probe.recv_calls);
        try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    }
    try std.testing.expect(loop.backend.rearm_calls >= 2);

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &client_probe);
    try client.send(&send_req, "dgram", server_ep);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try wait(&loop, &client_probe, send_done);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    switch (client_probe.send_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 5), progress.amount),
        .failure => return error.ExpectedProgress,
    }

    try inject_readable_until(&loop, wait_token, &server_probe, recv_done);
    try std.testing.expectEqual(@as(usize, 1), server_probe.recv_calls);
    switch (server_probe.recv_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 5), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(u64, 5), server_probe.message_len);
    try std.testing.expect(!server_probe.truncated);
    try std.testing.expect(server_probe.source.eql(client_ep));
    try std.testing.expectEqualStrings("dgram", buffer[0..5]);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(loop.backend.finish_calls >= 1);

    try server.close();
    try client.close();
    try wait(&loop, &server_probe, close_done);
    try wait(&loop, &client_probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: readiness cancel and close synthesize Canceled without OS code" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{
        .direct_ops = .{ true, true, true, true, false, false },
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try sock.bind(Endpoint.loopback(0));

    var cancel_req: ReceiveRequest = undefined;
    cancel_req.init_in_place(Probe.on_recv, &probe);
    var buffer: [4]u8 = @splat(0);
    try sock.receive(&cancel_req, &buffer);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try sock.cancel(&cancel_req.request),
    );
    try wait(&loop, &probe, recv_done);
    try std.testing.expectEqual(@as(usize, 1), probe.recv_calls);
    switch (probe.recv_result.?) {
        .failure => |failure| {
            try std.testing.expectEqual(error.Canceled, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedCanceled,
    }

    probe.recv_calls = 0;
    probe.recv_result = null;
    probe.order_len = 0;
    var close_req: ReceiveRequest = undefined;
    close_req.init_in_place(Probe.on_recv, &probe);
    try sock.receive(&close_req, &buffer);
    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expectEqual(@as(usize, 1), probe.recv_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    switch (probe.recv_result.?) {
        .failure => |failure| {
            try std.testing.expectEqual(error.Canceled, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
        },
        .progress => return error.ExpectedCanceled,
    }
    try std.testing.expect(!probe.socket_valid_at_close);
    try std.testing.expectEqualStrings("rc", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: direct failure preserves raw OS code once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try sock.bind(Endpoint.loopback(0));

    var req: SendRequest = undefined;
    req.init_in_place(Probe.on_send, &probe);
    try sock.send(&req, "x", Endpoint.loopback(9));
    const token = loop.backend.last_submit_token;
    try loop.backend.push(token, .{}, .{}, -13);
    try wait(&loop, &probe, send_done);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    switch (probe.send_result.?) {
        .failure => |failure| {
            try std.testing.expectEqual(error.Os, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 13), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(@as(u32, 1), loop.backend.direct_submit_calls);
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}
