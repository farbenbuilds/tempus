const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const io = std.testing.io;
const gpa = std.testing.allocator;
const timeout_ns = support.io_wait_timeout_ns;

const NativeLoop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;

const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);

fn all_equal(slice: []const u8, value: u8) bool {
    for (slice) |byte| {
        if (byte != value) return false;
    }
    return true;
}

fn init_native_loop(
    comptime Loop: type,
    loop: *Loop,
    config: tempus.LoopConfig,
) !void {
    if (comptime platform.is_linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .auto },
            config,
        );
    } else {
        if (comptime platform.is_kqueue) {
            try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
        } else if (comptime platform.is_windows) {
            const clock = try platform.windows.MonotonicClock.init();
            try loop.init_in_place(gpa, clock, config);
        }
    }
}

fn Round(comptime Loop: type) type {
    const Session = support.tcp_session.Session(Loop);
    const Stream = Session.StreamType;

    return struct {
        const Self = @This();

        session: Session,
        read_req: Stream.ReadRequest = undefined,
        write_req1: Stream.WriteRequest = undefined,
        write_req2: Stream.WriteRequest = undefined,
        read_storage: [24]u8 = @splat(0x5A),
        write_buffer1: [12]u8 = @splat(0x3C),
        write_buffer2: [8]u8 = @splat(0x7E),
        read_calls: usize = 0,
        write1_calls: usize = 0,
        write2_calls: usize = 0,
        expected_calls: usize = 0,
        inline_violation: bool = false,
        buffer_intact: bool = true,
        read_result: ?tempus.Result = null,
        write1_result: ?tempus.Result = null,
        read_canceled: bool = false,
        write1_canceled: bool = false,

        fn delivered(self: *const Self) usize {
            return self.read_calls + self.write1_calls + self.write2_calls;
        }

        fn on_read(req: *Stream.ReadRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.read_calls += 1;
            self.read_result = req.result();
            self.read_canceled = req.is_canceled();
            self.session.record('r');
            if (!all_equal(self.read_storage[16..], 0x5A)) self.buffer_intact = false;
        }

        fn on_write1(req: *Stream.WriteRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.write1_calls += 1;
            self.write1_result = req.result();
            self.write1_canceled = req.is_canceled();
            self.session.record('w');
            if (!all_equal(&self.write_buffer1, 0x3C)) self.buffer_intact = false;
        }

        fn on_write2(req: *Stream.WriteRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.write2_calls += 1;
            self.session.record('x');
            if (!all_equal(&self.write_buffer2, 0x7E)) self.buffer_intact = false;
        }

        fn client_done(self: *Self) bool {
            return self.delivered() >= self.expected_calls and self.session.client_close_calls == 1;
        }

        fn server_closed(self: *Self) bool {
            return self.session.server_close_calls == 1;
        }

        fn listener_closed(self: *Self) bool {
            return self.session.listener_close_calls == 1;
        }

        fn expect_no_inline(self: *Self, before: usize) void {
            if (self.delivered() != before) self.inline_violation = true;
        }

        fn drop_result(result: ?tempus.Result) ?tempus.Error {
            const value = result orelse return null;
            return switch (value) {
                .failure => |failure| failure.kind,
                .progress => null,
            };
        }
    };
}

fn wait_connected(comptime Loop: type, loop: *Loop, session: *support.tcp_session.Session(Loop)) !void {
    try support.wait_for(
        Loop,
        loop,
        io,
        session,
        support.tcp_session.Session(Loop).connected_or_failed,
        timeout_ns,
    );
    if (session.take_errors()) |err| return err;
}

fn run_round(comptime Loop: type, loop: *Loop, round_index: usize, seed: u64) !void {
    const RoundType = Round(Loop);
    var round: RoundType = .{ .session = .{ .loop = loop } };
    defer round.session.cleanup();
    try round.session.setup(.{ .write_queue_max = 1 });
    try wait_connected(Loop, loop, &round.session);

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const variant: u8 = @intCast(round_index % 4);
    const cancel_first = random.boolean();
    const tick_before = random.boolean();
    round.read_req.init_in_place(RoundType.on_read, &round);
    round.write_req1.init_in_place(RoundType.on_write1, &round);
    round.write_req2.init_in_place(RoundType.on_write2, &round);

    if (variant != 1) {
        try round.session.client.read(&round.read_req, round.read_storage[0..16]);
        round.expected_calls += 1;
        round.expect_no_inline(0);
    }
    if (variant == 1 or variant == 2 or variant == 3) {
        try round.session.client.write(&round.write_req1, &round.write_buffer1);
        round.expected_calls += 1;
        round.expect_no_inline(0);
        try std.testing.expectError(
            error.QueueFull,
            round.session.client.write(&round.write_req2, &round.write_buffer2),
        );
        try std.testing.expectEqual(
            tempus.RequestState.idle,
            round.write_req2.request.load_control_atomic().state,
        );
        try std.testing.expectEqual(@as(usize, 0), round.write2_calls);
        try std.testing.expectEqual(@as(usize, 1), round.session.client.pending_write_count());
    }
    if (tick_before) {
        loop.update_time();
        try loop.run_now(io);
    }

    const before_cancel = round.delivered();
    switch (variant) {
        0, 3 => {
            const target = if (variant == 0) &round.read_req.request else &round.write_req1.request;
            if (cancel_first) {
                const outcome = try round.session.client.cancel(target);
                try std.testing.expect(outcome == .accepted or outcome == .busy or
                    outcome == .already_completed or outcome == .not_submitted);
                round.expect_no_inline(before_cancel);
                try round.session.close_client();
                round.expect_no_inline(before_cancel);
            } else {
                try round.session.close_client();
                round.expect_no_inline(before_cancel);
                const outcome = try round.session.client.cancel(target);
                try std.testing.expect(outcome == .accepted or outcome == .busy or
                    outcome == .already_completed or outcome == .not_submitted);
                round.expect_no_inline(before_cancel);
            }
        },
        1, 2 => {
            if (cancel_first) {
                const outcome = try round.session.client.cancel(&round.write_req1.request);
                try std.testing.expect(outcome == .accepted or outcome == .busy or
                    outcome == .already_completed or outcome == .not_submitted);
                round.expect_no_inline(before_cancel);
                if (variant == 2) {
                    const read_outcome = try round.session.client.cancel(&round.read_req.request);
                    try std.testing.expect(read_outcome == .accepted or read_outcome == .busy or
                        read_outcome == .already_completed or read_outcome == .not_submitted);
                    round.expect_no_inline(before_cancel);
                }
                try round.session.close_client();
                round.expect_no_inline(before_cancel);
            } else {
                try round.session.close_client();
                round.expect_no_inline(before_cancel);
            }
        },
        else => unreachable,
    }

    if (!round.session.client_close_requested) try round.session.close_client();
    try support.wait_for(Loop, loop, io, &round, RoundType.client_done, timeout_ns);
    try round.session.close_server();
    try support.wait_for(Loop, loop, io, &round, RoundType.server_closed, timeout_ns);
    try round.session.close_listener();
    try support.wait_for(Loop, loop, io, &round, RoundType.listener_closed, timeout_ns);

    try std.testing.expectEqual(round.expected_calls, round.delivered());
    try std.testing.expectEqual(@as(usize, 0), round.write2_calls);
    try std.testing.expectEqual(@as(usize, if (variant == 1) 0 else 1), round.read_calls);
    try std.testing.expectEqual(@as(usize, if (variant == 0) 0 else 1), round.write1_calls);
    try std.testing.expect(!round.inline_violation);
    try std.testing.expect(round.buffer_intact);
    if (variant != 1) {
        try std.testing.expect(round.read_result != null);
        const read_kind = RoundType.drop_result(round.read_result);
        try std.testing.expectEqual(@as(?tempus.Error, error.Canceled), read_kind);
        try std.testing.expect(round.read_canceled);
        try std.testing.expect(all_equal(&round.read_storage, 0x5A));
    }
    if (variant != 0) {
        try std.testing.expect(round.write1_result != null);
        switch (round.write1_result.?) {
            .progress => |progress| try std.testing.expect(progress.amount <= round.write_buffer1.len),
            .failure => |failure| {
                try std.testing.expectEqual(error.Canceled, failure.kind);
                try std.testing.expect(round.write1_canceled);
            },
        }
        try std.testing.expect(all_equal(&round.write_buffer1, 0x3C));
    }
    try std.testing.expect(round.session.requests_before_closes());
    try std.testing.expect(!round.session.client_socket_valid_at_close);
    try std.testing.expect(!round.session.server_socket_valid_at_close);
    try std.testing.expect(!round.session.listener_socket_valid_at_close);
    try std.testing.expect(round.session.all_closes_done());
    try std.testing.expect(!loop.alive());

    const before_stale = round.delivered();
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.not_submitted,
        try round.session.client.cancel(&round.read_req.request),
    );
    try std.testing.expectEqual(before_stale, round.delivered());
    try std.testing.expectEqual(tempus.RequestState.idle, round.read_req.request.load_control_atomic().state);
}

test "Stress cancel close: fixed-seed native cancellation and close races preserve invariants" {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    const Loop = NativeLoop;
    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, .{});
    defer loop.deinit(gpa);
    var round_index: usize = 0;
    while (round_index < 16) : (round_index += 1) {
        // Fixed seeds drive action ordering; backend completion may win races.
        const seed: u64 = 0x5eed_1414 +% @as(u64, @intCast(round_index)) *% 0x9e37_79b9;
        try run_round(Loop, &loop, round_index, seed);
    }
}

const TimerLog = struct {
    ids: [20]u64 = @splat(0),
    deadlines: [20]u64 = @splat(0),
    len: usize = 0,
};

const TimerEntry = struct {
    log: *TimerLog,
    id: u64,

    fn on_timer(timer: *tempus.Timer) void {
        const self: *TimerEntry = @ptrCast(@alignCast(timer.userdata.?));
        std.debug.assert(self.log.len < self.log.ids.len);
        self.log.ids[self.log.len] = self.id;
        self.log.deadlines[self.log.len] = timer.deadline_ns;
        self.log.len += 1;
    }

    fn on_close(_: *tempus.Handle) void {}
};

fn run_timer_seed(seed: u64, result: *[20]u64) !usize {
    const timer_count = 20;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .timer_capacity_max = 32, .timer_batch_max = 64 });
    defer loop.deinit(gpa);
    var entries: [timer_count]TimerEntry = undefined;
    var timers: [timer_count]tempus.Timer = undefined;
    var order: [timer_count]usize = undefined;
    var deadlines: [timer_count]u64 = undefined;
    for (&order, 0..) |*slot, index| slot.* = index;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var index: usize = timer_count - 1;
    while (index > 0) : (index -= 1) {
        const swap_index = random.uintLessThan(usize, index + 1);
        const temp = order[index];
        order[index] = order[swap_index];
        order[swap_index] = temp;
    }
    const timeout_choices = [_]u64{ 0, 1, 1, 5, 5, 10, 20, 40 };
    for (0..timer_count) |timer_index| {
        const timeout = timeout_choices[random.uintLessThan(usize, timeout_choices.len)];
        deadlines[timer_index] = timeout;
    }
    var sequence: u64 = 1;
    var expected_deadlines: [timer_count]u64 = undefined;
    var expected_sequences: [timer_count]u64 = undefined;
    var expected_ids: [timer_count]u64 = undefined;
    for (order, 0..) |timer_index, arm_index| {
        entries[timer_index] = .{ .log = &log, .id = @intCast(timer_index) };
        timers[timer_index].init_in_place(TimerEntry.on_timer, TimerEntry.on_close, &entries[timer_index]);
        try loop.register_handle(&timers[timer_index].handle, false);
        try loop.timer_arm(&timers[timer_index], deadlines[timer_index], 0);
        expected_deadlines[arm_index] = deadlines[timer_index];
        expected_sequences[arm_index] = sequence;
        expected_ids[arm_index] = @intCast(timer_index);
        sequence += 1;
    }
    for (1..timer_count) |outer| {
        var inner = outer;
        while (inner > 0) : (inner -= 1) {
            const previous = inner - 1;
            const before = expected_deadlines[previous] > expected_deadlines[inner] or
                (expected_deadlines[previous] == expected_deadlines[inner] and
                    expected_sequences[previous] > expected_sequences[inner]);
            if (!before) break;
            std.mem.swap(u64, &expected_deadlines[previous], &expected_deadlines[inner]);
            std.mem.swap(u64, &expected_sequences[previous], &expected_sequences[inner]);
            std.mem.swap(u64, &expected_ids[previous], &expected_ids[inner]);
        }
    }
    try clock.set(1000);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, timer_count), log.len);
    for (0..timer_count) |log_index| {
        try std.testing.expectEqual(expected_ids[log_index], log.ids[log_index]);
        try std.testing.expectEqual(expected_deadlines[log_index], log.deadlines[log_index]);
        result[log_index] = log.ids[log_index];
    }
    for (&timers) |*timer| try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
    return log.len;
}

test "Stress timer order: fixed-seed deadlines and ties replay deterministically" {
    var first: [20]u64 = @splat(0);
    var second: [20]u64 = @splat(0);
    const first_len = try run_timer_seed(0x5eed_7e12, &first);
    const second_len = try run_timer_seed(0x5eed_7e12, &second);
    try std.testing.expectEqual(first_len, second_len);
    try std.testing.expectEqualSlices(u64, &first, &second);
}

fn run_timer_boundaries() !void {
    const max_time = std.math.maxInt(u64);
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .timer_capacity_max = 1 });
    defer loop.deinit(gpa);
    var entry: TimerEntry = .{ .log = &log, .id = 1 };
    var timer: tempus.Timer = undefined;
    timer.init_in_place(TimerEntry.on_timer, TimerEntry.on_close, &entry);
    try loop.register_handle(&timer.handle, false);
    try clock.set(max_time - 10);
    loop.update_time();
    try loop.timer_arm(&timer, max_time, 0);
    try std.testing.expectEqual(max_time, timer.deadline_ns);
    try loop.timer_arm(&timer, max_time, max_time);
    try clock.set(max_time);
    loop.update_time();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(max_time, timer.deadline_ns);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(max_time, timer.deadline_ns);
    try loop.timer_stop(&timer);

    var second_entry: TimerEntry = .{ .log = &log, .id = 2 };
    var second: tempus.Timer = undefined;
    second.init_in_place(TimerEntry.on_timer, TimerEntry.on_close, &second_entry);
    try loop.register_handle(&second.handle, false);
    try loop.timer_arm(&timer, 10, 0);
    try std.testing.expectError(error.QueueFull, loop.timer_arm(&second, 5, 0));
    try std.testing.expect(!second.is_armed());
    try loop.timer_stop(&timer);
    try loop.timer_arm(&second, 5, 0);
    try std.testing.expect(second.is_armed());
    try loop.timer_stop(&second);
    try loop.close_handle(&timer.handle);
    try loop.close_handle(&second.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

fn ignore_close(_: *tempus.Handle) void {}

fn handle_slot_closed(handle: *tempus.Handle) bool {
    return !handle.slot.is_valid();
}

test "Stress session errors: setup failure drains initialized handles without undefined cleanup" {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    const Loop = NativeLoop;
    const Session = support.tcp_session.Session(Loop);

    var config_loop: Loop = undefined;
    try init_native_loop(Loop, &config_loop, .{});
    defer config_loop.deinit(gpa);
    var config_session: Session = .{ .loop = &config_loop };
    try std.testing.expectError(error.InvalidArgument, config_session.setup(.{ .write_queue_max = 0 }));
    try std.testing.expect(!config_loop.alive());
    try std.testing.expectEqual(@as(usize, 1), config_session.listener_close_calls);
    try std.testing.expectEqual(@as(usize, 0), config_session.client_close_calls);
    try std.testing.expectEqual(@as(usize, 0), config_session.server_close_calls);
    config_session.cleanup();

    var capacity_loop: Loop = undefined;
    try init_native_loop(Loop, &capacity_loop, .{ .handle_capacity_max = 1 });
    defer capacity_loop.deinit(gpa);
    var capacity_session: Session = .{ .loop = &capacity_loop };
    try std.testing.expectError(error.QueueFull, capacity_session.setup(.{}));
    try std.testing.expect(!capacity_loop.alive());
    try std.testing.expectEqual(@as(usize, 1), capacity_session.listener_close_calls);
    try std.testing.expectEqual(@as(usize, 0), capacity_session.client_close_calls);

    var op_loop: Loop = undefined;
    try init_native_loop(Loop, &op_loop, .{ .stream_op_capacity_max = 1 });
    defer op_loop.deinit(gpa);
    var op_session: Session = .{ .loop = &op_loop };
    try std.testing.expectError(error.QueueFull, op_session.setup(.{}));
    try std.testing.expect(!op_loop.alive());
    try std.testing.expectEqual(@as(usize, 1), op_session.listener_close_calls);
    try std.testing.expectEqual(@as(usize, 1), op_session.client_close_calls);
    try std.testing.expectEqual(@as(usize, 0), op_session.server_close_calls);
}

test "Stress session errors: connect failure before accept closes without touching server state" {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    const Loop = NativeLoop;
    const Session = support.tcp_session.Session(Loop);
    const Listener = Session.ListenerType;

    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, .{});
    defer loop.deinit(gpa);

    var refused_listener: Listener = undefined;
    try refused_listener.init_in_place(&loop, io, .{}, ignore_close, null);
    try refused_listener.listen(tempus.TcpEndpoint.loopback(0), 4);
    const refused_endpoint = try refused_listener.local_endpoint();
    try refused_listener.close();
    try support.wait_for(Loop, &loop, io, &refused_listener.handle, handle_slot_closed, timeout_ns);

    var session: Session = .{ .loop = &loop, .connect_endpoint = refused_endpoint };
    try session.setup(.{});
    defer session.cleanup();
    try support.wait_for(Loop, &loop, io, &session, Session.connected_or_failed, timeout_ns);
    try std.testing.expectEqual(@as(?tempus.Error, error.ConnectionRefused), session.connect_error);
    try std.testing.expect(!session.server_ready);
    session.cleanup();
    try std.testing.expect(!loop.alive());
    try std.testing.expect(!session.server.core.handle.slot.is_valid());
    try std.testing.expectEqual(@as(usize, 0), session.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), session.client_close_calls);
    try std.testing.expectEqual(@as(usize, 1), session.listener_close_calls);
}

test "Stress session errors: accept start failure closes adopted socket without leaking" {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    const Loop = NativeLoop;
    const Session = support.tcp_session.Session(Loop);

    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, .{ .handle_capacity_max = 2 });
    defer loop.deinit(gpa);
    var session: Session = .{ .loop = &loop };
    try session.setup(.{});
    defer session.cleanup();
    try support.wait_for(Loop, &loop, io, &session, Session.connected_or_failed, timeout_ns);
    try std.testing.expectEqual(@as(?tempus.Error, error.QueueFull), session.accept_error);
    try std.testing.expect(!session.server_ready);
    try std.testing.expect(!session.server.core.transport.socket.is_valid());
    session.cleanup();
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(usize, 0), session.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), session.client_close_calls);
    try std.testing.expectEqual(@as(usize, 1), session.listener_close_calls);
}

test "Stress boundaries: zero queue and timer capacities reject without callbacks" {
    try std.testing.expectError(error.InvalidArgument, (tempus.StreamConfig{ .write_queue_max = 0 }).validate());
    try (tempus.StreamConfig{ .write_queue_max = std.math.maxInt(u32) }).validate();
    try std.testing.expectError(error.InvalidArgument, (tempus.LoopConfig{ .close_batch_max = 0 }).validate());
    try std.testing.expectError(error.InvalidArgument, (tempus.LoopConfig{ .timer_batch_max = 0 }).validate());
    try run_timer_boundaries();

    const FixtureType = support.stream_fixture.StreamFixture(FakeLoop, support.Clock);
    const Stream = FixtureType.StreamType;
    var fixture: FixtureType.Fixture = .{};
    try fixture.setup(.{ .write_queue_max = 1 }, false);
    defer fixture.teardown();

    var read_request: Stream.ReadRequest = undefined;
    var write_request1: Stream.WriteRequest = undefined;
    var write_request2: Stream.WriteRequest = undefined;
    var read_tag = FixtureType.Tag{ .rec = &fixture.rec, .code = 'r' };
    var tag1 = FixtureType.Tag{ .rec = &fixture.rec, .code = '1' };
    var tag2 = FixtureType.Tag{ .rec = &fixture.rec, .code = '2' };
    FixtureType.init_read(&read_request, &read_tag);
    FixtureType.init_write(&write_request1, &tag1);
    FixtureType.init_write(&write_request2, &tag2);
    var empty: [0]u8 = .{};
    try std.testing.expectError(error.InvalidArgument, fixture.stream.read(&read_request, &empty));
    try std.testing.expectError(error.InvalidArgument, fixture.stream.write(&write_request1, &empty));

    const payload = [_]u8{ 'a', 'b' };
    try fixture.stream.write(&write_request1, &payload);
    try std.testing.expectError(error.QueueFull, fixture.stream.write(&write_request2, &payload));
    try std.testing.expectEqual(tempus.RequestState.idle, write_request2.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 1), fixture.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.rec.write_len);
    try std.testing.expectError(
        error.InvalidArgument,
        fixture.stream.complete_write(&write_request1, .{ .progress = .{ .amount = payload.len + 1 } }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        fixture.stream.complete_write(&write_request1, .{ .progress = .{ .amount = 0 } }),
    );
    try fixture.stream.complete_write(&write_request1, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqualStrings(payload[1..], fixture.transport_state.write_buffers[1]);
    try fixture.stream.complete_write(&write_request1, .{ .progress = .{ .amount = 1 } });
    try fixture.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), fixture.rec.write_len);
    try FixtureType.expect_progress(fixture.rec.write_results[0], payload.len);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.not_submitted,
        try fixture.stream.cancel(&write_request1.request),
    );
    try std.testing.expectEqual(@as(usize, 2), fixture.transport_state.write_buffer_count);
    try fixture.stream.close();
    try fixture.drain();
}
