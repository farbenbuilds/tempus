const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;

const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;

fn noop_request(_: *Request) void {}

const CancelProbe = struct {
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    target_canceled: bool = false,
    target_domain: tempus.OsDomain = .none,
    target_os: u32 = 0,
    cancel_kind: ?tempus.Error = null,
    cancel_progress: ?u64 = null,

    fn record(self: *CancelProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn target_callback(req: *Request) void {
        const self: *CancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| {
                self.target_canceled = failure.kind == error.Canceled;
                self.target_domain = failure.os.domain;
                self.target_os = failure.os.value;
            },
            .progress => self.target_canceled = false,
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *CancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .failure => |failure| self.cancel_kind = failure.kind,
            .progress => |progress| self.cancel_progress = progress.amount,
        }
    }

    fn release(h: *Handle) void {
        const self: *CancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *CancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn init_epoll_loop(loop: *LinuxLoop, config: tempus.LoopConfig) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        config,
    );
}

fn epoll_loop_cancel_both_callbacks() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, .{ .completion_capacity_max = 8 });
    defer loop.deinit(gpa);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, CancelProbe.close, CancelProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, CancelProbe.target_callback, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.watch_fd(&target, pair[0], .{ .readable = true });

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
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        probe.target_os,
    );
    try std.testing.expect(probe.cancel_kind == null);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());
}

fn epoll_loop_cancel_already_ready_target_cancels() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, .{ .completion_capacity_max = 8 });
    defer loop.deinit(gpa);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, CancelProbe.close, CancelProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, CancelProbe.target_callback, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.watch_fd(&target, pair[0], .{ .readable = true });
    const written = try posix.Runtime.write_nonblocking(pair[1], "r");
    try std.testing.expectEqual(@as(usize, 1), written.progress);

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
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        probe.target_os,
    );
    try std.testing.expect(probe.cancel_kind == null);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());
}

const RetentionEntry = struct {
    owner: *RetentionProbe,
    id: u64,
};

const RetentionProbe = struct {
    entries: [2]RetentionEntry = undefined,
    order: [2]u64 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    close_calls: usize = 0,

    fn callback(req: *Request) void {
        const entry: *RetentionEntry = @ptrCast(@alignCast(req.userdata.?));
        entry.owner.order[entry.owner.order_len] = entry.id;
        entry.owner.order_len += 1;
        entry.owner.target_calls += 1;
    }

    fn close(h: *Handle) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn epoll_loop_retains_unprocessed_events() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 4,
    });
    defer loop.deinit(gpa);
    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, RetentionProbe.close, &probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);
    var r1: Request = undefined;
    var r2: Request = undefined;
    probe.entries[0] = .{ .owner = &probe, .id = 1 };
    probe.entries[1] = .{ .owner = &probe, .id = 2 };
    r1.init_in_place_on_handle(&h, RetentionProbe.callback, &probe.entries[0]);
    r2.init_in_place_on_handle(&h, RetentionProbe.callback, &probe.entries[1]);
    try loop.submit_request(&r1);
    try loop.activate_request(&r1);
    try loop.submit_request(&r2);
    try loop.activate_request(&r2);
    try loop.watch_fd(&r1, p1[0], .{ .readable = true });
    try loop.watch_fd(&r2, p2[0], .{ .readable = true });
    _ = try posix.Runtime.write_nonblocking(p1[1], "a");
    _ = try posix.Runtime.write_nonblocking(p2[1], "b");

    var dummy: Request = undefined;
    support.init_completing_request(&dummy, noop_request, &probe);
    loop.pending_requests += 1;
    try loop.completions.push(io, &dummy);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 1), probe.order[0]);
    try std.testing.expectEqual(@as(u64, 2), probe.order[1]);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Platform hardening live: epoll loop cancel delivers both callbacks and ECANCELED" {
    if (comptime platform.is_linux) try epoll_loop_cancel_both_callbacks();
}

test "Platform hardening live: epoll cancel discards already ready target readiness" {
    if (comptime platform.is_linux) try epoll_loop_cancel_already_ready_target_cancels();
}

test "Platform hardening live: epoll loop retains consumed events across QueueFull retry" {
    if (comptime platform.is_linux) try epoll_loop_retains_unprocessed_events();
}

fn epoll_loop_rejects_direct_write() !void {
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, .{});
    defer loop.deinit(gpa);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, CancelProbe.close, CancelProbe.release, &probe);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, CancelProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&req);
    try loop.activate_request(&req);

    const pending_before = loop.pending_requests;
    const sequence_before = req.hot.sequence;
    try std.testing.expectError(error.NotSupported, loop.submit_write(&req, .{ .value = 7 }, "abc", 4));
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(pending_before, loop.pending_requests);
    try std.testing.expectEqual(sequence_before, req.hot.sequence);
    try std.testing.expectEqual(tempus.RequestState.active, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.post_completion(io, &req, .{ .failure = .{ .kind = error.NotSupported } });
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Platform hardening live: epoll loop rejects direct write before acceptance" {
    if (comptime platform.is_linux) try epoll_loop_rejects_direct_write();
}
