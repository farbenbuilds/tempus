const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const io_uring_state = platform.io_uring_state;

const io_uring = if (platform.is_linux) platform.io_uring else struct {};

const ecanceled: i32 = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED)));

const io = std.testing.io;

const Handle = tempus.Handle;

const Request = tempus.Request;

const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;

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

const WakeOnSleep = struct {
    backend: *io_uring.IoUringBackend,
    gate: *platform.wake_gate.WakeGate,
    observed_sleep: std.atomic.Value(bool) = .init(false),

    fn run(self: *WakeOnSleep) void {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(5 * std.time.ns_per_s));
        // Bounded by the sleeping-gate deadline below.
        while (!self.gate.is_sleeping_for_test()) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return;
            support.yield_quiet();
        }
        self.observed_sleep.store(true, .release);
        self.backend.wake();
    }
};

fn consume_sleeping_wake(backend: *io_uring.IoUringBackend) !void {
    var waker: WakeOnSleep = .{ .backend = backend, .gate = &backend.wake_gate };
    const thread = try std.Thread.spawn(.{}, WakeOnSleep.run, .{&waker});
    const events = backend.poll(5 * std.time.ns_per_s) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(waker.observed_sleep.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
    try std.testing.expect(!backend.state.wake_armed);
}

fn cleanup_cancels_rearmed_wake_generation() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    const first_generation = backend.state.wake_generation;
    try consume_sleeping_wake(&backend);
    const second_generation = backend.state.wake_generation;
    try std.testing.expect(second_generation != first_generation);
    _ = try backend.poll(0);
    try std.testing.expect(backend.state.wake_armed);
    try consume_sleeping_wake(&backend);
    const third_generation = backend.state.wake_generation;
    try std.testing.expect(third_generation != second_generation);
    _ = try backend.poll(0);
    try std.testing.expect(backend.state.wake_armed);
    const per_sleep: u64 = switch (backend.wake_mode_for_test()) {
        .read_in_ring => 2,
        .poll_add_drain => 4,
    };
    try std.testing.expectEqual(per_sleep, backend.metrics().wake_syscalls);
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

const LoopWriteProbe = struct {
    loop: *LinuxLoop,
    handle: Handle = undefined,
    request: Request = undefined,
    request_calls: usize = 0,
    close_calls: usize = 0,
    progress: u64 = 0,
    failure: ?tempus.Failure = null,
    close_error: ?tempus.Error = null,

    fn on_request(req: *Request) void {
        const self: *LoopWriteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        switch (req.result) {
            .progress => |progress| self.progress = progress.amount,
            .failure => |failure| self.failure = failure,
        }
        if (self.request_calls == 1) {
            self.loop.close_handle(&self.handle) catch |err| {
                self.close_error = err;
            };
        }
    }

    fn on_close(h: *Handle) void {
        const self: *LoopWriteProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }

    fn done(self: *const LoopWriteProbe) bool {
        return self.request_calls == 1 and self.close_calls == 1;
    }
};

fn start_loop_write(
    probe: *LoopWriteProbe,
    loop: *LinuxLoop,
    fd: posix.Fd,
    buf: []const u8,
    offset: u64,
) !void {
    probe.* = .{ .loop = loop };
    probe.handle.init_in_place(.stream, LoopWriteProbe.on_close, probe);
    probe.request.init_in_place_on_handle(&probe.handle, LoopWriteProbe.on_request, probe);
    try loop.register_handle(&probe.handle, false);
    try loop.handle_activate(&probe.handle);
    try loop.submit_request(&probe.request);
    try loop.activate_request(&probe.request);
    try loop.submit_write(&probe.request, fd, buf, offset);
}

const FileOpProbe = struct {
    request: Request = undefined,
    calls: usize = 0,
    progress: u64 = 0,
    failure: ?tempus.Failure = null,

    fn on_request(req: *Request) void {
        const self: *FileOpProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        switch (req.result) {
            .progress => |progress| self.progress = progress.amount,
            .failure => |failure| self.failure = failure,
        }
    }

    fn done(self: *const FileOpProbe) bool {
        return self.calls == 1;
    }
};

fn loop_standalone_file_io() !void {
    const gpa = std.testing.allocator;
    var loop: LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_io_uring },
        .{},
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "standalone.bin", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "0123456789", 0);

    var write_probe: FileOpProbe = .{};
    write_probe.request.init_in_place(FileOpProbe.on_request, &write_probe);
    try std.testing.expect(write_probe.request.handle == null);
    try loop.submit_request(&write_probe.request);
    try loop.activate_request(&write_probe.request);
    try loop.submit_write(&write_probe.request, .{ .value = file.handle }, "abc", 4);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &write_probe,
        FileOpProbe.done,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), write_probe.calls);
    try std.testing.expect(write_probe.failure == null);
    try std.testing.expectEqual(@as(u64, 3), write_probe.progress);
    try std.testing.expect(!loop.alive());

    var read_buf: [10]u8 = @splat(0);
    var read_probe: FileOpProbe = .{};
    read_probe.request.init_in_place(FileOpProbe.on_request, &read_probe);
    try std.testing.expect(read_probe.request.handle == null);
    try loop.submit_request(&read_probe.request);
    try loop.activate_request(&read_probe.request);
    try loop.submit_read(&read_probe.request, .{ .value = file.handle }, &read_buf, 0);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &read_probe,
        FileOpProbe.done,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), read_probe.calls);
    try std.testing.expect(read_probe.failure == null);
    try std.testing.expectEqual(@as(u64, 10), read_probe.progress);
    try std.testing.expectEqualStrings("0123abc789", read_buf[0..]);
    try std.testing.expect(!loop.alive());
}

fn loop_regular_file_write() !void {
    const gpa = std.testing.allocator;
    var loop: LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_io_uring },
        .{},
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    try std.testing.expectEqual(contract.BackendKind.io_uring, loop.backend.active_kind());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "write.bin", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "0123456789", 0);

    var probe: LoopWriteProbe = undefined;
    try start_loop_write(&probe, &loop, .{ .value = file.handle }, "abc", 4);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &probe,
        LoopWriteProbe.done,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u64, 3), probe.progress);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.close_error == null);

    var contents: [10]u8 = @splat(0);
    const count = try file.readPositionalAll(io, &contents, 0);
    try std.testing.expectEqual(@as(usize, 10), count);
    try std.testing.expectEqualStrings("0123abc789", contents[0..]);

    var readonly = try tmp.dir.openFile(io, "write.bin", .{ .mode = .read_only });
    defer readonly.close(io);
    var failed: LoopWriteProbe = undefined;
    try start_loop_write(&failed, &loop, .{ .value = readonly.handle }, "x", 0);
    try support.wait_for(
        LinuxLoop,
        &loop,
        io,
        &failed,
        LoopWriteProbe.done,
        support.io_wait_timeout_ns,
    );
    const failure = failed.failure orelse return error.ExpectedWriteFailure;
    try std.testing.expectEqual(error.Os, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.BADF))),
        failure.os.value,
    );
    try std.testing.expectEqual(@as(usize, 1), failed.request_calls);
    try std.testing.expectEqual(@as(usize, 1), failed.close_calls);
    try std.testing.expectEqual(@as(u64, 0), failed.progress);
    try std.testing.expect(failed.close_error == null);

    var unchanged: [10]u8 = @splat(0);
    _ = try file.readPositionalAll(io, &unchanged, 0);
    try std.testing.expectEqualStrings("0123abc789", unchanged[0..]);
}

fn cancel_stream_token_skips_stale_matches() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const first = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(first[0]);
    defer support.close_fd_quiet(first[1]);
    const second = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(second[0]);
    defer support.close_fd_quiet(second[1]);
    var first_buf: [8]u8 = @splat(0);
    var second_buf: [8]u8 = @splat(0);
    _ = try backend.submit_read(first[0], &first_buf, 0, 0x901);
    _ = try backend.submit_read(second[0], &second_buf, 0, 0x901);
    try backend.cancel_stream_token(0x901);
    try backend.cancel_stream_token(0x901);
    try backend.cancel_stream_token(0x901);
    var canceled: usize = 0;
    var attempts: usize = 0;
    while (attempts < 200 and canceled < 2) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token != 0x901) continue;
            try std.testing.expect(event.get_flags().canceled);
            try std.testing.expectEqual(ecanceled, event.result_code);
            canceled += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), canceled);
    try std.testing.expect(!backend.has_user_work());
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

test "Platform io_uring: loop regular file write preserves offset bytes and raw errors" {
    if (comptime platform.is_linux) {
        try loop_regular_file_write();
    }
}

test "Platform io_uring: standalone regular file read and write use terminal CQEs" {
    if (comptime platform.is_linux) {
        try loop_standalone_file_io();
    }
}

test "Platform io_uring: cleanup cancels rearmed wake generation after consumed wakes" {
    if (comptime platform.is_linux) {
        try cleanup_cancels_rearmed_wake_generation();
    }
}

test "Platform io_uring: stream token cancel skips stale matches and stays idempotent" {
    if (comptime platform.is_linux) {
        try cancel_stream_token_skips_stale_matches();
    }
}
