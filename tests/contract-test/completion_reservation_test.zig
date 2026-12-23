const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Request = tempus.Request;
const FakeOpsBackend = support.FakeOpsBackend;
const OpsLoop = tempus.LoopType(FakeOpsBackend, *support.Clock);
const io = std.testing.io;
const gpa = std.testing.allocator;

const Probe = struct {
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    dummy_calls: usize = 0,
    target_amount: u64 = 0,
    cancel_kind: ?tempus.Error = null,

    fn record(self: *Probe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_target(req: *Request) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .progress => |progress| self.target_amount = progress.amount,
            .failure => {},
        }
    }

    fn on_cancel(req: *Request) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .failure => |failure| self.cancel_kind = failure.kind,
            .progress => {},
        }
    }

    fn on_dummy(req: *Request) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.dummy_calls += 1;
    }

    fn release(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

const FakeSetup = struct {
    clock: support.Clock = .{},
    handle: Handle = undefined,
    target: Request = undefined,
    cancel: Request = undefined,
    token: u64 = 0,
};

fn init_paired(
    loop: *OpsLoop,
    fixture: *FakeSetup,
    probe: *Probe,
    config: tempus.LoopConfig,
) !void {
    const backend = try FakeOpsBackend.init(gpa);
    try loop.init_in_place_with_backend(gpa, &fixture.clock, backend, config);
    loop.backend.cancel_returns_busy = true;
    loop.backend.auto_cancel_event = false;
    fixture.handle.init_in_place_with_release(
        .stream,
        Probe.close,
        Probe.release,
        probe,
    );
    try loop.register_handle(&fixture.handle, true);
    try loop.handle_activate(&fixture.handle);
    fixture.target.init_in_place_on_handle(&fixture.handle, Probe.on_target, probe);
    try loop.submit_request(&fixture.target);
    try loop.activate_request(&fixture.target);
    try loop.watch_fd(&fixture.target, 1, .{ .readable = true });
    fixture.token = loop.backend.last_token;
    fixture.cancel.init_in_place_on_handle(&fixture.handle, Probe.on_cancel, probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &fixture.target, &fixture.cancel),
    );
}

const RunWorker = struct {
    loop: *OpsLoop,
    err: ?tempus.Error = null,

    fn run(self: *RunWorker) void {
        self.loop.run_now(io) catch |err| {
            self.err = err;
        };
    }
};

fn configure_finish_gate(
    loop: *OpsLoop,
    entered: *support.FutexGate,
    release: *support.FutexGate,
) void {
    loop.backend.finish_entered = entered;
    loop.backend.finish_release = release;
    loop.backend.finish_io = io;
}

test "Completion reservation: concurrent push is rejected while finish_token blocks" {
    var fixture: FakeSetup = .{};
    var probe: Probe = .{};
    var loop: OpsLoop = undefined;
    try init_paired(&loop, &fixture, &probe, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 2,
    });
    defer loop.deinit(gpa);
    try loop.backend.push(.{ .token = fixture.token, .result_code = 5 });

    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    configure_finish_gate(&loop, &entered, &release);
    var worker: RunWorker = .{ .loop = &loop };
    const thread = try std.Thread.spawn(.{}, RunWorker.run, .{&worker});
    try std.testing.expect(entered.wait(io, 2 * std.time.ns_per_s));

    var extra: Request = undefined;
    support.init_completing_request(&extra, Probe.on_dummy, &probe);
    const push_error: ?tempus.Error = if (loop.completions.push(io, &extra)) |_| blk: {
        // Cleanup only for the old unreserved path so it fails the assertion, not a panic.
        var cleanup = loop.completions.splice_batch(io, 1);
        _ = cleanup.pop();
        break :blk null;
    } else |err| err;
    release.open(io);
    thread.join();

    try std.testing.expectEqual(@as(?tempus.Error, error.QueueFull), push_error);
    try std.testing.expect(worker.err == null);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u64, 5), probe.target_amount);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    try std.testing.expectEqualStrings("QK", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(usize, 0), probe.dummy_calls);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_calls);
    try std.testing.expect(loop.completions.has_capacity_for(io, 2));

    try loop.close_handle(&fixture.handle);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Completion reservation: finish_token failure rolls back capacity and retries once" {
    var fixture: FakeSetup = .{};
    var probe: Probe = .{};
    var loop: OpsLoop = undefined;
    try init_paired(&loop, &fixture, &probe, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 2,
    });
    defer loop.deinit(gpa);
    try loop.backend.push(.{ .token = fixture.token, .result_code = 6 });
    loop.backend.finish_fail = true;

    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    configure_finish_gate(&loop, &entered, &release);
    var worker: RunWorker = .{ .loop = &loop };
    const thread = try std.Thread.spawn(.{}, RunWorker.run, .{&worker});
    try std.testing.expect(entered.wait(io, 2 * std.time.ns_per_s));

    var extra: Request = undefined;
    support.init_completing_request(&extra, Probe.on_dummy, &probe);
    var push_ok = false;
    if (loop.completions.push(io, &extra)) |_| {
        push_ok = true;
    } else |_| {}
    if (push_ok) {
        var cleanup = loop.completions.splice_batch(io, 1);
        _ = cleanup.pop();
    }
    release.open(io);
    thread.join();

    const worker_err = worker.err;
    const capacity_ok = loop.completions.has_capacity_for(io, 2);
    loop.backend.finish_fail = false;
    loop.backend.finish_entered = null;
    loop.backend.finish_release = null;
    try loop.run_now(io);
    const polls_before_close = loop.backend.polls;
    try loop.close_handle(&fixture.handle);
    try loop.run(io);

    try std.testing.expect(!push_ok);
    try std.testing.expectEqual(@as(?tempus.Error, error.Os), worker_err);
    try std.testing.expect(capacity_ok);
    try std.testing.expectEqual(@as(usize, 1), polls_before_close);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.finish_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(u64, 6), probe.target_amount);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.cancel_kind);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}
