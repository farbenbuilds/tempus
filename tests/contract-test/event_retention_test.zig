const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const FakeOpsBackend = support.FakeOpsBackend;
const OpsLoop = tempus.LoopType(FakeOpsBackend, *support.Clock);
const io = std.testing.io;
const gpa = std.testing.allocator;

const Entry = struct {
    probe: *RetentionProbe,
    id: u64,
};

const RetentionProbe = struct {
    entries: [2]Entry = undefined,
    ids: [4]u64 = @splat(0),
    ids_len: usize = 0,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    dummy_calls: usize = 0,
    target_canceled: bool = false,
    target_amount: u64 = 0,
    target_os_domain: tempus.OsDomain = .none,
    target_os_value: u32 = 0,
    cancel_kind: ?tempus.Error = null,
    cancel_progress: ?u64 = null,

    fn record(self: *RetentionProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_request(req: *Request) void {
        const entry: *Entry = @ptrCast(@alignCast(req.userdata.?));
        const self = entry.probe;
        self.target_calls += 1;
        self.ids[self.ids_len] = entry.id;
        self.ids_len += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| {
                self.target_canceled = failure.kind == error.Canceled;
                self.target_os_domain = failure.os.domain;
                self.target_os_value = failure.os.value;
            },
            .progress => |progress| {
                self.target_canceled = false;
                self.target_amount = progress.amount;
            },
        }
    }

    fn on_cancel(req: *Request) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .failure => |failure| self.cancel_kind = failure.kind,
            .progress => |progress| self.cancel_progress = progress.amount,
        }
    }

    fn on_dummy(req: *Request) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(req.userdata.?));
        self.dummy_calls += 1;
    }

    fn release(h: *Handle) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn init_loop(loop: *OpsLoop, clock: *support.Clock, config: tempus.LoopConfig) !void {
    const backend = try FakeOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, config);
}

fn queue_dummy(loop: *OpsLoop, dummy: *Request, probe: *RetentionProbe) !void {
    support.init_completing_request(dummy, RetentionProbe.on_dummy, probe);
    // The dummy has no handle; keep loop pending accounting aligned with its delivery.
    loop.pending_requests += 1;
    try loop.completions.push(io, dummy);
}

fn init_target(
    loop: *OpsLoop,
    handle: *Handle,
    req: *Request,
    entry: *Entry,
    probe: *RetentionProbe,
    id: u64,
    fd: u32,
) !u64 {
    entry.* = .{ .probe = probe, .id = id };
    req.init_in_place_on_handle(handle, RetentionProbe.on_request, entry);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.watch_fd(req, fd, .{ .readable = true });
    return loop.backend.last_token;
}

test "Event retention: consumed batch retries with normal run_now without extra poll" {
    var clock: support.Clock = .{};
    const backend = try FakeOpsBackend.init(gpa);
    var live_backend = backend;
    live_backend.consume_on_poll = true;
    var loop: OpsLoop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, live_backend, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 4,
    });
    defer loop.deinit(gpa);

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, RetentionProbe.close, RetentionProbe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var requests: [2]Request = undefined;
    for (&requests, &probe.entries, 0..) |*req, *entry, index| {
        const token = try init_target(&loop, &h, req, entry, &probe, index + 11, @intCast(index + 1));
        try loop.backend.push(.{ .token = token, .result_code = @intCast(index + 1) });
    }
    var dummy: Request = undefined;
    try queue_dummy(&loop, &dummy, &probe);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.dummy_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.deferred_len);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.dummy_calls);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 11), probe.ids[0]);
    try std.testing.expectEqual(@as(u64, 12), probe.ids[1]);
    try std.testing.expectEqual(@as(usize, 0), loop.deferred_len);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.backend.finish_calls);

    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Event retention: single ready event drains after completions without extra poll" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_loop(&loop, &clock, .{
        .completion_capacity_max = 1,
        .completion_batch_max = 1,
    });
    defer loop.deinit(gpa);

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, RetentionProbe.close, RetentionProbe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var target: Request = undefined;
    const token = try init_target(&loop, &h, &target, &probe.entries[0], &probe, 21, 1);
    try loop.backend.push(.{ .token = token, .result_code = 4 });
    var dummy: Request = undefined;
    try queue_dummy(&loop, &dummy, &probe);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.dummy_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 21), probe.ids[0]);
    try std.testing.expectEqual(@as(u64, 4), probe.target_amount);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);

    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Event retention: paired target and cancel retry contiguously on QueueFull" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_loop(&loop, &clock, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 2,
    });
    defer loop.deinit(gpa);
    loop.backend.cancel_returns_busy = true;
    loop.backend.auto_cancel_event = false;

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, RetentionProbe.close, RetentionProbe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var target: Request = undefined;
    const token = try init_target(&loop, &h, &target, &probe.entries[0], &probe, 31, 1);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, RetentionProbe.on_cancel, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.backend.push(.{ .token = token, .result_code = 5 });
    var dummy: Request = undefined;
    try queue_dummy(&loop, &dummy, &probe);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.dummy_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u64, 5), probe.target_amount);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    try std.testing.expectEqualStrings("QK", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);

    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

test "Event retention: retained canceled pair preserves raw ECANCELED mapping" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_loop(&loop, &clock, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 2,
    });
    defer loop.deinit(gpa);
    loop.backend.cancel_returns_busy = true;
    loop.backend.auto_cancel_event = false;

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, RetentionProbe.close, RetentionProbe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var target: Request = undefined;
    const token = try init_target(&loop, &h, &target, &probe.entries[0], &probe, 41, 1);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, RetentionProbe.on_cancel, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    const canceled_code: u32 = @intCast(@backingInt(std.posix.E.CANCELED));
    var canceled: FakeOpsBackend.Event = .{
        .token = token,
        .result_code = -@as(i32, @intCast(canceled_code)),
    };
    canceled.set_flags(.{ .canceled = true });
    try loop.backend.push(canceled);
    var dummy: Request = undefined;
    try queue_dummy(&loop, &dummy, &probe);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_os_domain);
    try std.testing.expectEqual(canceled_code, probe.target_os_value);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expectEqualStrings("QK", probe.order[0..probe.order_len]);

    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expect(!loop.alive());
}

test "Event retention: retained close preserves raw OS error and release order" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_loop(&loop, &clock, .{
        .completion_capacity_max = 1,
        .completion_batch_max = 1,
    });
    defer loop.deinit(gpa);

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, RetentionProbe.close, RetentionProbe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var target: Request = undefined;
    const token = try init_target(&loop, &h, &target, &probe.entries[0], &probe, 51, 1);
    const raw_os: u32 = 13;
    try loop.backend.push(.{ .token = token, .result_code = -@as(i32, @intCast(raw_os)) });
    var dummy: Request = undefined;
    try queue_dummy(&loop, &dummy, &probe);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    loop.backend.auto_cancel_event = false;
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expect(!probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_os_domain);
    try std.testing.expectEqual(raw_os, probe.target_os_value);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}
