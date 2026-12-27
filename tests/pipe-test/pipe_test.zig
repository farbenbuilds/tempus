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
const Handle = tempus.pipe.Handle;
const Kind = tempus.pipe.Kind;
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

fn handle_closed(handle: *tempus.Handle) bool {
    return !handle.slot.is_valid();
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
    read_results: [4]?Result = @splat(null),
    read_canceled: [4]bool = @splat(false),
    read_calls: usize = 0,
    write_results: [4]?Result = @splat(null),
    write_canceled: [4]bool = @splat(false),
    write_calls: usize = 0,
    shutdown_results: [2]?Result = @splat(null),
    shutdown_calls: usize = 0,
    close_calls: usize = 0,
    handle_valid_at_close: bool = true,

    fn on_read(req: *Stream.ReadRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.read_calls < self.read_results.len);
        self.read_results[self.read_calls] = req.result();
        self.read_canceled[self.read_calls] = req.is_canceled();
        self.read_calls += 1;
    }

    fn on_write(req: *Stream.WriteRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.write_calls < self.write_results.len);
        self.write_results[self.write_calls] = req.result();
        self.write_canceled[self.write_calls] = req.is_canceled();
        self.write_calls += 1;
    }

    fn on_shutdown(req: *Stream.ShutdownRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.shutdown_calls < self.shutdown_results.len);
        self.shutdown_results[self.shutdown_calls] = req.result();
        self.shutdown_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *StreamCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.handle_valid_at_close = self.stream.core.transport.handle.is_valid();
    }
};

fn init_adopted(
    stream: *Stream,
    ctx: *StreamCtx,
    loop: *Loop,
    handle: Handle,
    config: tempus.pipe.Config,
) !void {
    try stream.init_adopted_in_place(loop, io, handle, config, StreamCtx.on_close, ctx);
    try stream.start(true);
}

fn anonymous_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var ends = try tempus.pipe.create_pipe();
    defer ends.close();
    const read_fd = posix.Fd{ .value = @intCast(ends.read.raw()) };
    const write_fd = posix.Fd{ .value = @intCast(ends.write.raw()) };

    var reader: Stream = undefined;
    var writer: Stream = undefined;
    var rctx: StreamCtx = .{ .stream = &reader };
    var wctx: StreamCtx = .{ .stream = &writer };
    try init_adopted(&reader, &rctx, &loop, ends.read, .{});
    ends.read = .invalid;
    try init_adopted(&writer, &wctx, &loop, ends.write, .{});
    ends.write = .invalid;

    var read_req: Stream.ReadRequest = undefined;
    var write_req: Stream.WriteRequest = undefined;
    read_req.init_in_place(StreamCtx.on_read, &rctx);
    write_req.init_in_place(StreamCtx.on_write, &wctx);
    var buffer: [8]u8 = @splat(0);
    try reader.read(&read_req, &buffer);
    try writer.write(&write_req, "hello");

    try wait(&loop, StreamCtx, &wctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.write_calls >= 1;
        }
    }.ready);
    try wait(&loop, StreamCtx, &rctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.read_calls >= 1;
        }
    }.ready);
    try expect_progress(wctx.write_results[0].?, 5);
    try expect_progress(rctx.read_results[0].?, 5);
    try std.testing.expectEqualStrings("hello", buffer[0..5]);

    var read_req2: Stream.ReadRequest = undefined;
    read_req2.init_in_place(StreamCtx.on_read, &rctx);
    try reader.read(&read_req2, &buffer);
    try writer.close();
    try wait(&loop, StreamCtx, &wctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try wait(&loop, StreamCtx, &rctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.read_calls >= 2;
        }
    }.ready);
    const eof = try expect_failure(rctx.read_results[1].?, error.EndOfStream);
    try std.testing.expectEqual(tempus.OsDomain.none, eof.os.domain);
    try std.testing.expectEqual(@as(usize, 1), wctx.close_calls);
    try std.testing.expect(!wctx.handle_valid_at_close);
    try socket_pair.expect_fd_closed(write_fd);

    try reader.close();
    try wait(&loop, StreamCtx, &rctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), rctx.close_calls);
    try std.testing.expect(!rctx.handle_valid_at_close);
    try std.testing.expect(!reader.core.transport.handle.is_valid());
    try socket_pair.expect_fd_closed(read_fd);
    try std.testing.expect(!loop.alive());
}

test "Pipe: anonymous pipe read, write, EOF, adoption, and close drain" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try anonymous_scenario(false);
}

test "Pipe: forced epoll readiness performs anonymous pipe lifecycle" {
    if (comptime platform.is_linux) try anonymous_scenario(true);
}

fn half_close_rejected_scenario() !void {
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var ends = try tempus.pipe.create_pipe();
    defer ends.close();
    var reader: Stream = undefined;
    var writer: Stream = undefined;
    var rctx: StreamCtx = .{ .stream = &reader };
    var wctx: StreamCtx = .{ .stream = &writer };
    try init_adopted(&reader, &rctx, &loop, ends.read, .{});
    ends.read = .invalid;
    try init_adopted(&writer, &wctx, &loop, ends.write, .{});
    ends.write = .invalid;

    var shutdown_req: Stream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(StreamCtx.on_shutdown, &rctx);
    try std.testing.expectError(error.NotSupported, reader.shutdown(&shutdown_req));
    try std.testing.expectEqual(tempus.RequestState.idle, shutdown_req.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), rctx.shutdown_calls);

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(StreamCtx.on_read, &rctx);
    var buffer: [2]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, writer.read(&read_req, &buffer));
    var write_req: Stream.WriteRequest = undefined;
    write_req.init_in_place(StreamCtx.on_write, &wctx);
    try std.testing.expectError(error.InvalidArgument, reader.write(&write_req, "x"));

    try reader.close();
    try writer.close();
    try wait(&loop, StreamCtx, &rctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try wait(&loop, StreamCtx, &wctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(!loop.alive());
}

test "Pipe: anonymous ends reject half-close and wrong-direction operations explicitly" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try half_close_rejected_scenario();
}

fn unix_shutdown_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    const client_fd = posix.Fd{ .value = @intCast(pair.client.raw()) };
    const peer_fd = posix.Fd{ .value = @intCast(pair.peer.raw()) };

    var client: Stream = undefined;
    var peer: Stream = undefined;
    var cctx: StreamCtx = .{ .stream = &client };
    var pctx: StreamCtx = .{ .stream = &peer };
    try init_adopted(&client, &cctx, &loop, pair.client, .{});
    pair.client = .invalid;
    try init_adopted(&peer, &pctx, &loop, pair.peer, .{});
    pair.peer = .invalid;

    var peer_read: Stream.ReadRequest = undefined;
    peer_read.init_in_place(StreamCtx.on_read, &pctx);
    var peer_buf: [8]u8 = @splat(0);
    try peer.read(&peer_read, &peer_buf);
    var client_write: Stream.WriteRequest = undefined;
    client_write.init_in_place(StreamCtx.on_write, &cctx);
    try client.write(&client_write, "abc");
    try wait(&loop, StreamCtx, &pctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.read_calls >= 1;
        }
    }.ready);
    try wait(&loop, StreamCtx, &cctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.write_calls >= 1;
        }
    }.ready);
    try expect_progress(pctx.read_results[0].?, 3);
    try std.testing.expectEqualStrings("abc", peer_buf[0..3]);

    var peer_read2: Stream.ReadRequest = undefined;
    peer_read2.init_in_place(StreamCtx.on_read, &pctx);
    try peer.read(&peer_read2, &peer_buf);
    var shutdown_req: Stream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(StreamCtx.on_shutdown, &cctx);
    try client.shutdown(&shutdown_req);
    try wait(&loop, StreamCtx, &cctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.shutdown_calls >= 1;
        }
    }.ready);
    try expect_progress(cctx.shutdown_results[0].?, 0);
    try wait(&loop, StreamCtx, &pctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.read_calls >= 2;
        }
    }.ready);
    _ = try expect_failure(pctx.read_results[1].?, error.EndOfStream);

    var peer_write: Stream.WriteRequest = undefined;
    peer_write.init_in_place(StreamCtx.on_write, &pctx);
    try peer.write(&peer_write, "ok");
    var client_read: Stream.ReadRequest = undefined;
    client_read.init_in_place(StreamCtx.on_read, &cctx);
    var client_buf: [8]u8 = @splat(0);
    try client.read(&client_read, &client_buf);
    try wait(&loop, StreamCtx, &cctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.read_calls >= 1;
        }
    }.ready);
    try expect_progress(cctx.read_results[0].?, 2);
    try std.testing.expectEqualStrings("ok", client_buf[0..2]);

    try client.close();
    try peer.close();
    try wait(&loop, StreamCtx, &cctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try wait(&loop, StreamCtx, &pctx, struct {
        fn ready(ctx: *StreamCtx) bool {
            return ctx.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), cctx.close_calls);
    try std.testing.expectEqual(@as(usize, 1), pctx.close_calls);
    try socket_pair.expect_fd_closed(client_fd);
    try socket_pair.expect_fd_closed(peer_fd);
    try std.testing.expect(!loop.alive());
}

test "Pipe: Unix socket read, write, half-close shutdown, and close drain" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try unix_shutdown_scenario(false);
}

test "Pipe: forced epoll readiness performs Unix socket half-close lifecycle" {
    if (comptime platform.is_linux) try unix_shutdown_scenario(true);
}

fn queue_cancel_scenario() !void {
    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    const peer_fd = posix.Fd{ .value = @intCast(pair.peer.raw()) };

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var client: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &client };
    try init_adopted(&client, &ctx, &loop, pair.client, .{ .write_queue_max = 1 });
    pair.client = .invalid;

    var req1: Stream.WriteRequest = undefined;
    var req2: Stream.WriteRequest = undefined;
    req1.init_in_place(StreamCtx.on_write, &ctx);
    req2.init_in_place(StreamCtx.on_write, &ctx);
    try client.write(&req1, "x");
    try std.testing.expectError(error.QueueFull, client.write(&req2, "y"));
    try std.testing.expectEqual(tempus.RequestState.idle, req2.request.load_control_atomic().state);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try client.cancel(&req1.request),
    );
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 1;
        }
    }.ready);
    try std.testing.expect(ctx.write_canceled[0]);
    const canceled = try expect_failure(ctx.write_results[0].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled.os.domain);
    try std.testing.expectEqual(@as(u32, 0), canceled.os.value);
    try std.testing.expectEqual(@as(u64, 0), req1.progress().amount);
    try std.testing.expectEqual(@as(usize, 0), ctx.close_calls);

    try socket_pair.drain_peer(peer_fd);
    var req3: Stream.WriteRequest = undefined;
    req3.init_in_place(StreamCtx.on_write, &ctx);
    try client.write(&req3, "z");
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 2;
        }
    }.ready);
    try expect_progress(ctx.write_results[1].?, 1);

    try client.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Pipe: bounded write queue returns QueueFull and cancels without replay" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try queue_cancel_scenario();
}

fn close_drain_scenario() !void {
    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var ends = try tempus.pipe.create_pipe();
    defer ends.close();
    const read_fd = posix.Fd{ .value = @intCast(ends.read.raw()) };
    var reader: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &reader };
    try init_adopted(&reader, &ctx, &loop, ends.read, .{});
    ends.read = .invalid;

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(StreamCtx.on_read, &ctx);
    var buffer: [4]u8 = @splat(0);
    try reader.read(&read_req, &buffer);
    try reader.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.read_calls >= 1 and context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(ctx.read_canceled[0]);
    const canceled = try expect_failure(ctx.read_results[0].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled.os.domain);
    try std.testing.expect(!ctx.handle_valid_at_close);
    try socket_pair.expect_fd_closed(read_fd);
    try std.testing.expect(!loop.alive());
}

test "Pipe: close drains an active read once and closes the descriptor once" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try close_drain_scenario();
}

fn broken_write_scenario() !void {
    const epipe_raw: u32 = @intCast(@backingInt(std.posix.E.PIPE));

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);

    var pair = try tempus.pipe.create_unix_pair();
    defer pair.close();
    var client: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &client };
    try init_adopted(&client, &ctx, &loop, pair.client, .{});
    pair.client = .invalid;
    pair.peer.close();
    var req: Stream.WriteRequest = undefined;
    req.init_in_place(StreamCtx.on_write, &ctx);
    try client.write(&req, "x");
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 1;
        }
    }.ready);
    const failure = try expect_failure(ctx.write_results[0].?, error.BrokenPipe);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(epipe_raw, failure.os.value);
    try client.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);

    var ends = try tempus.pipe.create_pipe();
    defer ends.close();
    var writer: Stream = undefined;
    var wctx: StreamCtx = .{ .stream = &writer };
    try init_adopted(&writer, &wctx, &loop, ends.write, .{});
    ends.write = .invalid;
    ends.read.close();
    var pipe_req: Stream.WriteRequest = undefined;
    pipe_req.init_in_place(StreamCtx.on_write, &wctx);
    try writer.write(&pipe_req, "x");
    try wait(&loop, StreamCtx, &wctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 1;
        }
    }.ready);
    const pipe_failure = try expect_failure(wctx.write_results[0].?, error.BrokenPipe);
    try std.testing.expectEqual(tempus.OsDomain.posix, pipe_failure.os.domain);
    try std.testing.expectEqual(epipe_raw, pipe_failure.os.value);
    try writer.close();
    try wait(&loop, StreamCtx, &wctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(!loop.alive());
}

test "Pipe: broken writes report raw EPIPE without changing process SIGPIPE state" {
    if (comptime Loop == void) return error.SkipZigTest;
    if (comptime platform.is_posix) try broken_write_scenario();
}

fn adopt_raw_scenario() !void {
    var raw = try posix.Runtime.pipe_nonblocking();
    const read_fd = raw[0];
    var handle = try Handle.from_fd(raw[0], .anonymous_read);
    raw[0] = .invalid;
    defer handle.close();
    // Best-effort cleanup of the unused peer descriptor during test teardown.
    defer posix.Runtime.close_fd(raw[1]) catch {};
    try std.testing.expectEqual(Kind.anonymous_read, handle.kind);
    try std.testing.expect(handle.is_valid());
    try std.testing.expectEqual(read_fd.value, handle.fd.value);
    try std.testing.expect(!Kind.anonymous_read.writable());
    try std.testing.expect(!Kind.anonymous_read.supports_shutdown());
    try std.testing.expect(Kind.unix_socket.supports_shutdown());

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    var stream: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &stream };
    try stream.init_in_place(&loop, io, .{}, StreamCtx.on_close, &ctx);
    try stream.adopt(handle);
    handle = .invalid;
    try stream.start(true);
    try stream.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try socket_pair.expect_fd_closed(read_fd);
}

test "Pipe: adopted raw descriptor configures nonblocking and closes once" {
    if (comptime platform.is_posix and Loop != void) try adopt_raw_scenario();
}
