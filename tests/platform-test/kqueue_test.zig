const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");
const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const is_kqueue_os = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const is_kqueue_target = is_kqueue_os and @sizeOf(usize) >= 8;
const kqueue = if (is_kqueue_os) platform.kqueue else struct {};
const KqueueLoop = if (is_kqueue_target)
    tempus.LoopType(platform.kqueue.Backend, posix.MonotonicClock)
else
    void;
const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;
fn unregister_quiet(backend: *kqueue.KqueueBackend, id: contract.RegistrationId) void {
    // Best-effort test cleanup: deinit asserts that no active registrations remain.
    backend.unregister_fd(id) catch {};
}
fn drain_cancels_quiet(backend: *kqueue.KqueueBackend) void {
    // Best-effort test cleanup: deinit asserts that no deferred cancels remain.
    var attempts: usize = 0;
    while (backend.pending_cancel_count() > 0 and attempts < 64) : (attempts += 1) {
        _ = backend.poll(0) catch return;
    }
}
fn wake_worker(
    backend: *kqueue.KqueueBackend,
    gate: *support.ManualGate,
    gate_observed: *std.atomic.Value(bool),
) void {
    var budget = support.WaitBudget.init(16);
    const opened = budget.poll(gate);
    // Release store publishes the observation; the main thread acquires it after join.
    gate_observed.store(opened, .release);
    backend.wake();
}

fn backend_wake(context: ?*anyopaque) void {
    const backend: *kqueue.KqueueBackend = @ptrCast(@alignCast(context.?));
    backend.wake();
}

fn pipe_readiness_and_hangup() !void {
    const allocator = std.testing.allocator;
    var backend = try kqueue.KqueueBackend.init(allocator);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    var write_fd = pair[1];
    defer if (write_fd.is_valid()) support.close_fd_quiet(write_fd);

    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x11);
    defer unregister_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const written = try posix.Runtime.write_nonblocking(write_fd, "a");
    try std.testing.expectEqual(@as(usize, 1), written.progress);
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0x11), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    try std.testing.expect(!ready[0].get_flags().canceled);
    try std.testing.expectEqual(@as(i32, 0), ready[0].result_code);

    var buffer: [4]u8 = @splat(0);
    const read = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expectEqual(@as(usize, 1), read.progress);

    try posix.Runtime.close_fd(write_fd);
    write_fd = .invalid;
    const hangup = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), hangup.len);
    try std.testing.expect(hangup[0].get_interest().hangup);

    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn wake_readiness_ordering() !void {
    const allocator = std.testing.allocator;
    var backend = try kqueue.KqueueBackend.init(allocator);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x12);
    defer unregister_quiet(&backend, id);
    backend.wake();
    _ = try posix.Runtime.write_nonblocking(pair[1], "xy");
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0x12), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    var drain: [2]u8 = @splat(0);
    const drained = try posix.Runtime.read_nonblocking(pair[0], &drain);
    try std.testing.expectEqual(@as(usize, 2), drained.progress);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
}

fn drain_wake_events() !void {
    var backend = try kqueue.KqueueBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn cross_thread_wake() !void {
    var backend = try kqueue.KqueueBackend.init(std.testing.allocator);
    defer backend.deinit();
    var gate: support.ManualGate = .{};
    gate.open();
    var gate_observed = std.atomic.Value(bool).init(false);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, 2 * std.time.ns_per_s, &backend, backend_wake);
    defer watchdog.stop(io);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &backend, &gate, &gate_observed });
    const events = backend.poll(null) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(gate_observed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

fn poll_timeouts() !void {
    var backend = try kqueue.KqueueBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(2_000_000)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(1)).len);
}

fn rearm_and_update_interest() !void {
    const allocator = std.testing.allocator;
    var backend = try kqueue.KqueueBackend.init(allocator);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    const oneshot: contract.Interest = .{ .readable = true, .oneshot = true };
    const read_id = try backend.register_fd(pair[0], oneshot, 0x31);
    defer unregister_quiet(&backend, read_id);
    const written = try posix.Runtime.write_nonblocking(pair[1], "ab");
    try std.testing.expectEqual(@as(usize, 2), written.progress);

    const first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(first[0].get_interest().readable);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    try backend.update_fd(read_id, .{ .readable = true });
    const second = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(second[0].get_interest().readable);
    try std.testing.expectEqual(@as(usize, 1), (try backend.poll(0)).len);
    try backend.unregister_fd(read_id);

    const other = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(other[0]);
    defer support.close_fd_quiet(other[1]);
    const write_id = try backend.register_fd(other[1], .{ .writable = true }, 0x32);
    defer unregister_quiet(&backend, write_id);
    const writable = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), writable.len);
    try std.testing.expect(writable[0].get_interest().writable);
    try backend.update_fd(write_id, .{ .writable = true, .oneshot = true });
    const changed = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expect(changed[0].get_interest().writable);
    try std.testing.expectEqual(@as(u64, 0x32), changed[0].token);
    try backend.unregister_fd(write_id);
}

fn cancel_deferred_translation() !void {
    var backend = try kqueue.KqueueBackend.init(std.testing.allocator);
    defer backend.deinit();
    defer drain_cancels_quiet(&backend);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x41);
    defer unregister_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());

    try backend.cancel(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    try std.testing.expectError(error.InvalidArgument, backend.cancel(id));
    try std.testing.expectError(error.InvalidArgument, backend.unregister_fd(id));
    try std.testing.expectError(error.InvalidArgument, backend.update_fd(id, .{ .readable = true }));

    const events = try backend.poll(null);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u64, 0x41), events[0].token);
    const flags = events[0].get_flags();
    try std.testing.expect(flags.canceled);
    try std.testing.expect(!flags.more);
    const expected_code = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED)));
    try std.testing.expectEqual(expected_code, events[0].result_code);
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
}

fn submit_before_cancel_ordering() !void {
    var backend = try kqueue.KqueueBackend.init(std.testing.allocator);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x51);
    _ = try posix.Runtime.write_nonblocking(pair[1], "ready");
    try std.testing.expectError(error.Busy, backend.cancel(id));
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    const ready_first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready_first.len);
    try std.testing.expectEqual(@as(u64, 0x51), ready_first[0].token);
    try std.testing.expect(ready_first[0].get_interest().readable);
    try std.testing.expect(!ready_first[0].get_flags().canceled);
    try backend.unregister_fd(id);
    var drain_buf: [8]u8 = @splat(0);
    const drained = try posix.Runtime.read_nonblocking(pair[0], &drain_buf);
    try std.testing.expectEqual(@as(usize, 5), drained.progress);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const second = try backend.register_fd(pair[0], .{ .readable = true }, 0x52);
    defer unregister_quiet(&backend, second);
    try backend.cancel(second);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    const canceled = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    try std.testing.expectEqual(@as(u64, 0x52), canceled[0].token);
    try std.testing.expect(canceled[0].get_flags().canceled);
}

fn stale_generation_and_close() !void {
    const allocator = std.testing.allocator;
    var backend = try kqueue.KqueueBackend.init(allocator);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var read_fd = pair[0];
    defer if (read_fd.is_valid()) support.close_fd_quiet(read_fd);

    const first_id = try backend.register_fd(read_fd, .{ .readable = true }, 0x61);
    defer unregister_quiet(&backend, first_id);
    try backend.unregister_fd(first_id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());

    const second_id = try backend.register_fd(read_fd, .{ .readable = true }, 0x62);
    defer unregister_quiet(&backend, second_id);
    try std.testing.expect(!second_id.eql(first_id));
    try std.testing.expect(second_id.generation != first_id.generation);
    try std.testing.expectError(error.InvalidArgument, backend.update_fd(first_id, .{ .writable = true }));
    try std.testing.expectError(error.InvalidArgument, backend.unregister_fd(first_id));
    try std.testing.expectError(error.InvalidArgument, backend.cancel(first_id));

    try std.testing.expectError(
        error.InvalidArgument,
        backend.close_fd_after_unregister(second_id, posix.Fd.invalid),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        backend.close_fd_after_unregister(second_id, pair[1]),
    );
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());

    try backend.close_fd_after_unregister(second_id, read_fd);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.Os, posix.Runtime.read_nonblocking(read_fd, &buffer));
    read_fd = .invalid;
}

fn bounded_capacity_and_batch() !void {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgument, (kqueue.Config{ .max_registrations = 0 }).validate());
    try std.testing.expectError(error.InvalidArgument, (kqueue.Config{ .event_batch_max = 0 }).validate());
    try (kqueue.Config{}).validate();

    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);
    const p3 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p3[0]);
    defer support.close_fd_quiet(p3[1]);

    var limited = try kqueue.KqueueBackend.init_with_config(allocator, .{
        .max_registrations = 2,
        .event_batch_max = 1,
    });
    defer limited.deinit();
    try std.testing.expectError(error.InvalidArgument, limited.register_fd(posix.Fd.invalid, .{ .readable = true }, 0));
    try std.testing.expectError(error.InvalidArgument, limited.register_fd(p3[0], .{}, 0));
    const id1 = try limited.register_fd(p1[0], .{ .readable = true }, 0x71);
    defer unregister_quiet(&limited, id1);
    const id2 = try limited.register_fd(p2[0], .{ .readable = true }, 0x72);
    defer unregister_quiet(&limited, id2);
    try std.testing.expectError(error.QueueFull, limited.register_fd(p3[0], .{ .readable = true }, 0x73));
    try std.testing.expectEqual(@as(u32, 2), limited.active_count());

    _ = try posix.Runtime.write_nonblocking(p1[1], "a");
    _ = try posix.Runtime.write_nonblocking(p2[1], "b");
    const first = try limited.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    const first_token = first[0].token;
    const second = try limited.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(first_token != second[0].token);
    try limited.unregister_fd(id1);
    try limited.unregister_fd(id2);
    // Level-ready pipe data stays buffered for reuse unless drained before requeueing the descriptors.
    var drain_buf: [4]u8 = @splat(0);
    const drained_first = try posix.Runtime.read_nonblocking(p1[0], &drain_buf);
    try std.testing.expectEqual(@as(usize, 1), drained_first.progress);
    try std.testing.expectEqual(@as(u8, 'a'), drain_buf[0]);
    const drained_first_empty = try posix.Runtime.read_nonblocking(p1[0], &drain_buf);
    try std.testing.expect(drained_first_empty == .would_block);
    const drained_second = try posix.Runtime.read_nonblocking(p2[0], &drain_buf);
    try std.testing.expectEqual(@as(usize, 1), drained_second.progress);
    try std.testing.expectEqual(@as(u8, 'b'), drain_buf[0]);
    const drained_second_empty = try posix.Runtime.read_nonblocking(p2[0], &drain_buf);
    try std.testing.expect(drained_second_empty == .would_block);

    var queued = try kqueue.KqueueBackend.init_with_config(allocator, .{
        .max_registrations = 2,
        .event_batch_max = 1,
    });
    defer queued.deinit();
    defer drain_cancels_quiet(&queued);
    const qa = try queued.register_fd(p1[0], .{ .readable = true }, 0x74);
    defer unregister_quiet(&queued, qa);
    const qb = try queued.register_fd(p2[0], .{ .readable = true }, 0x75);
    defer unregister_quiet(&queued, qb);
    try queued.cancel(qa);
    try queued.cancel(qb);
    try std.testing.expectEqual(@as(u32, 2), queued.pending_cancel_count());
    try std.testing.expectError(error.QueueFull, queued.register_fd(p3[0], .{ .readable = true }, 0x76));
    const cancel_first = try queued.poll(null);
    try std.testing.expectEqual(@as(usize, 1), cancel_first.len);
    try std.testing.expectEqual(@as(u64, 0x74), cancel_first[0].token);
    try std.testing.expect(cancel_first[0].get_flags().canceled);
    const cancel_second = try queued.poll(null);
    try std.testing.expectEqual(@as(usize, 1), cancel_second.len);
    try std.testing.expectEqual(@as(u64, 0x75), cancel_second[0].token);
    try std.testing.expect(cancel_second[0].get_flags().canceled);
    const reused = try queued.register_fd(p3[0], .{ .readable = true }, 0x76);
    defer unregister_quiet(&queued, reused);
    try queued.unregister_fd(reused);
}

fn contract_validation() !void {
    contract.validate_full_backend(kqueue.KqueueBackend);
    var backend = try kqueue.KqueueBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(contract.BackendKind.kqueue, backend.active_kind());
}

fn loop_close_drain() !void {
    const Probe = struct {
        order: [8]u8 = @splat(0),
        order_len: usize = 0,
        release_calls: usize = 0,
        close_calls: usize = 0,
        request_calls: usize = 0,

        fn record(self: *@This(), code: u8) void {
            std.debug.assert(self.order_len < self.order.len);
            self.order[self.order_len] = code;
            self.order_len += 1;
        }

        fn release(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.release_calls += 1;
            self.record('R');
        }

        fn on_request(req: *Request) void {
            const self: *@This() = @ptrCast(@alignCast(req.userdata.?));
            self.request_calls += 1;
            self.record('Q');
        }

        fn close(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
            self.record('C');
        }
    };

    var probe: Probe = .{};
    var loop: KqueueLoop = undefined;
    const clock: posix.MonotonicClock = .{};
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, pair[0], .{ .readable = true });
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

fn flush_drains_ready_behind_batch_limit() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(std.testing.allocator, .{
        .max_registrations = 2,
        .event_batch_max = 1,
    });
    defer backend.deinit();
    const first_pipe = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(first_pipe[0]);
    defer support.close_fd_quiet(first_pipe[1]);
    const second_pipe = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(second_pipe[0]);
    defer support.close_fd_quiet(second_pipe[1]);

    const first_id = try backend.register_fd(first_pipe[0], .{ .readable = true }, 0x81);
    defer unregister_quiet(&backend, first_id);
    const second_id = try backend.register_fd(second_pipe[0], .{ .readable = true }, 0x82);
    defer unregister_quiet(&backend, second_id);
    _ = try posix.Runtime.write_nonblocking(first_pipe[1], "a");
    _ = try posix.Runtime.write_nonblocking(second_pipe[1], "b");

    try std.testing.expectError(error.Busy, backend.cancel(second_id));
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());

    const first_ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first_ready.len);
    const first_token = first_ready[0].token;
    const first_canceled = first_ready[0].get_flags().canceled;
    const first_result = first_ready[0].result_code;
    try std.testing.expect(first_ready[0].get_interest().readable);
    const second_ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second_ready.len);
    const second_token = second_ready[0].token;
    const second_canceled = second_ready[0].get_flags().canceled;
    const second_result = second_ready[0].result_code;
    try std.testing.expect(first_token != second_token);
    try std.testing.expect(first_token == 0x81 or first_token == 0x82);
    try std.testing.expect(second_token == 0x81 or second_token == 0x82);
    try std.testing.expect(!first_canceled and !second_canceled);
    try std.testing.expectEqual(@as(i32, 0), first_result);
    try std.testing.expectEqual(@as(i32, 0), second_result);
    try backend.unregister_fd(first_id);
    try backend.unregister_fd(second_id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn cancel_leaves_other_level_fd_pollable() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(std.testing.allocator, .{
        .max_registrations = 2,
        .event_batch_max = 1,
    });
    defer backend.deinit();
    defer drain_cancels_quiet(&backend);
    const first = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(first[0]);
    defer support.close_fd_quiet(first[1]);
    const second = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(second[0]);
    defer support.close_fd_quiet(second[1]);
    const first_id = try backend.register_fd(first[0], .{ .readable = true }, 0x83);
    defer unregister_quiet(&backend, first_id);
    const second_id = try backend.register_fd(second[0], .{ .readable = true }, 0x84);
    defer unregister_quiet(&backend, second_id);
    _ = try posix.Runtime.write_nonblocking(second[1], "r");
    const before = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqual(@as(u64, 0x84), before[0].token);
    try backend.cancel(first_id);
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    const canceled = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    try std.testing.expect(canceled[0].get_flags().canceled);
    for (0..3) |_| {
        const ready = try backend.poll(0);
        try std.testing.expectEqual(@as(usize, 1), ready.len);
        try std.testing.expectEqual(@as(u64, 0x84), ready[0].token);
    }
    try std.testing.expectEqual(kqueue.read_filter_bit, backend.slots[1].filters);
    try backend.unregister_fd(second_id);
}

test "Platform kqueue: pipe readiness and hangup after write end closes" {
    if (comptime is_kqueue_target) try pipe_readiness_and_hangup();
}
test "Platform kqueue: EVFILT_USER wake and pipe readiness ordering" {
    if (comptime is_kqueue_target) try wake_readiness_ordering();
}
test "Platform kqueue: wake coalesces and never emits a ready event" {
    if (comptime is_kqueue_target) try drain_wake_events();
}
test "Platform kqueue: cross-thread wake unblocks poll(null)" {
    if (comptime is_kqueue_target) try cross_thread_wake();
}
test "Platform kqueue: zero and finite timeouts return cleanly" {
    if (comptime is_kqueue_target) try poll_timeouts();
}
test "Platform kqueue: oneshot rearm and interest update change readiness" {
    if (comptime is_kqueue_target) try rearm_and_update_interest();
}
test "Platform kqueue: cancel defers a canceled ready event until poll" {
    if (comptime is_kqueue_target) try cancel_deferred_translation();
}
test "Platform kqueue: queued target is flushed and canceled before close" {
    if (comptime is_kqueue_target) try submit_before_cancel_ordering();
}
test "Platform kqueue: stale generations are rejected and close waits for unregister" {
    if (comptime is_kqueue_target) try stale_generation_and_close();
}
test "Platform kqueue: config bounds, event batch, and cancel queue stay bounded" {
    if (comptime is_kqueue_target) try bounded_capacity_and_batch();
}
test "Platform kqueue: flush drains ready targets behind a one-event batch limit" {
    if (comptime is_kqueue_target) try flush_drains_ready_behind_batch_limit();
}
test "Platform kqueue: full backend contract and loop close drain ordering" {
    if (comptime is_kqueue_target) {
        try contract_validation();
        try loop_close_drain();
    }
}
test "Platform kqueue: cancelling one token keeps other level pipes pollable" {
    if (comptime is_kqueue_target) try cancel_leaves_other_level_fd_pollable();
}
test "Platform kqueue: 32-bit targets return NotSupported instead of truncating generations" {
    if (comptime is_kqueue_os and @sizeOf(usize) < 8) {
        try std.testing.expectError(error.NotSupported, kqueue.KqueueBackend.init(gpa));
    }
}
test "Platform signatures: kqueue stream stubs take concrete types" {
    if (comptime is_kqueue_os) {
        comptime {
            const Backend = kqueue.Backend;
            const Driver = tempus.loop.stream_driver.Driver(Backend);
            const Socket = tempus.TcpSocket;
            const Slots = @TypeOf(@as(Driver, undefined).slots);
            const AcceptState = @TypeOf(@as(std.meta.Child(Slots), undefined).accept_state);
            const SendState = @TypeOf(@as(tempus.UdpSendRequest, undefined).datagram);
            const RecvState = @TypeOf(@as(tempus.UdpReceiveRequest, undefined).datagram);
            const Outcome = contract.DatagramSubmitOutcome;
            std.debug.assert(@TypeOf(Backend.stream_supports_direct) == fn (*const Backend) bool);
            std.debug.assert(@TypeOf(Backend.stream_submit_accept) ==
                fn (*Backend, *Socket, *AcceptState, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(Backend.stream_submit_connect) ==
                fn (*Backend, *Socket, *const anyopaque, u32, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(Backend.stream_submit_send) ==
                fn (*Backend, *Socket, []const u8, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(Backend.stream_submit_recv) ==
                fn (*Backend, *Socket, []u8, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(Backend.stream_submit_sendmsg) ==
                fn (*Backend, *Socket, *SendState, []const u8, u64) tempus.Error!void);
            std.debug.assert(@TypeOf(Backend.stream_submit_recvmsg) ==
                fn (*Backend, *Socket, *RecvState, []const u8, u64) tempus.Error!Outcome);
        }
    }
}
