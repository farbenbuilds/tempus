//! Linux epoll persistent shared-waiter direction delta and close ordering tests.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const LinuxStream = if (platform.is_linux) tempus.TcpStreamType(LinuxLoop) else void;

fn init_epoll_loop(loop: *LinuxLoop) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        .{
            .handle_capacity_max = 32,
            .completion_capacity_max = 64,
            .stream_op_capacity_max = 16,
            .poll_event_batch_max = 64,
            .completion_batch_max = 32,
            .close_batch_max = 16,
        },
    );
}

fn expect_epoll_ctl(
    backend: tempus.metrics.BackendCounters,
    register_calls: u64,
    update_calls: u64,
    finish_calls: u64,
    unregister_calls: u64,
) !void {
    try std.testing.expectEqual(register_calls, backend.register_calls);
    try std.testing.expectEqual(update_calls, backend.update_calls);
    try std.testing.expectEqual(@as(u64, 0), backend.cancel_calls);
    try std.testing.expectEqual(@as(u64, 0), backend.deferred_cancels);
    try std.testing.expectEqual(finish_calls, backend.finish_calls);
    try std.testing.expectEqual(unregister_calls, backend.unregister_calls);
    const epoll_ctl_calls = backend.register_calls + backend.update_calls +
        backend.cancel_calls + backend.finish_calls + backend.unregister_calls;
    try std.testing.expectEqual(
        epoll_ctl_calls,
        backend.syscalls - backend.poll_syscalls - backend.wake_syscalls,
    );
}

fn expect_progress(result: tempus.Result, expected: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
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

const SharedCtx = struct {
    loop: *LinuxLoop,
    stream: *LinuxStream,
    read_result: ?tempus.Result = null,
    write_result: ?tempus.Result = null,
    read_calls: usize = 0,
    write_calls: usize = 0,
    close_calls: usize = 0,
    active_zero_at_close: bool = false,
    socket_valid_at_close: bool = true,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    target_cancels: usize = 0,

    fn record(self: *SharedCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_read(req: *LinuxStream.ReadRequest) void {
        const self: *SharedCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
        self.read_result = req.result();
        self.record('r');
    }

    fn on_write(req: *LinuxStream.WriteRequest) void {
        const self: *SharedCtx = @ptrCast(@alignCast(req.userdata.?));
        self.write_calls += 1;
        self.write_result = req.result();
        self.record('w');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *SharedCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.socket_valid_at_close = self.stream.core.transport.socket.is_valid();
        self.record('c');
    }

    fn cancels_reached(self: *SharedCtx) bool {
        return self.read_calls + self.write_calls >= self.target_cancels;
    }

    fn closed(self: *SharedCtx) bool {
        return self.close_calls >= 1;
    }

    fn read_reached(self: *SharedCtx) bool {
        return self.read_calls >= 1;
    }
};

fn shared_waiter_direction_delta_and_reuse() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    var stream: LinuxStream = undefined;
    var ctx: SharedCtx = .{ .loop = &loop, .stream = &stream };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, SharedCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);

    var read_req: LinuxStream.ReadRequest = undefined;
    var write_req: LinuxStream.WriteRequest = undefined;
    var read_buf: [8]u8 = @splat(0);
    const write_buf = [_]u8{'x'};
    read_req.init_in_place(SharedCtx.on_read, &ctx);
    write_req.init_in_place(SharedCtx.on_write, &ctx);
    try stream.read(&read_req, &read_buf);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
    try stream.write(&write_req, &write_buf);
    try expect_epoll_ctl(loop.metrics().backend, 1, 1, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&read_req.request),
    );
    ctx.target_cancels = 1;
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        SharedCtx.cancels_reached,
        support.io_wait_timeout_ns,
    );
    try expect_canceled_without_code(ctx.read_result.?);
    try expect_epoll_ctl(loop.metrics().backend, 1, 2, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&write_req.request),
    );
    ctx.target_cancels = 2;
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        SharedCtx.cancels_reached,
        support.io_wait_timeout_ns,
    );
    try expect_canceled_without_code(ctx.write_result.?);
    // The persistent wait remains registered while idle with no waiters.
    try expect_epoll_ctl(loop.metrics().backend, 1, 2, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqualStrings("rw", ctx.order[0..ctx.order_len]);

    // A new read replaces the sticky write interest with one direction delta.
    read_req.init_in_place(SharedCtx.on_read, &ctx);
    ctx.read_calls = 0;
    ctx.read_result = null;
    try stream.read(&read_req, &read_buf);
    try expect_epoll_ctl(loop.metrics().backend, 1, 3, 0, 0);
    const sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "ok");
    try std.testing.expectEqual(@as(usize, 2), sent.progress);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        SharedCtx.read_reached,
        support.io_wait_timeout_ns,
    );
    try expect_progress(ctx.read_result.?, 2);

    try stream.close();
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        SharedCtx.closed,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try expect_epoll_ctl(loop.metrics().backend, 1, 3, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
}

fn shared_waiter_close_ordering() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open_backpressure();
    defer pair.close();
    try socket_pair.fill_client_send_buffer(pair.client.fd);
    var stream: LinuxStream = undefined;
    var ctx: SharedCtx = .{ .loop = &loop, .stream = &stream };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, SharedCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);

    var read_req: LinuxStream.ReadRequest = undefined;
    var write_req: LinuxStream.WriteRequest = undefined;
    var read_buf: [8]u8 = @splat(0);
    const write_buf = [_]u8{'x'};
    read_req.init_in_place(SharedCtx.on_read, &ctx);
    write_req.init_in_place(SharedCtx.on_write, &ctx);
    try stream.read(&read_req, &read_buf);
    try stream.write(&write_req, &write_buf);
    try expect_epoll_ctl(loop.metrics().backend, 1, 1, 0, 0);

    try stream.close();
    try std.testing.expectEqual(@as(usize, 0), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.write_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.close_calls);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        SharedCtx.closed,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.write_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try expect_canceled_without_code(ctx.read_result.?);
    try expect_canceled_without_code(ctx.write_result.?);
    try std.testing.expectEqualStrings("rwc", ctx.order[0..ctx.order_len]);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try expect_epoll_ctl(loop.metrics().backend, 1, 1, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

test "Platform epoll: shared waiter direction delta persists across cancel" {
    if (comptime platform.is_linux) try shared_waiter_direction_delta_and_reuse();
}

test "Platform epoll: close drains shared waiters before delete and close callback" {
    if (comptime platform.is_linux) try shared_waiter_close_ordering();
}
