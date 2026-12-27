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

fn pump_quiet(loop: *FakeLoop, steps: usize) void {
    // Best-effort teardown drain; loop.deinit below reports leaked state.
    pump(loop, steps) catch {};
}

fn close_socket_quiet(sock: *UdpSocket) void {
    // Best-effort teardown after assertions; loop.deinit reports leaked handles.
    sock.close() catch {};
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
    send_progress_sum: u64 = 0,
    send_was_canceled: bool = false,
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
        self.send_was_canceled = req.is_canceled();
        switch (self.send_result.?) {
            .progress => |progress| self.send_progress_sum += progress.amount,
            .failure => {},
        }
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

fn two_sends_done(probe: *Probe) bool {
    return probe.send_calls >= 2;
}

fn recv_done(probe: *Probe) bool {
    return probe.recv_calls >= 1;
}

fn close_done(probe: *Probe) bool {
    return probe.close_calls >= 1;
}

fn expect_progress(result: Result, expected: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

fn expect_canceled(result: Result) !void {
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.Canceled, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedCanceled,
    }
}

test "UDP deterministic: oversized buffer length rejects before acceptance" {
    if (comptime @sizeOf(usize) <= 4) return error.SkipZigTest;
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try sock.bind(Endpoint.loopback(0));
    const handle_index = sock.handle.slot.index;
    const sequence_before = loop.request_sequence_next;
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[handle_index].pending_ops);

    var tiny: [1]u8 = .{0};
    const too_large: usize = @as(usize, std.math.maxInt(i32)) + 1;
    const huge_send: []const u8 = @as([*]const u8, &tiny)[0..too_large];
    const huge_recv: []u8 = @as([*]u8, &tiny)[0..too_large];

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &probe);
    try std.testing.expectError(
        error.InvalidArgument,
        sock.send(&send_req, huge_send, Endpoint.loopback(9)),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, send_req.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(u64, 0), send_req.pending_token);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[handle_index].pending_ops);
    try std.testing.expectEqual(sequence_before, loop.request_sequence_next);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &probe);
    try std.testing.expectError(error.InvalidArgument, sock.receive(&recv_req, huge_recv));
    try std.testing.expectEqual(tempus.RequestState.idle, recv_req.request.load_control_atomic().state);
    try std.testing.expect(sock.receive_active == null);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[handle_index].pending_ops);
    try std.testing.expectEqual(sequence_before, loop.request_sequence_next);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.direct_submit_calls);
    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 0), probe.send_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.recv_calls);

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: max i32 buffer length is admitted without allocation" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    defer {
        if (sock.state() == .bound) close_socket_quiet(&sock);
        pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }
    try sock.bind(Endpoint.loopback(0));

    var tiny: [1]u8 = .{0};
    const limit: usize = @intCast(std.math.maxInt(i32));
    const boundary_send: []const u8 = @as([*]const u8, &tiny)[0..limit];
    const boundary_recv: []u8 = @as([*]u8, &tiny)[0..limit];

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &probe);
    try sock.send(&send_req, boundary_send, Endpoint.loopback(9));
    try std.testing.expect(send_req.pending_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try sock.cancel(&send_req.request),
    );
    try wait(&loop, &probe, send_done);
    try expect_canceled(probe.send_result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &probe);
    try sock.receive(&recv_req, boundary_recv);
    try std.testing.expect(sock.receive_active != null);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try sock.cancel(&recv_req.request),
    );
    try wait(&loop, &probe, recv_done);
    try expect_canceled(probe.recv_result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: active send cancellation and close drain settle once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    defer {
        if (sock.state() == .bound) close_socket_quiet(&sock);
        pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }
    try sock.bind(Endpoint.loopback(0));

    var cancel_req: SendRequest = undefined;
    cancel_req.init_in_place(Probe.on_send, &probe);
    try sock.send(&cancel_req, "abc", Endpoint.loopback(9));
    try std.testing.expect(cancel_req.pending_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try sock.cancel(&cancel_req.request),
    );
    try wait(&loop, &probe, send_done);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    try expect_canceled(probe.send_result.?);
    try std.testing.expect(probe.send_was_canceled);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    probe.send_calls = 0;
    probe.send_result = null;
    probe.order_len = 0;
    var drain_req: SendRequest = undefined;
    drain_req.init_in_place(Probe.on_send, &probe);
    try sock.send(&drain_req, "xyz", Endpoint.loopback(9));
    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try expect_canceled(probe.send_result.?);
    try std.testing.expect(!probe.socket_valid_at_close);
    try std.testing.expectEqualStrings("sc", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: simultaneous sends complete independently" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try sock.bind(Endpoint.loopback(0));

    var first: SendRequest = undefined;
    var second: SendRequest = undefined;
    first.init_in_place(Probe.on_send, &probe);
    second.init_in_place(Probe.on_send, &probe);
    try sock.send(&first, "abc", Endpoint.loopback(9));
    try sock.send(&second, "de", Endpoint.loopback(9));
    try std.testing.expectEqual(@as(u32, 2), loop.backend.direct_submit_calls);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.active_count());
    try std.testing.expect(first.pending_token != 0);
    try std.testing.expect(second.pending_token != 0);
    try std.testing.expect(first.pending_token != second.pending_token);

    try loop.backend.push(first.pending_token, .{}, .{}, 3);
    try loop.backend.push(second.pending_token, .{}, .{}, 2);
    try wait(&loop, &probe, two_sends_done);
    try std.testing.expectEqual(@as(usize, 2), probe.send_calls);
    try std.testing.expectEqual(@as(u64, 5), probe.send_progress_sum);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: zero-length datagram crosses readiness path" {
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

    var buffer: [4]u8 = @splat(0xA5);
    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &server_probe);
    try server.receive(&recv_req, &buffer);
    const wait_token = loop.backend.last_watch_token;
    try std.testing.expect(wait_token != 0);

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &client_probe);
    try client.send(&send_req, "", server_ep);
    try wait(&loop, &client_probe, send_done);
    try expect_progress(client_probe.send_result.?, 0);

    try inject_readable_until(&loop, wait_token, &server_probe, recv_done);
    try expect_progress(server_probe.recv_result.?, 0);
    try std.testing.expectEqual(@as(u64, 0), server_probe.message_len);
    try std.testing.expect(!server_probe.truncated);
    try std.testing.expect(server_probe.source.eql(client_ep));
    for (buffer) |byte| try std.testing.expectEqual(@as(u8, 0xA5), byte);

    try server.close();
    try client.close();
    try wait(&loop, &server_probe, close_done);
    try wait(&loop, &client_probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "UDP deterministic: backend cancel and finish failures retry once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    var probe: Probe = .{};
    var sock: UdpSocket = undefined;
    try sock.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    defer {
        if (sock.state() == .bound) close_socket_quiet(&sock);
        pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }
    try sock.bind(Endpoint.loopback(0));

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &probe);
    try sock.send(&send_req, "abc", Endpoint.loopback(9));
    loop.backend.fail_cancel_remaining = 1;
    try std.testing.expectError(error.Os, sock.cancel(&send_req.request));
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.send_calls);
    try std.testing.expectEqual(
        tempus.RequestState.active,
        send_req.request.load_control_atomic().state,
    );
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try sock.cancel(&send_req.request),
    );
    try wait(&loop, &probe, send_done);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    try expect_canceled(probe.send_result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    probe.send_calls = 0;
    probe.send_result = null;
    probe.order_len = 0;
    var finish_req: SendRequest = undefined;
    finish_req.init_in_place(Probe.on_send, &probe);
    try sock.send(&finish_req, "xyz", Endpoint.loopback(9));
    loop.backend.fail_finish_remaining = 1;
    try loop.backend.push(finish_req.pending_token, .{}, .{}, 3);
    try std.testing.expectError(error.Os, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 0), probe.send_calls);
    try std.testing.expect(loop.deferred_len > 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.send_calls);
    try expect_progress(probe.send_result.?, 3);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    try sock.close();
    try wait(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}
