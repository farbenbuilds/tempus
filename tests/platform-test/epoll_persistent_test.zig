//! Linux epoll persistent stream registration tests.
//!
//! These integration tests run the real forced-epoll loop over ephemeral
//! loopback sockets and assert deterministic epoll_ctl counts, deferred
//! cancellation, shared-waiter direction deltas, close ordering, fd reuse,
//! stale generation rejection, EAGAIN handling, and idle readiness behavior.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const epoll = if (platform.is_linux) platform.epoll else struct {};
const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const LinuxStream = if (platform.is_linux) tempus.TcpStreamType(LinuxLoop) else void;
const LinuxUdpSocket = if (platform.is_linux) tempus.UdpSocketType(LinuxLoop) else void;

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

fn active_wait_token(loop: *LinuxLoop) ?u64 {
    for (loop.stream_ops.waits) |wait| {
        if (wait.active) return wait.token;
    }
    return null;
}

const TcpReadCtx = struct {
    loop: *LinuxLoop,
    stream: *LinuxStream,
    read_results: [8]tempus.Result = @splat(.{ .progress = .{ .amount = 0 } }),
    read_calls: usize = 0,
    target_reads: usize = 0,
    close_calls: usize = 0,
    active_zero_at_close: bool = false,
    socket_valid_at_close: bool = true,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *TcpReadCtx, code: u8) void {
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_read(req: *LinuxStream.ReadRequest) void {
        const self: *TcpReadCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.read_calls < self.read_results.len);
        self.read_results[self.read_calls] = req.result();
        self.read_calls += 1;
        self.record('r');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *TcpReadCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.socket_valid_at_close = self.stream.core.transport.socket.is_valid();
        self.record('c');
    }

    fn reads_reached(self: *TcpReadCtx) bool {
        return self.read_calls >= self.target_reads;
    }

    fn closed(self: *TcpReadCtx) bool {
        return self.close_calls >= 1;
    }
};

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

fn wait_reads(loop: *LinuxLoop, ctx: *TcpReadCtx) !void {
    try support.wait_for(
        LinuxLoop,
        loop,
        io,
        ctx,
        TcpReadCtx.reads_reached,
        support.io_wait_timeout_ns,
    );
}

fn wait_close(loop: *LinuxLoop, ctx: *TcpReadCtx) !void {
    try support.wait_for(
        LinuxLoop,
        loop,
        io,
        ctx,
        TcpReadCtx.closed,
        support.io_wait_timeout_ns,
    );
}

fn persistent_tcp_round_trips() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open();
    defer pair.close();
    var stream: LinuxStream = undefined;
    var ctx: TcpReadCtx = .{ .loop = &loop, .stream = &stream };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, TcpReadCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);

    var req: LinuxStream.ReadRequest = undefined;
    var buf: [4]u8 = @splat(0);
    const rounds: usize = 4;
    var round: usize = 0;
    while (round < rounds) : (round += 1) {
        req.init_in_place(TcpReadCtx.on_read, &ctx);
        ctx.target_reads = round + 1;
        try stream.read(&req, &buf);
        try std.testing.expectEqual(round, ctx.read_calls);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
        try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
        const sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "abcd");
        try std.testing.expectEqual(@as(usize, 4), sent.progress);
        try wait_reads(&loop, &ctx);
        try expect_progress(ctx.read_results[round], 4);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
    }

    try stream.close();
    try wait_close(&loop, &ctx);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 1, 0);
}

const UdpCancelCtx = struct {
    loop: *LinuxLoop,
    socket: *LinuxUdpSocket,
    results: [8]tempus.Result = @splat(.{ .progress = .{ .amount = 0 } }),
    recv_calls: usize = 0,
    target_recvs: usize = 0,
    close_calls: usize = 0,
    active_zero_at_close: bool = false,
    socket_valid_at_close: bool = true,

    fn on_recv(req: *tempus.UdpReceiveRequest) void {
        const self: *UdpCancelCtx = @ptrCast(@alignCast(req.userdata.?));
        std.debug.assert(self.recv_calls < self.results.len);
        self.results[self.recv_calls] = req.result();
        self.recv_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *UdpCancelCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.socket_valid_at_close = self.socket.socket.is_valid();
    }

    fn recvs_reached(self: *UdpCancelCtx) bool {
        return self.recv_calls >= self.target_recvs;
    }

    fn closed(self: *UdpCancelCtx) bool {
        return self.close_calls >= 1;
    }
};

fn persistent_udp_deferred_cancellation() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);
    var socket: LinuxUdpSocket = undefined;
    var ctx: UdpCancelCtx = .{ .loop = &loop, .socket = &socket };
    try socket.init_in_place(&loop, io, .{}, UdpCancelCtx.on_close, &ctx);
    try socket.bind(tempus.UdpEndpoint.loopback(0));

    var req: tempus.UdpReceiveRequest = undefined;
    var buf: [8]u8 = @splat(0);
    const rounds: usize = 4;
    var round: usize = 0;
    while (round < rounds) : (round += 1) {
        req.init_in_place(UdpCancelCtx.on_recv, &ctx);
        ctx.target_recvs = round + 1;
        try socket.receive(&req, &buf);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
        try std.testing.expectEqual(
            tempus.RequestCancelOutcome.accepted,
            try socket.cancel(&req.request),
        );
        // Cancellation never invokes the request callback inline.
        try std.testing.expectEqual(round, ctx.recv_calls);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
        try support.wait_for(
            LinuxLoop,
            &loop,
            io,
            &ctx,
            UdpCancelCtx.recvs_reached,
            support.io_wait_timeout_ns,
        );
        try expect_canceled_without_code(ctx.results[round]);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
        try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
        try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    }

    try socket.close();
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &ctx,
        UdpCancelCtx.closed,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(!ctx.socket_valid_at_close);
    try std.testing.expect(ctx.active_zero_at_close);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 1, 0);
}

fn persistent_fd_reuse_and_stale_generation() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);

    var first_pair = try socket_pair.open();
    defer first_pair.close();
    var first_stream: LinuxStream = undefined;
    var first_ctx: TcpReadCtx = .{ .loop = &loop, .stream = &first_stream };
    try first_stream.init_adopted_in_place(
        &loop,
        io,
        first_pair.client,
        .{},
        TcpReadCtx.on_close,
        &first_ctx,
    );
    first_pair.client = .invalid;
    try first_stream.start(false);
    var first_req: LinuxStream.ReadRequest = undefined;
    var first_buf: [4]u8 = @splat(0);
    first_req.init_in_place(TcpReadCtx.on_read, &first_ctx);
    try first_stream.read(&first_req, &first_buf);
    const old_token = active_wait_token(&loop) orelse return error.ExpectedWait;
    const reused_raw = first_stream.core.transport.socket.fd;
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
    try first_stream.close();
    try wait_close(&loop, &first_ctx);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 1, 0);

    var second_pair = try socket_pair.open();
    defer second_pair.close();
    try std.testing.expect(second_pair.client.fd.value == reused_raw.value or
        second_pair.peer.fd.value == reused_raw.value);
    var second_stream: LinuxStream = undefined;
    var second_ctx: TcpReadCtx = .{ .loop = &loop, .stream = &second_stream };
    var adopted = second_pair.client;
    var peer = second_pair.peer;
    if (second_pair.client.fd.value != reused_raw.value) {
        adopted = second_pair.peer;
        peer = second_pair.client;
    }
    try second_stream.init_adopted_in_place(
        &loop,
        io,
        adopted,
        .{},
        TcpReadCtx.on_close,
        &second_ctx,
    );
    second_pair.client = .invalid;
    second_pair.peer = .invalid;
    try second_stream.start(false);
    var second_req: LinuxStream.ReadRequest = undefined;
    var second_buf: [4]u8 = @splat(0);
    second_req.init_in_place(TcpReadCtx.on_read, &second_ctx);
    try second_stream.read(&second_req, &second_buf);
    const new_token = active_wait_token(&loop) orelse return error.ExpectedWait;
    try std.testing.expect(new_token != old_token);
    try expect_epoll_ctl(loop.metrics().backend, 2, 0, 1, 0);

    // A stale-generation event for the old wait index is ignored by the driver.
    var stale: tempus.ReadyEvent = .{ .token = old_token, .result_code = 0 };
    stale.set_interest(.{ .readable = true });
    const stale_events = [1]tempus.ReadyEvent{stale};
    var processed: usize = 0;
    try loop.stream_ops.process_events(
        LinuxLoop,
        &loop,
        io,
        &stale_events,
        &processed,
    );
    try std.testing.expectEqual(@as(usize, 1), processed);
    try std.testing.expectEqual(@as(usize, 0), second_ctx.read_calls);

    const sent = try posix.Runtime.send_nonblocking(peer.fd, "data");
    try std.testing.expectEqual(@as(usize, 4), sent.progress);
    second_ctx.target_reads = 1;
    try wait_reads(&loop, &second_ctx);
    try expect_progress(second_ctx.read_results[0], 4);
    try second_stream.close();
    try wait_close(&loop, &second_ctx);
    try expect_epoll_ctl(loop.metrics().backend, 2, 0, 2, 0);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

fn persistent_eagain_and_idle_readiness() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop);
    defer loop.deinit(gpa);
    var pair = try socket_pair.open();
    defer pair.close();
    var stream: LinuxStream = undefined;
    var ctx: TcpReadCtx = .{ .loop = &loop, .stream = &stream };
    try stream.init_adopted_in_place(&loop, io, pair.client, .{}, TcpReadCtx.on_close, &ctx);
    pair.client = .invalid;
    try stream.start(false);

    var req: LinuxStream.ReadRequest = undefined;
    var buf: [4]u8 = @splat(0);
    req.init_in_place(TcpReadCtx.on_read, &ctx);
    ctx.target_reads = 1;
    try stream.read(&req, &buf);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
    const wait_token = active_wait_token(&loop) orelse return error.ExpectedWait;

    // Repeated readiness events whose syscall still returns EAGAIN keep the
    // persistent wait armed without rearming or finishing it.
    var event: tempus.ReadyEvent = .{ .token = wait_token, .result_code = 0 };
    event.set_interest(.{ .readable = true });
    const events = [1]tempus.ReadyEvent{event};
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var processed: usize = 0;
        try loop.stream_ops.process_events(LinuxLoop, &loop, io, &events, &processed);
        try std.testing.expectEqual(@as(usize, 1), processed);
        try std.testing.expectEqual(@as(usize, 0), ctx.read_calls);
        try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);
        try std.testing.expect(loop.stream_ops.waits[0].active);
    }

    const sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "live");
    try std.testing.expectEqual(@as(usize, 4), sent.progress);
    try wait_reads(&loop, &ctx);
    try expect_progress(ctx.read_results[0], 4);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);

    // With no active waiter the sticky readable interest is edge-triggered:
    // one idle readiness event is observed, then idle polls stay quiet.
    const idle_sent = try posix.Runtime.send_nonblocking(pair.peer.fd, "idle");
    try std.testing.expectEqual(@as(usize, 4), idle_sent.progress);
    const before_idle = loop.metrics().backend;
    var idle_round: usize = 0;
    while (idle_round < 4) : (idle_round += 1) {
        try loop.run_now(io);
    }
    const after_idle = loop.metrics().backend;
    const idle_delta = after_idle.delta(before_idle);
    try std.testing.expect(idle_delta.ready_events <= 1);
    try std.testing.expectEqual(@as(u64, 4), idle_delta.poll_syscalls);
    try std.testing.expectEqual(@as(usize, 1), ctx.read_calls);
    try expect_epoll_ctl(after_idle, 1, 0, 0, 0);

    // The next read consumes already-ready data synchronously without a wake.
    req.init_in_place(TcpReadCtx.on_read, &ctx);
    ctx.target_reads = 2;
    try stream.read(&req, &buf);
    try wait_reads(&loop, &ctx);
    try expect_progress(ctx.read_results[1], 4);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 0, 0);

    try stream.close();
    try wait_close(&loop, &ctx);
    try expect_epoll_ctl(loop.metrics().backend, 1, 0, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

test "Platform epoll: persistent TCP read round trips add once and delete on close" {
    if (comptime platform.is_linux) try persistent_tcp_round_trips();
}

test "Platform epoll: persistent UDP cancellation stays deferred and add-once" {
    if (comptime platform.is_linux) try persistent_udp_deferred_cancellation();
}

test "Platform epoll: persistent wait handles fd reuse and stale generations" {
    if (comptime platform.is_linux) try persistent_fd_reuse_and_stale_generation();
}

fn oneshot_rearm_mod_same_interest() !void {
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const oneshot: tempus.Interest = .{ .readable = true, .oneshot = true };
    const id = try backend.register_fd(pair[0], oneshot, 0x71);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    _ = try posix.Runtime.write_nonblocking(pair[1], "a");
    const first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    // A one-shot registration must rearm with MOD even for identical interest.
    try backend.update_fd(id, oneshot);
    const after_rearm = backend.metrics();
    try std.testing.expectEqual(@as(u64, 1), after_rearm.register_calls);
    try std.testing.expectEqual(@as(u64, 1), after_rearm.update_calls);
    const second = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(@as(u64, 0x71), second[0].token);
    try backend.unregister_fd(id);
}

fn persistent_edge_delta_skip_and_no_spin() !void {
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const readable: tempus.Interest = .{ .readable = true };
    const id = try backend.register_stream_fd(pair[0], readable, 0x81);
    try backend.update_fd(id, readable);
    try std.testing.expectEqual(@as(u64, 0), backend.metrics().update_calls);
    _ = try posix.Runtime.write_nonblocking(pair[1], "ab");
    const first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(first[0].get_interest().readable);
    // Edge-triggered readiness is not repeated while the data stays unread.
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var scratch: [2]u8 = @splat(0);
    _ = try posix.Runtime.read_nonblocking(pair[0], &scratch);
    _ = try posix.Runtime.write_nonblocking(pair[1], "cd");
    const second = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    const writable: tempus.Interest = .{ .writable = true };
    try backend.update_fd(id, writable);
    try backend.update_fd(id, writable);
    try std.testing.expectEqual(@as(u64, 1), backend.metrics().update_calls);
    try backend.finish_token_strict(0x81);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(u64, 1), backend.metrics().finish_calls);
    try std.testing.expectError(error.InvalidArgument, backend.update_fd(id, readable));
    try std.testing.expectError(error.InvalidArgument, backend.finish_token_strict(0x81));
}

test "Platform epoll: persistent wait handles EAGAIN and idle readiness without spin" {
    if (comptime platform.is_linux) try persistent_eagain_and_idle_readiness();
}

test "Platform epoll: oneshot rearm still issues MOD for identical interest" {
    if (comptime platform.is_linux) try oneshot_rearm_mod_same_interest();
}

test "Platform epoll: persistent edge update skips same mask and suppresses idle spins" {
    if (comptime platform.is_linux) try persistent_edge_delta_skip_and_no_spin();
}
