const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeOpsBackend = support.FakeOpsBackend;

const OpsLoop = tempus.LoopType(FakeOpsBackend, *support.Clock);
const PlainLoop = tempus.LoopType(support.FakeBackend, *support.Clock);

fn noop_request(_: *Request) void {}

fn init_ops_loop(loop: *OpsLoop, clock: *support.Clock) !void {
    const backend = try FakeOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, .{});
}

const ReleaseCounter = struct {
    release_calls: usize = 0,
    close_calls: usize = 0,
    request_calls: usize = 0,
    canceled: bool = false,
    release_pending_cancels: u32 = 255,
    backend: ?*FakeOpsBackend = null,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *ReleaseCounter, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const ReleaseCounter) []const u8 {
        return self.order[0..self.order_len];
    }

    fn on_request(req: *Request) void {
        const self: *ReleaseCounter = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| self.canceled = failure.kind == error.Canceled,
            .progress => self.canceled = false,
        }
    }

    fn release(h: *Handle) void {
        const self: *ReleaseCounter = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
        if (self.backend) |backend| self.release_pending_cancels = backend.pending_cancel_count();
    }

    fn close(h: *Handle) void {
        const self: *ReleaseCounter = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

const ReentrantProbe = struct {
    loop: *PlainLoop,
    handle: *Handle,
    request_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    release_at_callback: usize = 99,
    close_at_callback: usize = 99,
    resubmit_outcome: ?tempus.Error = null,
    close_outcome: ?tempus.Error = null,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *ReentrantProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const ReentrantProbe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn on_request(req: *Request) void {
        const self: *ReentrantProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.record('Q');
        if (self.loop.submit_request(req)) |_| {} else |err| self.resubmit_outcome = err;
        if (self.loop.close_handle(self.handle)) |_| {} else |err| self.close_outcome = err;
        self.release_at_callback = self.release_calls;
        self.close_at_callback = self.close_calls;
    }

    fn release(h: *Handle) void {
        const self: *ReentrantProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *ReentrantProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

test "Close drain: op driver reserves, aborts, commits, and rejects duplicates and closing handles" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);

    loop.backend.fail_watch = true;
    try std.testing.expectError(error.QueueFull, loop.watch_fd(&req, 7, .{ .readable = true }));
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    loop.backend.fail_watch = false;
    try loop.watch_fd(&req, 7, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.backend.watch_calls);
    try std.testing.expectError(error.Busy, loop.watch_fd(&req, 7, .{ .readable = true }));
    try std.testing.expectEqual(@as(u32, 2), loop.backend.watch_calls);

    try loop.close_handle(&h);
    var req2: Request = undefined;
    req2.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try std.testing.expectError(error.Closing, loop.watch_fd(&req2, 8, .{ .readable = true }));
    try std.testing.expectError(error.Closing, loop.submit_request(&req2));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Close drain: pending cancel retry forces zero poll timeout" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, 3, .{ .readable = true });

    loop.backend.fail_cancel_queue_full = 1;
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try std.testing.expect(loop.ops.has_pending_cancels());
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);

    try loop.run(io);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.cancel_calls);
    try std.testing.expect(!loop.backend.saw_null_timeout);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Close drain: pending backend cancels defer phase-eight release" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{ .backend = &loop.backend };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, 5, .{ .readable = true });
    const token = loop.backend.last_token;

    loop.backend.cancel_sets_pending = true;
    loop.backend.auto_cancel_event = false;
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try loop.backend.push(.{ .token = token, .result_code = 3 });

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());

    loop.backend.release_cancel_on_poll = true;
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, null), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), probe.release_pending_cancels);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Close drain: process_ready preserves op slot when completion queue is full" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    const backend = try FakeOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, &clock, backend, .{ .completion_capacity_max = 2 });
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, 1, .{ .readable = true });
    const token = loop.backend.last_token;
    try loop.backend.push(.{ .token = token, .result_code = 9 });

    var dummy1: Request = undefined;
    var dummy2: Request = undefined;
    support.init_completing_request(&dummy1, noop_request, &probe);
    support.init_completing_request(&dummy2, noop_request, &probe);
    // Injected completions keep loop pending accounting aligned with delivery.
    loop.pending_requests += 2;
    try loop.completions.push(io, &dummy1);
    try loop.completions.push(io, &dummy2);
    try std.testing.expect(!loop.completions.has_capacity(io));

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.finish_calls);
    try std.testing.expectEqual(tempus.RequestState.active, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Close drain: process_ready preserves op slot on invalid request state" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, 2, .{ .readable = true });
    const token = loop.backend.last_token;
    try loop.backend.push(.{ .token = token, .result_code = 4 });

    req.store_control_atomic(.{});
    try std.testing.expectError(error.InvalidArgument, loop.run_now(io));
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);

    req.store_control_atomic(.{ .state = .active });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expect(!loop.alive());
}

test "Close drain: release callback required for adoption and immutable once registered" {
    var clock: support.Clock = .{};
    var loop: PlainLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var counter: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, ReleaseCounter.close, &counter);
    try std.testing.expectError(error.InvalidArgument, loop.register_handle(&h, true));
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expect(!loop.alive());

    try loop.register_handle(&h, false);
    try std.testing.expect(h.slot.is_valid());
    try std.testing.expectError(error.Busy, h.set_release_callback(ReleaseCounter.release));
    try std.testing.expect(h.release_callback == null);
    try loop.close_handle(&h);
    try loop.run_now(io);

    var h2: Handle = undefined;
    h2.init_in_place(.stream, ReleaseCounter.close, &counter);
    try loop.register_handle(&h2, false);
    try std.testing.expectError(error.InvalidArgument, loop.handle_adopt(&h2));
    try std.testing.expect(!loop.handle_hot[h2.slot.index].get_flags().adopted);
    try std.testing.expectError(error.Busy, h2.set_release_callback(null));
    try loop.close_handle(&h2);
    try loop.run_now(io);

    var h3: Handle = undefined;
    h3.init_in_place(.stream, ReleaseCounter.close, &counter);
    try h3.set_release_callback(ReleaseCounter.release);
    try loop.register_handle(&h3, false);
    try loop.handle_adopt(&h3);
    try std.testing.expect(loop.handle_hot[h3.slot.index].get_flags().adopted);
    try std.testing.expectError(error.Busy, h3.set_release_callback(null));
    try loop.close_handle(&h3);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), counter.release_calls);
    try std.testing.expectEqual(@as(usize, 3), counter.close_calls);
}

test "Close drain: closed handle loop entry points return InvalidArgument" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: ReleaseCounter = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReleaseCounter.close, ReleaseCounter.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);

    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReleaseCounter.on_request, &probe);
    try std.testing.expectError(error.InvalidArgument, loop.submit_request(&req));
    try std.testing.expectError(error.InvalidArgument, loop.close_handle(&h));
    try std.testing.expectError(error.InvalidArgument, loop.handle_adopt(&h));
    try std.testing.expectError(error.InvalidArgument, loop.handle_activate(&h));
    try std.testing.expectError(error.InvalidArgument, loop.watch_fd(&req, 0, .{ .readable = true }));
}

test "Close drain: callback reentrancy defers bound close and rejects resubmission" {
    var clock: support.Clock = .{};
    var loop: PlainLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, ReentrantProbe.close, ReentrantProbe.release, undefined);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, ReentrantProbe.on_request, undefined);
    var probe: ReentrantProbe = .{ .loop = &loop, .handle = &h };
    h.userdata = &probe;
    req.userdata = &probe;
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 1 } });

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.resubmit_outcome);
    try std.testing.expect(probe.close_outcome == null);
    try std.testing.expectEqual(@as(usize, 0), probe.release_at_callback);
    try std.testing.expectEqual(@as(usize, 0), probe.close_at_callback);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);
    try std.testing.expect(!loop.alive());
}

test "Linux backend: canceled flag takes precedence over nonnegative result" {
    if (comptime !platform.is_linux) return;
    const linux_backend = tempus.platform.linux.Backend;
    var backend = try linux_backend.init(gpa);
    defer backend.deinit();

    var canceled_event: tempus.ReadyEvent = .{ .token = 1, .result_code = 5 };
    canceled_event.set_flags(.{ .canceled = true });
    const canceled_result = backend.event_result(canceled_event);
    try std.testing.expectEqual(tempus.Error.Canceled, canceled_result.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, canceled_result.failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        canceled_result.failure.os.value,
    );

    const progress_event: tempus.ReadyEvent = .{ .token = 2, .result_code = 7 };
    const progress_result = backend.event_result(progress_event);
    try std.testing.expectEqual(@as(u64, 7), progress_result.progress.amount);
}
