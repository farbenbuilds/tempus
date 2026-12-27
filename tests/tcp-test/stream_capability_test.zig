const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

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
const RingStream = if (RingLoop == void) void else tempus.tcp.StreamType(RingLoop);
const RingListener = if (RingLoop == void) void else tempus.tcp.ListenerType(RingLoop);
const io = std.testing.io;
const gpa = std.testing.allocator;

fn noop_close(_: *tempus.Handle) void {}

const Missing = enum { accept, connect, send_recv };

const Probe = struct {
    calls: usize = 0,
    close_calls: usize = 0,
    result: ?tempus.Result = null,

    fn on_read(req: *RingStream.ReadRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn on_write(req: *RingStream.WriteRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn probe_called_once(probe: *Probe) bool {
    return probe.calls >= 1;
}

fn probe_called_twice(probe: *Probe) bool {
    return probe.calls >= 2;
}

fn close_adopted_stream(stream: *RingStream, started: bool) void {
    if (started or stream.core.handle.slot.is_valid()) {
        support.close_stream_quiet(stream);
    } else {
        stream.core.transport.close(&stream.core);
    }
}

fn baseline_caps() contract.RingCapabilities {
    return .{
        .poll_add = true,
        .timeout = true,
        .async_cancel = true,
        .accept = true,
        .connect = true,
        .send_recv = true,
        .read_write = true,
    };
}

fn missing_caps(missing: Missing) contract.RingCapabilities {
    var caps = baseline_caps();
    switch (missing) {
        .accept => caps.accept = false,
        .connect => caps.connect = false,
        .send_recv => caps.send_recv = false,
    }
    return caps;
}

fn supports_kind(backend: *const linux.Backend, raw: u8) bool {
    if (comptime @hasDecl(linux.Backend, "stream_supports_kind")) {
        const op: contract.StreamOp = @fromBackingInt(raw);
        return backend.stream_supports_kind(op);
    }
    return backend.stream_supports_direct();
}

fn init_ring_loop(loop: *RingLoop, capabilities: contract.RingCapabilities) !bool {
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
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 64,
        .completion_batch_max = 16,
    });
    return true;
}

fn init_missing_loop(loop: *RingLoop, missing: Missing) !bool {
    return init_ring_loop(loop, missing_caps(missing));
}

fn pump(loop: *RingLoop, steps: usize) !void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
}

const RingCounts = struct {
    poll_add: usize,
    accept: usize,
    connect: usize,
    send: usize,
    recv: usize,
};

fn ring_op_counts(backend: *const io_uring.IoUringBackend) RingCounts {
    var counts: RingCounts = .{ .poll_add = 0, .accept = 0, .connect = 0, .send = 0, .recv = 0 };
    for (backend.state.oneshots) |slot| {
        if (slot.get_state() == .unused) continue;
        const kind: io_uring_state.OpKind = @fromBackingInt(slot.op_kind);
        switch (kind) {
            .poll_add => counts.poll_add += 1,
            .accept => counts.accept += 1,
            .connect => counts.connect += 1,
            .send => counts.send += 1,
            .recv => counts.recv += 1,
            else => {},
        }
    }
    return counts;
}

test "Ring capability: probe-override ring reports per-kind socket capability gaps" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    const cases = [_]struct { missing: Missing, raw: u8 }{
        .{ .missing = .accept, .raw = 0 },
        .{ .missing = .connect, .raw = 1 },
        .{ .missing = .send_recv, .raw = 3 },
    };
    for (cases) |case| {
        var loop: RingLoop = undefined;
        if (!try init_missing_loop(&loop, case.missing)) continue;
        defer loop.deinit(gpa);
        const backend = &loop.backend;
        try std.testing.expect(!backend.stream_supports_direct());
        try std.testing.expect(!supports_kind(backend, case.raw));
        switch (case.missing) {
            .accept => {
                try std.testing.expect(supports_kind(backend, 1));
                try std.testing.expect(supports_kind(backend, 3));
            },
            .connect => {
                try std.testing.expect(supports_kind(backend, 0));
                try std.testing.expect(supports_kind(backend, 3));
            },
            .send_recv => {
                try std.testing.expect(supports_kind(backend, 0));
                try std.testing.expect(supports_kind(backend, 1));
                try std.testing.expect(!supports_kind(backend, 2));
                try std.testing.expect(!supports_kind(backend, 3));
            },
        }
    }
}

test "Ring capability: missing socket op fails pre-acceptance without staging an SQE" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();

    const cases = [_]Missing{ .accept, .connect, .send_recv };
    for (cases) |missing| {
        var loop: RingLoop = undefined;
        if (!try init_missing_loop(&loop, missing)) continue;
        defer loop.deinit(gpa);
        const ring = loop.backend.as_io_uring() orelse return error.ExpectedRing;
        const token: u64 = 0x100;
        switch (missing) {
            .accept => try std.testing.expectError(
                error.NotSupported,
                loop.backend.stream_submit_accept(&pair.client, undefined, token),
            ),
            .connect => {
                var address: std.posix.sockaddr.in = .{
                    .port = std.mem.nativeToBig(u16, 1),
                    .addr = std.mem.nativeToBig(u32, 0x7f00_0001),
                };
                const len: u32 = @intCast(@sizeOf(std.posix.sockaddr.in));
                try std.testing.expectError(
                    error.NotSupported,
                    loop.backend.stream_submit_connect(&pair.client, &address, len, token),
                );
            },
            .send_recv => {
                var buf = [_]u8{'z'};
                try std.testing.expectError(
                    error.NotSupported,
                    loop.backend.stream_submit_send(&pair.client, &buf, token),
                );
                try std.testing.expectError(
                    error.NotSupported,
                    loop.backend.stream_submit_recv(&pair.client, &buf, token),
                );
            },
        }
        try std.testing.expectEqual(@as(u32, 0), ring.state.used_user_cq());
    }
}

test "Ring capability: missing recv capability falls back to ring readiness before acceptance" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var loop: RingLoop = undefined;
    if (!try init_missing_loop(&loop, .send_recv)) return error.SkipZigTest;

    var probe: Probe = .{};
    var stream: RingStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, stream_started);
        support.pump_quiet(&loop, 8);
        loop.deinit(gpa);
    }
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, Probe.on_close, &probe);
    stream_initialized = true;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var req: RingStream.ReadRequest = undefined;
    req.init_in_place(Probe.on_read, &probe);
    var buf: [4]u8 = @splat(0);
    try stream.read(&req, &buf);
    const ring = loop.backend.as_io_uring() orelse return error.ExpectedRing;
    const counts = ring_op_counts(ring);
    try std.testing.expectEqual(@as(usize, 1), counts.poll_add);
    try std.testing.expectEqual(@as(usize, 0), counts.recv);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    const written = try posix.Runtime.write_nonblocking(pair.peer.fd, "q");
    try std.testing.expectEqual(@as(usize, 1), written.progress);
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &probe,
        probe_called_once,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    switch (probe.result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 1), progress.amount),
        .failure => return error.ExpectedReadProgress,
    }
    try std.testing.expectEqualStrings("q", buf[0..1]);
}

test "Ring capability: forced ring readiness stream_rearm and finish work" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var loop: RingLoop = undefined;
    if (!try init_missing_loop(&loop, .send_recv)) return error.SkipZigTest;
    defer {
        support.pump_quiet(&loop, 8);
        loop.deinit(gpa);
    }

    const token = tempus.loop.stream_driver.encode_wait_token(0, 1);
    const initial: contract.Interest = .{ .readable = true, .oneshot = true };
    const updated: contract.Interest = .{ .readable = true, .writable = true, .oneshot = true };
    try loop.backend.stream_watch(&pair.client, initial, token);
    try loop.backend.stream_rearm(token, updated);
    try std.testing.expect(loop.backend.active_count() >= 1);
    try loop.backend.stream_finish(token);
    try std.testing.expectError(error.InvalidArgument, loop.backend.stream_rearm(token, initial));
    try std.testing.expectError(error.InvalidArgument, loop.backend.stream_finish(token));
    try pump(&loop, 16);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
}

test "Ring capability: forced ring dual readiness waiters rearm on shared socket" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);

    var loop: RingLoop = undefined;
    if (!try init_missing_loop(&loop, .send_recv)) return error.SkipZigTest;
    var probe: Probe = .{};
    var stream: RingStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, stream_started);
        support.pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, Probe.on_close, &probe);
    stream_initialized = true;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var read_req: RingStream.ReadRequest = undefined;
    var write_req: RingStream.WriteRequest = undefined;
    read_req.init_in_place(Probe.on_read, &probe);
    write_req.init_in_place(Probe.on_write, &probe);
    var read_buf: [8]u8 = @splat(0);
    const write_buf = "w";
    try stream.read(&read_req, &read_buf);
    try stream.write(&write_req, write_buf);

    const ring = loop.backend.as_io_uring() orelse return error.ExpectedRing;
    const counts = ring_op_counts(ring);
    try std.testing.expect(counts.poll_add > 0);
    try std.testing.expectEqual(@as(usize, 0), counts.send);
    try std.testing.expectEqual(@as(usize, 0), counts.recv);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&read_req.request),
    );
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &probe,
        probe_called_once,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&write_req.request),
    );
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &probe,
        probe_called_twice,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
}

const RingAcceptProbe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    accepted_valid: bool = false,

    fn on_accept(req: *tempus.TcpAcceptRequest) void {
        const self: *RingAcceptProbe = @ptrCast(@alignCast(req.userdata.?));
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
};

fn ring_accept_probe_called(probe: *RingAcceptProbe) bool {
    return probe.calls >= 1;
}

const RingConnectProbe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,

    fn on_connect(req: *tempus.TcpConnectRequest) void {
        const self: *RingConnectProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }
};

fn ring_connect_probe_called(probe: *RingConnectProbe) bool {
    return probe.calls >= 1;
}

test "Ring capability: successful direct accept and connect SQEs avoid readiness and replay" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var loop: RingLoop = undefined;
    if (!try init_ring_loop(&loop, baseline_caps())) return error.SkipZigTest;
    var listener: RingListener = undefined;
    var client: RingStream = undefined;
    var listener_started = false;
    var client_started = false;
    defer {
        if (client_started and loop.alive()) support.close_stream_quiet(&client);
        if (listener_started and loop.alive()) support.close_listener_quiet(&listener);
        support.pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }

    try listener.init_in_place(&loop, io, .{}, noop_close, null);
    try listener.listen(tempus.TcpEndpoint.loopback(0), 8);
    listener_started = true;
    const endpoint = try listener.local_endpoint();

    var accept_probe: RingAcceptProbe = .{};
    var accept_req: tempus.TcpAcceptRequest = undefined;
    accept_req.init_in_place(RingAcceptProbe.on_accept, &accept_probe);
    try listener.accept(&accept_req);
    var counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 1), counts.accept);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    var connect_probe: RingConnectProbe = .{};
    var connect_req: tempus.TcpConnectRequest = undefined;
    connect_req.init_in_place(RingConnectProbe.on_connect, &connect_probe);
    try client.init_in_place(&loop, io, .{}, noop_close, null);
    try client.start(false);
    client_started = true;
    try client.connect(&connect_req, endpoint);
    counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 1), counts.accept);
    try std.testing.expectEqual(@as(usize, 1), counts.connect);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &accept_probe,
        ring_accept_probe_called,
        support.io_wait_timeout_ns,
    );
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &connect_probe,
        ring_connect_probe_called,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), accept_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), connect_probe.calls);
    switch (accept_probe.result.?) {
        .progress => try std.testing.expect(accept_probe.accepted_valid),
        .failure => return error.ExpectedAcceptProgress,
    }
    switch (connect_probe.result.?) {
        .progress => try std.testing.expect(client.is_connected()),
        .failure => return error.ExpectedConnectProgress,
    }
    counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 0), counts.accept);
    try std.testing.expectEqual(@as(usize, 0), counts.connect);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), accept_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), connect_probe.calls);
}

test "Ring capability: successful direct send and recv SQEs avoid readiness and replay" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var loop: RingLoop = undefined;
    if (!try init_ring_loop(&loop, baseline_caps())) return error.SkipZigTest;
    var probe: Probe = .{};
    var stream: RingStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, stream_started);
        support.pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }

    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, Probe.on_close, &probe);
    stream_initialized = true;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var write_req: RingStream.WriteRequest = undefined;
    write_req.init_in_place(Probe.on_write, &probe);
    const payload = "ping";
    try stream.write(&write_req, payload);
    var counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 1), counts.send);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &probe,
        probe_called_once,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    switch (probe.result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
        .failure => return error.ExpectedWriteProgress,
    }
    counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 0), counts.send);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    var received: [4]u8 = @splat(0);
    switch (try posix.Runtime.recv_nonblocking(pair.peer.fd, &received)) {
        .progress => |amount| try std.testing.expectEqual(@as(usize, 4), amount),
        .would_block, .end_of_stream => return error.ExpectedWrittenBytes,
    }
    try std.testing.expectEqualStrings(payload, &received);

    const written = try posix.Runtime.write_nonblocking(pair.peer.fd, "q");
    try std.testing.expectEqual(@as(usize, 1), written.progress);
    var read_req: RingStream.ReadRequest = undefined;
    read_req.init_in_place(Probe.on_read, &probe);
    var read_buf: [4]u8 = @splat(0);
    try stream.read(&read_req, &read_buf);
    counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 1), counts.recv);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);
    try support.wait_for(
        RingLoop,
        &loop,
        io,
        &probe,
        probe_called_twice,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    switch (probe.result.?) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 1), progress.amount),
        .failure => return error.ExpectedReadProgress,
    }
    try std.testing.expectEqualStrings("q", read_buf[0..1]);
    counts = ring_op_counts(loop.backend.as_io_uring() orelse return error.ExpectedRing);
    try std.testing.expectEqual(@as(usize, 0), counts.recv);
    try std.testing.expectEqual(@as(usize, 0), counts.poll_add);

    try pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
}
