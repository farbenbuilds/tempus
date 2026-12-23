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

const is_kqueue_target = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const kqueue = if (is_kqueue_target) platform.kqueue else struct {};

const KqueueLoop = if (is_kqueue_target)
    tempus.LoopType(platform.kqueue.Backend, posix.MonotonicClock)
else
    void;

fn noop_kqueue_request(_: *Request) void {}

fn close_quiet(fd: posix.Fd) void {
    // Best-effort test cleanup: close failures must not mask the assertion under test.
    posix.Runtime.close_fd(fd) catch {};
}

fn unregister_quiet(backend: anytype, id: anytype) void {
    // Best-effort test cleanup: deinit asserts that no active registrations remain.
    backend.unregister_fd(id) catch {};
}

fn drain_backend_quiet(backend: anytype) void {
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
    defer close_quiet(p1[0]);
    defer close_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer close_quiet(p2[0]);
    defer close_quiet(p2[1]);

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
    defer close_quiet(pair[0]);
    defer close_quiet(pair[1]);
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
    defer close_quiet(pair[0]);
    defer close_quiet(pair[1]);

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
    defer close_quiet(pair[0]);
    defer close_quiet(pair[1]);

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
