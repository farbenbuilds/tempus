const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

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
const io = std.testing.io;
const gpa = std.testing.allocator;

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
