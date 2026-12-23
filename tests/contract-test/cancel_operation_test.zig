const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const FakeOpsBackend = support.FakeOpsBackend;
const OpsLoop = tempus.LoopType(FakeOpsBackend, *support.Clock);
const io = std.testing.io;
const gpa = std.testing.allocator;

const CancelProbe = struct {
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    target_canceled: bool = false,
    target_amount: u64 = 0,
    target_os_domain: tempus.OsDomain = .none,
    target_os_value: u32 = 0,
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
                self.target_os_domain = failure.os.domain;
                self.target_os_value = failure.os.value;
            },
            .progress => |progress| {
                self.target_canceled = false;
                self.target_amount = progress.amount;
            },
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

fn init_ops_loop(loop: *OpsLoop, clock: *support.Clock, config: tempus.LoopConfig) !void {
    const backend = try FakeOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, config);
}

fn setup_active_request(
    loop: *OpsLoop,
    handle: *Handle,
    req: *Request,
    probe: *CancelProbe,
) !void {
    handle.init_in_place_with_release(.stream, CancelProbe.close, CancelProbe.release, probe);
    req.init_in_place_on_handle(handle, CancelProbe.target_callback, probe);
    try loop.register_handle(handle, true);
    try loop.handle_activate(handle);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.watch_fd(req, 1, .{ .readable = true });
}

test "Cancel operation: target then distinct cancel callback once before release and close" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, probe.target_os_domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        probe.target_os_value,
    );
    try std.testing.expect(probe.cancel_kind == null);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

test "Cancel operation: ready target result is preserved and cancel reports busy" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);
    loop.backend.cancel_returns_busy = true;
    loop.backend.auto_cancel_event = false;

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    try loop.backend.push(.{ .token = loop.backend.last_token, .result_code = 5 });
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!probe.target_canceled);
    try std.testing.expectEqual(@as(u64, 5), probe.target_amount);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

test "Cancel operation: race after cancel preserves real completion then cancel busy" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);
    loop.backend.auto_cancel_event = false;

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.backend.push(.{ .token = loop.backend.last_token, .result_code = 3 });
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!probe.target_canceled);
    try std.testing.expectEqual(@as(u64, 3), probe.target_amount);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
}

test "Cancel operation: completion capacity bounds cancel acceptance without callbacks" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{ .completion_capacity_max = 1 });
    defer loop.deinit(gpa);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectError(error.QueueFull, loop.cancel_operation(io, &target, &cancel_req));
    try std.testing.expectEqual(tempus.RequestState.idle, cancel_req.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.cancel_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
}

test "Cancel operation: backend QueueFull retries without losing either callback" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);
    loop.backend.fail_cancel_queue_full = 1;

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

test "Cancel operation: completed target rejects cancel without callback" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    try loop.backend.push(.{ .token = loop.backend.last_token, .result_code = 4 });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 4), probe.target_amount);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.not_submitted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, cancel_req.load_control_atomic().state);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Cancel operation: duplicate cancel request is rejected busy" {
    var clock: support.Clock = .{};
    var loop: OpsLoop = undefined;
    try init_ops_loop(&loop, &clock, .{});
    defer loop.deinit(gpa);

    var probe: CancelProbe = .{};
    var h: Handle = undefined;
    var target: Request = undefined;
    try setup_active_request(&loop, &h, &target, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    var second: Request = undefined;
    second.init_in_place_on_handle(&h, CancelProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.busy,
        try loop.cancel_operation(io, &target, &second),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, second.load_control_atomic().state);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}
