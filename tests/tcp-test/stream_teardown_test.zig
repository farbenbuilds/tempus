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
const Result = tempus.Result;

fn init_loop(loop: *FakeLoop, clock: *support.Clock) !void {
    try loop.init_in_place_with_backend(gpa, clock, .{
        .legacy_supports_direct = false,
        .direct_ops = .{ false, false, false, false, false, false },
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

fn close_adopted_stream(stream: *FakeStream, loop: *FakeLoop, started: bool) void {
    if (started or stream.core.handle.slot.is_valid()) {
        // Best-effort teardown, including setup errdefer; loop.deinit reports leaks.
        support.close_stream_quiet(stream);
        support.pump_quiet(loop, 8);
    } else {
        stream.core.transport.close(&stream.core);
    }
}

fn expect_failure(result: Result, kind: tempus.Error) !void {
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

    fn on_read(req: *FakeStream.ReadRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.record('r');
    }

    fn on_write(req: *FakeStream.WriteRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.record('w');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('c');
    }
};

const SetupFailure = enum {
    none,
    init_adopted,
    after_adoption,
};

const SetupOptions = struct {
    failure: SetupFailure = .none,
};

const DualFixture = struct {
    pair: socket_pair.Pair = .{ .client = .invalid, .peer = .invalid },
    loop: FakeLoop = undefined,
    clock: support.Clock = .{},
    stream: FakeStream = undefined,
    loop_initialized: bool = false,
    stream_initialized: bool = false,
    stream_started: bool = false,
    client_fd: platform.posix.Fd = .invalid,
    peer_fd: platform.posix.Fd = .invalid,
    read_req: FakeStream.ReadRequest = undefined,
    write_req: FakeStream.WriteRequest = undefined,
    read_buf: [8]u8 = @splat(0),
    write_buf: [1]u8 = .{'x'},
    wait_token: u64 = 0,

    fn setup_read_write(self: *DualFixture, probe: *Probe) !void {
        return self.setup_read_write_with(probe, .{});
    }

    fn setup_read_write_with(self: *DualFixture, probe: *Probe, options: SetupOptions) !void {
        self.* = .{};
        errdefer self.cleanup();
        self.pair = try socket_pair.open_backpressure();
        self.client_fd = self.pair.client.fd;
        self.peer_fd = self.pair.peer.fd;
        try socket_pair.fill_client_send_buffer(self.pair.client.fd);
        try init_loop(&self.loop, &self.clock);
        self.loop_initialized = true;
        const config: tempus.TcpConfig = if (options.failure == .init_adopted)
            .{ .write_queue_max = 0 }
        else
            .{};
        try self.stream.init_adopted_in_place(
            &self.loop,
            io,
            self.pair.client,
            config,
            Probe.on_close,
            probe,
        );
        self.stream_initialized = true;
        self.pair.client = .invalid;
        if (options.failure == .after_adoption) return error.InjectedSetupFailure;
        try self.stream.start(false);
        self.stream_started = true;

        self.read_req.init_in_place(Probe.on_read, probe);
        self.write_req.init_in_place(Probe.on_write, probe);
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

    fn cleanup(self: *DualFixture) void {
        if (self.loop_initialized) {
            if (self.stream_initialized) {
                close_adopted_stream(&self.stream, &self.loop, self.stream_started);
            }
            self.loop.deinit(gpa);
            self.loop_initialized = false;
            self.stream_initialized = false;
            self.stream_started = false;
        }
        self.pair.close();
    }

    fn teardown(self: *DualFixture) void {
        self.cleanup();
    }
};

const SingleFixture = struct {
    pair: socket_pair.Pair = .{ .client = .invalid, .peer = .invalid },
    loop: FakeLoop = undefined,
    clock: support.Clock = .{},
    stream: FakeStream = undefined,
    loop_initialized: bool = false,
    stream_initialized: bool = false,
    stream_started: bool = false,
    read_req: FakeStream.ReadRequest = undefined,
    read_buf: [8]u8 = @splat(0),

    fn setup_read(self: *SingleFixture, probe: *Probe) !void {
        self.* = .{};
        errdefer self.cleanup();
        self.pair = try socket_pair.open();
        try init_loop(&self.loop, &self.clock);
        self.loop_initialized = true;
        try self.stream.init_adopted_in_place(
            &self.loop,
            io,
            self.pair.client,
            .{},
            Probe.on_close,
            probe,
        );
        self.stream_initialized = true;
        self.pair.client = .invalid;
        try self.stream.start(false);
        self.stream_started = true;
        self.read_req.init_in_place(Probe.on_read, probe);
        try self.stream.read(&self.read_req, &self.read_buf);
        try std.testing.expectEqual(@as(u32, 1), self.loop.backend.watch_calls);
    }

    fn cleanup(self: *SingleFixture) void {
        if (self.loop_initialized) {
            if (self.stream_initialized) {
                close_adopted_stream(&self.stream, &self.loop, self.stream_started);
            }
            self.loop.deinit(gpa);
            self.loop_initialized = false;
            self.stream_initialized = false;
            self.stream_started = false;
        }
        self.pair.close();
    }

    fn teardown(self: *SingleFixture) void {
        self.cleanup();
    }
};

test "Readiness teardown: setup failure closes pair before and after adoption" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    for ([_]SetupFailure{ .init_adopted, .after_adoption }) |failure| {
        var probe: Probe = .{};
        var fx: DualFixture = .{};
        const expected: anyerror = if (failure == .init_adopted)
            error.InvalidArgument
        else
            error.InjectedSetupFailure;
        try std.testing.expectError(
            expected,
            fx.setup_read_write_with(&probe, .{ .failure = failure }),
        );
        try socket_pair.expect_fd_closed(fx.client_fd);
        try socket_pair.expect_fd_closed(fx.peer_fd);
        try std.testing.expect(!fx.loop.alive());
        try std.testing.expect(!fx.loop_initialized);
    }
}

test "Readiness teardown: cancel finish failure propagates and rolls back" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var probe: Probe = .{};
    var fx: SingleFixture = .{};
    try fx.setup_read(&probe);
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
    try expect_failure(probe.result.?, error.Canceled);

    try fx.loop.backend.inject(wait_token, .{ .readable = true });
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    var next_req: FakeStream.ReadRequest = undefined;
    var next_buf: [4]u8 = @splat(0);
    next_req.init_in_place(Probe.on_read, &probe);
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
    var fx: DualFixture = .{};
    try fx.setup_read_write(&probe);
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
    var fx: DualFixture = .{};
    try fx.setup_read_write(&probe);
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
    try expect_failure(probe.result.?, error.Canceled);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.write_req.request),
    );
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.backend.active_registrations);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try expect_failure(probe.result.?, error.Canceled);
}

fn expect_failure_value(result: Result, kind: tempus.Error) !tempus.Failure {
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
    var fx: SingleFixture = .{};
    try fx.setup_read(&probe);
    defer fx.teardown();
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&fx.read_req.request),
    );
    try pump(&fx.loop, 2);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const failure = try expect_failure_value(probe.result.?, error.Canceled);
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

    fn on_write(req: *FakeStream.WriteRequest) void {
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

    fn on_close(h: *tempus.Handle) void {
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
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);

    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_loop(&loop, &clock);
    var ctx: StalledWriteCtx = .{};
    var stream: FakeStream = undefined;
    var stream_initialized = false;
    var stream_started = false;
    defer {
        if (stream_initialized) close_adopted_stream(&stream, &loop, stream_started);
        loop.deinit(gpa);
    }

    try stream.init_adopted_in_place(
        &loop,
        io,
        pair.client,
        .{ .write_queue_max = 2 },
        StalledWriteCtx.on_close,
        &ctx,
    );
    stream_initialized = true;
    ctx.stream = &stream;
    pair.client = .invalid;
    try stream.start(false);
    stream_started = true;

    var active_tag = StalledWriteTag{ .ctx = &ctx, .active = true };
    var queued_tag = StalledWriteTag{ .ctx = &ctx, .active = false };
    var active_req: FakeStream.WriteRequest = undefined;
    var queued_req: FakeStream.WriteRequest = undefined;
    active_req.init_in_place(StalledWriteCtx.on_write, &active_tag);
    queued_req.init_in_place(StalledWriteCtx.on_write, &queued_tag);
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
    const active_failure = try expect_failure_value(ctx.active_result.?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, active_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), active_failure.os.value);
    _ = try expect_failure_value(ctx.queued_result.?, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 3), ctx.order_len);
    try std.testing.expectEqual(@as(u8, 'c'), ctx.order[2]);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
}
