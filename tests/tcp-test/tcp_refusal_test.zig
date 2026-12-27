const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");

const platform = tempus.platform;
const Loop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;
const Stream = if (Loop == void) void else tempus.tcp.StreamType(Loop);
const Listener = if (Loop == void) void else tempus.tcp.ListenerType(Loop);
const Endpoint = tempus.TcpEndpoint;
const ConnectRequest = tempus.TcpConnectRequest;
const Result = tempus.Result;
const AcceptRequest = tempus.TcpAcceptRequest;
const FakeBackend = fake.FakeStreamBackend;
const FakeLoop = tempus.LoopType(FakeBackend, *support.Clock);
const FakeListener = tempus.tcp.ListenerType(FakeLoop);
const io = std.testing.io;
const gpa = std.testing.allocator;

fn init_fake_loop(loop: *FakeLoop, clock: *support.Clock, backend: FakeBackend) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .stream_op_capacity_max = 16,
        .poll_event_batch_max = 32,
        .completion_batch_max = 16,
    });
}

fn fake_pump(loop: *FakeLoop, steps: usize) !void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
}

fn fake_pump_quiet(loop: *FakeLoop, steps: usize) void {
    // Best-effort teardown drain; loop.deinit below reports leaked state.
    fake_pump(loop, steps) catch {};
}

fn fake_close_listener_quiet(listener: *FakeListener) void {
    // Best-effort teardown after assertions; loop.deinit reports leaked handles.
    listener.close() catch {};
}

fn init_loop(loop: *Loop) !void {
    const config: tempus.LoopConfig = .{
        .handle_capacity_max = 32,
        .completion_capacity_max = 64,
        .stream_op_capacity_max = 32,
        .poll_event_batch_max = 64,
        .completion_batch_max = 32,
    };
    if (comptime platform.is_linux) {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, config);
    }
}

fn wait(
    loop: *Loop,
    comptime Context: type,
    context: *Context,
    comptime predicate: fn (*Context) bool,
) !void {
    return support.wait_for(Loop, loop, io, context, predicate, support.io_wait_timeout_ns);
}

fn handle_closed(handle: *tempus.Handle) bool {
    return !handle.slot.is_valid();
}

fn noop_connect(_: *ConnectRequest) void {}
fn other_dispatch(_: *tempus.Request) void {}
fn noop_close(_: *tempus.Handle) void {}

fn expect_failure(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => return error.ExpectedFailure,
    };
}

fn has_original_callback(req: *const AcceptRequest) bool {
    return req.request.callback == @as(?tempus.RequestCallback, AcceptRequest.dispatch_accept);
}

const RefusedCtx = struct {
    loop: *Loop,
    connect_result: ?Result = null,
    connect_calls: usize = 0,
    close_calls: usize = 0,

    fn on_connect(req: *ConnectRequest) void {
        const self: *RefusedCtx = @ptrCast(@alignCast(req.userdata.?));
        self.connect_calls += 1;
        self.connect_result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *RefusedCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn refused_connect_done(ctx: *RefusedCtx) bool {
    return ctx.connect_calls >= 1;
}

fn refused_close_done(ctx: *RefusedCtx) bool {
    return ctx.close_calls >= 1;
}

test "TCP: connect request rejects stale pending token without mutation" {
    var req: ConnectRequest = undefined;
    req.init_in_place(noop_connect, null);
    try req.validate_submission();
    req.pending_token = 0x55;
    const before = req.request.load_control_atomic();
    try std.testing.expectError(error.Busy, req.validate_submission());
    try std.testing.expectEqual(@as(u64, 0x55), req.pending_token);
    try std.testing.expectEqual(@as(?*tempus.Handle, null), req.request.handle);
    try std.testing.expectEqual(before, req.request.load_control_atomic());
}

test "TCP: cancel rejects non-connect dispatch callback without mutation" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);

    var stream: Stream = undefined;
    try stream.init_in_place(&loop, io, .{}, noop_close, null);
    var req: ConnectRequest = undefined;
    req.init_in_place(noop_connect, null);
    req.request.callback = other_dispatch;
    req.pending_token = 0x55;
    const before = req.request.load_control_atomic();
    try std.testing.expectError(error.InvalidArgument, stream.cancel(&req.request));
    try std.testing.expectEqual(@as(?tempus.RequestCallback, other_dispatch), req.request.callback);
    try std.testing.expectEqual(@as(?ConnectRequest.ConnectCallback, noop_connect), req.callback);
    try std.testing.expectEqual(@as(u64, 0x55), req.pending_token);
    try std.testing.expectEqual(@as(?*tempus.Handle, null), req.request.handle);
    try std.testing.expectEqual(before, req.request.load_control_atomic());
}

const AcceptStartCtx = struct {
    calls: usize = 0,
    close_calls: usize = 0,
    result: ?Result = null,

    fn on_accept(req: *AcceptRequest) void {
        const self: *AcceptStartCtx = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *AcceptStartCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "TCP: listener accept start failure rejects synchronously without callback" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    const backend = FakeBackend{
        .direct_ops = .{ true, true, true, true, true, true },
        .legacy_supports_direct = true,
        .fail_submit_remaining = 1,
    };
    try init_fake_loop(&loop, &clock, backend);
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            fake_close_listener_quiet(&listener);
            fake_pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptStartCtx = .{};
    try listener.init_in_place(&loop, io, .{}, AcceptStartCtx.on_close, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);
    var req: AcceptRequest = undefined;
    req.init_in_place(AcceptStartCtx.on_accept, &ctx);
    try std.testing.expectError(error.Os, listener.accept(&req));
    const after = req.request.load_control_atomic();
    try std.testing.expectEqual(tempus.RequestState.idle, after.state);
    try std.testing.expectEqual(@as(u64, 0), req.pending_token);
    try std.testing.expectEqual(@as(usize, 0), listener.accept_count);
    try std.testing.expect(listener.accept_head == null);
    try std.testing.expect(listener.accept_active == null);
    try fake_pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls);
    try std.testing.expect(has_original_callback(&req));

    // Failed admission restores dispatch so the same request can be reused.
    try listener.accept(&req);
    const token = req.pending_token;
    try std.testing.expect(token != 0);
    try loop.backend.push(token, .{ .readable = true }, .{}, accept_failure_code);
    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    const failure = try expect_failure(ctx.result.?, error.Os);
    try std.testing.expectEqual(@as(u32, 103), failure.os.value);
    try std.testing.expect(has_original_callback(&req));

    try listener.close();
    try fake_pump(&loop, 4);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}

test "TCP: connect refusal preserves typed error and raw OS code" {
    if (comptime Loop == void) return error.SkipZigTest;
    var loop: Loop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);

    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, struct {
        fn noop(_: *tempus.Handle) void {}
    }.noop, null);
    try listener.listen(Endpoint.loopback(0), 4);
    const bound = try listener.local_endpoint();
    try listener.close();
    try wait(&loop, tempus.Handle, &listener.handle, handle_closed);
    try std.testing.expect(!loop.alive());

    var ctx: RefusedCtx = .{ .loop = &loop };
    var stream: Stream = undefined;
    try stream.init_in_place(&loop, io, .{}, RefusedCtx.on_close, &ctx);
    try stream.start(false);
    var req: ConnectRequest = undefined;
    req.init_in_place(RefusedCtx.on_connect, &ctx);
    try stream.connect(&req, bound);
    try wait(&loop, RefusedCtx, &ctx, refused_connect_done);
    try std.testing.expectEqual(@as(usize, 1), ctx.connect_calls);
    const failure = try expect_failure(ctx.connect_result.?, error.ConnectionRefused);
    if (comptime platform.is_windows) {
        try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
        try std.testing.expectEqual(@as(u32, 10061), failure.os.value);
    } else {
        try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
        try std.testing.expect(failure.os.value != 0);
    }
    try stream.close();
    try wait(&loop, RefusedCtx, &ctx, refused_close_done);
    try std.testing.expect(!loop.alive());
}

const accept_failure_code: i32 = -103;
const last_failure_code: i32 = -125;

const AcceptSeqTag = struct {
    ctx: *AcceptSeqCtx,
    index: usize,
};

const AcceptSeqCtx = struct {
    calls: [3]usize = @splat(0),
    canceled: [3]bool = @splat(false),
    results: [3]?Result = .{ null, null, null },
    order: [8]usize = @splat(0),
    order_len: usize = 0,
    close_calls: usize = 0,

    fn on_accept(req: *AcceptRequest) void {
        const tag: *AcceptSeqTag = @ptrCast(@alignCast(req.userdata.?));
        const self = tag.ctx;
        std.debug.assert(tag.index < self.calls.len);
        self.calls[tag.index] += 1;
        self.canceled[tag.index] = req.is_canceled();
        self.results[tag.index] = req.result();
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = tag.index;
        self.order_len += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *AcceptSeqCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "TCP: accept completion releases active, resumes queue, and orders callbacks once" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake_loop(&loop, &clock, FakeBackend{});
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            fake_close_listener_quiet(&listener);
            fake_pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptSeqCtx = .{};
    try listener.init_in_place(&loop, io, .{ .accept_queue_max = 4 }, AcceptSeqCtx.on_close, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);
    try std.testing.expectEqual(tempus.TcpListenerState.listening, listener.state());

    var tags: [3]AcceptSeqTag = .{
        .{ .ctx = &ctx, .index = 0 },
        .{ .ctx = &ctx, .index = 1 },
        .{ .ctx = &ctx, .index = 2 },
    };
    var reqs: [3]AcceptRequest = undefined;
    for (&reqs, 0..) |*req, index| req.init_in_place(AcceptSeqCtx.on_accept, &tags[index]);
    try listener.accept(&reqs[0]);
    try listener.accept(&reqs[1]);
    try listener.accept(&reqs[2]);
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 3), listener.accept_count);
    try std.testing.expect(reqs[0].linked and reqs[1].linked and reqs[2].linked);
    try std.testing.expectEqual(tempus.RequestState.queued, reqs[1].request.load_control_atomic().state);
    try std.testing.expectEqual(tempus.RequestState.queued, reqs[2].request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), ctx.order_len);
    const first_token = reqs[0].pending_token;
    try std.testing.expect(first_token != 0);

    // Next accept start fails deterministically; first completion arrives via fake failure event.
    loop.backend.fail_submit_remaining = 1;
    try loop.backend.push(first_token, .{ .readable = true }, .{}, accept_failure_code);
    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls[2]);
    try std.testing.expectEqual(@as(usize, 1), ctx.order_len);
    try std.testing.expectEqual(@as(usize, 0), ctx.order[0]);
    const first_failure = try expect_failure(ctx.results[0].?, error.Os);
    try std.testing.expectEqual(tempus.OsDomain.posix, first_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 103), first_failure.os.value);

    // Active release unlinks the completed request and pumps the queued request.
    try std.testing.expect(listener.accept_active == &reqs[1]);
    try std.testing.expect(!reqs[0].linked);
    try std.testing.expect(reqs[0].queue_prev == null and reqs[0].queue_next == null);
    try std.testing.expectEqual(@as(u32, 2), listener.accept_count);
    try std.testing.expectEqual(tempus.RequestState.completing, reqs[1].request.load_control_atomic().state);

    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 0), ctx.calls[2]);
    try std.testing.expectEqual(@as(usize, 2), ctx.order_len);
    try std.testing.expectEqual(@as(usize, 1), ctx.order[1]);
    const start_failure = try expect_failure(ctx.results[1].?, error.Os);
    try std.testing.expectEqual(tempus.OsDomain.none, start_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), start_failure.os.value);
    try std.testing.expect(listener.accept_active == &reqs[2]);
    try std.testing.expect(!reqs[1].linked);
    try std.testing.expectEqual(@as(u32, 1), listener.accept_count);
    const last_token = reqs[2].pending_token;
    try std.testing.expect(last_token != 0);
    try std.testing.expect(last_token != first_token);
    try std.testing.expectEqual(tempus.RequestState.active, reqs[2].request.load_control_atomic().state);

    try loop.backend.push(last_token, .{ .readable = true }, .{}, last_failure_code);
    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[2]);
    try std.testing.expectEqual(@as(usize, 3), ctx.order_len);
    try std.testing.expectEqual(@as(usize, 2), ctx.order[2]);
    const last_failure = try expect_failure(ctx.results[2].?, error.Os);
    try std.testing.expectEqual(tempus.OsDomain.posix, last_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 125), last_failure.os.value);
    try std.testing.expect(listener.accept_active == null);
    try std.testing.expect(listener.accept_head == null and listener.accept_tail == null);
    try std.testing.expectEqual(@as(u32, 0), listener.accept_count);
    for (&reqs) |*req| {
        try std.testing.expect(!req.linked);
        try std.testing.expectEqual(@as(u64, 0), req.pending_token);
        try std.testing.expectEqual(tempus.RequestState.idle, req.request.load_control_atomic().state);
        try std.testing.expect(has_original_callback(req));
    }

    reqs[0].init_in_place(AcceptSeqCtx.on_accept, &tags[0]);
    try listener.accept(&reqs[0]);
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 1), listener.accept_count);
    const reused_token = reqs[0].pending_token;
    try std.testing.expect(reused_token != 0);
    try std.testing.expectEqual(@as(usize, 3), ctx.order_len);
    try loop.backend.push(reused_token, .{ .readable = true }, .{}, accept_failure_code);
    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 2), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 4), ctx.order_len);
    try std.testing.expectEqual(@as(usize, 0), ctx.order[3]);
    const reused_failure = try expect_failure(ctx.results[0].?, error.Os);
    try std.testing.expectEqual(@as(u32, 103), reused_failure.os.value);
    try std.testing.expect(listener.accept_active == null);
    try std.testing.expectEqual(@as(u32, 0), listener.accept_count);

    try listener.close();
    try fake_pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expectEqual(tempus.TcpListenerState.closed, listener.state());
    try std.testing.expect(!loop.alive());
}

test "TCP: active and queued accept cancellation settles once and drains on close" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake_loop(&loop, &clock, FakeBackend{});
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            fake_close_listener_quiet(&listener);
            fake_pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptSeqCtx = .{};
    try listener.init_in_place(&loop, io, .{ .accept_queue_max = 4 }, AcceptSeqCtx.on_close, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);

    var tags: [2]AcceptSeqTag = .{
        .{ .ctx = &ctx, .index = 0 },
        .{ .ctx = &ctx, .index = 1 },
    };
    var reqs: [2]AcceptRequest = undefined;
    for (&reqs, 0..) |*req, index| req.init_in_place(AcceptSeqCtx.on_accept, &tags[index]);
    try listener.accept(&reqs[0]);
    try listener.accept(&reqs[1]);
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 2), listener.accept_count);
    try std.testing.expectEqual(tempus.RequestState.queued, reqs[1].request.load_control_atomic().state);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try listener.cancel(&reqs[1].request),
    );
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try listener.cancel(&reqs[0].request),
    );
    try fake_pump(&loop, 2);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 2), ctx.order_len);
    try std.testing.expect(ctx.canceled[0] and ctx.canceled[1]);
    const cancel_queued = try expect_failure(ctx.results[0].?, error.Canceled);
    const cancel_active = try expect_failure(ctx.results[1].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, cancel_queued.os.domain);
    try std.testing.expectEqual(@as(u32, 0), cancel_queued.os.value);
    try std.testing.expectEqual(tempus.OsDomain.none, cancel_active.os.domain);
    try std.testing.expectEqual(@as(u32, 0), cancel_active.os.value);
    try std.testing.expect(listener.accept_active == null);
    try std.testing.expect(listener.accept_head == null and listener.accept_tail == null);
    try std.testing.expectEqual(@as(u32, 0), listener.accept_count);
    for (&reqs) |*req| {
        try std.testing.expect(!req.linked);
        try std.testing.expectEqual(@as(u64, 0), req.pending_token);
    }

    reqs[0].init_in_place(AcceptSeqCtx.on_accept, &tags[0]);
    reqs[1].init_in_place(AcceptSeqCtx.on_accept, &tags[1]);
    try listener.accept(&reqs[0]);
    try listener.accept(&reqs[1]);
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 2), listener.accept_count);
    try std.testing.expectEqual(@as(usize, 2), ctx.order_len);
    try std.testing.expect(reqs[0].pending_token != 0);
    try std.testing.expectEqual(tempus.RequestState.queued, reqs[1].request.load_control_atomic().state);

    try listener.close();
    try fake_pump(&loop, 3);
    try std.testing.expectEqual(@as(usize, 2), ctx.calls[0]);
    try std.testing.expectEqual(@as(usize, 2), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 4), ctx.order_len);
    try std.testing.expect(ctx.canceled[0] and ctx.canceled[1]);
    const drained_active = try expect_failure(ctx.results[0].?, error.Canceled);
    const drained_queued = try expect_failure(ctx.results[1].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, drained_active.os.domain);
    try std.testing.expectEqual(tempus.OsDomain.none, drained_queued.os.domain);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expectEqual(tempus.TcpListenerState.closed, listener.state());
    try std.testing.expect(listener.accept_active == null);
    try std.testing.expect(listener.accept_head == null and listener.accept_tail == null);
    try std.testing.expectEqual(@as(u32, 0), listener.accept_count);
    for (&reqs) |*req| {
        try std.testing.expect(!req.linked);
        try std.testing.expectEqual(@as(u64, 0), req.pending_token);
    }
    try std.testing.expect(!loop.alive());
}

test "TCP: queued external cancel and forged cancel preserve state and bounds" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake_loop(&loop, &clock, FakeBackend{});
    var listener: FakeListener = undefined;
    defer {
        if (loop.alive() or loop.stream_ops.active_count() != 0) {
            fake_close_listener_quiet(&listener);
            fake_pump_quiet(&loop, 8);
        }
        loop.deinit(gpa);
    }
    defer listener.socket.close();

    var ctx: AcceptSeqCtx = .{};
    try listener.init_in_place(&loop, io, .{ .accept_queue_max = 4 }, AcceptSeqCtx.on_close, &ctx);
    try listener.listen(Endpoint.loopback(0), 8);
    var tags: [3]AcceptSeqTag = .{
        .{ .ctx = &ctx, .index = 0 },
        .{ .ctx = &ctx, .index = 1 },
        .{ .ctx = &ctx, .index = 2 },
    };
    var reqs: [3]AcceptRequest = undefined;
    for (&reqs, 0..) |*req, index| req.init_in_place(AcceptSeqCtx.on_accept, &tags[index]);
    try listener.accept(&reqs[0]);
    try listener.accept(&reqs[1]);
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 2), listener.accept_count);

    const idle_before = reqs[2].request.load_control_atomic();
    try std.testing.expectEqual(tempus.RequestCancelOutcome.not_submitted, try listener.cancel(&reqs[2].request));
    var foreign: tempus.Handle = undefined;
    foreign.init_in_place(.stream, noop_close, null);
    reqs[2].request.handle = &foreign;
    try std.testing.expectError(error.InvalidArgument, listener.cancel(&reqs[2].request));
    reqs[2].request.handle = null;
    reqs[2].request.callback = other_dispatch;
    const forged_before = reqs[2].request.load_control_atomic();
    try std.testing.expectError(error.InvalidArgument, listener.cancel(&reqs[2].request));
    try std.testing.expectEqual(@as(?tempus.RequestCallback, other_dispatch), reqs[2].request.callback);
    try std.testing.expectEqual(forged_before, reqs[2].request.load_control_atomic());
    reqs[2].request.callback = AcceptRequest.dispatch_accept;
    try std.testing.expectEqual(idle_before, reqs[2].request.load_control_atomic());

    const installed = reqs[0].request.callback;
    try std.testing.expect(installed != null and installed.? != AcceptRequest.dispatch_accept);
    reqs[0].request.callback = other_dispatch;
    const active_before = reqs[0].request.load_control_atomic();
    try std.testing.expectError(error.InvalidArgument, listener.cancel(&reqs[0].request));
    try std.testing.expectEqual(active_before, reqs[0].request.load_control_atomic());
    try std.testing.expectEqual(@as(?tempus.RequestCallback, other_dispatch), reqs[0].request.callback);
    reqs[0].request.callback = installed;
    const token = reqs[0].pending_token;
    try std.testing.expect(token != 0 and token == listener.accept_token);
    reqs[0].pending_token = token ^ 1;
    try std.testing.expectError(error.InvalidArgument, listener.cancel(&reqs[0].request));
    try std.testing.expectEqual(token ^ 1, reqs[0].pending_token);
    try std.testing.expectEqual(token, listener.accept_token);
    reqs[0].pending_token = token;

    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, try loop.cancel_request(io, &reqs[1].request));
    try std.testing.expect(reqs[1].linked);
    try std.testing.expectEqual(tempus.RequestState.completing, reqs[1].request.load_control_atomic().state);
    try fake_pump(&loop, 1);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[1]);
    try std.testing.expectEqual(@as(usize, 1), ctx.order_len);
    try std.testing.expectEqual(@as(usize, 1), ctx.order[0]);
    try std.testing.expect(ctx.canceled[1]);
    const canceled = try expect_failure(ctx.results[1].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled.os.domain);
    try std.testing.expectEqual(@as(u32, 0), canceled.os.value);
    try std.testing.expect(!reqs[1].linked);
    try std.testing.expectEqual(@as(u64, 0), reqs[1].pending_token);
    try std.testing.expect(has_original_callback(&reqs[1]));
    try std.testing.expect(listener.accept_active == &reqs[0]);
    try std.testing.expectEqual(@as(u32, 1), listener.accept_count);

    try listener.close();
    try fake_pump(&loop, 3);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls[0]);
    try std.testing.expect(ctx.canceled[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expectEqual(tempus.TcpListenerState.closed, listener.state());
    try std.testing.expect(listener.accept_active == null);
    try std.testing.expectEqual(@as(u32, 0), listener.accept_count);
    try std.testing.expect(has_original_callback(&reqs[0]));
    try std.testing.expect(!loop.alive());
}
