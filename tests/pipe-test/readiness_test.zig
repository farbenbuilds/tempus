const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const Loop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;
const Stream = if (Loop == void) void else tempus.pipe.StreamType(Loop);
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn init_loop(loop: *Loop, force_epoll: bool) !void {
    const config: tempus.LoopConfig = .{
        .handle_capacity_max = 32,
        .completion_capacity_max = 64,
        .stream_op_capacity_max = 32,
        .poll_event_batch_max = 64,
        .completion_batch_max = 32,
    };
    if (comptime platform.is_linux) {
        if (force_epoll) {
            try loop.init_in_place_with_backend_config(
                gpa,
                posix.MonotonicClock{},
                .{ .preference = .force_epoll },
                config,
            );
            return;
        }
        try loop.init_in_place(gpa, posix.MonotonicClock{}, config);
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, posix.MonotonicClock{}, config);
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

fn expect_failure(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

fn expect_progress(result: Result, amount: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(amount, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

const StreamCtx = struct {
    stream: *Stream,
    write_results: [4]?Result = @splat(null),
    write_canceled: [4]bool = @splat(false),
    write_calls: usize = 0,
    shutdown_results: [2]?Result = @splat(null),
    shutdown_calls: usize = 0,
    close_calls: usize = 0,
    handle_valid_at_close: bool = true,
    log: [8]u8 = @splat(0),
    log_len: usize = 0,

    fn append(self: *StreamCtx, code: u8) void {
        std.debug.assert(self.log_len < self.log.len);
        self.log[self.log_len] = code;
        self.log_len += 1;
    }

    fn on_write(req: *Stream.WriteRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.write_calls < self.write_results.len);
        self.write_results[self.write_calls] = req.result();
        self.write_canceled[self.write_calls] = req.is_canceled();
        self.write_calls += 1;
        self.append('w');
    }

    fn on_shutdown(req: *Stream.ShutdownRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.shutdown_calls < self.shutdown_results.len);
        self.shutdown_results[self.shutdown_calls] = req.result();
        self.shutdown_calls += 1;
        self.append('s');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *StreamCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.handle_valid_at_close = self.stream.core.transport.handle.is_valid();
        self.append('c');
    }
};

fn init_adopted(
    stream: *Stream,
    ctx: *StreamCtx,
    loop: *Loop,
    handle: tempus.PipeHandle,
    config: tempus.pipe.Config,
) !void {
    try stream.init_adopted_in_place(loop, io, handle, config, StreamCtx.on_close, ctx);
    try stream.start(true);
}

fn drain_pattern(fd: posix.Fd, expected: []const u8, offset: *usize) !void {
    var scratch: [8192]u8 = @splat(0);
    var attempts: usize = 0;
    while (attempts < 1024) : (attempts += 1) {
        switch (try posix.Runtime.recv_nonblocking(fd, &scratch)) {
            .progress => |amount| {
                const end = offset.* + amount;
                try std.testing.expect(end <= expected.len);
                try std.testing.expectEqualSlices(u8, expected[offset.*..end], scratch[0..amount]);
                offset.* = end;
            },
            .would_block => return,
            .end_of_stream => return error.UnexpectedEndOfStream,
        }
    }
    return error.ExpectedWouldBlock;
}

fn partial_write_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);
    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    const client_fd = posix.Fd{ .value = @intCast(pair.client.raw()) };
    const peer_fd = posix.Fd{ .value = @intCast(pair.peer.raw()) };
    try socket_pair.fill_client_send_buffer(client_fd);

    var stream: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &stream };
    try init_adopted(&stream, &ctx, &loop, pair.client, .{ .write_queue_max = 2 });
    pair.client = .invalid;

    const total: usize = 1024 * 1024;
    const payload = try gpa.alloc(u8, total);
    defer gpa.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @truncate(index % 251);

    var req: Stream.WriteRequest = undefined;
    req.init_in_place(StreamCtx.on_write, &ctx);
    try stream.write(&req, payload);
    try std.testing.expectEqual(@as(usize, 0), ctx.write_calls);

    // Remove the pre-fill so the pending large write can make partial progress.
    try socket_pair.drain_peer(peer_fd);
    const writable = try socket_pair.wait_fd(
        io,
        client_fd,
        std.posix.POLL.OUT,
        socket_pair.wait_timeout_ns,
    );
    try std.testing.expect((writable & std.posix.POLL.OUT) != 0);
    loop.update_time();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), ctx.write_calls);

    var received: usize = 0;
    var attempts: usize = 0;
    while (ctx.write_calls == 0 and attempts < 256) : (attempts += 1) {
        try drain_pattern(peer_fd, payload, &received);
        if (ctx.write_calls > 0) break;
        const ready = try socket_pair.wait_fd(
            io,
            client_fd,
            std.posix.POLL.OUT,
            socket_pair.wait_timeout_ns,
        );
        try std.testing.expect((ready & std.posix.POLL.OUT) != 0);
        loop.update_time();
        try loop.run_now(io);
    }
    try drain_pattern(peer_fd, payload, &received);
    try std.testing.expectEqual(@as(usize, 1), ctx.write_calls);
    try expect_progress(ctx.write_results[0].?, total);
    try std.testing.expectEqual(total, received);

    try stream.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(!loop.alive());
}

test "Pipe readiness: partial write resubmits suffix until cumulative progress" {
    if (comptime platform.is_posix and Loop != void) try partial_write_scenario(false);
}

test "Pipe readiness: forced epoll partial write resumption" {
    if (comptime platform.is_linux) try partial_write_scenario(true);
}

fn shutdown_behind_writes_scenario() !void {
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    const peer_fd = posix.Fd{ .value = @intCast(pair.peer.raw()) };

    var stream: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &stream };
    try init_adopted(&stream, &ctx, &loop, pair.client, .{ .write_queue_max = 4 });
    pair.client = .invalid;

    var w1: Stream.WriteRequest = undefined;
    var w2: Stream.WriteRequest = undefined;
    var shutdown_req: Stream.ShutdownRequest = undefined;
    w1.init_in_place(StreamCtx.on_write, &ctx);
    w2.init_in_place(StreamCtx.on_write, &ctx);
    shutdown_req.init_in_place(StreamCtx.on_shutdown, &ctx);
    try stream.write(&w1, "abc");
    try stream.write(&w2, "de");
    try stream.shutdown(&shutdown_req);
    try std.testing.expectEqual(@as(usize, 0), ctx.write_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.shutdown_calls);

    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 2 and context.shutdown_calls >= 1;
        }
    }.ready);
    try expect_progress(ctx.write_results[0].?, 3);
    try expect_progress(ctx.write_results[1].?, 2);
    try expect_progress(ctx.shutdown_results[0].?, 0);
    try std.testing.expectEqualStrings("wws", ctx.log[0..ctx.log_len]);

    var received: [5]u8 = @splat(0);
    try socket_pair.read_exact(io, peer_fd, &received, socket_pair.wait_timeout_ns);
    try std.testing.expectEqualStrings("abcde", &received);
    try socket_pair.expect_peer_eof(io, peer_fd, socket_pair.wait_timeout_ns);

    try stream.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(!loop.alive());
}

test "Pipe readiness: shutdown queues behind writes and preserves ordering" {
    if (comptime platform.is_posix and Loop != void) try shutdown_behind_writes_scenario();
}

fn close_active_write_scenario() !void {
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    const client_fd = posix.Fd{ .value = @intCast(pair.client.raw()) };
    try socket_pair.fill_client_send_buffer(client_fd);

    var stream: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &stream };
    try init_adopted(&stream, &ctx, &loop, pair.client, .{});
    pair.client = .invalid;

    var req: Stream.WriteRequest = undefined;
    req.init_in_place(StreamCtx.on_write, &ctx);
    try stream.write(&req, "blocked");
    try std.testing.expectEqual(@as(usize, 0), ctx.write_calls);

    try stream.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 1 and context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(ctx.write_canceled[0]);
    const canceled = try expect_failure(ctx.write_results[0].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled.os.domain);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!ctx.handle_valid_at_close);
    try socket_pair.expect_fd_closed(client_fd);
    try std.testing.expect(!loop.alive());
}

test "Pipe readiness: close drains an active write before closing the descriptor" {
    if (comptime platform.is_posix and Loop != void) try close_active_write_scenario();
}

const PipeOnlyBackend = struct {
    pub fn stream_pipe_supports_direct(_: *const @This()) bool {
        return false;
    }

    pub fn stream_submit_pipe_read(
        _: *@This(),
        _: *tempus.PipeHandle,
        _: []u8,
        _: u64,
    ) tempus.Error!void {
        return error.NotSupported;
    }

    pub fn stream_submit_pipe_write(
        _: *@This(),
        _: *tempus.PipeHandle,
        _: []const u8,
        _: u64,
    ) tempus.Error!void {
        return error.NotSupported;
    }

    pub fn stream_watch_pipe(
        _: *@This(),
        _: *tempus.PipeHandle,
        _: tempus.Interest,
        _: u64,
    ) tempus.Error!void {
        return error.NotSupported;
    }

    pub fn stream_rearm(_: *@This(), _: u64, _: tempus.Interest) tempus.Error!void {
        return error.NotSupported;
    }

    pub fn stream_cancel(_: *@This(), _: u64) tempus.Error!void {
        return error.NotSupported;
    }

    pub fn stream_finish(_: *@This(), _: u64) tempus.Error!void {
        return error.NotSupported;
    }
};

fn noop_completion(
    _: *anyopaque,
    _: Result,
    _: usize,
    _: tempus.loop.stream_driver.DatagramInfo,
) tempus.Error!void {}

test "Pipe driver: pipe hooks without socket stream hooks are rejected" {
    const Driver = tempus.loop.stream_driver.Driver(PipeOnlyBackend);
    var driver: Driver = .{};
    try driver.init_in_place(gpa, 4);
    defer driver.deinit(gpa);
    var pipe_handle: tempus.PipeHandle = .invalid;
    var bound: tempus.Handle = .{};
    var dummy_loop: u8 = 0;
    var context: u8 = 0;
    try std.testing.expectError(
        error.NotSupported,
        driver.submit_pipe(
            u8,
            &dummy_loop,
            .pipe_read,
            &pipe_handle,
            &bound,
            "x",
            &context,
            noop_completion,
        ),
    );
    try std.testing.expectEqual(@as(u32, 0), driver.active_count());
}
