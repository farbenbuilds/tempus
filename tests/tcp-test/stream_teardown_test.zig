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
const Result = tempus.Result;

fn initLoop(loop: *FakeLoop, clock: *support.Clock) !void {
    try loop.init_in_place_with_backend(gpa, clock, .{
        .legacy_supports_direct = false,
        .direct_ops = .{ false, false, false, false },
    }, .{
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

fn expectFailure(result: Result, kind: tempus.Error) !void {
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(kind, failure.kind),
        .progress => return error.ExpectedFailure,
    }
}

const Probe = struct {
    calls: usize = 0,
    result: ?Result = null,
    close_calls: usize = 0,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *Probe, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn onRead(req: *FakeStream.ReadRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.record('r');
    }

    fn onWrite(req: *FakeStream.WriteRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.record('w');
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('c');
    }
};

const DualFixture = struct {
    pair: socket_pair.Pair,
    loop: FakeLoop = undefined,
    clock: support.Clock = .{},
    stream: FakeStream = undefined,
    read_req: FakeStream.ReadRequest = undefined,
    write_req: FakeStream.WriteRequest = undefined,
    read_buf: [8]u8 = @splat(0),
    write_buf: [1]u8 = .{'x'},
    wait_token: u64 = 0,

    fn setupReadWrite(self: *DualFixture, probe: *Probe) !void {
        self.pair = try socket_pair.open();
        try fillClientSendBuffer(self.pair.client.fd);
        try initLoop(&self.loop, &self.clock);
        try self.stream.init_adopted_in_place(
            &self.loop,
            io,
            self.pair.client,
            .{},
            Probe.onClose,
            probe,
        );
        self.pair.client = .invalid;
        try self.stream.start(false);

        self.read_req.init_in_place(Probe.onRead, probe);
        self.write_req.init_in_place(Probe.onWrite, probe);
        try self.stream.read(&self.read_req, &self.read_buf);
        try std.testing.expectEqual(@as(u32, 1), self.loop.backend.watch_calls);
        try self.stream.write(&self.write_req, &self.write_buf);
        try std.testing.expectEqual(@as(u32, 1), self.loop.backend.active_registrations);
        try std.testing.expectEqual(@as(u32, 2), self.loop.backend.watch_calls +
            self.loop.backend.rearm_calls);
        self.wait_token = self.loop.backend.last_watch_token;
        const interest = self.loop.backend.interest_for(self.wait_token) orelse
            return error.ExpectedWaitRegistration;
        try std.testing.expect(interest.readable and interest.writable);
    }

    fn teardown(self: *DualFixture) void {
        if (self.loop.alive() or self.loop.stream_ops.active_count() != 0) {
            // Best-effort cleanup after a failed assertion; ownership stays explicit.
            self.stream.close() catch {};
            pump(&self.loop, 8) catch {};
        }
        self.loop.deinit(gpa);
        self.pair.close();
    }
};

const SingleFixture = struct {
    pair: socket_pair.Pair,
    loop: FakeLoop = undefined,
    clock: support.Clock = .{},
    stream: FakeStream = undefined,
    read_req: FakeStream.ReadRequest = undefined,
    read_buf: [8]u8 = @splat(0),

    fn setupRead(self: *SingleFixture, probe: *Probe) !void {
        self.pair = try socket_pair.open();
        try initLoop(&self.loop, &self.clock);
        try self.stream.init_adopted_in_place(
            &self.loop,
            io,
            self.pair.client,
            .{},
            Probe.onClose,
            probe,
        );
        self.pair.client = .invalid;
        try self.stream.start(false);
        self.read_req.init_in_place(Probe.onRead, probe);
        try self.stream.read(&self.read_req, &self.read_buf);
        try std.testing.expectEqual(@as(u32, 1), self.loop.backend.watch_calls);
    }

    fn teardown(self: *SingleFixture) void {
        if (self.loop.alive() or self.loop.stream_ops.active_count() != 0) {
            self.stream.close() catch {};
            pump(&self.loop, 8) catch {};
        }
        self.loop.deinit(gpa);
        self.pair.close();
    }
};

test "Readiness teardown: cancel finish failure propagates and rolls back" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var probe: Probe = .{};
    var fx: SingleFixture = undefined;
    try fx.setupRead(&probe);
    defer fx.teardown();
    const wait_token = fx.loop.backend.last_watch_token;

    fx.loop.backend.fail_finish_remaining = 1;
    try std.testing.expectError(
        error.Os,
        fx.stream.cancel(&fx.read_req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), fx.loop.backend.active_registrations);
    try std.testing.expect(fx.loop.backend.has_registration(wait_token));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.read_req.request),
    );
    try std.testing.expectEqual(@as(u32, 0), fx.loop.backend.active_registrations);
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expectFailure(probe.result.?, error.Canceled);

    try fx.loop.backend.inject(wait_token, .{ .readable = true });
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    var next_req: FakeStream.ReadRequest = undefined;
    var next_buf: [4]u8 = @splat(0);
    next_req.init_in_place(Probe.onRead, &probe);
    try fx.stream.read(&next_req, &next_buf);
    const next_token = fx.loop.backend.last_watch_token;
    try std.testing.expect(next_token != wait_token);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&next_req.request),
    );
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.backend.active_registrations);
}

test "Readiness teardown: close with shared wait finish failure retries then closes" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var probe: Probe = .{};
    var fx: DualFixture = undefined;
    try fx.setupReadWrite(&probe);
    defer fx.teardown();

    fx.loop.backend.fail_finish_remaining = 2;
    try fx.stream.close();
    try std.testing.expectError(error.Os, fx.loop.run_now(io));
    try std.testing.expectEqual(@as(u32, 1), fx.loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(fx.stream.core.transport.socket.is_valid());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try pump(&fx.loop, 4);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!fx.stream.core.transport.socket.is_valid());
    try std.testing.expectEqual(@as(u32, 0), fx.loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqualStrings("rwc", probe.order[0..probe.order_len]);
}

test "Readiness teardown: rearm failure with two waiters rolls back cancel" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var probe: Probe = .{};
    var fx: DualFixture = undefined;
    try fx.setupReadWrite(&probe);
    defer fx.teardown();
    const wait_token = fx.wait_token;

    fx.loop.backend.fail_rearm_remaining = 1;
    try std.testing.expectError(
        error.Os,
        fx.stream.cancel(&fx.read_req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), fx.loop.backend.active_registrations);
    const interest = fx.loop.backend.interest_for(wait_token) orelse
        return error.ExpectedWaitRegistration;
    try std.testing.expect(interest.readable and interest.writable);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.read_req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), fx.loop.backend.active_registrations);
    const narrowed = fx.loop.backend.interest_for(wait_token) orelse
        return error.ExpectedWaitRegistration;
    try std.testing.expect(!narrowed.readable and narrowed.writable);
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expectFailure(probe.result.?, error.Canceled);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.write_req.request),
    );
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try expectFailure(probe.result.?, error.Canceled);
}

fn expectFailureValue(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => return error.ExpectedFailure,
    };
}

test "Readiness teardown: synthetic readiness cancel reports no raw OS code" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var probe: Probe = .{};
    var fx: SingleFixture = undefined;
    try fx.setupRead(&probe);
    defer fx.teardown();
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.read_req.request),
    );
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const failure = try expectFailureValue(probe.result.?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), failure.os.value);
}

const StalledWriteCtx = struct {
    stream: *FakeStream = undefined,
    active_calls: usize = 0,
    queued_calls: usize = 0,
    close_calls: usize = 0,
    active_result: ?Result = null,
    queued_result: ?Result = null,
    socket_valid_at_close: bool = true,
    order: [4]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *StalledWriteCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn onWrite(req: *FakeStream.WriteRequest) void {
        const tag: *StalledWriteTag = @ptrCast(@alignCast(req.userdata.?));
        const self = tag.ctx;
        if (tag.active) {
            self.active_calls += 1;
            self.active_result = req.result();
            self.record('a');
        } else {
            self.queued_calls += 1;
            self.queued_result = req.result();
            self.record('q');
        }
    }

    fn onClose(h: *tempus.Handle) void {
        const self: *StalledWriteCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.socket_valid_at_close = self.stream.core.transport.socket.is_valid();
        self.record('c');
    }
};

const StalledWriteTag = struct {
    ctx: *StalledWriteCtx,
    active: bool,
};

test "Readiness teardown: close drains a stalled write and queued write before close" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var pair = try socket_pair.open();
    defer pair.close();
    try fillClientSendBuffer(pair.client.fd);

    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try initLoop(&loop, &clock);
    var ctx: StalledWriteCtx = .{};
    var stream: FakeStream = undefined;
    var started = false;
    defer {
        if (started and loop.alive()) stream.close() catch {};
        pump(&loop, 8) catch {};
        loop.deinit(gpa);
    }

    try stream.init_adopted_in_place(
        &loop,
        io,
        pair.client,
        .{ .write_queue_max = 2 },
        StalledWriteCtx.onClose,
        &ctx,
    );
    ctx.stream = &stream;
    pair.client = .invalid;
    try stream.start(false);
    started = true;

    var active_tag = StalledWriteTag{ .ctx = &ctx, .active = true };
    var queued_tag = StalledWriteTag{ .ctx = &ctx, .active = false };
    var active_req: FakeStream.WriteRequest = undefined;
    var queued_req: FakeStream.WriteRequest = undefined;
    active_req.init_in_place(StalledWriteCtx.onWrite, &active_tag);
    queued_req.init_in_place(StalledWriteCtx.onWrite, &queued_tag);
    const active_buf = [_]u8{'a'};
    const queued_buf = [_]u8{'b'};
    try stream.write(&active_req, &active_buf);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expectEqual(@as(u32, 1), stream.pending_write_count());
    try stream.write(&queued_req, &queued_buf);
    try std.testing.expectEqual(@as(u32, 2), stream.pending_write_count());

    try stream.close();
    try std.testing.expectEqual(@as(usize, 0), ctx.active_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.queued_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.active_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.queued_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    const active_failure = try expectFailureValue(ctx.active_result.?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, active_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), active_failure.os.value);
    _ = try expectFailureValue(ctx.queued_result.?, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 3), ctx.order_len);
    try std.testing.expectEqual(@as(u8, 'c'), ctx.order[2]);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
}
