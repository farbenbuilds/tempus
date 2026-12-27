const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const WriteOpsBackend = support.WriteOpsBackend;
const WriteLoop = tempus.LoopType(WriteOpsBackend, *support.Clock);
const ops = tempus.loop.ops;
const io = std.testing.io;
const gpa = std.testing.allocator;

const AdmissionProbe = struct {
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    progress: u64 = 0,
    failure: ?tempus.Failure = null,
    cancel_progress: ?u64 = null,

    fn record(self: *AdmissionProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const AdmissionProbe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn target_callback(req: *Request) void {
        const self: *AdmissionProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .progress => |progress| {
                self.progress = progress.amount;
                self.failure = null;
            },
            .failure => |failure| self.failure = failure,
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *AdmissionProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .progress => |progress| self.cancel_progress = progress.amount,
            .failure => {},
        }
    }

    fn release(h: *Handle) void {
        const self: *AdmissionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *AdmissionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn init_write_loop(loop: *WriteLoop, clock: *support.Clock) !void {
    const backend = try WriteOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, .{});
}

test "Loop ops admission: standalone request rejects foreign loop operations" {
    var clock_a: support.Clock = .{};
    var clock_b: support.Clock = .{};
    var loop_a: WriteLoop = undefined;
    var loop_b: WriteLoop = undefined;
    try init_write_loop(&loop_a, &clock_a);
    defer loop_a.deinit(gpa);
    try init_write_loop(&loop_b, &clock_b);
    defer loop_b.deinit(gpa);

    var probe: AdmissionProbe = .{};
    var req: Request = undefined;
    req.init_in_place(AdmissionProbe.target_callback, &probe);
    try loop_a.submit_request(&req);
    try loop_a.activate_request(&req);

    var read_buf: [2]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, loop_b.submit_write(&req, 7, "no", 1));
    try std.testing.expectError(error.InvalidArgument, loop_b.submit_read(&req, 7, &read_buf, 1));
    try std.testing.expectEqual(@as(u32, 0), loop_b.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 0), loop_b.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 0), loop_b.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_b.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop_a.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);

    try loop_a.submit_write(&req, 7, "ok", 1);
    try loop_a.backend.push(.{
        .token = loop_a.backend.last_write_token,
        .result_code = 2,
    });
    try loop_a.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 2), probe.progress);
    try std.testing.expectEqual(@as(u32, 0), loop_a.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_a.pending_requests);
    try std.testing.expect(!loop_a.alive());
    try std.testing.expect(!loop_b.alive());
}

test "Loop ops admission: ownership survives rollback cancellation and clears for reuse" {
    var clock_a: support.Clock = .{};
    var clock_b: support.Clock = .{};
    var loop_a: WriteLoop = undefined;
    var loop_b: WriteLoop = undefined;
    try init_write_loop(&loop_a, &clock_a);
    defer loop_a.deinit(gpa);
    try init_write_loop(&loop_b, &clock_b);
    defer loop_b.deinit(gpa);

    var probe: AdmissionProbe = .{};
    var req: Request = undefined;
    req.init_in_place(AdmissionProbe.target_callback, &probe);
    try loop_a.submit_request(&req);
    try loop_a.activate_request(&req);

    loop_a.backend.fail_write_error = error.QueueFull;
    loop_a.backend.fail_write_remaining = 1;
    try std.testing.expectError(error.QueueFull, loop_a.submit_write(&req, 3, "one", 0));
    try std.testing.expectError(error.InvalidArgument, loop_b.submit_write(&req, 3, "two", 0));
    try std.testing.expectEqual(@as(u32, 0), loop_b.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 0), loop_b.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_b.pending_requests);

    try loop_a.submit_write(&req, 3, "one", 1);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place(AdmissionProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop_a.cancel_operation(io, &req, &cancel_req),
    );
    try std.testing.expectError(error.InvalidArgument, loop_b.submit_write(&req, 3, "no", 2));
    try std.testing.expectEqual(@as(u32, 0), loop_b.backend.submit_write_calls);
    try loop_a.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop_a.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_a.pending_requests);
    try std.testing.expect(!loop_a.alive());

    try loop_b.submit_request(&req);
    try loop_b.activate_request(&req);
    try loop_b.submit_write(&req, 5, "b", 2);
    try loop_b.backend.push(.{
        .token = loop_b.backend.last_write_token,
        .result_code = 1,
    });
    try loop_b.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 1), probe.progress);
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u32, 0), loop_b.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_b.pending_requests);
    try std.testing.expect(!loop_b.alive());
}

test "Loop ops admission: rolled back standalone submission releases ownership for reuse" {
    var clock_a: support.Clock = .{};
    var clock_b: support.Clock = .{};
    var loop_a: WriteLoop = undefined;
    var loop_b: WriteLoop = undefined;
    try init_write_loop(&loop_a, &clock_a);
    defer loop_a.deinit(gpa);
    try init_write_loop(&loop_b, &clock_b);
    defer loop_b.deinit(gpa);

    var probe: AdmissionProbe = .{};
    var req: Request = undefined;
    req.init_in_place(AdmissionProbe.target_callback, &probe);
    try loop_a.submit_request(&req);
    try std.testing.expectEqual(tempus.RequestState.submitted, req.load_control_atomic().state);
    try std.testing.expect(ops.rollback_submitted_request(WriteLoop, &loop_a, &req));
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), loop_a.pending_requests);

    try loop_b.submit_request(&req);
    try loop_b.activate_request(&req);
    try loop_b.submit_write(&req, 6, "ok", 0);
    try loop_b.backend.push(.{
        .token = loop_b.backend.last_write_token,
        .result_code = 2,
    });
    try loop_b.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 2), probe.progress);
    try std.testing.expectEqual(@as(u32, 0), loop_b.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop_b.pending_requests);
    try std.testing.expect(!loop_a.alive());
    try std.testing.expect(!loop_b.alive());
}

test "Loop ops admission: pending standalone cancel request rejects new operations" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: AdmissionProbe = .{};
    var target: Request = undefined;
    target.init_in_place(AdmissionProbe.target_callback, &probe);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.submit_write(&target, 5, "target", 0);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place(AdmissionProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);

    var read_buf: [2]u8 = @splat(0);
    try std.testing.expectError(error.Busy, loop.submit_read(&cancel_req, 9, &read_buf, 0));
    try std.testing.expectError(error.Busy, loop.submit_write(&cancel_req, 9, "no", 0));
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);

    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

test "Loop ops admission: pending bound cancel request rejects reuse until completion" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: AdmissionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, AdmissionProbe.close, AdmissionProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, AdmissionProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    try loop.submit_write(&target, 5, "target", 0);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, AdmissionProbe.cancel_callback, &probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);

    var read_buf: [2]u8 = @splat(0);
    try std.testing.expectError(error.Busy, loop.submit_read(&cancel_req, 9, &read_buf, 0));
    try std.testing.expectError(error.Busy, loop.watch_fd(&cancel_req, 9, .{ .readable = true }));
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, cancel_req.load_control_atomic().state);

    try loop.submit_request(&cancel_req);
    try loop.activate_request(&cancel_req);
    try loop.submit_write(&cancel_req, 12, "reuse", 2);
    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 4,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.cancel_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}
