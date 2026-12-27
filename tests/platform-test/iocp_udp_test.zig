const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const contract = platform.contract;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) platform.windows else struct {};

const WindowsLoop = if (is_windows_target)
    tempus.LoopType(platform.windows.Backend, platform.windows.MonotonicClock)
else
    void;
const UdpSocket = if (is_windows_target) tempus.UdpSocketType(WindowsLoop) else void;
const Endpoint = tempus.UdpEndpoint;
const SendRequest = tempus.UdpSendRequest;
const ReceiveRequest = tempus.UdpReceiveRequest;
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn init_loop(loop: *WindowsLoop) !void {
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{
        .handle_capacity_max = 16,
        .completion_capacity_max = 32,
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 64,
        .completion_batch_max = 16,
    });
}

fn pump_until(loop: *WindowsLoop, context: *Probe, comptime predicate: fn (*Probe) bool) !void {
    return support.wait_for(WindowsLoop, loop, io, context, predicate, support.io_wait_timeout_ns);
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
    order: [4]u8 = @splat(0),
    order_len: usize = 0,
    socket_valid_at_close: bool = true,

    fn record(self: *Probe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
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

fn expect_progress(result: Result, expected: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

fn wsa_msgsize_maps_raw_os_code() !void {
    var loop: WindowsLoop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);
    const event = tempus.ReadyEvent{ .result_code = -10040 };
    switch (loop.backend.event_result(event)) {
        .failure => |failure| {
            try std.testing.expectEqual(tempus.Error.Os, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 10040), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

fn queued_oversized_receive_reports_truncation() !void {
    var loop: WindowsLoop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    try server.init_in_place(&loop, io, .{}, Probe.on_close, &server_probe);
    try client.init_in_place(&loop, io, .{}, Probe.on_close, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    const server_ep = try server.local_endpoint();
    const client_ep = try client.local_endpoint();

    // Send first so the datagram is queued when receive posts; this drives the
    // synchronous WSAEMSGSIZE path instead of the deferred completion path.
    const oversized = "0123456789abcdefghijklmnopqrstuv";
    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &client_probe);
    try client.send(&send_req, oversized, server_ep);
    try pump_until(&loop, &client_probe, send_done);
    try expect_progress(client_probe.send_result.?, oversized.len);

    var guard: [16]u8 = @splat(0xA5);
    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &server_probe);
    try server.receive(&recv_req, guard[0..8]);
    try pump_until(&loop, &server_probe, recv_done);
    try expect_progress(server_probe.recv_result.?, 8);
    try std.testing.expectEqual(@as(u64, 8), server_probe.message_len);
    try std.testing.expect(server_probe.truncated);
    try std.testing.expect(server_probe.source.eql(client_ep));
    try std.testing.expectEqualStrings(oversized[0..8], guard[0..8]);
    for (guard[8..]) |byte| try std.testing.expectEqual(@as(u8, 0xA5), byte);

    try server.close();
    try client.close();
    try pump_until(&loop, &server_probe, close_done);
    try pump_until(&loop, &client_probe, close_done);
    try std.testing.expect(!server_probe.socket_valid_at_close);
    try std.testing.expect(!loop.alive());
}

fn canceled_receive_retains_slot_until_packet() !void {
    var loop: WindowsLoop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    try server.init_in_place(&loop, io, .{}, Probe.on_close, &server_probe);
    try client.init_in_place(&loop, io, .{}, Probe.on_close, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));

    var buffer: [8]u8 = @splat(0x5A);
    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.on_recv, &server_probe);
    try server.receive(&recv_req, &buffer);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    var slot_index: ?usize = null;
    for (loop.stream_ops.slots, 0..) |slot, index| {
        if (slot.state == .active) {
            slot_index = index;
            break;
        }
    }
    const index = slot_index orelse return error.ExpectedActiveRecvSlot;
    const slot = &loop.stream_ops.slots[index];
    try std.testing.expectEqual(tempus.loop.stream_driver.OpKind.recvmsg, slot.kind);
    try std.testing.expect(slot.native != null);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try server.cancel(&recv_req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try std.testing.expect(slot.state == .cancel_pending);
    try std.testing.expect(slot.native != null);
    for (buffer) |byte| try std.testing.expectEqual(@as(u8, 0x5A), byte);
    try std.testing.expectEqual(@as(usize, 0), server_probe.recv_calls);

    try server.close();
    try client.close();
    try std.testing.expectEqual(@as(usize, 0), server_probe.close_calls);
    try pump_until(&loop, &server_probe, close_done);
    try pump_until(&loop, &client_probe, close_done);
    try std.testing.expectEqual(@as(usize, 1), server_probe.recv_calls);
    try std.testing.expectEqualStrings("rc", server_probe.order[0..server_probe.order_len]);
    try std.testing.expect(!server_probe.socket_valid_at_close);
    const result = server_probe.recv_result orelse return error.ExpectedRecvResult;
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(tempus.Error.Canceled, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 995), failure.os.value);
        },
        .progress => return error.ExpectedCanceled,
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());
    try std.testing.expect(!loop.alive());
}

fn close_during_send_waits_for_packet() !void {
    var loop: WindowsLoop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);

    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    try server.init_in_place(&loop, io, .{}, Probe.on_close, &server_probe);
    try client.init_in_place(&loop, io, .{}, Probe.on_close, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    const server_ep = try server.local_endpoint();

    var payload: [16]u8 = "0123456789abcdef".*;
    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.on_send, &client_probe);
    try client.send(&send_req, &payload, server_ep);
    try std.testing.expect(send_req.pending_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    var slot_index: ?usize = null;
    for (loop.stream_ops.slots, 0..) |slot, index| {
        if (slot.state == .active) {
            slot_index = index;
            break;
        }
    }
    const index = slot_index orelse return error.ExpectedActiveSendSlot;
    try std.testing.expectEqual(tempus.loop.stream_driver.OpKind.sendmsg, loop.stream_ops.slots[index].kind);
    try std.testing.expect(loop.stream_ops.slots[index].native != null);

    try client.close();
    try std.testing.expectEqual(@as(usize, 0), client_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());
    try std.testing.expectEqualStrings("0123456789abcdef", &payload);

    try pump_until(&loop, &client_probe, close_done);
    try std.testing.expectEqual(@as(usize, 1), client_probe.send_calls);
    try std.testing.expectEqualStrings("sc", client_probe.order[0..client_probe.order_len]);
    try std.testing.expect(!client_probe.socket_valid_at_close);
    try std.testing.expectEqualStrings("0123456789abcdef", &payload);
    switch (client_probe.send_result.?) {
        .progress => |progress| try std.testing.expect(progress.amount <= payload.len),
        .failure => |failure| try std.testing.expectEqual(tempus.Error.Canceled, failure.kind),
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    try server.close();
    try pump_until(&loop, &server_probe, close_done);
    try std.testing.expect(!loop.alive());
}

test "Platform IOCP UDP: WSAEMSGSIZE maps to raw Windows code" {
    if (comptime is_windows_target) try wsa_msgsize_maps_raw_os_code();
}

test "Platform IOCP UDP: queued oversized receive reports truncation and source" {
    if (comptime is_windows_target) try queued_oversized_receive_reports_truncation();
}

test "Platform IOCP UDP: canceled receive retains slot until completion packet" {
    if (comptime is_windows_target) try canceled_receive_retains_slot_until_packet();
}

test "Platform IOCP UDP: close during send waits for packet and orders callbacks" {
    if (comptime is_windows_target) try close_during_send_waits_for_packet();
}

fn windows_rejects_oversized_transfers() !void {
    var backend: windows.Backend = undefined;
    var tiny: [1]u8 = .{0};
    const too_large: usize = @as(usize, std.math.maxInt(i32)) + 1;
    const oversized_mut: []u8 = @as([*]u8, &tiny)[0..too_large];
    const oversized_const: []const u8 = @as([*]const u8, &tiny)[0..too_large];

    var handle = windows.BoundHandle.init(windows.Handle.from_raw(@ptrFromInt(1)));
    try std.testing.expectError(
        error.InvalidArgument,
        backend.submit_read(&handle, oversized_mut, 0, 1),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        backend.submit_write(&handle, oversized_const, 0, 1),
    );

    var raw_socket = windows.BoundSocket.init(windows.Socket.from_raw(1));
    try std.testing.expectError(
        error.InvalidArgument,
        backend.submit_socket_recv(&raw_socket, oversized_mut, 1),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        backend.submit_socket_send(&raw_socket, oversized_const, 1),
    );

    var socket: tempus.TcpSocket = .{ .bound = raw_socket };
    var send_state: @TypeOf(@as(SendRequest, undefined).datagram) = .{};
    var recv_state: @TypeOf(@as(ReceiveRequest, undefined).datagram) = .{};
    try std.testing.expectError(
        error.InvalidArgument,
        windows.Backend.stream_submit_sendmsg(&backend, &socket, &send_state, oversized_const, 1),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        windows.Backend.stream_submit_recvmsg(&backend, &socket, &recv_state, oversized_const, 1),
    );
}

test "Platform IOCP UDP: rejects unrepresentable transfer lengths at admission" {
    if (comptime is_windows_target) try windows_rejects_oversized_transfers();
}

test "Platform signatures: IOCP datagram receivers take concrete types" {
    if (comptime is_windows_target) {
        comptime {
            const SendState = @TypeOf(@as(SendRequest, undefined).datagram);
            const RecvState = @TypeOf(@as(ReceiveRequest, undefined).datagram);
            const Outcome = contract.DatagramSubmitOutcome;
            std.debug.assert(@TypeOf(windows.Backend.stream_submit_sendmsg) ==
                fn (*windows.IocpBackend, *tempus.TcpSocket, *SendState, []const u8, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(windows.Backend.stream_submit_recvmsg) ==
                fn (*windows.IocpBackend, *tempus.TcpSocket, *RecvState, []const u8, u64) tempus.Error!Outcome);
        }
    }
}
