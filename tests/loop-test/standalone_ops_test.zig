const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const WriteOpsBackend = support.WriteOpsBackend;
const WriteLoop = tempus.LoopType(WriteOpsBackend, *support.Clock);
const io = std.testing.io;
const gpa = std.testing.allocator;

const StandaloneProbe = struct {
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    progress: u64 = 0,
    failure: ?tempus.Failure = null,
    cancel_progress: ?u64 = null,
    cancel_failure: ?tempus.Failure = null,

    fn record(self: *StandaloneProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const StandaloneProbe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn target_callback(req: *Request) void {
        const self: *StandaloneProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .progress => |progress| self.progress = progress.amount,
            .failure => |failure| self.failure = failure,
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *StandaloneProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .progress => |progress| self.cancel_progress = progress.amount,
            .failure => |failure| self.cancel_failure = failure,
        }
    }

    fn release(h: *Handle) void {
        const self: *StandaloneProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *StandaloneProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn init_write_loop(loop: *WriteLoop, clock: *support.Clock) !void {
    const backend = try WriteOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, .{});
}

fn init_standalone_request(loop: *WriteLoop, req: *Request, probe: *StandaloneProbe) !void {
    req.init_in_place(StandaloneProbe.target_callback, probe);
    try loop.submit_request(req);
    try loop.activate_request(req);
}

test "Loop standalone ops: handle-less read and write complete with terminal CQEs" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var req: Request = undefined;
    req.init_in_place(StandaloneProbe.target_callback, &probe);
    try std.testing.expect(req.handle == null);
    try std.testing.expectError(error.InvalidArgument, loop.submit_write(&req, 12, "no", 0));
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_write_calls);
    try loop.submit_request(&req);
    try loop.activate_request(&req);

    var read_buf: [4]u8 = @splat(0);
    try loop.submit_read(&req, 12, &read_buf, 256);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 12), loop.backend.last_read_fd);
    try std.testing.expectEqual(@as(u64, 256), loop.backend.last_read_offset);
    try std.testing.expect(loop.backend.last_read_buffer.ptr == read_buf[0..].ptr);
    try std.testing.expect(loop.backend.last_read_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);

    try std.testing.expectError(error.Busy, loop.submit_write(&req, 12, "x", 0));
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

    try loop.backend.push(.{
        .token = loop.backend.last_read_token,
        .result_code = 4,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 4), probe.progress);
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);

    var write_req: Request = undefined;
    try init_standalone_request(&loop, &write_req, &probe);
    const payload = "wxyz";
    try loop.submit_write(&write_req, 13, payload, 512);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 13), loop.backend.last_write_fd);
    try std.testing.expectEqual(@as(u64, 512), loop.backend.last_write_offset);
    try std.testing.expect(loop.backend.last_write_buffer.ptr == payload.ptr);
    try std.testing.expect(loop.backend.last_write_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectError(error.Busy, loop.submit_read(&write_req, 13, &read_buf, 0));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_read_calls);

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 3,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 3), probe.progress);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, write_req.load_control_atomic().state);
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: rejected read and write roll back reservation and pending accounting" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var req: Request = undefined;
    try init_standalone_request(&loop, &req, &probe);
    const sequence_before = req.hot.sequence;

    loop.backend.fail_write_error = error.QueueFull;
    loop.backend.fail_write_remaining = 1;
    try std.testing.expectError(error.QueueFull, loop.submit_write(&req, 3, "one", 1));
    const first_write_token = loop.backend.last_write_token;
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(sequence_before, req.hot.sequence);
    try std.testing.expectEqual(tempus.RequestState.active, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);

    var read_buf: [2]u8 = @splat(0);
    loop.backend.fail_read_error = error.QueueFull;
    loop.backend.fail_read_remaining = 1;
    try std.testing.expectError(error.QueueFull, loop.submit_read(&req, 4, &read_buf, 2));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(sequence_before, req.hot.sequence);

    try loop.submit_write(&req, 3, "two", 5);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 5), loop.backend.last_write_offset);
    try std.testing.expect(loop.backend.last_write_token != first_write_token);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 3,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 3), probe.progress);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: handle-less cancellation delivers target then cancel" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var req: Request = undefined;
    try init_standalone_request(&loop, &req, &probe);
    try loop.submit_write(&req, 5, "cancel", 0);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place(StandaloneProbe.cancel_callback, &probe);
    try std.testing.expect(req.handle == null);
    try std.testing.expect(cancel_req.handle == null);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &req, &cancel_req),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);
    try loop.run(io);

    const failure = probe.failure orelse return error.ExpectedCanceledFailure;
    try std.testing.expectEqual(error.Canceled, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        failure.os.value,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expect(probe.cancel_failure == null);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqualStrings("QK", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: rejected cancellation rolls back standalone pending accounting" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var req: Request = undefined;
    try init_standalone_request(&loop, &req, &probe);
    try loop.submit_write(&req, 5, "rollback", 0);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place(StandaloneProbe.cancel_callback, &probe);
    loop.backend.cancel_error = error.Os;

    try std.testing.expectError(error.Os, loop.cancel_operation(io, &req, &cancel_req));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try std.testing.expectEqual(tempus.RequestState.idle, cancel_req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 2,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 2), probe.progress);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: mismatched cancellation handles are rejected" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, StandaloneProbe.close, &probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);

    var standalone_target: Request = undefined;
    try init_standalone_request(&loop, &standalone_target, &probe);
    try loop.submit_write(&standalone_target, 7, "target", 0);
    var bound_cancel: Request = undefined;
    bound_cancel.init_in_place_on_handle(&h, StandaloneProbe.cancel_callback, &probe);
    try std.testing.expectError(
        error.InvalidArgument,
        loop.cancel_operation(io, &standalone_target, &bound_cancel),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, bound_cancel.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.cancel_calls);

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 2,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    var bound_target: Request = undefined;
    bound_target.init_in_place_on_handle(&h, StandaloneProbe.target_callback, &probe);
    try loop.submit_request(&bound_target);
    try loop.activate_request(&bound_target);
    try loop.submit_write(&bound_target, 8, "bound", 4);
    var standalone_cancel: Request = undefined;
    standalone_cancel.init_in_place(StandaloneProbe.cancel_callback, &probe);
    try std.testing.expectError(
        error.InvalidArgument,
        loop.cancel_operation(io, &bound_target, &standalone_cancel),
    );
    try std.testing.expectEqual(tempus.RequestState.idle, standalone_cancel.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.cancel_calls);

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 4,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: watch_fd requires handle while bound watcher still drains" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var standalone: Request = undefined;
    try init_standalone_request(&loop, &standalone, &probe);
    const sequence_before = standalone.hot.sequence;
    try std.testing.expectError(
        error.InvalidArgument,
        loop.watch_fd(&standalone, 7, .{ .readable = true }),
    );
    try std.testing.expectEqual(@as(u32, 0), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(sequence_before, standalone.hot.sequence);
    try std.testing.expectEqual(tempus.RequestState.active, standalone.load_control_atomic().state);

    try loop.post_completion(io, &standalone, .{ .progress = .{ .amount = 0 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, StandaloneProbe.close, StandaloneProbe.release, &probe);
    var bound: Request = undefined;
    bound.init_in_place_on_handle(&h, StandaloneProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&bound);
    try loop.activate_request(&bound);
    try loop.watch_fd(&bound, 8, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.watch_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QQRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Loop standalone ops: bound validation still rejects closing handles" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: StandaloneProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, StandaloneProbe.close, StandaloneProbe.release, &probe);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, StandaloneProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.close_handle(&h);
    try std.testing.expectError(error.Closing, loop.submit_write(&req, 9, "x", 0));
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);

    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 0 } });
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}
