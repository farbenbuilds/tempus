//! Deterministic epoll persistent MOD/DEL failure, close-gate, and fd-reuse tests.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const epoll_mod = if (platform.is_linux) platform.epoll else struct {};
const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const LinuxStream = if (platform.is_linux) tempus.TcpStreamType(LinuxLoop) else void;

const ReadCtx = struct {
    loop: *LinuxLoop,
    stream: *LinuxStream,
    close_on_read: bool = false,
    read_calls: usize = 0,
    write_calls: usize = 0,
    close_calls: usize = 0,
    result: ?tempus.Result = null,
    active_zero_at_close: bool = false,
    socket_valid_at_close: bool = true,
    close_started: bool = false,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *ReadCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_read(req: *LinuxStream.ReadRequest) void {
        const self: *ReadCtx = @ptrCast(@alignCast(req.userdata.?));
        self.result = req.result();
        self.read_calls += 1;
        self.record('r');
        if (self.close_on_read and !self.close_started) {
            self.close_started = true;
            self.stream.close() catch |err| {
                std.debug.panic("close in callback failed: {s}", .{@errorName(err)});
            };
            self.record('x');
        }
    }

    fn on_write(req: *LinuxStream.WriteRequest) void {
        const self: *ReadCtx = @ptrCast(@alignCast(req.userdata.?));
        self.write_calls += 1;
        self.record('w');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *ReadCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.socket_valid_at_close = self.stream.core.transport.socket.is_valid();
        self.record('c');
    }

    fn closed(self: *ReadCtx) bool {
        return self.close_calls >= 1;
    }
};

fn active_wait_count(loop: *const LinuxLoop) usize {
    var count: usize = 0;
    for (loop.stream_ops.waits) |wait| {
        if (wait.active) count += 1;
    }
    return count;
}

fn init_loop(loop: *LinuxLoop, stream_capacity: u32, epoll_registrations: u32) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{
            .preference = .force_epoll,
            .epoll = .{
                .max_registrations = epoll_registrations,
                .event_batch_max = 64,
            },
        },
        .{
            .handle_capacity_max = 16,
            .completion_capacity_max = 32,
            .stream_op_capacity_max = stream_capacity,
            .poll_event_batch_max = 64,
            .completion_batch_max = 32,
            .close_batch_max = 16,
        },
    );
}

fn epoll_backend(loop: *LinuxLoop) *epoll_mod.EpollBackend {
    return loop.backend.as_epoll().?;
}

fn expect_raw_access_failure(failure: tempus.Failure) !void {
    try std.testing.expectEqual(error.AccessDenied, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.ACCES))),
        failure.os.value,
    );
}

fn expect_canceled_without_code(result: tempus.Result) !void {
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.Canceled, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedCanceled,
    }
}

fn expect_progress(result: tempus.Result, expected: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

fn expect_read_delivered(loop: *LinuxLoop, ctx: *ReadCtx, target: usize) !void {
    var step: usize = 0;
    while (step < 32 and ctx.read_calls < target) : (step += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(target, ctx.read_calls);
}

fn close_and_wait(loop: *LinuxLoop, ctx: *ReadCtx) !void {
    var step: usize = 0;
    while (step < 32 and !ctx.closed()) : (step += 1) {
        try loop.run_now(io);
    }
    try std.testing.expect(ctx.closed());
}

fn open_second_reusing_fd(
    old_fd: posix.Fd,
    pair: *socket_pair.Pair,
    adopted: *tempus.TcpSocket,
    peer: *tempus.TcpSocket,
) !void {
    pair.* = try socket_pair.open();
    if (pair.client.fd.value == old_fd.value) {
        adopted.* = pair.client;
        peer.* = pair.peer;
        pair.client = .invalid;
        return;
    }
    try std.testing.expectEqual(old_fd.value, pair.peer.fd.value);
    adopted.* = pair.peer;
    peer.* = pair.client;
    pair.peer = .invalid;
}

fn callback_close_transient_del_fault_and_fd_reuse() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 8, 16);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open();
    defer pair.close();
    var stream: LinuxStream = undefined;
    var ctx: ReadCtx = .{
        .loop = &loop,
        .stream = &stream,
        .close_on_read = true,
    };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, ReadCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);
    var req: LinuxStream.ReadRequest = undefined;
    var buf: [2]u8 = @splat(0);
    req.init_in_place(ReadCtx.on_read, &ctx);
    try stream.read(&req, &buf);
    const old_fd = stream.core.transport.socket.fd;

    epoll_backend(&loop).faults.finish_remaining = 1;
    epoll_backend(&loop).faults.finish_errno = .ACCES;
    const sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "ok");
    try std.testing.expectEqual(@as(usize, 2), sent.progress);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try expect_progress(ctx.result.?, 2);
    try std.testing.expect(ctx.close_started);
    // The failed persistent DEL must gate close callbacks and descriptor close.
    try std.testing.expectEqual(@as(usize, 0), ctx.close_calls);
    try std.testing.expect(stream.core.transport.socket.is_valid());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.teardown_waits);
    const failure = loop.stream_ops.liveness.last_failure orelse return error.ExpectedRawFailure;
    try expect_raw_access_failure(failure);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expect(!stream.core.transport.socket.is_valid());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.teardown_waits);
    try std.testing.expectEqualStrings("rxc", ctx.order[0..ctx.order_len]);

    epoll_backend(&loop).faults.finish_remaining = 0;
    var second_pair: socket_pair.Pair = .{ .client = .invalid, .peer = .invalid };
    defer second_pair.close();
    var adopted: tempus.TcpSocket = .invalid;
    var peer: tempus.TcpSocket = .invalid;
    try open_second_reusing_fd(old_fd, &second_pair, &adopted, &peer);
    var second: LinuxStream = undefined;
    var second_ctx: ReadCtx = .{ .loop = &loop, .stream = &second };
    try second.init_adopted_in_place(&loop, io, adopted, .{}, ReadCtx.on_close, &second_ctx);
    try second.start(false);
    var second_req: LinuxStream.ReadRequest = undefined;
    var second_buf: [2]u8 = @splat(0);
    second_req.init_in_place(ReadCtx.on_read, &second_ctx);
    try second.read(&second_req, &second_buf);
    const second_sent = try posix.Runtime.send_nonblocking(peer.fd, "hi");
    try std.testing.expectEqual(@as(usize, 2), second_sent.progress);
    try expect_read_delivered(&loop, &second_ctx, 1);
    try expect_progress(second_ctx.result.?, 2);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, 1), active_wait_count(&loop));
    try second.close();
    try close_and_wait(&loop, &second_ctx);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

fn callback_close_persistent_del_faults_bounded() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 8, 16);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open();
    defer pair.close();
    var stream: LinuxStream = undefined;
    var ctx: ReadCtx = .{
        .loop = &loop,
        .stream = &stream,
        .close_on_read = true,
    };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, ReadCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);
    var req: LinuxStream.ReadRequest = undefined;
    var buf: [2]u8 = @splat(0);
    req.init_in_place(ReadCtx.on_read, &ctx);
    try stream.read(&req, &buf);
    const old_fd = stream.core.transport.socket.fd;

    epoll_backend(&loop).faults.finish_remaining = 100;
    epoll_backend(&loop).faults.finish_errno = .ACCES;
    const sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "ok");
    try std.testing.expectEqual(@as(usize, 2), sent.progress);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.close_calls);
    try std.testing.expect(stream.core.transport.socket.is_valid());
    const first_failure = loop.stream_ops.liveness.last_failure orelse
        return error.ExpectedRawFailure;
    try expect_raw_access_failure(first_failure);

    var returned_errors: usize = 0;
    var step: usize = 0;
    while (step < 16 and !ctx.closed()) : (step += 1) {
        loop.run_now(io) catch |err| {
            try std.testing.expectEqual(error.AccessDenied, err);
            returned_errors += 1;
            continue;
        };
    }
    try std.testing.expect(ctx.closed());
    try std.testing.expectEqual(@as(usize, 7), returned_errors);
    try std.testing.expectEqual(@as(u64, 8), loop.metrics().backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.teardown_waits);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expect(!stream.core.transport.socket.is_valid());
    const retained = loop.stream_ops.liveness.last_failure orelse
        return error.ExpectedRawFailure;
    try expect_raw_access_failure(retained);

    epoll_backend(&loop).faults.finish_remaining = 0;
    var second_pair: socket_pair.Pair = .{ .client = .invalid, .peer = .invalid };
    defer second_pair.close();
    var adopted: tempus.TcpSocket = .invalid;
    var peer: tempus.TcpSocket = .invalid;
    try open_second_reusing_fd(old_fd, &second_pair, &adopted, &peer);
    var second: LinuxStream = undefined;
    var second_ctx: ReadCtx = .{ .loop = &loop, .stream = &second };
    try second.init_adopted_in_place(&loop, io, adopted, .{}, ReadCtx.on_close, &second_ctx);
    try second.start(false);
    var second_req: LinuxStream.ReadRequest = undefined;
    var second_buf: [2]u8 = @splat(0);
    second_req.init_in_place(ReadCtx.on_read, &second_ctx);
    try second.read(&second_req, &second_buf);
    const second_sent = try posix.Runtime.send_nonblocking(peer.fd, "no");
    try std.testing.expectEqual(@as(usize, 2), second_sent.progress);
    try expect_read_delivered(&loop, &second_ctx, 1);
    try expect_progress(second_ctx.result.?, 2);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try second.close();
    try close_and_wait(&loop, &second_ctx);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

fn persistent_mod_fault_retry_and_raw_error() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 8, 16);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    var stream: LinuxStream = undefined;
    var ctx: ReadCtx = .{ .loop = &loop, .stream = &stream };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, ReadCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);
    var read_req: LinuxStream.ReadRequest = undefined;
    var write_req: LinuxStream.WriteRequest = undefined;
    var read_buf: [8]u8 = @splat(0);
    const write_buf = [_]u8{'x'};
    read_req.init_in_place(ReadCtx.on_read, &ctx);
    write_req.init_in_place(ReadCtx.on_write, &ctx);
    try stream.read(&read_req, &read_buf);
    try stream.write(&write_req, &write_buf);

    epoll_backend(&loop).faults.rearm_remaining = 1;
    epoll_backend(&loop).faults.rearm_errno = .ACCES;
    try std.testing.expectError(
        error.AccessDenied,
        stream.cancel(&read_req.request),
    );
    const failure = loop.stream_ops.liveness.last_failure orelse return error.ExpectedRawFailure;
    try expect_raw_access_failure(failure);
    try std.testing.expectEqual(@as(usize, 0), ctx.read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.liveness.live_waits);
    try std.testing.expect(loop.stream_ops.waits[0].needs_retry);
    try std.testing.expect(loop.stream_ops.liveness.retry_waits > 0);

    try loop.run_now(io);
    try std.testing.expect(!loop.stream_ops.waits[0].needs_retry);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.retry_waits);
    try std.testing.expectEqual(@as(usize, 0), ctx.read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&read_req.request),
    );
    try expect_read_delivered(&loop, &ctx, 1);
    try expect_canceled_without_code(ctx.result.?);
    try stream.close();
    try close_and_wait(&loop, &ctx);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

test "Platform epoll: persistent MOD fault retries and preserves raw errno" {
    if (comptime platform.is_linux) try persistent_mod_fault_retry_and_raw_error();
}

test "Platform epoll: callback close DEL fault gates close and keeps reused fd safe" {
    if (comptime platform.is_linux) try callback_close_transient_del_fault_and_fd_reuse();
}

test "Platform epoll: persistent DEL fault retries are bounded before close" {
    if (comptime platform.is_linux) try callback_close_persistent_del_faults_bounded();
}
