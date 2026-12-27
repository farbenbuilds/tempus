const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const RealLoop = tempus.LoopType(support.FakeBackend, *support.Clock);

/// Deterministic loop wrapper that injects cancel/activate contention between
/// stream admission steps and records cancel outcomes for assertions.
const HookedLoop = struct {
    inner: RealLoop = undefined,
    io: std.Io = std.testing.io,
    /// Only satisfies generic rollback compilation; contention tests never roll back.
    pending_requests: u32 = 0,
    cancel_on_activate: bool = false,
    activate_busy_remaining: u8 = 0,
    cancel_busy_remaining: u8 = 0,
    cancel_error: ?tempus.Error = null,
    cancel_error_call: ?usize = null,
    cancel_calls: usize = 0,
    last_cancel_outcome: ?tempus.RequestCancelOutcome = null,

    pub fn init_in_place(
        self: *HookedLoop,
        gpa: std.mem.Allocator,
        clock: *support.Clock,
        config: tempus.LoopConfig,
    ) tempus.Error!void {
        self.* = .{};
        return self.inner.init_in_place(gpa, clock, config);
    }

    pub fn deinit(self: *HookedLoop, gpa: std.mem.Allocator) void {
        self.inner.deinit(gpa);
    }

    pub fn alive(self: *const HookedLoop) bool {
        return self.inner.alive();
    }

    pub fn run_now(self: *HookedLoop, run_io: std.Io) tempus.Error!void {
        return self.inner.run_now(run_io);
    }

    pub fn register_handle(
        self: *HookedLoop,
        h: *tempus.Handle,
        adopted: bool,
    ) tempus.Error!void {
        return self.inner.register_handle(h, adopted);
    }

    pub fn handle_activate(self: *HookedLoop, h: *tempus.Handle) tempus.Error!void {
        return self.inner.handle_activate(h);
    }

    pub fn handle_finish_op(self: *HookedLoop, h: *tempus.Handle) tempus.Error!void {
        return self.inner.handle_finish_op(h);
    }

    pub fn close_handle(self: *HookedLoop, h: *tempus.Handle) tempus.Error!void {
        return self.inner.close_handle(h);
    }

    pub fn submit_request(self: *HookedLoop, req: *tempus.Request) tempus.Error!void {
        return self.inner.submit_request(req);
    }

    pub fn enqueue_request(self: *HookedLoop, req: *tempus.Request) tempus.Error!void {
        return self.inner.enqueue_request(req);
    }

    pub fn activate_request(self: *HookedLoop, req: *tempus.Request) tempus.Error!void {
        if (self.cancel_on_activate) {
            self.cancel_on_activate = false;
            const outcome = try self.cancel_request(self.io, req);
            std.debug.assert(outcome == .accepted);
        }
        if (self.activate_busy_remaining > 0) {
            self.activate_busy_remaining -= 1;
            return error.Busy;
        }
        return self.inner.activate_request(req);
    }

    pub fn post_completion(
        self: *HookedLoop,
        completion_io: std.Io,
        req: *tempus.Request,
        result: tempus.Result,
    ) tempus.Error!void {
        return self.inner.post_completion(completion_io, req, result);
    }

    pub fn post_completion_or_retain(
        self: *HookedLoop,
        completion_io: std.Io,
        req: *tempus.Request,
        result: tempus.Result,
    ) tempus.Error!void {
        return self.inner.post_completion_or_retain(completion_io, req, result);
    }

    pub fn cancel_request(
        self: *HookedLoop,
        cancel_io: std.Io,
        req: *tempus.Request,
    ) tempus.Error!tempus.RequestCancelOutcome {
        _ = cancel_io;
        self.cancel_calls += 1;
        if (self.cancel_error) |err| {
            if (self.cancel_error_call) |at| {
                if (self.cancel_calls == at) return err;
            } else {
                return err;
            }
        }
        if (self.cancel_busy_remaining > 0) {
            self.cancel_busy_remaining -= 1;
            return .busy;
        }
        const outcome = try self.inner.cancel_request(self.io, req);
        self.last_cancel_outcome = outcome;
        return outcome;
    }
};

const F = support.stream_fixture.StreamFixture(HookedLoop, support.Clock);
const Stream = F.StreamType;
const Fixture = F.Fixture;
const Tag = F.Tag;
const io = std.testing.io;

test "Stream: cancel before read activation hands off one Canceled callback" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var tag = Tag{ .rec = &fx.rec, .code = 'r' };
    var req: Stream.ReadRequest = undefined;
    F.init_read(&req, &tag);
    var buf: [2]u8 = @splat(0);
    fx.loop.cancel_on_activate = true;
    try fx.stream.read(&req, &buf);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fx.loop.last_cancel_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_read_calls);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.read_len);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("r");
    try std.testing.expect(fx.rec.read_canceled[0]);
    _ = try F.expect_failure(fx.rec.read_results[0], error.Canceled);

    try fx.stream.read(&req, &buf);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_read_calls);
    try fx.stream.complete_read(&req, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("rr");
    try fx.stream.close();
    try fx.drain();
}
test "Stream: cancel before write activation hands off one Canceled callback" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tag = Tag{ .rec = &fx.rec, .code = 'w' };
    var req: Stream.WriteRequest = undefined;
    F.init_write(&req, &tag);
    var buf: [2]u8 = .{ 'a', 'b' };
    fx.loop.cancel_on_activate = true;
    try fx.stream.write(&req, &buf);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fx.loop.last_cancel_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_write_calls);
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());
    try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    try std.testing.expect(fx.rec.write_canceled[0]);
    _ = try F.expect_failure(fx.rec.write_results[0], error.Canceled);
    try std.testing.expectEqual(@as(u64, 0), req.progress().amount);
    try std.testing.expectEqual(@as(u32, 0), fx.stream.pending_write_count());

    try fx.stream.write(&req, &buf);
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_write_calls);
    try fx.stream.complete_write(&req, .{ .progress = .{ .amount = 2 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("ww");
    try fx.stream.close();
    try fx.drain();
}
test "Stream: cancel before shutdown activation preserves open writes" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var sh: Stream.ShutdownRequest = undefined;
    F.init_shutdown(&sh, &ts);
    fx.loop.cancel_on_activate = true;
    try fx.stream.shutdown(&sh);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fx.loop.last_cancel_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), fx.transport_state.start_shutdown_calls);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("s");
    try std.testing.expect(fx.rec.shutdown_canceled[0]);
    _ = try F.expect_failure(fx.rec.shutdown_results[0], error.Canceled);

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var w: Stream.WriteRequest = undefined;
    F.init_write(&w, &tw);
    const buf: [1]u8 = .{'x'};
    try fx.stream.write(&w, &buf);
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("sw");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: pump writes retries activation contention and cancels queued winner" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 3 }, false);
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
    const b1: [1]u8 = .{'a'};
    const b2: [1]u8 = .{'b'};
    const b3: [1]u8 = .{'c'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.write(&w3, &b3);

    fx.loop.activate_busy_remaining = 1;
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("1");
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try std.testing.expectEqualStrings("b", fx.transport_state.write_buffers[1]);

    fx.loop.cancel_on_activate = true;
    try fx.stream.complete_write(&w2, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("12");
    try std.testing.expectEqual(@as(usize, 2), fx.transport_state.start_write_calls);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("123");
    try std.testing.expect(fx.rec.write_canceled[2]);
    _ = try F.expect_failure(fx.rec.write_results[2], error.Canceled);
    try fx.stream.close();
    try fx.drain();
}

test "Stream: pump shutdown retries activation contention" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var w: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    F.init_write(&w, &tw);
    F.init_shutdown(&sh, &ts);
    const buf: [1]u8 = .{'a'};
    try fx.stream.write(&w, &buf);
    try fx.stream.shutdown(&sh);

    fx.loop.activate_busy_remaining = 1;
    try fx.stream.complete_write(&w, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("w");
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.start_shutdown_calls);
    try fx.stream.complete_shutdown(&sh, .{ .progress = .{ .amount = 0 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("ws");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: close retries busy queued cancellation before commit" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    const b1: [1]u8 = .{'a'};
    const b2: [1]u8 = .{'b'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    fx.loop.cancel_busy_remaining = 1;
    try fx.stream.close();
    try std.testing.expectEqual(tempus.StreamState.closing, fx.stream.state());
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try fx.loop.run_now(io);
    try fx.rec.expect_log("2");
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("21C");
    try std.testing.expectEqual(@as(usize, 1), fx.transport_state.close_calls);
    try fx.drain();
}

test "Stream: close cancellation failure rolls back stream commit for retry" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 3 }, false);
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
    const b1: [1]u8 = .{'1'};
    const b2: [1]u8 = .{'2'};
    const b3: [1]u8 = .{'3'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.write(&w3, &b3);

    fx.loop.cancel_error = error.QueueFull;
    fx.loop.cancel_error_call = 2;
    try std.testing.expectError(error.QueueFull, fx.stream.close());
    try std.testing.expectEqual(tempus.StreamState.open, fx.stream.state());
    try std.testing.expectEqual(@as(u32, 3), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);

    fx.loop.cancel_error = null;
    fx.loop.cancel_error_call = null;
    try fx.stream.close();
    try std.testing.expectEqual(tempus.StreamState.closing, fx.stream.state());
    try std.testing.expectEqual(@as(u32, 1), fx.stream.pending_write_count());
    try fx.loop.run_now(io);
    try fx.rec.expect_log("bc");
    try std.testing.expect(fx.rec.write_canceled[0]);
    try std.testing.expect(fx.rec.write_canceled[1]);
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("bcaC");
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try fx.drain();
}

test "Stream: close contention exhaustion leaves stream open for retry" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 2 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = '1' };
    var t2 = Tag{ .rec = &fx.rec, .code = '2' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    const b1: [1]u8 = .{'a'};
    const b2: [1]u8 = .{'b'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);

    fx.loop.cancel_busy_remaining = 255;
    try std.testing.expectError(error.Busy, fx.stream.close());
    try std.testing.expectEqual(tempus.StreamState.open, fx.stream.state());
    try std.testing.expectEqual(@as(u32, 2), fx.stream.pending_write_count());
    try std.testing.expectEqual(@as(usize, 0), fx.rec.close_calls);

    fx.loop.cancel_busy_remaining = 0;
    try fx.stream.close();
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("21C");
    try std.testing.expectEqual(@as(usize, 1), fx.rec.close_calls);
    try fx.drain();
}

const E = tempus.Error;
const R = tempus.Result;
fn unsupported3(_: anytype, _: anytype, _: anytype) E!void {
    return error.NotSupported;
}
fn unsupported4(_: anytype, _: anytype, _: anytype, _: anytype) E!void {
    return error.NotSupported;
}
fn unsupported5(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype) E!void {
    return error.NotSupported;
}
fn noop2(_: anytype, _: anytype) E!void {}
const DirectBackend = struct {
    events: [1]tempus.ReadyEvent = @splat(.{}),
    len: usize = 0,
    token: u64 = 0,
    send_calls: usize = 0,
    pub const Event = tempus.ReadyEvent;
    pub const Fd = u32;
    pub const Interest = tempus.Interest;
    pub fn init(_: std.mem.Allocator) E!@This() {
        return .{};
    }
    pub fn deinit(self: *@This()) void {
        self.* = .{};
    }
    pub fn poll(self: *@This(), _: ?u64) E![]const Event {
        defer self.len = 0;
        return self.events[0..self.len];
    }
    pub fn wake(_: *@This()) void {}
    pub fn event_result(_: *const @This(), event: Event) R {
        return .{ .progress = .{ .amount = @intCast(event.result_code) } };
    }
    pub fn poll_event_limit(_: *const @This()) u32 {
        return 1;
    }
    pub fn push(self: *@This(), event: Event) void {
        self.events[0] = event;
        self.len = 1;
    }
    pub fn stream_supports_direct(_: *const @This()) bool {
        return true;
    }
    pub fn stream_submit_send(self: *@This(), _: anytype, _: []const u8, token: u64) E!void {
        self.token = token;
        self.send_calls += 1;
    }
    pub const watch_fd = unsupported4;
    pub const submit_read = unsupported5;
    pub const cancel_token = noop2;
    pub const finish_token = noop2;
    pub const stream_submit_accept = unsupported4;
    pub const stream_submit_recv = unsupported4;
    pub const stream_submit_sendmsg = unsupported5;
    pub const stream_submit_recvmsg = support.unsupported_recvmsg;
    pub const stream_watch = unsupported4;
    pub const stream_rearm = unsupported3;
    pub const stream_cancel = noop2;
    pub const stream_finish = noop2;
    pub const stream_submit_connect = unsupported5;
};

const DirectLoop = tempus.LoopType(DirectBackend, *support.Clock);
const DirectStream = tempus.tcp.StreamType(DirectLoop);

const DirectCtx = struct {
    calls: usize = 0,
    close_calls: usize = 0,
    result: ?R = null,
    canceled: bool = false,
    fn onWrite(req: *DirectStream.WriteRequest) void {
        const self: *DirectCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.canceled = req.is_canceled();
    }
    fn onClose(h: *tempus.Handle) void {
        const self: *DirectCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Stream: direct partial completion after accepted cancel settles once" {
    const gpa = std.testing.allocator;
    var clock = support.Clock{};
    var loop: DirectLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer if (!loop.alive()) loop.deinit(gpa);

    var stream: DirectStream = undefined;
    var ctx: DirectCtx = .{};
    var adopted_sock = try tempus.TcpSocket.create();
    defer adopted_sock.close();
    try stream.init_adopted_in_place(&loop, io, adopted_sock, .{}, DirectCtx.onClose, &ctx);
    adopted_sock = .invalid;
    try stream.start(false);

    var req: DirectStream.WriteRequest = undefined;
    req.init_in_place(DirectCtx.onWrite, &ctx);
    var buf: [4]u8 = .{ 'a', 'b', 'c', 'd' };
    try stream.write(&req, &buf);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.send_calls);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try stream.cancel(&req.request));

    loop.backend.push(.{ .token = loop.backend.token, .result_code = 1 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    try std.testing.expect(ctx.canceled);
    const canceled = (try F.expect_failure(ctx.result.?, error.Canceled)).?;
    try std.testing.expectEqual(tempus.RawOsCode{}, canceled.os);
    try std.testing.expectEqual(@as(u64, 1), req.progress().amount);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.send_calls);
    try std.testing.expectEqual(@as(u32, 0), stream.pending_write_count());
    try std.testing.expectEqual(tempus.RequestState.idle, req.request.load_control_atomic().state);
    try stream.close();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Stream: queued write and shutdown cancellation report is_canceled" {
    var fx: Fixture = .{};
    try fx.setup(.{ .write_queue_max = 3 }, false);
    defer fx.teardown();

    var t1 = Tag{ .rec = &fx.rec, .code = 'a' };
    var t2 = Tag{ .rec = &fx.rec, .code = 'b' };
    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var sh: Stream.ShutdownRequest = undefined;
    F.init_write(&w1, &t1);
    F.init_write(&w2, &t2);
    F.init_shutdown(&sh, &ts);
    const b1: [1]u8 = .{'1'};
    const b2: [1]u8 = .{'2'};
    try fx.stream.write(&w1, &b1);
    try fx.stream.write(&w2, &b2);
    try fx.stream.shutdown(&sh);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&w2.request),
    );
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&sh.request),
    );
    try fx.loop.run_now(io);
    try fx.rec.expect_log("bs");
    try std.testing.expect(fx.rec.write_canceled[0]);
    try std.testing.expect(fx.rec.shutdown_canceled[0]);
    _ = try F.expect_failure(fx.rec.write_results[0], error.Canceled);
    _ = try F.expect_failure(fx.rec.shutdown_results[0], error.Canceled);
    try fx.stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try fx.loop.run_now(io);
    try fx.rec.expect_log("bsa");
    try fx.stream.close();
    try fx.drain();
}

test "Stream: active transport cancellation reports is_canceled for all request types" {
    var fx: Fixture = .{};
    try fx.setup(.{}, false);
    defer fx.teardown();

    var tr = Tag{ .rec = &fx.rec, .code = 'r' };
    var rd: Stream.ReadRequest = undefined;
    F.init_read(&rd, &tr);
    var rbuf: [2]u8 = @splat(0);
    try fx.stream.read(&rd, &rbuf);
    fx.transport_state.cancel_read = .accepted;
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&rd.request),
    );
    try fx.loop.run_now(io);
    try std.testing.expect(fx.rec.read_canceled[0]);

    var tw = Tag{ .rec = &fx.rec, .code = 'w' };
    var wr: Stream.WriteRequest = undefined;
    F.init_write(&wr, &tw);
    const buf: [2]u8 = .{ 'a', 'b' };
    try fx.stream.write(&wr, &buf);
    fx.transport_state.cancel_write = .accepted;
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&wr.request),
    );
    try fx.loop.run_now(io);
    try std.testing.expect(fx.rec.write_canceled[0]);

    var ts = Tag{ .rec = &fx.rec, .code = 's' };
    var sh: Stream.ShutdownRequest = undefined;
    F.init_shutdown(&sh, &ts);
    try fx.stream.shutdown(&sh);
    fx.transport_state.cancel_shutdown = .accepted;
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fx.stream.cancel(&sh.request),
    );
    try fx.loop.run_now(io);
    try fx.rec.expect_log("rws");
    try std.testing.expect(fx.rec.shutdown_canceled[0]);
    try fx.stream.close();
    try fx.drain();
}
