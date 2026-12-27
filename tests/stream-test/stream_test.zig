const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Phase = tempus.LoopPhase;
const Result = tempus.Result;
const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const F = support.stream_fixture.StreamFixture(Loop, support.Clock);
const Stream = F.StreamType;
const Fixture = F.Fixture;
const Tag = F.Tag;
const Config = tempus.StreamConfig;
const io = std.testing.io;
const gpa = std.testing.allocator;

test "Stream: init validates config and starts with caller-owned storage" {
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var transport_state: support.FakeStreamTransport.State = .{};
    var stream: Stream = undefined;
    try std.testing.expectError(error.InvalidArgument, stream.init_in_place(
        &loop,
        io,
        .{ .state = &transport_state },
        .{ .write_queue_max = 0 },
        F.noop_close,
        null,
    ));
    try stream.init_in_place(&loop, io, .{ .state = &transport_state }, .{}, F.noop_close, null);
    try std.testing.expectEqual(tempus.StreamState.open, stream.state());
    try std.testing.expectEqual(@as(u32, 0), stream.pending_write_count());
    try std.testing.expect(tempus.StreamType == tempus.stream.StreamType);
    try std.testing.expect(tempus.StreamConfig == tempus.stream.Config);
    try std.testing.expect(tempus.StreamState == tempus.stream.State);
    try std.testing.expect(tempus.StreamCancelDisposition == tempus.stream.CancelDisposition);
    try std.testing.expect(tempus.HandlePrepareCloseCallback == tempus.handle.PrepareCloseCallback);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Stream, "handle"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Stream.WriteRequest, "request"));
    try stream.start(false);
    var walk = loop.handle_walk();
    try std.testing.expect(walk.next() != null);
    try stream.close();
    try loop.run_now(io);
}

test "Stream: one read enforces Busy and delivers progress, EOF, and raw errors" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var r1: Stream.ReadRequest = undefined;
    var r2: Stream.ReadRequest = undefined;
    F.init_read(&r1, &t1);
    F.init_read(&r2, &t2);
    var buf1: [4]u8 = @splat(0);
    var buf2: [4]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, fx.stream.read(&r1, buf1[0..0]));
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_read_calls);

    try fx.stream.read(&r1, &buf1);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_read_calls);
    try std.testing.expect(fx.transport_state.read_buffers[0].ptr == &buf1);
    try std.testing.expectError(error.Busy, fx.stream.read(&r2, &buf2));
    try std.testing.expectEqual(tempus.RequestState.idle, r2.request.load_control_atomic().state);
    buf1[0] = 'A';
    buf1[1] = 'B';
    try fx.stream.complete_read(&r1, .{ .progress = .{ .amount = 2 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.read_len);
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.read_len);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), fx.rec.last_callback_phase);
    try F.expect_progress(fx.rec.read_results[0], 2);
    try std.testing.expect(fx.transport_state.read_buffers[0][0] == 'A');

    try fx.stream.read(&r1, &buf2);
    try fx.stream.complete_read(&r1, F.failure(error.EndOfStream, 0));
    try fx.loop.run_now(io);
    _ = try F.expect_failure(fx.rec.read_results[1], error.EndOfStream);

    try fx.stream.read(&r1, &buf2);
    try fx.stream.complete_read(&r1, F.failure(error.ConnectionReset, 104));
    try fx.loop.run_now(io);
    const raw = (try F.expect_failure(fx.rec.read_results[2], error.ConnectionReset)).?;
    try std.testing.expectEqual(tempus.OsDomain.posix, raw.os.domain);
    try std.testing.expectEqual(@as(u32, 104), raw.os.value);
    try fx.rec.expect_log("111");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: read start failure rolls back without callback and allows retry" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var tag = Tag{ .rec = &fx.rec, .code = 'r' };
    var req: Stream.ReadRequest = undefined;
    F.init_read(&req, &tag);
    var buf: [2]u8 = @splat(0);
    fx.transport_state.read_fail = error.QueueFull;
    try std.testing.expectError(error.QueueFull, fx.stream.read(&req, &buf));
    try std.testing.expectEqual(tempus.RequestState.idle, req.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.handle_hot[fx.stream.handle.slot.index].pending_ops);
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.read_len);

    fx.transport_state.read_fail = null;
    try fx.stream.read(&req, &buf);
    try fx.stream.complete_read(&req, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.read_len);
    try fx.rec.expect_log("r");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: bounded FIFO writes expose partial progress without replay" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var t3 = Tag{ .rec = &fx.rec, .code = '3' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var w3: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    F.init_write(&w3, &t3);
    var b1: [3]u8 = .{ 'a', 'b', 'c' };
    var b2: [2]u8 = .{ 'd', 'e' };
    const b3: [1]u8 = .{'f'};
    try std.testing.expectError(error.InvalidArgument, fx.stream.write(&w1, b1[0..0]));
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 2), fx.stream.pending_write_count());
    try std.testing.expectError(error.QueueFull, fx.stream.write(&w3, &b3));
    try std.testing.expectEqual(tempus.RequestState.idle, w3.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.write_buffer_count);
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 4 } }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 0 } }),
    );

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqualStrings("bc", fx.transport_state.write_buffers[1]);
    try std.testing.expectEqual(@as(u32, 2), fx.stream.pending_write_count());
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 3 } }),
    );
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 2 } });
    try std.testing.expectEqual(@as(usize, 0), fx.rec.write_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try F.expect_progress(fx.rec.write_results[0], 3);
    try std.testing.expectEqual(@as(usize, 3), fx.transport_state.start_write_calls);
    try std.testing.expectEqualStrings("de", fx.transport_state.write_buffers[2]);
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try F.expect_progress(fx.rec.write_results[1], 2);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 3), fx.transport_state.start_write_calls);
    b1[0] = 'z';
    try fx.stream.write(&w3, &b3);
    try std.testing.expectEqual(@as(usize, 4), fx.transport_state.start_write_calls);
    try fx.stream.complete_write(&w3, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("123");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: shutdown waits for queued writes and rejects writes after request" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tw1 = Tag{ .rec = &fx.rec, .code = 'w' };
    var tw2 = Tag{ .rec = &fx.rec, .code = 'W' };
    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var tr = Tag{ .rec = &fx.rec, .code = 'r' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    var sh2: Stream.ShutdownRequest = undefined;
    var w3: Stream.WriteRequest = undefined;
    var rd: Stream.ReadRequest = undefined;
    F.init_write(&w1, &tw1);
    F.init_write(&w2, &tw2);
    F.init_shutdown(&sh, &ts);
    F.init_shutdown(&sh2, &ts);
    F.init_write(&w3, &tw1);
    F.init_read(&rd, &tr);
    var b1: [1]u8 = .{'1'};
    var b2: [1]u8 = .{'2'};
    var b3: [1]u8 = .{'3'};
    var rbuf: [2]u8 = @splat(0);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.shutdown(&sh);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try std.testing.expectError(error.Closing, fx.stream.write(&w3, &b3));
    try std.testing.expectError(error.Busy, fx.stream.shutdown(&sh2));

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wW");
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_shutdown(&sh2, .{ .progress = .{ .amount = 0 } }),
    );
    try fx.stream.complete_shutdown(&sh, .{ .progress = .{ .amount = 0 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wWs");
    try F.expect_progress(fx.rec.shutdown_results[0], 0);
    try std.testing.expectError(error.Closing, fx.stream.write(&w3, &b3));
    try fx.stream.read(&rd, &rbuf);
    try fx.stream.complete_read(&rd, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("wWsr");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: queued shutdown cancel reopens writes and active cancel reports Busy or Canceled" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var tx = Tag{ .rec = &fx.rec, .code = 'x' };
    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    var sh2: Stream.ShutdownRequest = undefined;
    F.init_write(&w1, &tw);
    F.init_write(&w2, &tx);
    F.init_shutdown(&sh, &ts);
    F.init_shutdown(&sh2, &ts);
    var b1: [1]u8 = .{'a'};
    var b2: [1]u8 = .{'b'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.shutdown(&sh);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&sh.request));
    try std.testing.expectEqual(@as(usize, 0), fx.rec.shutdown_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("s");
    _ = try F.expect_failure(fx.rec.shutdown_results[0], error.Canceled);
    try fx.stream.write(&w2, &b2);
    try fx.stream.shutdown(&sh2);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("sw");
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("swx");
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, try fx.stream.cancel(&sh2.request));
    fx.transport_state.cancel_shutdown = .accepted;
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&sh2.request));
    try fx.loop.run_now(io);
    try fx.rec.expect_log("swxs");
    const raw = (try F.expect_failure(fx.rec.shutdown_results[1], error.Canceled)).?;
    try std.testing.expectEqual(@as(u32, 125), raw.os.value);
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: shutdown start failures roll back immediate and settle queued requests" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var sh: Stream.ShutdownRequest = undefined;
    var sh2: Stream.ShutdownRequest = undefined;
    var w: Stream.WriteRequest = undefined;
    F.init_shutdown(&sh, &ts);
    F.init_shutdown(&sh2, &ts);
    F.init_write(&w, &tw);
    const b: [1]u8 = .{'z'};
    fx.transport_state.shutdown_fail = error.QueueFull;
    try std.testing.expectError(error.QueueFull, fx.stream.shutdown(&sh));
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, sh.request.load_control_atomic().state);
    fx.transport_state.shutdown_fail = null;
    try fx.stream.write(&w, &b);
    try fx.stream.shutdown(&sh2);
    fx.transport_state.shutdown_fail = error.BrokenPipe;
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.shutdown_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("ws");
    _ = try F.expect_failure(fx.rec.shutdown_results[0], error.BrokenPipe);
    try std.testing.expectError(error.Closing, fx.stream.write(&w, &b));
    try std.testing.expectEqual(@as(u32, 0), fx.loop.pending_requests);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: cancellation distinguishes queued, active, completed, and foreign requests" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    var b1: [1]u8 = .{'1'};
    var b2: [1]u8 = .{'2'};
    try std.testing.expectEqual(tempus.RequestCancelOutcome.not_submitted, try fx.stream.cancel(&w1.request));
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, try fx.stream.cancel(&w1.request));
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&w2.request));
    try std.testing.expectEqual(tempus.RequestCancelOutcome.already_completed, try fx.stream.cancel(&w2.request));
    try fx.loop.run_now(io);
    try fx.rec.expect_log("2");
    _ = try F.expect_failure(fx.rec.write_results[0], error.Canceled);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    fx.transport_state.cancel_error = error.QueueFull;
    try std.testing.expectError(error.QueueFull, fx.stream.cancel(&w1.request));
    fx.transport_state.cancel_error = null;
    fx.transport_state.cancel_write = .accepted;
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&w1.request));
    try fx.loop.run_now(io);
    try fx.rec.expect_log("21");
    _ = try F.expect_failure(fx.rec.write_results[1], error.Canceled);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.not_submitted, try fx.stream.cancel(&w1.request));

    var other: Stream.ReadRequest = undefined;
    var t3 = Tag{ .rec = &fx.rec, .code = 'r' };
    F.init_read(&other, &t3);
    var foreign_handle: Handle = undefined;
    foreign_handle.init_in_place(.stream, F.noop_close, &fx.rec);
    other.request.handle = &foreign_handle;
    try std.testing.expectError(error.InvalidArgument, fx.stream.cancel(&other.request));
    try fx.stream.close();
    try fx.drain();
}

test "Stream: active read cancel validates completion bounds and preserves state on failure" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var tr = Tag{ .rec = &fx.rec, .code = 'r' };
    var rd: Stream.ReadRequest = undefined;
    var idle: Stream.ReadRequest = undefined;
    F.init_read(&rd, &tr);
    F.init_read(&idle, &tr);
    var buf: [2]u8 = @splat(0);
    try fx.stream.read(&rd, &buf);
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_read(&idle, .{ .progress = .{ .amount = 0 } }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        fx.stream.complete_read(&rd, .{ .progress = .{ .amount = 3 } }),
    );
    try std.testing.expectEqual(@as(usize, 0), fx.rec.read_len);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, try fx.stream.cancel(&rd.request));
    fx.transport_state.cancel_error = error.QueueFull;
    try std.testing.expectError(error.QueueFull, fx.stream.cancel(&rd.request));
    fx.transport_state.cancel_error = null;
    fx.transport_state.cancel_read = .accepted;
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try fx.stream.cancel(&rd.request));
    try std.testing.expectEqual(@as(usize, 0), fx.rec.read_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("r");
    _ = try F.expect_failure(fx.rec.read_results[0], error.Canceled);
    try std.testing.expectEqual(@as(usize, 3), fx.transport_state.cancel_read_calls);
    try fx.stream.read(&rd, &buf);
    try fx.stream.complete_read(&rd, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("rr");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: close drains active work and cancels queued writes before close callback" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, true);
    defer fx.teardown();

    var tr = Tag{ .rec = &fx.rec, .code = 'r' };
    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var tq = Tag{ .rec = &fx.rec, .code = 'q' };
    var rd: Stream.ReadRequest = undefined;
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_read(&rd, &tr);
    F.init_write(&w1, &tw);
    F.init_write(&w2, &tq);
    var rbuf: [2]u8 = @splat(0);
    var b1: [1]u8 = .{'a'};
    var b2: [1]u8 = .{'b'};
    try fx.stream.read(&rd, &rbuf);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    fx.transport_state.cancel_read = .accepted;
    _ = try fx.stream.cancel(&rd.request);
    try fx.stream.close();
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try std.testing.expectEqual(tempus.StreamState.closing, fx.stream.state());
    try std.testing.expectError(error.Closing, fx.stream.close());
    var extra_buf: [1]u8 = .{'z'};
    try std.testing.expectError(error.Closing, fx.stream.read(&rd, &extra_buf));
    try fx.loop.run_now(io);
    try fx.rec.expect_log("rq");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try std.testing.expect(fx.loop.alive());
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);

    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("rqwC");
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), fx.rec.close_phase);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.transport_close_calls_at_callback);
    try std.testing.expectEqual(tempus.StreamState.closed, fx.stream.state());
    try std.testing.expect(!fx.stream.handle.slot.is_valid());
    try std.testing.expect(!fx.loop.alive());
}

test "Stream: reentrant read callback submits next read and close drains it asynchronously" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var r1: Stream.ReadRequest = undefined;
    var r2: Stream.ReadRequest = undefined;
    var b1: [1]u8 = @splat(0);
    var b2: [1]u8 = @splat(0);
    var ctx: F.ReadCloseCtx = .{ .stream = &fx.stream, .next_req = &r2, .next_buf = &b2, .rec = &fx.rec };
    r1.init_in_place(F.ReadCloseCtx.on_read, &ctx);
    F.init_read(&r2, &t2);
    try fx.stream.read(&r1, &b1);
    try fx.stream.complete_read(&r1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try std.testing.expect(ctx.submit_error == null and ctx.close_error == null);
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_read_calls);
    try std.testing.expectEqual(tempus.StreamState.closing, fx.stream.state());
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try fx.stream.complete_read(&r2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12C");
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.close_calls);
    try std.testing.expect(!fx.loop.alive());
}

test "Stream: close from write callback cancels queued write before close callback" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    const b1: [1]u8 = .{'1'};
    const b2: [1]u8 = .{'2'};
    var ctx: F.CloseWriteCtx = .{ .stream = &fx.stream, .rec = &fx.rec };
    w1.init_in_place(F.CloseWriteCtx.on_write, &ctx);
    F.init_write(&w2, &t2);
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try std.testing.expect(ctx.close_error == null);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12C");
    _ = try F.expect_failure(fx.rec.write_results[1], error.Canceled);
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.close_calls);
    try std.testing.expect(!fx.loop.alive());
}

test "Stream: public signatures stay explicitly typed" {
    try std.testing.expect(@TypeOf(Stream.read) ==
        fn (*Stream, *Stream.ReadRequest, []u8) tempus.Error!void);
    try std.testing.expect(@TypeOf(Stream.write) ==
        fn (*Stream, *Stream.WriteRequest, []const u8) tempus.Error!void);
    try std.testing.expect(@TypeOf(Stream.shutdown) ==
        fn (*Stream, *Stream.ShutdownRequest) tempus.Error!void);
    const TcpStream = tempus.TcpStreamType(Loop);
    try std.testing.expect(@TypeOf(TcpStream.connect) ==
        fn (*TcpStream, *tempus.TcpConnectRequest, tempus.TcpEndpoint) tempus.Error!void);
    const UdpSocket = tempus.UdpSocketType(Loop);
    try std.testing.expect(@TypeOf(UdpSocket.send) ==
        fn (*UdpSocket, *tempus.UdpSendRequest, []const u8, tempus.UdpEndpoint) tempus.Error!void);
}
