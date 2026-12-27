const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const io_uring_state = platform.io_uring_state;

const io_uring = if (platform.is_linux) platform.io_uring else struct {};

const ecanceled: i32 = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED)));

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

fn nop_timeouts_and_wake() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    try std.testing.expect(!backend.has_user_work());
    try std.testing.expect(!backend.is_buffer_pinned(io_uring_state.OpId.invalid));
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const id = try backend.submit_nop(0xA1);
    try std.testing.expect(id.is_valid());
    const event = try poll_for_token(&backend, 0xA1, 100);
    try std.testing.expectEqual(@as(i32, 0), event.result_code);
    try std.testing.expect(!event.get_flags().canceled);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(2_000_000)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(1)).len);

    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    var wake_backend = try open_ring(gpa, .{});
    defer wake_backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try wake_backend.poll(0)).len);
    var gate: support.ManualGate = .{};
    gate.open();
    var gate_observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &wake_backend, &gate, &gate_observed });
    const woken = wake_backend.poll(null) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(gate_observed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), woken.len);
}

fn poll_add_and_pipe_ops() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const invalid_fd = posix.Fd.invalid;
    const stdin_fd = posix.Fd{ .value = 0 };
    try std.testing.expectError(error.InvalidArgument, backend.submit_poll_add(invalid_fd, .{ .readable = true }, 1));
    try std.testing.expectError(error.InvalidArgument, backend.submit_poll_add(stdin_fd, .{}, 1));
    try std.testing.expectError(error.InvalidArgument, backend.submit_close(invalid_fd, 1));

    const readiness = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(readiness[0]);
    defer support.close_fd_quiet(readiness[1]);
    _ = try backend.submit_poll_add(readiness[0], .{ .readable = true }, 0x101);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    _ = try posix.Runtime.write_nonblocking(readiness[1], "x");
    const ready_event = try poll_for_token(&backend, 0x101, 100);
    try std.testing.expect((ready_event.result_code & @as(i32, std.posix.POLL.IN)) != 0);
    try std.testing.expect(ready_event.get_interest().readable);
    try std.testing.expect(!ready_event.get_flags().canceled);

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const empty: [8]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, backend.submit_read(pair[0], empty[0..0], 0, 2));
    try std.testing.expectError(error.InvalidArgument, backend.submit_write(pair[1], &.{}, 0, 2));
    const write_id = try backend.submit_write(pair[1], "hello", 0, 0x102);
    try std.testing.expect(backend.is_buffer_pinned(write_id));
    const write_event = try poll_for_token(&backend, 0x102, 100);
    try std.testing.expectEqual(@as(i32, 5), write_event.result_code);
    try std.testing.expect(!backend.is_buffer_pinned(write_id));

    var buffer: [8]u8 = @splat(0);
    const read_id = try backend.submit_read(pair[0], &buffer, 0, 0x103);
    try std.testing.expect(backend.is_buffer_pinned(read_id));
    const read_event = try poll_for_token(&backend, 0x103, 100);
    try std.testing.expectEqual(@as(i32, 5), read_event.result_code);
    try std.testing.expectEqualStrings("hello", buffer[0..5]);
    try std.testing.expect(!backend.is_buffer_pinned(read_id));

    const close_pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(close_pair[1]);
    _ = try backend.submit_close(close_pair[0], 0x104);
    const close_event = try poll_for_token(&backend, 0x104, 100);
    try std.testing.expectEqual(@as(i32, 0), close_event.result_code);
}

fn cancel_races_and_backpressure() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    var buffer: [16]u8 = @splat(0);
    const read_id = try backend.submit_read(pair[0], &buffer, 0, 0x301);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expect(backend.is_buffer_pinned(read_id));
    try backend.cancel_oneshot(read_id);
    try std.testing.expect(backend.is_buffer_pinned(read_id));
    try std.testing.expectError(error.Busy, backend.cancel_oneshot(read_id));

    var events_count: usize = 0;
    var saw_canceled = false;
    var attempts: usize = 0;
    while (attempts < 200 and !saw_canceled) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            events_count += 1;
            if (event.token == 0x301) {
                try std.testing.expect(event.get_flags().canceled);
                try std.testing.expectEqual(ecanceled, event.result_code);
                saw_canceled = true;
            }
        }
    }
    try std.testing.expect(saw_canceled);
    try std.testing.expectEqual(@as(usize, 1), events_count);
    try std.testing.expect(!backend.is_buffer_pinned(read_id));
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const ready_pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(ready_pair[0]);
    defer support.close_fd_quiet(ready_pair[1]);
    _ = try posix.Runtime.write_nonblocking(ready_pair[1], "ok");
    var ready_buffer: [8]u8 = @splat(0);
    const target_id = try backend.submit_read(ready_pair[0], &ready_buffer, 0, 0x302);
    try backend.cancel_oneshot(target_id);
    var target: ?contract.ReadyEvent = null;
    attempts = 0;
    while (attempts < 200 and target == null) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token == 0x302) target = event;
        }
    }

    const target_event = target orelse return error.ExpectedTargetEvent;
    try std.testing.expectEqual(@as(i32, 2), target_event.result_code);
    try std.testing.expect(!target_event.get_flags().canceled);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    var limited = try open_ring(gpa, .{
        .sq_entries = 4,
        .cq_entries = 8,
        .cq_cancel_reserve = 2,
        .cq_batch_max = 4,
        .max_oneshot = 2,
        .max_multishot = 1,
        .max_provided_buffers = 2,
    });
    defer limited.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try limited.poll(0)).len);
    const qa = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(qa[0]);
    defer support.close_fd_quiet(qa[1]);
    const qb = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(qb[0]);
    defer support.close_fd_quiet(qb[1]);
    var ba: [4]u8 = @splat(0);
    var bb: [4]u8 = @splat(0);
    const op_a = try limited.submit_read(qa[0], &ba, 0, 0x401);
    const op_b = try limited.submit_read(qb[0], &bb, 0, 0x402);
    try std.testing.expectError(error.QueueFull, limited.submit_nop(0x403));
    try limited.cancel_oneshot(op_a);
    try std.testing.expectError(error.QueueFull, limited.cancel_oneshot(op_b));
    var got_a = false;
    attempts = 0;
    while (attempts < 200 and !got_a) : (attempts += 1) {
        for (try limited.poll(1_000_000)) |event| {
            if (event.token == 0x401) {
                try std.testing.expect(event.get_flags().canceled);
                got_a = true;
            }
        }
    }
    try std.testing.expect(got_a);
    try std.testing.expect(limited.is_buffer_pinned(op_b));
}

test "Platform io_uring: nop, timeouts, coalesced wake, and cross-thread wake" {
    if (comptime platform.is_linux) {
        try nop_timeouts_and_wake();
    }
}

test "Platform io_uring: poll_add and direct pipe SQE operations" {
    if (comptime platform.is_linux) {
        try poll_add_and_pipe_ops();
    }
}

test "Platform io_uring: cancel races, pinned buffers, and reserved CQ headroom" {
    if (comptime platform.is_linux) {
        try cancel_races_and_backpressure();
    }
}
