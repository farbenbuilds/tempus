const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");
const socket_pair = @import("../support/socket_pair.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;
const Platform = tempus.platform;
const Handle = tempus.Handle;
const Endpoint = tempus.UdpEndpoint;
const Result = tempus.Result;
const StreamLoop = tempus.LoopType(fake.FakeStreamBackend, *support.Clock);
const UdpSocket = tempus.UdpSocketType(StreamLoop);
const SendRequest = tempus.UdpSendRequest;
const ReceiveRequest = tempus.UdpReceiveRequest;
const Driver = tempus.loop.stream_driver.Driver(fake.FakeStreamBackend);
const Slot = @typeInfo(@FieldType(Driver, "slots")).pointer.child;

fn init_loop(loop: *StreamLoop, clock: *support.Clock, backend: fake.FakeStreamBackend) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .handle_capacity_max = 16,
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 32,
        .close_batch_max = 16,
    });
}

const Probe = struct {
    send_calls: usize = 0,
    recv_calls: usize = 0,
    close_calls: usize = 0,
    send_result: ?Result = null,
    recv_result: ?Result = null,
    recv_source: Endpoint = .{},
    recv_message_len: u64 = 0,
    recv_truncated: bool = false,

    fn on_send(req: *SendRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.send_calls += 1;
        self.send_result = req.result();
    }

    fn on_recv(req: *ReceiveRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
        self.recv_source = req.source;
        self.recv_message_len = req.message_len;
        self.recv_truncated = req.truncated;
    }

    fn on_close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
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

fn pump_until(loop: *StreamLoop, probe: *Probe, comptime ready: fn (*Probe) bool) !void {
    var step: usize = 0;
    while (step < 64 and !ready(probe)) : (step += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
    if (!ready(probe)) return error.ExpectedCompletion;
}

fn assert_consistent(loop: *StreamLoop) !void {
    loop.stream_ops.liveness.assert_consistent(loop.stream_ops.slots);
}

const DriverCallbackProbe = struct {
    calls: usize = 0,
    result: ?Result = null,

    fn on_complete(
        context: *anyopaque,
        result: Result,
        accepted_raw: usize,
        datagram: tempus.loop.stream_driver.DatagramInfo,
    ) tempus.Error!void {
        _ = accepted_raw;
        _ = datagram;
        const self: *DriverCallbackProbe = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.result = result;
    }
};

fn noop_handle_close(_: *Handle) void {}

fn submit_driver_recv(
    loop: *StreamLoop,
    socket: *tempus.TcpSocket,
    bound: *Handle,
    buffer: []u8,
    recv_req: *ReceiveRequest,
    probe: *DriverCallbackProbe,
) !u64 {
    return loop.stream_ops.submit(
        StreamLoop,
        loop,
        .recvmsg,
        socket,
        bound,
        buffer,
        .{},
        @ptrCast(&recv_req.datagram),
        @ptrCast(probe),
        DriverCallbackProbe.on_complete,
    );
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

fn send_loopback_udp(fd: Platform.posix.Fd, port: u16, payload: []const u8) !void {
    var address: std.posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f00_0001),
    };
    const rc_raw = if (builtin.link_libc)
        std.posix.system.sendto(
            fd.value,
            @ptrCast(payload.ptr),
            payload.len,
            0,
            @ptrCast(&address),
            @sizeOf(std.posix.sockaddr.in),
        )
    else
        std.posix.system.sendto(
            fd.value,
            payload.ptr,
            payload.len,
            0,
            @ptrCast(&address),
            @sizeOf(std.posix.sockaddr.in),
        );
    const rc: isize = if (builtin.link_libc) rc_raw else @bitCast(rc_raw);
    if (std.posix.errno(rc) != .SUCCESS) return error.SendFailed;
}

test "Stream liveness: exact counters follow every slot transition" {
    var driver: Driver = undefined;
    try driver.init_in_place(gpa, 3);
    defer driver.deinit(gpa);
    const liveness = &driver.liveness;
    const first = &driver.slots[0];
    const second = &driver.slots[1];
    liveness.assert_consistent(driver.slots);
    try std.testing.expectEqual(@as(u32, 0), liveness.live_slots);
    try std.testing.expect(!liveness.has_pending_cancels());

    liveness.set_slot_state(first, .active);
    liveness.set_slot_state(first, .active);
    liveness.assert_consistent(driver.slots);
    try std.testing.expectEqual(@as(u32, 1), liveness.live_slots);
    try std.testing.expect(!liveness.has_pending_cancels());

    liveness.set_slot_state(first, .pending_complete);
    liveness.set_slot_state(second, .cancel_retry);
    liveness.assert_consistent(driver.slots);
    try std.testing.expectEqual(@as(u32, 2), liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), liveness.pending_complete_count);
    try std.testing.expectEqual(@as(u32, 1), liveness.cancel_retry_count);
    try std.testing.expect(liveness.has_pending_cancels());

    liveness.set_slot_state(first, .cancel_pending);
    liveness.assert_consistent(driver.slots);
    try std.testing.expectEqual(@as(u32, 0), liveness.pending_complete_count);
    try std.testing.expectEqual(@as(u32, 1), liveness.cancel_pending_count);
    try std.testing.expectEqual(@as(u32, 1), liveness.cancel_retry_count);

    const const_liveness: *const @TypeOf(driver.liveness) = &driver.liveness;
    try std.testing.expect(const_liveness.has_pending_cancels());
    liveness.clear_slot(first);
    liveness.clear_slot(second);
    liveness.assert_consistent(driver.slots);
    try std.testing.expectEqual(@as(u32, 0), liveness.live_slots);
    try std.testing.expect(!const_liveness.has_pending_cancels());
}

test "Stream liveness: pending completion delivery clears hints with another live slot" {
    var clock: support.Clock = .{};
    var loop: StreamLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var socket: UdpSocket = undefined;
    try socket.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try socket.bind(Endpoint.loopback(0));

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &probe);
    try socket.send(&send_req, "abc", Endpoint.loopback(9));
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expect(!loop.stream_ops.liveness.has_pending_cancels());

    loop.backend.recvmsg_outcome = .immediate_truncated;
    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &probe);
    var buffer: [4]u8 = @splat(0);
    try socket.receive(&recv_req, &buffer);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expect(loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);

    try loop.stream_ops.run_ready(StreamLoop, &loop, io);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expect(!loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);

    try pump_until(&loop, &probe, recv_done);
    try std.testing.expect(probe.recv_result != null);
    switch (probe.recv_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expect(probe.recv_truncated);
    try std.testing.expectEqual(@as(u16, 9), probe.recv_source.port);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try socket.cancel(&send_req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.cancel_pending_count);
    try pump_until(&loop, &probe, send_done);
    try expect_canceled(probe.send_result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expect(!loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);

    try socket.close();
    try pump_until(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "Stream liveness: cancel retry skip and resume paths track exact flags" {
    var clock: support.Clock = .{};
    var loop: StreamLoop = undefined;
    try init_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var socket: UdpSocket = undefined;
    try socket.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try socket.bind(Endpoint.loopback(0));
    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &probe);
    try socket.send(&send_req, "abc", Endpoint.loopback(9));

    try loop.stream_ops.retry_cancels(StreamLoop, &loop);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.cancel_retry_count);

    loop.backend.fail_cancel_remaining = 1;
    try socket.close();
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.cancel_retry_count);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.cancel_pending_count);
    try std.testing.expect(loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.stream_ops.retry_cancels(StreamLoop, &loop);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.cancel_retry_count);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.cancel_pending_count);
    try assert_consistent(&loop);

    try loop.stream_ops.retry_cancels(StreamLoop, &loop);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.cancel_calls);
    try pump_until(&loop, &probe, send_done);
    try expect_canceled(probe.send_result.?);
    try pump_until(&loop, &probe, close_done);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expect(!loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);
    try std.testing.expect(!loop.alive());
}

test "Stream liveness: readiness shared wait detach and sync finish counters" {
    if (comptime !Platform.is_posix) return;
    var clock: support.Clock = .{};
    var loop: StreamLoop = undefined;
    try init_loop(&loop, &clock, .{
        .direct_ops = .{ true, true, false, false, false, false },
    });
    defer loop.deinit(gpa);

    var socket = try tempus.TcpSocket.create_datagram();
    defer socket.close();
    try socket.bind_endpoint(Endpoint.loopback(0));
    var bound: Handle = .{};
    bound.init_in_place(.stream, noop_handle_close, null);
    var first_probe: DriverCallbackProbe = .{};
    var second_probe: DriverCallbackProbe = .{};
    var first_req: ReceiveRequest = undefined;
    var second_req: ReceiveRequest = undefined;
    var first_buffer: [4]u8 = @splat(0);
    var second_buffer: [4]u8 = @splat(0);
    const first_token = try submit_driver_recv(
        &loop,
        &socket,
        &bound,
        &first_buffer,
        &first_req,
        &first_probe,
    );
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);

    const second_token = try submit_driver_recv(
        &loop,
        &socket,
        &bound,
        &second_buffer,
        &second_req,
        &second_probe,
    );
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try assert_consistent(&loop);

    try std.testing.expectEqual(
        tempus.loop.stream_driver.CancelOutcome.accepted,
        try loop.stream_ops.cancel(StreamLoop, &loop, first_token),
    );
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.finish_calls);
    try std.testing.expect(loop.stream_ops.waits[0].active);
    try assert_consistent(&loop);
    try loop.stream_ops.run_ready(StreamLoop, &loop, io);
    try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
    try expect_canceled(first_probe.result.?);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.pending_complete_count);

    try std.testing.expectEqual(
        tempus.loop.stream_driver.CancelOutcome.accepted,
        try loop.stream_ops.cancel(StreamLoop, &loop, second_token),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expect(loop.backend.finish_calls >= 1);
    try std.testing.expect(!loop.stream_ops.waits[0].active);
    try assert_consistent(&loop);
    try loop.stream_ops.run_ready(StreamLoop, &loop, io);
    try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
    try expect_canceled(second_probe.result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try assert_consistent(&loop);
}

test "Stream liveness: readiness fail wait clears shared wait and slots" {
    if (comptime !Platform.is_posix) return;
    var clock: support.Clock = .{};
    var loop: StreamLoop = undefined;
    try init_loop(&loop, &clock, .{
        .direct_ops = .{ true, true, false, false, false, false },
    });
    defer loop.deinit(gpa);

    var socket = try tempus.TcpSocket.create_datagram();
    defer socket.close();
    try socket.bind_endpoint(Endpoint.loopback(0));
    var bound: Handle = .{};
    bound.init_in_place(.stream, noop_handle_close, null);
    var first_probe: DriverCallbackProbe = .{};
    var second_probe: DriverCallbackProbe = .{};
    var first_req: ReceiveRequest = undefined;
    var second_req: ReceiveRequest = undefined;
    var first_buffer: [4]u8 = @splat(0);
    var second_buffer: [4]u8 = @splat(0);
    _ = try submit_driver_recv(&loop, &socket, &bound, &first_buffer, &first_req, &first_probe);
    _ = try submit_driver_recv(&loop, &socket, &bound, &second_buffer, &second_req, &second_probe);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    const wait_token = loop.backend.last_watch_token;
    try loop.backend.push(wait_token, .{}, .{ .canceled = true }, 0);

    var step: usize = 0;
    while (step < 64 and (first_probe.calls == 0 or second_probe.calls == 0)) : (step += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
    try expect_canceled(first_probe.result.?);
    try expect_canceled(second_probe.result.?);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expect(loop.backend.finish_calls >= 1);
    try std.testing.expect(!loop.stream_ops.waits[0].active);
    try assert_consistent(&loop);
}

test "Stream liveness: readiness immediate syscall completion enters pending state" {
    if (comptime !Platform.is_posix) return;
    var clock: support.Clock = .{};
    var loop: StreamLoop = undefined;
    try init_loop(&loop, &clock, .{
        .direct_ops = .{ true, true, false, false, false, false },
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{};
    var socket: UdpSocket = undefined;
    try socket.init_in_place(&loop, io, .{}, Probe.on_close, &probe);
    try socket.bind(Endpoint.loopback(0));
    const endpoint = try socket.local_endpoint();
    const sender = try Platform.posix.Runtime.socket_nonblocking(
        std.posix.AF.INET,
        std.posix.SOCK.DGRAM,
        0,
    );
    defer support.close_fd_quiet(sender);
    try send_loopback_udp(sender, endpoint.port, "ping");
    // macOS may deliver loopback UDP asynchronously after sendto; wait for the
    // kernel to mark the receiver readable before submitting the immediate path.
    const receiver_fd: Platform.posix.Fd = .{ .value = @intCast(socket.socket.raw()) };
    const ready = try socket_pair.wait_fd(
        io,
        receiver_fd,
        std.posix.POLL.IN,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((ready & std.posix.POLL.IN) != 0);

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &probe);
    var buffer: [4]u8 = @splat(0);
    try socket.receive(&recv_req, &buffer);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.pending_complete_count);
    try std.testing.expect(loop.stream_ops.liveness.has_pending_cancels());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);
    try assert_consistent(&loop);

    try pump_until(&loop, &probe, recv_done);
    switch (probe.recv_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqualStrings("ping", buffer[0..4]);
    try std.testing.expect(!probe.recv_truncated);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expect(!loop.stream_ops.liveness.has_pending_cancels());
    try assert_consistent(&loop);
    try socket.close();
    try pump_until(&loop, &probe, close_done);
    try std.testing.expect(!loop.alive());
}
