const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const io_uring_state = platform.io_uring_state;

const linux = if (platform.is_linux) platform.linux else struct {};
const io_uring = if (platform.is_linux) platform.io_uring else struct {};
const RingLoop = if (platform.is_linux)
    tempus.LoopType(platform.linux.Backend, posix.MonotonicClock)
else
    void;
const UdpSocket = if (RingLoop == void) void else tempus.UdpSocketType(RingLoop);
const Endpoint = tempus.UdpEndpoint;
const SendRequest = tempus.UdpSendRequest;
const ReceiveRequest = tempus.UdpReceiveRequest;
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn ringCoreCaps(sendmsg: bool, recvmsg: bool) contract.RingCapabilities {
    return .{
        .poll_add = true,
        .timeout = true,
        .async_cancel = true,
        .read_write = true,
        .sendmsg = sendmsg,
        .recvmsg = recvmsg,
    };
}

fn initRingLoop(loop: *RingLoop, capabilities: contract.RingCapabilities) !bool {
    const backend = linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{
            .status = .ready,
            .capabilities = capabilities,
        },
    }) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return false,
        else => return err,
    };
    try loop.init_in_place_with_backend(gpa, posix.MonotonicClock{}, backend, .{
        .handle_capacity_max = 16,
        .completion_capacity_max = 32,
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 64,
        .completion_batch_max = 16,
    });
    return true;
}

fn pump(loop: *RingLoop, steps: usize) !void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
}

const Counts = struct {
    poll_add: usize = 0,
    sendmsg: usize = 0,
    recvmsg: usize = 0,
};

fn ringCounts(loop: *RingLoop) Counts {
    var counts: Counts = .{};
    const backend = loop.backend.as_io_uring() orelse return counts;
    for (backend.state.oneshots) |slot| {
        if (slot.get_state() == .unused) continue;
        const kind: io_uring_state.OpKind = @fromBackingInt(slot.op_kind);
        switch (kind) {
            .poll_add => counts.poll_add += 1,
            .sendmsg => counts.sendmsg += 1,
            .recvmsg => counts.recvmsg += 1,
            else => {},
        }
    }
    return counts;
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

    fn onSend(req: *SendRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.send_calls += 1;
        self.send_result = req.result();
    }

    fn onRecv(req: *ReceiveRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
        self.source = req.source;
        self.message_len = req.message_len;
        self.truncated = req.truncated;
    }

    fn onClose(_: *tempus.Handle) void {
        // Shared probe counts through the close callback below.
    }
};

fn sendDone(probe: *Probe) bool {
    return probe.send_calls >= 1;
}

fn recvDone(probe: *Probe) bool {
    return probe.recv_calls >= 1;
}

fn noopClose(_: *tempus.Handle) void {}

fn wait(loop: *RingLoop, probe: *Probe, comptime predicate: fn (*Probe) bool) !void {
    return support.wait_for(RingLoop, loop, io, probe, predicate, support.io_wait_timeout_ns);
}

fn closePair(loop: *RingLoop, server: *UdpSocket, client: *UdpSocket) void {
    if (server.state() == .bound) server.close() catch {};
    if (client.state() == .bound) client.close() catch {};
    pump(loop, 16) catch {};
}

test "UDP ring capability: direct sendmsg and recvmsg SQEs avoid poll_add" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var loop: RingLoop = undefined;
    if (!try initRingLoop(&loop, ringCoreCaps(true, true))) return error.SkipZigTest;
    defer loop.deinit(gpa);

    try std.testing.expect(loop.backend.stream_supports_kind(.sendmsg));
    try std.testing.expect(loop.backend.stream_supports_kind(.recvmsg));

    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    try server.init_in_place(&loop, io, .{}, Probe.onClose, &server_probe);
    try client.init_in_place(&loop, io, .{}, noopClose, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    defer closePair(&loop, &server, &client);
    const server_ep = try server.local_endpoint();

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.onRecv, &server_probe);
    var buffer: [8]u8 = @splat(0);
    try server.receive(&recv_req, &buffer);
    var counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 1), counts.recvmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.onSend, &client_probe);
    try client.send(&send_req, "direct", server_ep);
    counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 1), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 1), counts.recvmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    try wait(&loop, &client_probe, sendDone);
    try wait(&loop, &server_probe, recvDone);
    try std.testing.expectEqual(@as(usize, 1), client_probe.send_calls);
    try std.testing.expectEqual(@as(usize, 1), server_probe.recv_calls);
    switch (client_probe.send_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 6), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    switch (server_probe.recv_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 6), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqualStrings("direct", buffer[0..6]);
    try std.testing.expectEqual(@as(u64, 6), server_probe.message_len);
    try std.testing.expect(!server_probe.truncated);
    counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 0), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.recvmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);
}

test "UDP ring capability: missing recvmsg selects readiness without recvmsg SQE or replay" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var loop: RingLoop = undefined;
    if (!try initRingLoop(&loop, ringCoreCaps(true, false))) return error.SkipZigTest;
    defer loop.deinit(gpa);

    try std.testing.expect(loop.backend.stream_supports_kind(.sendmsg));
    try std.testing.expect(!loop.backend.stream_supports_kind(.recvmsg));

    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    try server.init_in_place(&loop, io, .{}, noopClose, &server_probe);
    try client.init_in_place(&loop, io, .{}, noopClose, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    defer closePair(&loop, &server, &client);
    const server_ep = try server.local_endpoint();

    var recv_req: ReceiveRequest = undefined;
    recv_req.init_in_place(Probe.onRecv, &server_probe);
    var buffer: [8]u8 = @splat(0);
    try server.receive(&recv_req, &buffer);
    var counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 0), counts.recvmsg);
    try std.testing.expect(counts.poll_add >= 1);

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.onSend, &client_probe);
    try client.send(&send_req, "fallback", server_ep);
    counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 1), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.recvmsg);

    try wait(&loop, &client_probe, sendDone);
    try wait(&loop, &server_probe, recvDone);
    try std.testing.expectEqual(@as(usize, 1), server_probe.recv_calls);
    switch (server_probe.recv_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 8), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqualStrings("fallback", buffer[0..8]);
    counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 0), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.recvmsg);
}

test "UDP ring capability: missing sendmsg falls back without sendmsg SQE or replay" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var loop: RingLoop = undefined;
    if (!try initRingLoop(&loop, ringCoreCaps(false, true))) return error.SkipZigTest;
    defer loop.deinit(gpa);

    try std.testing.expect(!loop.backend.stream_supports_kind(.sendmsg));
    try std.testing.expect(loop.backend.stream_supports_kind(.recvmsg));

    var server_probe: Probe = .{};
    var client_probe: Probe = .{};
    var server: UdpSocket = undefined;
    var client: UdpSocket = undefined;
    try server.init_in_place(&loop, io, .{}, noopClose, &server_probe);
    try client.init_in_place(&loop, io, .{}, noopClose, &client_probe);
    try server.bind(Endpoint.loopback(0));
    try client.bind(Endpoint.loopback(0));
    defer closePair(&loop, &server, &client);
    const server_ep = try server.local_endpoint();

    var send_req: SendRequest = undefined;
    send_req.init_in_place(Probe.onSend, &client_probe);
    try client.send(&send_req, "ready", server_ep);
    var counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 0), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);
    try std.testing.expectEqual(@as(usize, 0), counts.recvmsg);
    try wait(&loop, &client_probe, sendDone);
    try std.testing.expectEqual(@as(usize, 1), client_probe.send_calls);
    switch (client_probe.send_result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 5), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    counts = ringCounts(&loop);
    try std.testing.expectEqual(@as(usize, 0), counts.sendmsg);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);
}
