const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const F = support.stream_fixture.StreamFixture(Loop, support.Clock);
const Stream = F.StreamType;
const Fixture = F.Fixture;
const Tag = F.Tag;
const io = std.testing.io;

fn expect_write_buffer(fx: *const Fixture, index: usize, expected: []const u8) !void {
    try std.testing.expect(index < fx.transport_state.write_buffer_count);
    try std.testing.expectEqualStrings(expected, fx.transport_state.write_buffers[index]);
}

test "Stream: partial write rejects zero progress without resubmission spin" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tag = Tag{ .rec = &fx.rec, .code = '1' };
    var w: Stream.WriteRequest = undefined;
    F.init_write(&w, &tag);
    var buf: [2]u8 = .{ 'a', 'b' };
    try fx.stream.write(&w, &buf);
    try expect_write_buffer(&fx, 0, "ab");

    try std.testing.expectError(error.InvalidArgument, fx.stream.complete_write(&w, .{ .progress = .{ .amount = 0 } }));
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expectEqual(tempus.RequestState.active, w.request.load_control_atomic().state);

    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try expect_write_buffer(&fx, 1, "b");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);

    try std.testing.expectError(error.InvalidArgument, fx.stream.complete_write(&w, .{ .progress = .{ .amount = 0 } }));
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);

    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try F.expect_progress(fx.rec.write_results[0], 2);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write delays queued writes and shutdown until suffix settles" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var t_w = Tag{ .rec = &fx.rec, .code = 'W' };
    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    F.init_write(&w1, &tw);
    F.init_write(&w2, &t_w);
    F.init_shutdown(&sh, &ts);
    var b1: [4]u8 = .{ 'a', 'b', 'c', 'd' };
    var b2: [2]u8 = .{ 'x', 'y' };
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.shutdown(&sh);
    try expect_write_buffer(&fx, 0, "abcd");
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try expect_write_buffer(&fx, 1, "bcd");
    try std.testing.expectEqual(@as(u32, 2), fx.stream.pending_write_count());

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 2 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try expect_write_buffer(&fx, 2, "d");
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 3), fx.transport_state.start_write_calls);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    try F.expect_progress(fx.rec.write_results[0], 4);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try expect_write_buffer(&fx, 3, "xy");
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());

    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 1), fx.rec.write_len);
    try expect_write_buffer(&fx, 4, "y");
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);

    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wW");
    try F.expect_progress(fx.rec.write_results[1], 2);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try fx.stream.complete_shutdown(&sh, .{ .progress = .{ .amount = 0 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wWs");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write failure retains prefix amount and raw error" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    var b1: [4]u8 = .{ 'a', 'b', 'c', 'd' };
    var b2: [2]u8 = .{ 'e', 'f' };
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 2 } });
    try expect_write_buffer(&fx, 1, "cd");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);

    try fx.stream.complete_write(&w1, F.failure(error.BrokenPipe, 32));
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    const raw = (try F.expect_failure(fx.rec.write_results[0], error.BrokenPipe)).?;
    try std.testing.expectEqual(tempus.OsDomain.posix, raw.os.domain);
    try std.testing.expectEqual(@as(u32, 32), raw.os.value);
    try std.testing.expectEqual(@as(u64, 2), w1.progress().amount);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.write_len);
    try expect_write_buffer(&fx, 2, "ef");
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());

    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try F.expect_progress(fx.rec.write_results[1], 2);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write start failure settles once with retained prefix" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    var b1: [3]u8 = .{ 'a', 'b', 'c' };
    var b2: [2]u8 = .{ 'd', 'e' };
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    fx.transport_state.write_fail = error.QueueFull;
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expectEqual(tempus.RequestState.completing, w1.request.load_control_atomic().state);
    try expect_write_buffer(&fx, 1, "bc");

    fx.transport_state.write_fail = null;
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    _ = try F.expect_failure(fx.rec.write_results[0], error.QueueFull);
    try std.testing.expectEqual(@as(u64, 1), w1.progress().amount);
    try expect_write_buffer(&fx, 2, "de");
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write cancel retains prefix amount and raw error" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    var b1: [3]u8 = .{ 'a', 'b', 'c' };
    var b2: [2]u8 = .{ 'd', 'e' };
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try expect_write_buffer(&fx, 1, "bc");
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, try fx.stream.cancel(&w1.request));
    fx.transport_state.cancel_write = .accepted;
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&w1.request));
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    const raw = (try F.expect_failure(fx.rec.write_results[0], error.Canceled)).?;
    try std.testing.expectEqual(@as(u32, 125), raw.os.value);
    try std.testing.expectEqual(@as(u64, 1), w1.progress().amount);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.write_len);
    try expect_write_buffer(&fx, 2, "de");
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());

    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write retries stay reentrant with queued submissions" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 3 }, false);
    defer fx.teardown();

    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var t3 = Tag{ .rec = &fx.rec, .code = '3' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var w3: Stream.WriteRequest = undefined;
    var b1: [2]u8 = .{ 'a', 'b' };
    var b2: [2]u8 = .{ 'c', 'd' };
    var b3: [2]u8 = .{ 'e', 'f' };
    var ctx: F.ReentrantWriteCtx = .{ .stream = &fx.stream, .next_req = &w3, .next_buf = &b3, .rec = &fx.rec };
    w1.init_in_place(F.ReentrantWriteCtx.on_write, &ctx);
    F.init_write(&w2, &t2);
    F.init_write(&w3, &t3);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try expect_write_buffer(&fx, 1, "b");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expect(ctx.submit_error == null);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try std.testing.expect(ctx.submit_error == null);
    try F.expect_progress(fx.rec.write_results[0], 2);
    try expect_write_buffer(&fx, 2, "cd");

    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try expect_write_buffer(&fx, 3, "d");
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try expect_write_buffer(&fx, 4, "ef");
    try fx.stream.complete_write(&w3, .{ .progress = .{ .amount = 1 } });
    try expect_write_buffer(&fx, 5, "f");
    try fx.stream.complete_write(&w3, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("123");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: partial write close waits for active suffix and closes once" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var w: Stream.WriteRequest = undefined;
    F.init_write(&w, &tw);
    var buf: [3]u8 = .{ 'a', 'b', 'c' };
    try fx.stream.write(&w, &buf);
    try fx.stream.close();
    try std.testing.expectEqual(tempus.StreamState.closing, fx.stream.state());
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);

    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try expect_write_buffer(&fx, 1, "bc");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expect(fx.loop.alive());

    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wC");
    try F.expect_progress(fx.rec.write_results[0], 3);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.transport_close_calls_at_callback);
    try std.testing.expectEqual(tempus.StreamState.closed, fx.stream.state());
    try std.testing.expect(!fx.loop.alive());
}

test "Stream: byte-at-a-time partial writes decrease suffix without replay" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 1 }, false);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var w: Stream.WriteRequest = undefined;
    F.init_write(&w, &tw);
    var buf: [8]u8 = .{ 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h' };
    try fx.stream.write(&w, &buf);
    try expect_write_buffer(&fx, 0, "abcdefgh");

    var index: usize = 1;
    while (index < buf.len) : (index += 1) {
        try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
        try std.testing.expectEqual(@as(usize, index + 1), fx.transport_state.start_write_calls);
        try expect_write_buffer(&fx, index, buf[index..]);
        try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    }
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    try F.expect_progress(fx.rec.write_results[0], 8);
    try std.testing.expectEqual(@as(usize, 8), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());
    try fx.stream.close();
    try fx.drain();
}

test "Stream: write start failures roll back immediate and settle queued requests" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = 'a' };
    var t2 = Tag{ .rec = &fx.rec, .code = 'b' };
    var t3 = Tag{ .rec = &fx.rec, .code = 'c' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var w3: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    F.init_write(&w3, &t3);
    var b1: [1]u8 = .{'a'};
    var b2: [1]u8 = .{'b'};
    var b3: [1]u8 = .{'c'};
    fx.transport_state.write_fail = error.QueueFull;
    try std.testing.expectError(error.QueueFull, fx.stream.write(&w1, &b1));
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, w1.request.load_control_atomic().state);

    fx.transport_state.write_fail = null;
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    fx.transport_state.write_fail = error.QueueFull;
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("a");
    try F.expect_progress(fx.rec.write_results[0], 1);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.write_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("ab");
    _ = try F.expect_failure(fx.rec.write_results[1], error.QueueFull);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());

    fx.transport_state.write_fail = null;
    try fx.stream.write(&w3, &b3);
    try fx.stream.complete_write(&w3, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("abc");
    try fx.stream.close();
    try fx.drain();
}

const SaturateWriteCtx = struct {
    loop: *Loop,
    rec: *F.Probe,
    dummy: *tempus.Request,
    code: u8,
    fill_error: ?tempus.Error = null,
    filled: bool = false,

    fn on_write(req: *Stream.WriteRequest) void {
        const self: *SaturateWriteCtx = @ptrCast(@alignCast(req.userdata.?));
        self.rec.append(self.code);
        self.rec.write_results[self.rec.write_len] = req.result();
        self.rec.write_canceled[self.rec.write_len] = req.is_canceled();
        self.rec.write_len += 1;
        if (self.filled) return;
        self.filled = true;
        support.init_completing_request(self.dummy, noop_dummy, self.rec);
        self.loop.pending_requests += 1;
        self.loop.completions.push(io, self.dummy) catch |err| {
            self.fill_error = err;
        };
    }

    fn noop_dummy(_: *tempus.Request) void {}
};

fn queue_dummy(fx: *Fixture, req: *tempus.Request) !void {
    support.init_completing_request(req, SaturateWriteCtx.noop_dummy, &fx.rec);
    fx.loop.pending_requests += 1;
    try fx.loop.completions.push(io, req);
}

test "Stream: pump write start failure retains completion on QueueFull" {
    var fx: Fixture = .{};
    try fx.setup_with_completion_limits(.{ .write_queue_max = 2 }, false, 2, 1);
    defer fx.teardown();

    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var dummy0: tempus.Request = undefined;
    var dummy1: tempus.Request = undefined;
    const b1: [1]u8 = .{'a'};
    const b2: [1]u8 = .{'b'};
    var ctx: SaturateWriteCtx = .{
        .loop = &fx.loop,
        .rec = &fx.rec,
        .dummy = &dummy1,
        .code = '1',
    };
    w1.init_in_place(SaturateWriteCtx.on_write, &ctx);
    F.init_write(&w2, &t2);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try queue_dummy(&fx, &dummy0);
    try std.testing.expect(!fx.loop.completions.has_capacity(io));

    fx.transport_state.write_fail = error.BrokenPipe;
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(?tempus.Error, null), ctx.fill_error);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.write_len);
    try std.testing.expectEqual(tempus.RequestState.completing, w2.request.load_control_atomic().state);

    try fx.loop.run_now(io);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    _ = try F.expect_failure(fx.rec.write_results[1], error.BrokenPipe);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: pump shutdown start failure retains completion on QueueFull" {
    var fx: Fixture = .{};
    try fx.setup_with_completion_limits(.{ .write_queue_max = 2 }, false, 2, 1);
    defer fx.teardown();

    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var w: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    var dummy0: tempus.Request = undefined;
    var dummy1: tempus.Request = undefined;
    const b: [1]u8 = .{'a'};
    var ctx: SaturateWriteCtx = .{
        .loop = &fx.loop,
        .rec = &fx.rec,
        .dummy = &dummy1,
        .code = 'w',
    };
    w.init_in_place(SaturateWriteCtx.on_write, &ctx);
    F.init_shutdown(&sh, &ts);
    try fx.stream.write(&w, &b);
    try fx.stream.shutdown(&sh);
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try queue_dummy(&fx, &dummy0);
    try std.testing.expect(!fx.loop.completions.has_capacity(io));

    fx.transport_state.shutdown_fail = error.BrokenPipe;
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.shutdown_len);
    try std.testing.expectEqual(tempus.RequestState.completing, sh.request.load_control_atomic().state);

    try fx.loop.run_now(io);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("ws");
    _ = try F.expect_failure(fx.rec.shutdown_results[0], error.BrokenPipe);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: suffix start failure retains completion on QueueFull without retry" {
    var fx: Fixture = .{};
    try fx.setup_with_completion_limits(.{ .write_queue_max = 1 }, false, 2, 1);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var w: Stream.WriteRequest = undefined;
    F.init_write(&w, &tw);
    const buf_len = 4;
    var buf: [buf_len]u8 = .{ 'a', 'b', 'c', 'd' };
    var dummy0: tempus.Request = undefined;
    var dummy1: tempus.Request = undefined;
    try fx.stream.write(&w, &buf);
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try queue_dummy(&fx, &dummy0);
    try queue_dummy(&fx, &dummy1);
    try std.testing.expect(!fx.loop.completions.has_capacity(io));

    fx.transport_state.write_fail = error.BrokenPipe;
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(tempus.RequestState.completing, w.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(u64, 3), w.progress().amount);
    try std.testing.expectEqual(@as(usize, 4), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);

    var attempts: usize = 0;
    while (fx.rec.write_len == 0 and attempts < 8) : (attempts += 1) try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    _ = try F.expect_failure(fx.rec.write_results[0], error.BrokenPipe);
    try std.testing.expectEqual(@as(u64, 3), w.progress().amount);
    try std.testing.expectEqual(@as(usize, 4), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: reentrant write callback queues behind existing FIFO entry" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 3 }, false);
    defer fx.teardown();

    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var t3 = Tag{ .rec = &fx.rec, .code = '3' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var w3: Stream.WriteRequest = undefined;
    const b1: [1]u8 = .{'1'};
    const b2: [1]u8 = .{'2'};
    const b3: [1]u8 = .{'3'};
    var ctx: F.ReentrantWriteCtx = .{ .stream = &fx.stream, .next_req = &w3, .next_buf = &b3, .rec = &fx.rec };
    w1.init_in_place(F.ReentrantWriteCtx.on_write, &ctx);
    F.init_write(&w2, &t2);
    F.init_write(&w3, &t3);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try std.testing.expect(ctx.submit_error == null);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try fx.stream.complete_write(&w3, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("123");
    try fx.stream.close();
    try fx.drain();
}
