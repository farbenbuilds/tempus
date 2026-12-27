const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const observers = tempus.observers;
const ops = tempus.loop.ops;
const stream_driver = tempus.loop.stream_driver;
const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeBackend = fake.FakeStreamBackend;
const FakeLoop = tempus.LoopType(FakeBackend, *support.Clock);
const FakeStream = tempus.tcp.StreamType(FakeLoop);

const observer_flag: u64 = 1 << 63;
const stream_flag: u64 = 1 << 62;
const namespace_mask: u64 = observer_flag | stream_flag;

fn noop_request(_: *tempus.Request) void {}
fn noop_close(_: *tempus.Handle) void {}
fn noop_poll(_: *tempus.Poll) void {}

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

fn with_generation(token: u64, generation: u32) u64 {
    const mask: u64 = @as(u64, 0x3fff_ffff) << 32;
    return (token & ~mask) | (@as(u64, generation) << 32);
}

test "Token isolation: encoders keep disjoint namespace bits and generation masks" {
    const observer_token = observers.encode_token(7, 11);
    const op_token = ops.Token.encode(7, 11);
    const slot_token = stream_driver.encode_token(7, 11);
    const wait_token = stream_driver.encode_wait_token(7, 11);

    try std.testing.expectEqual(@as(u64, observer_flag), observers.token_flag);
    try std.testing.expectEqual(@as(u64, stream_flag), stream_driver.token_flag);
    try std.testing.expectEqual(observers.token_generation_max, ops.Token.generation_max);
    try std.testing.expectEqual(observers.token_generation_max, stream_driver.token_generation_max);
    try std.testing.expectEqual(@as(u32, 0x3fff_ffff), observers.token_generation_max);
    try std.testing.expectEqual(@as(u64, observer_flag), observer_token & namespace_mask);
    try std.testing.expectEqual(@as(u64, 0), op_token & namespace_mask);
    try std.testing.expectEqual(@as(u64, stream_flag), slot_token & namespace_mask);
    try std.testing.expectEqual(@as(u64, stream_flag), wait_token & namespace_mask);
    try std.testing.expect(observer_token != op_token);
    try std.testing.expect(observer_token != slot_token);
    try std.testing.expect(slot_token != wait_token);

    comptime {
        const generation_bits: u64 = @as(u64, observers.token_generation_max) << 32;
        std.debug.assert(generation_bits & namespace_mask == 0);
        std.debug.assert(generation_bits & stream_driver.wait_bit == 0);
        std.debug.assert(observers.token_flag != stream_driver.token_flag);
        std.debug.assert((observers.token_flag & stream_driver.token_flag) == 0);
        std.debug.assert(ops.Token.generation_max == observers.token_generation_max);
        std.debug.assert(stream_driver.token_generation_max == observers.token_generation_max);
    }

    const both = observer_flag | stream_flag;
    const both_observer = with_generation(observer_token, 11) | both;
    const both_slot = with_generation(slot_token, 11) | both;
    const both_wait = with_generation(wait_token, 11) | both;
    try std.testing.expect(observers.decode_token(both_observer) == null);
    try std.testing.expect(stream_driver.decode_token(both_slot) == null);
    try std.testing.expect(stream_driver.decode_wait_token(both_wait) == null);
}

test "Token isolation: ops table rejects stream namespace directly" {
    var table: ops.Table = .{};
    try table.init_in_place(gpa, 4);
    defer table.deinit(gpa);

    const reservation = try table.reserve();
    var req: tempus.Request = undefined;
    req.init_in_place(noop_request, null);
    var h: tempus.Handle = undefined;
    h.init_in_place(.stream, noop_close, null);
    table.commit(reservation, &req, &h);
    try std.testing.expect(ops.Token.decode(reservation.token) != null);
    try std.testing.expect(ops.Token.decode(reservation.token | stream_flag) == null);
    try std.testing.expect(ops.Token.decode(reservation.token | observer_flag) == null);
    try std.testing.expect(ops.Token.decode(reservation.token | stream_flag | observer_flag) == null);
    try std.testing.expect(table.resolve(reservation.token) != null);
    try std.testing.expect(table.resolve(reservation.token | stream_flag) == null);
    try std.testing.expect(table.resolve(reservation.token | observer_flag) == null);
    try std.testing.expect(table.resolve(reservation.token | stream_flag | observer_flag) == null);
    try std.testing.expect(table.resolve(with_generation(reservation.token, 2)) == null);
}

const RouteProbe = struct {
    request_calls: usize = 0,
    request_result: ?tempus.Result = null,
    poll_calls: usize = 0,
    write_calls: usize = 0,
    read_calls: usize = 0,
    write_result: ?tempus.Result = null,
    close_calls: usize = 0,

    fn on_request(req: *tempus.Request) void {
        const self: *RouteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.request_result = req.result;
    }

    fn on_poll(p: *tempus.Poll) void {
        const self: *RouteProbe = @ptrCast(@alignCast(p.userdata.?));
        self.poll_calls += 1;
    }

    fn on_write(req: *FakeStream.WriteRequest) void {
        const self: *RouteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.write_calls += 1;
        self.write_result = req.result();
    }

    fn on_read(req: *FakeStream.ReadRequest) void {
        const self: *RouteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *RouteProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Token routing: ops, observer, and direct stream-slot events resolve only in owner" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    var probe: RouteProbe = .{};
    var stream: FakeStream = undefined;
    var stream_started = false;
    var ops_handle: tempus.Handle = undefined;
    var ops_registered = false;
    var poll_handle: tempus.Poll = undefined;
    var poll_registered = false;
    defer {
        if (stream_started and loop.alive()) {
            support.close_stream_quiet(&stream);
        }
        if (poll_registered) support.close_handle_quiet(&loop, &poll_handle.handle);
        if (ops_registered) support.close_handle_quiet(&loop, &ops_handle);
        support.pump_quiet(&loop, 8);
        loop.deinit(gpa);
    }

    ops_handle.init_in_place(.stream, noop_close, &probe);
    try loop.register_handle(&ops_handle, false);
    ops_registered = true;
    try loop.handle_activate(&ops_handle);
    var target: tempus.Request = undefined;
    target.init_in_place_on_handle(&ops_handle, RouteProbe.on_request, &probe);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.watch_fd(&target, 1, .{ .readable = true });
    const ops_token = loop.backend.last_watch_token;
    try std.testing.expectEqual(@as(u64, 0), ops_token & namespace_mask);

    poll_handle.init_in_place(RouteProbe.on_poll, noop_close, &probe);
    try loop.register_handle(&poll_handle.handle, false);
    poll_registered = true;
    try loop.poll_start(&poll_handle, 2, .{ .readable = true });
    const observer_token = loop.backend.last_watch_token;
    try std.testing.expectEqual(@as(u64, observer_flag), observer_token & namespace_mask);

    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, RouteProbe.on_close, &probe);
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;
    var write_req: FakeStream.WriteRequest = undefined;
    write_req.init_in_place(RouteProbe.on_write, &probe);
    const write_buf = "abcd";
    try stream.write(&write_req, write_buf);
    const slot_token = loop.backend.last_submit_token;
    try std.testing.expectEqual(@as(u64, stream_flag), slot_token & namespace_mask);

    try loop.backend.push(ops_token, .{ .readable = true }, .{}, 3);
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.poll_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.write_calls);

    try loop.backend.inject(observer_token, .{ .readable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.write_calls);

    try loop.backend.push(slot_token, .{}, .{}, 4);
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.write_calls);
    try std.testing.expectEqual(tempus.Result{ .progress = .{ .amount = 4 } }, probe.write_result.?);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls);

    // Forged observer|stream tokens and stale generations belong to no owner.
    try loop.backend.inject(observer_token | stream_flag, .{ .readable = true });
    try loop.backend.push(ops_token | stream_flag, .{ .readable = true }, .{}, 3);
    try loop.backend.push(with_generation(ops_token, 2), .{ .readable = true }, .{}, 3);
    try loop.backend.push(with_generation(observer_token, 2), .{ .readable = true }, .{}, 0);
    try loop.backend.push(with_generation(slot_token, 2), .{}, .{}, 4);
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.write_calls);

    var forged_req: FakeStream.WriteRequest = undefined;
    forged_req.init_in_place(RouteProbe.on_write, &probe);
    try stream.write(&forged_req, write_buf);
    const forged_slot = loop.backend.last_submit_token;
    try loop.backend.push(forged_slot | observer_flag, .{}, .{}, 4);
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.write_calls);
    try loop.backend.push(forged_slot, .{}, .{}, 4);
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 2), probe.write_calls);
}

test "Token routing: readiness stream-wait events reject forged namespace bits and stale tokens" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{
        .legacy_supports_direct = false,
        .direct_ops = .{ false, false, false, false, false, false },
    });
    var probe: RouteProbe = .{};
    var stream: FakeStream = undefined;
    var started = false;
    defer {
        if (started and loop.alive()) support.close_stream_quiet(&stream);
        support.pump_quiet(&loop, 8);
        loop.deinit(gpa);
    }

    const client_fd = pair.client.fd;
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, RouteProbe.on_close, &probe);
    pair.client = .invalid;
    try stream.start(false);
    started = true;

    var read_req: FakeStream.ReadRequest = undefined;
    read_req.init_in_place(RouteProbe.on_read, &probe);
    var read_buf: [4]u8 = @splat(0);
    try stream.read(&read_req, &read_buf);
    const wait_token = loop.backend.last_watch_token;
    try std.testing.expectEqual(@as(u64, stream_flag), wait_token & namespace_mask);
    try std.testing.expect((wait_token & stream_driver.wait_bit) != 0);

    const written = try posix.Runtime.write_nonblocking(pair.peer.fd, "z");
    try std.testing.expectEqual(@as(usize, 1), written.progress);
    const readable = try socket_pair.wait_fd(
        io,
        client_fd,
        std.posix.POLL.IN,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((readable & std.posix.POLL.IN) != 0);

    try loop.backend.inject(wait_token | observer_flag, .{ .readable = true });
    try loop.backend.inject(wait_token | observer_flag | stream_flag, .{ .readable = true });
    try loop.backend.inject(with_generation(wait_token, 2), .{ .readable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 0), probe.read_calls);

    try loop.backend.inject(wait_token, .{ .readable = true });
    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.read_calls);
    try std.testing.expectEqualStrings("z", read_buf[0..1]);
}

const MixedOrderProbe = struct {
    ops_calls: [2]usize = .{ 0, 0 },
    ops_amount: [2]u64 = .{ 0, 0 },
    poll_calls: [2]usize = .{ 0, 0 },
    stream_calls: usize = 0,
    stream_amount: u64 = 0,
    close_calls: usize = 0,

    fn on_op(req: *tempus.Request) void {
        const tag: *MixedOpTag = @ptrCast(@alignCast(req.userdata.?));
        const self = tag.probe;
        self.ops_calls[tag.index] += 1;
        switch (req.result) {
            .progress => |progress| self.ops_amount[tag.index] = progress.amount,
            .failure => {},
        }
    }

    fn on_stream_read(req: *FakeStream.ReadRequest) void {
        const self: *MixedOrderProbe = @ptrCast(@alignCast(req.userdata.?));
        self.stream_calls += 1;
        switch (req.result()) {
            .progress => |progress| self.stream_amount = progress.amount,
            .failure => {},
        }
    }

    fn on_poll(p: *tempus.Poll) void {
        const tag: *MixedPollTag = @ptrCast(@alignCast(p.userdata.?));
        tag.probe.poll_calls[tag.index] += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *MixedOrderProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

const MixedOpTag = struct {
    probe: *MixedOrderProbe,
    index: usize,
};

const MixedPollTag = struct {
    probe: *MixedOrderProbe,
    index: usize,
};

test "Token routing: stream event failure defers operations without replaying observers" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock, .{});
    var probe: MixedOrderProbe = .{};
    var ops_handle: tempus.Handle = undefined;
    var poll_a: tempus.Poll = undefined;
    var poll_b: tempus.Poll = undefined;
    var stream: FakeStream = undefined;
    var stream_started = false;
    defer {
        if (stream_started and loop.alive()) support.close_stream_quiet(&stream);
        if (poll_a.handle.slot.is_valid()) support.close_handle_quiet(&loop, &poll_a.handle);
        if (poll_b.handle.slot.is_valid()) support.close_handle_quiet(&loop, &poll_b.handle);
        if (ops_handle.slot.is_valid()) support.close_handle_quiet(&loop, &ops_handle);
        support.pump_quiet(&loop, 16);
        loop.deinit(gpa);
    }

    ops_handle.init_in_place(.stream, noop_close, &probe);
    try loop.register_handle(&ops_handle, false);
    try loop.handle_activate(&ops_handle);
    var op_tag0 = MixedOpTag{ .probe = &probe, .index = 0 };
    var op_tag1 = MixedOpTag{ .probe = &probe, .index = 1 };
    var target0: tempus.Request = undefined;
    var target1: tempus.Request = undefined;
    target0.init_in_place_on_handle(&ops_handle, MixedOrderProbe.on_op, &op_tag0);
    target1.init_in_place_on_handle(&ops_handle, MixedOrderProbe.on_op, &op_tag1);
    try loop.submit_request(&target0);
    try loop.activate_request(&target0);
    try loop.watch_fd(&target0, 51, .{ .readable = true });
    const op0_token = loop.backend.last_watch_token;
    try loop.submit_request(&target1);
    try loop.activate_request(&target1);
    try loop.watch_fd(&target1, 52, .{ .readable = true });
    const op1_token = loop.backend.last_watch_token;

    var poll_tag_a = MixedPollTag{ .probe = &probe, .index = 0 };
    var poll_tag_b = MixedPollTag{ .probe = &probe, .index = 1 };
    poll_a.init_in_place(MixedOrderProbe.on_poll, noop_close, &poll_tag_a);
    poll_b.init_in_place(MixedOrderProbe.on_poll, noop_close, &poll_tag_b);
    try loop.register_handle(&poll_a.handle, false);
    try loop.poll_start(&poll_a, 61, .{ .readable = true });
    const poll_a_token = loop.backend.last_watch_token;
    try loop.register_handle(&poll_b.handle, false);
    try loop.poll_start(&poll_b, 62, .{ .readable = true });
    const poll_b_token = loop.backend.last_watch_token;

    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, MixedOrderProbe.on_close, &probe);
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;
    var read_req: FakeStream.ReadRequest = undefined;
    read_req.init_in_place(MixedOrderProbe.on_stream_read, &probe);
    var read_buf: [4]u8 = @splat(0);
    try stream.read(&read_req, &read_buf);
    const stream_token = loop.backend.last_submit_token;

    try loop.backend.push(op0_token, .{ .readable = true }, .{}, 3);
    try loop.backend.inject(poll_a_token, .{ .readable = true });
    try loop.backend.push(stream_token, .{}, .{}, 1);
    try loop.backend.inject(poll_b_token, .{ .readable = true });
    try loop.backend.push(op1_token, .{ .readable = true }, .{}, 4);
    loop.backend.fail_finish_remaining = 1;

    try std.testing.expectError(error.Os, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls[0]);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls[1]);
    try std.testing.expectEqual(@as(usize, 0), probe.ops_calls[0]);
    try std.testing.expectEqual(@as(usize, 0), probe.ops_calls[1]);
    try std.testing.expectEqual(@as(usize, 0), probe.stream_calls);
    try std.testing.expect(loop.deferred_len > 0);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls[0]);
    try std.testing.expectEqual(@as(usize, 1), probe.poll_calls[1]);
    try std.testing.expectEqual(@as(usize, 1), probe.ops_calls[0]);
    try std.testing.expectEqual(@as(u64, 3), probe.ops_amount[0]);
    try std.testing.expectEqual(@as(usize, 1), probe.ops_calls[1]);
    try std.testing.expectEqual(@as(u64, 4), probe.ops_amount[1]);
    try std.testing.expectEqual(@as(usize, 1), probe.stream_calls);
    try std.testing.expectEqual(@as(u64, 1), probe.stream_amount);
    try std.testing.expectEqual(@as(u32, 0), loop.deferred_len);

    try stream.close();
    try loop.close_handle(&poll_a.handle);
    try loop.close_handle(&poll_b.handle);
    try loop.close_handle(&ops_handle);
    try pump(&loop, 16);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}
