const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const io_uring = if (platform.is_linux) platform.io_uring else struct {};

const linux = if (platform.is_linux) platform.linux else struct {};

const LinuxLoop = if (platform.is_linux) tempus.LoopType(platform.linux.Backend, posix.MonotonicClock) else void;

fn baseline_caps() contract.RingCapabilities {
    return .{
        .poll_add = true,
        .timeout = true,
        .async_cancel = true,
        .accept = true,
        .connect = true,
        .send_recv = true,
        .read_write = true,
    };
}

fn open_ring(gpa: std.mem.Allocator, config: io_uring.Config) !io_uring.IoUringBackend {
    return io_uring.IoUringBackend.init_with_config(gpa, config) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
}

fn poll_for_token(
    backend: *io_uring.IoUringBackend,
    token: u64,
    attempts_max: usize,
) !contract.ReadyEvent {
    var attempts: usize = 0;
    while (attempts < attempts_max) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token == token) return event;
        }
    }
    return error.ExpectedReadyEvent;
}

fn wake_worker(
    backend: *io_uring.IoUringBackend,
    gate: *support.ManualGate,
    gate_observed: *std.atomic.Value(bool),
) void {
    var budget = support.WaitBudget.init(16);
    const opened = budget.poll(gate);
    gate_observed.store(opened, .release);
    backend.wake();
}

fn selection_matrix() !void {
    const gpa = std.testing.allocator;
    var forced_epoll = try linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer forced_epoll.deinit();
    try std.testing.expectEqual(contract.BackendKind.epoll, forced_epoll.active_kind());
    try std.testing.expect(forced_epoll.as_epoll() != null);
    try std.testing.expect(forced_epoll.as_io_uring() == null);

    var blocked_epoll = try linux.Backend.init_with_config(gpa, .{
        .preference = .force_epoll,
        .probe_override = .{ .status = .blocked },
    });
    defer blocked_epoll.deinit();
    try std.testing.expectEqual(contract.BackendKind.epoll, blocked_epoll.active_kind());

    const fallbacks = [_]contract.RingSetupStatus{ .unavailable, .blocked, .missing_baseline };
    for (fallbacks) |status| {
        var backend = try linux.Backend.init_with_config(gpa, .{
            .preference = .auto,
            .probe_override = .{ .status = status },
        });
        defer backend.deinit();
        try std.testing.expectEqual(contract.BackendKind.epoll, backend.active_kind());
        try std.testing.expect(backend.as_epoll() != null);
    }

    try std.testing.expectError(error.OutOfMemory, linux.Backend.init_with_config(gpa, .{
        .preference = .auto,
        .probe_override = .{ .status = .resource_exhausted },
    }));
    try std.testing.expectError(error.Os, linux.Backend.init_with_config(gpa, .{
        .preference = .auto,
        .probe_override = .{ .status = .unexpected },
    }));

    try std.testing.expectError(error.AccessDenied, linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{ .status = .blocked },
    }));
    try std.testing.expectError(error.NotSupported, linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{ .status = .unavailable },
    }));
    try std.testing.expectError(error.NotSupported, linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{ .status = .missing_baseline },
    }));
    try std.testing.expectError(error.OutOfMemory, linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{ .status = .resource_exhausted },
    }));
    try std.testing.expectError(error.Os, linux.Backend.init_with_config(gpa, .{
        .preference = .force_io_uring,
        .probe_override = .{ .status = .unexpected },
    }));

    var ring_supported = false;
    const forced_live = linux.Backend.init_with_config(gpa, .{ .preference = .force_io_uring });
    if (forced_live) |forced_const| {
        var forced = forced_const;
        defer forced.deinit();
        try std.testing.expectEqual(contract.BackendKind.io_uring, forced.active_kind());
        ring_supported = true;
    } else |err| switch (err) {
        error.AccessDenied, error.NotSupported => {},
        else => return err,
    }

    var auto_live = try linux.Backend.init(gpa);
    defer auto_live.deinit();
    if (ring_supported) {
        try std.testing.expectEqual(contract.BackendKind.io_uring, auto_live.active_kind());
    } else {
        try std.testing.expectEqual(contract.BackendKind.epoll, auto_live.active_kind());
    }

    const ready_override = linux.Backend.init_with_config(gpa, .{
        .preference = .auto,
        .probe_override = .{ .status = .ready, .capabilities = baseline_caps() },
    });
    if (ready_override) |selected_const| {
        var selected = selected_const;
        defer selected.deinit();
        try std.testing.expectEqual(contract.BackendKind.io_uring, selected.active_kind());
        try std.testing.expect(selected.as_io_uring() != null);
        try std.testing.expect(selected.capabilities().has_baseline());
    } else |err| switch (err) {
        error.AccessDenied, error.NotSupported => try std.testing.expect(!ring_supported),
        else => return err,
    }
}

fn config_validation() !void {
    try (io_uring.Config{}).validate();
    try (io_uring.Config{ .sq_entries = 32768, .cq_entries = 32768 }).validate();
    try (io_uring.Config{ .cq_entries = 97 }).validate();
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .cq_entries = 96 }).validate());
    const boundary: io_uring.Config = .{
        .sq_entries = 4,
        .cq_entries = 11,
        .cq_cancel_reserve = 2,
        .cq_batch_max = 4,
        .max_oneshot = 4,
        .max_multishot = 4,
        .max_provided_buffers = 1,
    };
    try boundary.validate();
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{
        .sq_entries = 4,
        .cq_entries = 10,
        .cq_cancel_reserve = 2,
        .cq_batch_max = 4,
        .max_oneshot = 4,
        .max_multishot = 4,
        .max_provided_buffers = 1,
    }).validate());
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .sq_entries = 0 }).validate());
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .sq_entries = 3 }).validate());
    try std.testing.expectError(
        error.InvalidArgument,
        (io_uring.Config{ .sq_entries = 32768, .cq_entries = 16384 }).validate(),
    );
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .cq_batch_max = 0 }).validate());
    try std.testing.expectError(
        error.InvalidArgument,
        (io_uring.Config{ .cq_entries = 16, .cq_batch_max = 32 }).validate(),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        (io_uring.Config{ .cq_entries = 16, .cq_cancel_reserve = 16 }).validate(),
    );
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .max_oneshot = 0 }).validate());
    try std.testing.expectError(error.InvalidArgument, (io_uring.Config{ .max_multishot = 0 }).validate());
    try std.testing.expectError(
        error.InvalidArgument,
        (io_uring.Config{ .max_provided_buffers = 0 }).validate(),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        io_uring.IoUringBackend.init_with_config(std.testing.allocator, .{ .sq_entries = 3 }),
    );
}

fn collect_two(
    backend: *io_uring.IoUringBackend,
    token_a: u64,
    token_b: u64,
) ![2]contract.ReadyEvent {
    var found: [2]?contract.ReadyEvent = .{ null, null };
    var attempts: usize = 0;
    while (attempts < 200 and (found[0] == null or found[1] == null)) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token == token_a) found[0] = event;
            if (event.token == token_b) found[1] = event;
        }
    }
    return .{ found[0] orelse return error.ExpectedAcceptEvent, found[1] orelse return error.ExpectedConnectEvent };
}

fn tcp_direct_ops() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 8);
    const bound = try posix.Runtime.getsockname(listener);
    const flags = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;

    _ = try backend.submit_accept(listener, null, null, flags, 0x201);
    const first_client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(first_client);
    _ = try posix.Runtime.connect_nonblocking(first_client, &bound);
    const accept_event = try poll_for_token(&backend, 0x201, 200);
    try std.testing.expect(accept_event.result_code >= 0);
    const first_peer = posix.Fd{ .value = accept_event.result_code };
    defer support.close_fd_quiet(first_peer);

    _ = try backend.submit_accept(listener, null, null, flags, 0x202);
    const second_client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(second_client);
    const addr: *const std.posix.sockaddr = @ptrCast(&bound);
    const addrlen: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
    _ = try backend.submit_connect(second_client, addr, addrlen, 0x203);
    const pair_events = try collect_two(&backend, 0x202, 0x203);
    try std.testing.expect(pair_events[0].result_code >= 0);
    try std.testing.expectEqual(@as(i32, 0), pair_events[1].result_code);
    const second_peer = posix.Fd{ .value = pair_events[0].result_code };
    var second_peer_open = true;
    defer if (second_peer_open) support.close_fd_quiet(second_peer);

    try std.testing.expectError(
        error.InvalidArgument,
        backend.submit_send(second_client, &.{}, 0, 0x204),
    );
    _ = try backend.submit_send(second_client, "ping", 0, 0x204);
    const send_event = try poll_for_token(&backend, 0x204, 200);
    try std.testing.expectEqual(@as(i32, 4), send_event.result_code);
    var buffer: [8]u8 = @splat(0);
    _ = try backend.submit_recv(second_peer, &buffer, 0, 0x205);
    const recv_event = try poll_for_token(&backend, 0x205, 200);
    try std.testing.expectEqual(@as(i32, 4), recv_event.result_code);
    try std.testing.expectEqualStrings("ping", buffer[0..4]);

    second_peer_open = false;
    _ = try backend.submit_close(second_peer, 0x206);
    const close_event = try poll_for_token(&backend, 0x206, 200);
    try std.testing.expectEqual(@as(i32, 0), close_event.result_code);
}

fn fill_sq_with_reads(
    backend: *io_uring.IoUringBackend,
    pipe_read: posix.Fd,
    buffers: *[64][4]u8,
    token_base: u64,
) !usize {
    var count: usize = 0;
    while (count < buffers.len) : (count += 1) {
        _ = backend.submit_read(pipe_read, &buffers[count], 0, token_base + count) catch |err| switch (err) {
            error.QueueFull => return count,
            else => return err,
        };
    }
    return count;
}

fn full_sq_deinit_cancels_cleanly() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var buffers: [64][4]u8 = @splat(@as([4]u8, .{ 0, 0, 0, 0 }));
    const staged = try fill_sq_with_reads(&backend, pair[0], &buffers, 0x500);
    try std.testing.expectEqual(@as(usize, 64), staged);
    backend.deinit();
}

fn full_sq_finite_timeout_stays_nonblocking() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var buffers: [64][4]u8 = @splat(@as([4]u8, .{ 0, 0, 0, 0 }));
    const staged = try fill_sq_with_reads(&backend, pair[0], &buffers, 0x600);
    try std.testing.expectEqual(@as(usize, 64), staged);
    const events = try backend.poll(1_000_000);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

fn wake_not_starved_by_cancels_or_full_sq() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{
        .sq_entries = 4,
        .cq_entries = 8,
        .cq_cancel_reserve = 2,
        .cq_batch_max = 4,
        .max_oneshot = 4,
        .max_multishot = 1,
        .max_provided_buffers = 2,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var b0: [4]u8 = @splat(0);
    var b1: [4]u8 = @splat(0);
    var b2: [4]u8 = @splat(0);
    const op_a = try backend.submit_read(pair[0], &b0, 0, 0x601);
    const op_b = try backend.submit_read(pair[0], &b1, 0, 0x602);
    _ = try backend.submit_read(pair[0], &b2, 0, 0x603);
    try backend.cancel_oneshot(op_a);
    try std.testing.expectError(error.QueueFull, backend.cancel_oneshot(op_b));
    var gate: support.ManualGate = .{};
    gate.open();
    var gate_observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &backend, &gate, &gate_observed });
    const events = backend.poll(null) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(gate_observed.load(.acquire));
    try std.testing.expect(events.len <= 1);
    if (events.len == 1) {
        try std.testing.expectEqual(@as(u64, 0x601), events[0].token);
        try std.testing.expect(events[0].get_flags().canceled);
    }
}

fn loop_integration() !void {
    const gpa = std.testing.allocator;
    var forced = linux.Backend.init_with_config(gpa, .{ .preference = .force_io_uring }) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer forced.deinit();
    try std.testing.expectEqual(contract.BackendKind.io_uring, forced.active_kind());

    var loop: LinuxLoop = undefined;
    try loop.init_in_place(gpa, posix.MonotonicClock{}, .{});
    defer loop.deinit(gpa);
    try std.testing.expectEqual(contract.BackendKind.io_uring, loop.backend.active_kind());
    try std.testing.expect(loop.now() > 0);
    try loop.run_now(std.testing.io);
}

test "Platform io_uring: selection matrix, fallback, and forced preference" {
    if (comptime platform.is_linux) {
        try selection_matrix();
    }
}

test "Platform io_uring: config bounds and live init validation" {
    if (comptime platform.is_linux) {
        try config_validation();
    }
}

test "Platform io_uring: direct loopback TCP accept, connect, send, recv, close" {
    if (comptime platform.is_linux) {
        try tcp_direct_ops();
    }
}

test "Platform io_uring: loop type integration selects io_uring on supported host" {
    if (comptime platform.is_linux) {
        try loop_integration();
    }
}

test "Platform io_uring: full SQ deinit cancels long-lived reads without hanging" {
    if (comptime platform.is_linux) {
        try full_sq_deinit_cancels_cleanly();
    }
}

test "Platform io_uring: finite timeout with full SQ returns without blocking" {
    if (comptime platform.is_linux) {
        try full_sq_finite_timeout_stays_nonblocking();
    }
}

test "Platform io_uring: wake is not starved by saturated controls or full SQ" {
    if (comptime platform.is_linux) {
        try wake_not_starved_by_cancels_or_full_sq();
    }
}

test "Platform signatures: linux stream datagram hooks take concrete types" {
    if (comptime platform.is_linux) {
        comptime {
            const SendState = @TypeOf(@as(tempus.UdpSendRequest, undefined).datagram);
            const RecvState = @TypeOf(@as(tempus.UdpReceiveRequest, undefined).datagram);
            const Outcome = contract.DatagramSubmitOutcome;
            std.debug.assert(@TypeOf(linux.Backend.stream_submit_sendmsg) ==
                fn (*linux.Backend, *tempus.TcpSocket, *SendState, []const u8, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(linux.Backend.stream_submit_recvmsg) ==
                fn (*linux.Backend, *tempus.TcpSocket, *RecvState, []const u8, u64) tempus.Error!Outcome);
        }
    }
}
