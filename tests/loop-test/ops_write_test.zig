const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const WriteOpsBackend = support.WriteOpsBackend;
const WriteLoop = tempus.LoopType(WriteOpsBackend, *support.Clock);
const ReadOnlyLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);
const io = std.testing.io;
const gpa = std.testing.allocator;

const WriteProbe = struct {
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    request_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    progress: u64 = 0,
    failure: ?tempus.Failure = null,
    cancel_progress: ?u64 = null,
    cancel_failure: ?tempus.Failure = null,

    fn record(self: *WriteProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const WriteProbe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn target_callback(req: *Request) void {
        const self: *WriteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.record('Q');
        switch (req.result) {
            .progress => |progress| self.progress = progress.amount,
            .failure => |failure| self.failure = failure,
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *WriteProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .progress => |progress| self.cancel_progress = progress.amount,
            .failure => |failure| self.cancel_failure = failure,
        }
    }

    fn release(h: *Handle) void {
        const self: *WriteProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *WriteProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn init_write_loop(loop: *WriteLoop, clock: *support.Clock) !void {
    const backend = try WriteOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, clock, backend, .{});
}

fn init_handle_and_request(loop: *WriteLoop, h: *Handle, req: *Request, probe: *WriteProbe) !void {
    h.init_in_place_with_release(.stream, WriteProbe.close, WriteProbe.release, probe);
    req.init_in_place_on_handle(h, WriteProbe.target_callback, probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
}

test "Loop write ops: submit_write preserves const buffer offset and terminal progress" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);

    const payload = "abcdefg";
    try loop.submit_write(&req, 7, payload, 42);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 7), loop.backend.last_write_fd);
    try std.testing.expectEqual(@as(u64, 42), loop.backend.last_write_offset);
    try std.testing.expect(loop.backend.last_write_buffer.ptr == payload.ptr);
    try std.testing.expectEqualStrings(payload, loop.backend.last_write_buffer);
    try std.testing.expect(loop.backend.last_write_token != 0);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 7,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u64, 7), probe.progress);
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);

    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: terminal raw OS failure is delivered once" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);

    const raw_access_denied: u32 = @intCast(@backingInt(std.posix.E.ACCES));
    try loop.submit_write(&req, 3, "raw", 9);
    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = -@as(i32, @intCast(raw_access_denied)),
    });
    try loop.run_now(io);

    const failure = probe.failure orelse return error.ExpectedFailure;
    try std.testing.expectEqual(error.Os, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(raw_access_denied, failure.os.value);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);

    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: rejected write aborts reservation and retry succeeds" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);

    loop.backend.fail_write_error = error.QueueFull;
    loop.backend.fail_write_remaining = 1;
    try std.testing.expectError(error.QueueFull, loop.submit_write(&req, 3, "retry", 1));
    const first_token = loop.backend.last_write_token;
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(tempus.RequestState.active, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);

    try loop.submit_write(&req, 3, "ret", 8);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 8), loop.backend.last_write_offset);
    try std.testing.expect(loop.backend.last_write_token != first_token);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 3,
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u64, 3), probe.progress);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());

    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: cancel operation delivers target then cancel before release" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);
    try loop.submit_write(&req, 5, "cancel", 0);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, WriteProbe.cancel_callback, &probe);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &req, &cancel_req),
    );
    try loop.close_handle(&h);
    try loop.run(io);

    const failure = probe.failure orelse return error.ExpectedCanceledFailure;
    try std.testing.expectEqual(error.Canceled, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        failure.os.value,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expect(probe.cancel_failure == null);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqualStrings("QKRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: close cancels pending write and releases after terminal CQE" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);
    try loop.submit_write(&req, 2, "drain", 6);

    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

    try loop.run(io);
    const failure = probe.failure orelse return error.ExpectedCanceledFailure;
    try std.testing.expectEqual(error.Canceled, failure.kind);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.CANCELED))),
        failure.os.value,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: terminal CQE wins when cancel observes busy" {
    var clock: support.Clock = .{};
    var loop: WriteLoop = undefined;
    try init_write_loop(&loop, &clock);
    defer loop.deinit(gpa);
    loop.backend.cancel_returns_busy = true;
    loop.backend.auto_cancel_event = false;

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    try init_handle_and_request(&loop, &h, &req, &probe);
    try loop.submit_write(&req, 4, "race", 2);
    try loop.backend.push(.{
        .token = loop.backend.last_write_token,
        .result_code = 4,
    });
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, WriteProbe.cancel_callback, &probe);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &req, &cancel_req),
    );
    try loop.close_handle(&h);
    try loop.run(io);

    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u64, 4), probe.progress);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    const cancel_failure = probe.cancel_failure orelse return error.ExpectedBusy;
    try std.testing.expectEqual(error.Busy, cancel_failure.kind);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expectEqualStrings("QKRC", probe.order_slice());
    try std.testing.expect(!loop.alive());
}

test "Loop write ops: read-only backend returns NotSupported before acceptance" {
    var clock: support.Clock = .{};
    var loop: ReadOnlyLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);

    var probe: WriteProbe = .{};
    var h: Handle = undefined;
    var req: Request = undefined;
    h.init_in_place_with_release(.stream, WriteProbe.close, WriteProbe.release, &probe);
    req.init_in_place_on_handle(&h, WriteProbe.target_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&req);
    try loop.activate_request(&req);

    const pending_before = loop.pending_requests;
    const sequence_before = req.hot.sequence;
    try std.testing.expectError(error.NotSupported, loop.submit_write(&req, 9, "nope", 0));
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(pending_before, loop.pending_requests);
    try std.testing.expectEqual(sequence_before, req.hot.sequence);
    try std.testing.expectEqual(tempus.RequestState.active, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.post_completion(io, &req, .{ .failure = .{ .kind = error.NotSupported } });
    try loop.run_now(io);
    const failure = probe.failure orelse return error.ExpectedNotSupported;
    try std.testing.expectEqual(error.NotSupported, failure.kind);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);

    try loop.close_handle(&h);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}
