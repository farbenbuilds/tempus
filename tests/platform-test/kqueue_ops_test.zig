const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;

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

fn noop_kqueue_request(_: *Request) void {}

fn unregister_quiet(backend: *kqueue.KqueueBackend, id: contract.RegistrationId) void {
    // Best-effort test cleanup: deinit asserts that no active registrations remain.
    backend.unregister_fd(id) catch {};
}

fn drain_backend_quiet(backend: *kqueue.KqueueBackend) void {
    // Best-effort test cleanup: deinit asserts that deferred events drained.
    var attempts: usize = 0;
    while (attempts < 64) : (attempts += 1) {
        const events = backend.poll(0) catch return;
        if (events.len == 0 and backend.pending_cancel_count() == 0) return;
    }
}

fn duplicate_tokens_rejected() !void {
    var backend = try kqueue.KqueueBackend.init(gpa);
    defer backend.deinit();
    defer drain_backend_quiet(&backend);
    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);

    const first = try backend.register_fd(p1[0], .{ .readable = true }, 0x91);
    defer unregister_quiet(&backend, first);
    try std.testing.expectError(
        error.AlreadyExists,
        backend.register_fd(p2[0], .{ .readable = true }, 0x91),
    );
    try backend.unregister_fd(first);

    const pending = try backend.register_fd(p1[0], .{ .readable = true }, 0x92);
    try backend.cancel(pending);
    try std.testing.expectError(
        error.AlreadyExists,
        backend.register_fd(p2[0], .{ .readable = true }, 0x92),
    );
    const canceled = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    const reused = try backend.register_fd(p2[0], .{ .readable = true }, 0x92);
    try backend.unregister_fd(reused);
}

fn transactional_update_rollback() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .test_fail_filter_bits = kqueue.write_filter_bit,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true, .oneshot = true }, 0x41);
    defer unregister_quiet(&backend, id);
    _ = try posix.Runtime.write_nonblocking(pair[1], "z");

    try std.testing.expectError(
        error.Os,
        backend.update_fd(id, .{ .readable = true, .writable = true }),
    );
    backend.config.test_fail_filter_bits = 0;
    const restored = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), restored.len);
    try std.testing.expect(restored[0].get_interest().readable);
    try std.testing.expect(!restored[0].get_interest().writable);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    try backend.update_fd(id, .{ .readable = true });
    const level = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), level.len);
    try std.testing.expect(level[0].get_interest().readable);
    try std.testing.expect(!level[0].get_interest().writable);
    try std.testing.expectEqual(@as(usize, 1), (try backend.poll(0)).len);
    try backend.unregister_fd(id);
}

const LoopCancelProbe = struct {
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    target_canceled: bool = false,
    target_os_domain: tempus.OsDomain = .none,
    target_os_value: u32 = 0,
    cancel_kind: ?tempus.Error = null,
    cancel_progress: ?u64 = null,

    fn record(self: *LoopCancelProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn target_callback(req: *Request) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| {
                self.target_canceled = failure.kind == error.Canceled;
                self.target_os_domain = failure.os.domain;
                self.target_os_value = failure.os.value;
            },
            .progress => self.target_canceled = false,
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .failure => |failure| self.cancel_kind = failure.kind,
            .progress => |progress| self.cancel_progress = progress.amount,
        }
    }

    fn release(h: *Handle) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn loop_cancel_target(ready_before_cancel: bool) !void {
    var loop: KqueueLoop = undefined;
    try loop.init_in_place(gpa, posix.MonotonicClock{}, .{});
    defer loop.deinit(gpa);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    var probe: LoopCancelProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, LoopCancelProbe.close, LoopCancelProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, LoopCancelProbe.target_callback, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, LoopCancelProbe.cancel_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.watch_fd(&target, pair[0], .{ .readable = true });
    if (ready_before_cancel) _ = try posix.Runtime.write_nonblocking(pair[1], "r");

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    if (ready_before_cancel) {
        try std.testing.expect(!probe.target_canceled);
        try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    } else {
        try std.testing.expect(probe.target_canceled);
        try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_os_domain);
        try std.testing.expectEqual(
            @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
            probe.target_os_value,
        );
        try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());
}

const LoopRetainProbe = struct {
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    target_canceled: bool = false,

    fn record(self: *LoopRetainProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn target_callback(req: *Request) void {
        const self: *LoopRetainProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| self.target_canceled = failure.kind == error.Canceled,
            .progress => self.target_canceled = false,
        }
    }

    fn release(h: *Handle) void {
        const self: *LoopRetainProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *LoopRetainProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn loop_retained_close_without_extra_poll() !void {
    var loop: KqueueLoop = undefined;
    try loop.init_in_place(gpa, posix.MonotonicClock{}, .{ .completion_capacity_max = 1 });
    defer loop.deinit(gpa);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    var probe: LoopRetainProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, LoopRetainProbe.close, LoopRetainProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, LoopRetainProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.watch_fd(&target, pair[0], .{ .readable = true });
    const written = try posix.Runtime.write_nonblocking(pair[1], "r");
    try std.testing.expectEqual(@as(usize, 1), written.progress);

    var dummy: Request = undefined;
    support.init_completing_request(&dummy, noop_kqueue_request, null);
    loop.pending_requests += 1;
    try loop.completions.push(io, &dummy);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(u32, 1), loop.deferred_len);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);

    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.flushed_len);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expect(!probe.target_canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(u32, 0), loop.deferred_len);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());
}

const SocketPair = struct {
    client: posix.Fd,
    peer: posix.Fd,

    fn close(self: *SocketPair) void {
        support.close_fd_quiet(self.client);
        support.close_fd_quiet(self.peer);
    }
};

fn open_connected_pair(backend: *kqueue.KqueueBackend) !SocketPair {
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 4);
    const address = try posix.Runtime.getsockname(listener);
    const listener_id = try backend.register_fd(listener, .{ .readable = true }, 0xF0);
    defer unregister_quiet(backend, listener_id);
    const client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    errdefer support.close_fd_quiet(client);
    _ = try posix.Runtime.connect_nonblocking(client, &address);
    var peer: ?posix.Fd = null;
    var attempts: usize = 0;
    while (attempts < 100 and peer == null) : (attempts += 1) {
        _ = try backend.poll(1_000_000);
        peer = posix.Runtime.accept_nonblocking(listener) catch |err| switch (err) {
            error.WouldBlock => null,
            else => return err,
        };
    }
    const accepted = peer orelse return error.ExpectedAcceptedSocket;
    return .{ .client = client, .peer = accepted };
}

fn expect_socket_read_write_ready(fd: posix.Fd) !void {
    // Poll both readiness states without consuming bytes so both filters are active when registered.
    var readable = [_]std.posix.pollfd{.{
        .fd = fd.raw(),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&readable, 1000));
    try std.testing.expect((readable[0].revents & std.posix.POLL.IN) != 0);
    var writable = [_]std.posix.pollfd{.{
        .fd = fd.raw(),
        .events = std.posix.POLL.OUT,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&writable, 1000));
    try std.testing.expect((writable[0].revents & std.posix.POLL.OUT) != 0);
}

fn cancel_merges_multi_filter_socket_pair() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 1,
        .event_batch_max = 1,
    });
    defer backend.deinit();
    var pair = try open_connected_pair(&backend);
    defer pair.close();
    const sent = try posix.Runtime.send_nonblocking(pair.peer, "hi");
    try std.testing.expectEqual(@as(usize, 2), sent.progress);
    try expect_socket_read_write_ready(pair.client);

    const id = try backend.register_fd(pair.client, .{ .readable = true, .writable = true }, 0xA1);
    defer unregister_quiet(&backend, id);
    try std.testing.expectError(error.Busy, backend.cancel(id));
    try std.testing.expectEqual(@as(u32, 1), backend.flushed_len);
    const events = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u64, 0xA1), events[0].token);
    try std.testing.expect(events[0].get_interest().readable);
    try std.testing.expect(events[0].get_interest().writable);
    try std.testing.expect(!events[0].get_flags().canceled);
    try std.testing.expectEqual(@as(i32, 0), events[0].result_code);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn register_failure_advances_generation_and_drops_stale_events() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 1,
        .event_batch_max = 4,
        .test_fail_filter_bits = kqueue.write_filter_bit,
        .test_fail_remove_bits = kqueue.read_filter_bit,
    });
    defer backend.deinit();
    const stale_pipe = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(stale_pipe[0]);
    defer support.close_fd_quiet(stale_pipe[1]);
    const fresh_pipe = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(fresh_pipe[0]);
    defer support.close_fd_quiet(fresh_pipe[1]);

    try std.testing.expectError(
        error.Os,
        backend.register_fd(stale_pipe[0], .{ .readable = true, .writable = true }, 0xB1),
    );
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    backend.config.test_fail_filter_bits = 0;
    backend.config.test_fail_remove_bits = 0;
    const id = try backend.register_fd(fresh_pipe[0], .{ .readable = true }, 0xB2);
    defer unregister_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 2), id.generation);

    _ = try posix.Runtime.write_nonblocking(stale_pipe[1], "s");
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    _ = try posix.Runtime.write_nonblocking(fresh_pipe[1], "f");
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0xB2), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn update_rollback_does_not_swallow_cleanup_failure() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 1,
        .test_fail_filter_bits = kqueue.write_filter_bit,
        .test_fail_remove_bits = kqueue.read_filter_bit,
        .test_fail_remove_after = 1,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const old_interest: contract.Interest = .{ .readable = true, .oneshot = true };
    const id = try backend.register_fd(pair[0], old_interest, 0xC1);
    defer unregister_quiet(&backend, id);

    try std.testing.expectError(
        error.Os,
        backend.update_fd(id, .{ .readable = true, .writable = true }),
    );
    try std.testing.expectEqual(kqueue.read_filter_bit, backend.slots[0].filters);
    try std.testing.expectEqual(@backingInt(old_interest), backend.slots[0].interest);
    backend.config.test_fail_filter_bits = 0;
    backend.config.test_fail_remove_bits = 0;
    _ = try posix.Runtime.write_nonblocking(pair[1], "u");
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expect(ready[0].get_interest().readable);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn flush_delete_failure_retains_event_and_state() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 2,
        .event_batch_max = 1,
        .test_fail_remove_bits = kqueue.read_filter_bit,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0xD1);
    defer unregister_quiet(&backend, id);
    _ = try posix.Runtime.write_nonblocking(pair[1], "e");

    try std.testing.expectError(error.Os, backend.cancel(id));
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 1), backend.flushed_len);
    try std.testing.expectEqual(kqueue.read_filter_bit, backend.slots[0].filters);
    backend.config.test_fail_remove_bits = 0;
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0xD1), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    try std.testing.expect(!ready[0].get_flags().canceled);
    try std.testing.expectEqual(@as(u32, 0), backend.flushed_len);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn cancel_reported_delete_failure_keeps_slot() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 1,
        .test_fail_remove_bits = kqueue.read_filter_bit,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0xD2);
    defer unregister_quiet(&backend, id);
    _ = try posix.Runtime.write_nonblocking(pair[1], "r");
    const first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);

    try std.testing.expectError(error.Os, backend.cancel(id));
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(kqueue.read_filter_bit, backend.slots[0].filters);
    backend.config.test_fail_remove_bits = 0;
    try std.testing.expectError(error.Busy, backend.cancel(id));
    try std.testing.expectEqual(@as(u32, 0), backend.slots[0].filters);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn poll_delete_failure_retains_event() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 1,
        .test_fail_remove_bits = kqueue.read_filter_bit,
    });
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true, .oneshot = true }, 0xD3);
    defer unregister_quiet(&backend, id);
    _ = try posix.Runtime.write_nonblocking(pair[1], "p");

    try std.testing.expectError(error.Os, backend.poll(0));
    try std.testing.expectEqual(@as(u32, 1), backend.flushed_len);
    try std.testing.expectEqual(kqueue.read_filter_bit, backend.slots[0].filters);
    backend.config.test_fail_remove_bits = 0;
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0xD3), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    try std.testing.expectEqual(@as(u32, 0), backend.flushed_len);
    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

test "Platform kqueue ops: duplicate tokens are rejected including pending cancels" {
    if (comptime is_kqueue_target) try duplicate_tokens_rejected();
}

test "Platform kqueue ops: transactional multi-filter update rolls back partial failure" {
    if (comptime is_kqueue_target) try transactional_update_rollback();
}

test "Platform kqueue ops: loop cancel preserves ready target and delivers both callbacks" {
    if (comptime is_kqueue_target) try loop_cancel_target(true);
}

test "Platform kqueue ops: loop cancel delivers canceled target and cancel callback before close" {
    if (comptime is_kqueue_target) try loop_cancel_target(false);
}

test "Platform kqueue ops: retained close drains without extra poll or duplicate flush" {
    if (comptime is_kqueue_target) try loop_retained_close_without_extra_poll();
}

test "Platform kqueue ops: cancellation merges socket read and write readiness across batches" {
    if (comptime is_kqueue_target) try cancel_merges_multi_filter_socket_pair();
}

test "Platform kqueue ops: failed register advances generation and rejects stale events" {
    if (comptime is_kqueue_target) try register_failure_advances_generation_and_drops_stale_events();
}

test "Platform kqueue ops: update rollback reports cleanup failure and stays usable" {
    if (comptime is_kqueue_target) try update_rollback_does_not_swallow_cleanup_failure();
}

test "Platform kqueue ops: flush deletion failure retains the ready event and filters" {
    if (comptime is_kqueue_target) try flush_delete_failure_retains_event_and_state();
}

test "Platform kqueue ops: reported cancel deletion failure keeps the slot" {
    if (comptime is_kqueue_target) try cancel_reported_delete_failure_keeps_slot();
}

test "Platform kqueue ops: poll deletion failure retains the oneshot event" {
    if (comptime is_kqueue_target) try poll_delete_failure_retains_event();
}

fn cancel_snapshots_unrelated_oneshot_once() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{ .event_batch_max = 1 });
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 2049), backend.raw_events.len);
    const ready_pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(ready_pair[0]);
    defer support.close_fd_quiet(ready_pair[1]);
    const idle_pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(idle_pair[0]);
    defer support.close_fd_quiet(idle_pair[1]);
    const oneshot_id = try backend.register_fd(ready_pair[0], .{ .readable = true, .oneshot = true }, 1);
    defer unregister_quiet(&backend, oneshot_id);
    _ = try posix.Runtime.write_nonblocking(ready_pair[1], "o");
    try backend.cancel(try backend.register_fd(idle_pair[0], .{ .readable = true }, 2));
    const canceled = try backend.poll(0);
    try std.testing.expect(canceled.len == 1 and canceled[0].token == 2 and canceled[0].get_flags().canceled);
    const ready = try backend.poll(0);
    try std.testing.expect(ready.len == 1 and ready[0].token == 1 and ready[0].get_interest().readable);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(u8, 0), backend.slots[0].filters);
}

test "Platform kqueue ops: cancel snapshot disarms unrelated oneshot once" {
    if (comptime is_kqueue_target) try cancel_snapshots_unrelated_oneshot_once();
}
