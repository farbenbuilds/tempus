const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;

const Request = tempus.Request;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);

const Phase = tempus.loop.Phase;

const io = std.testing.io;

const gpa = std.testing.allocator;

test {
    _ = @import("close_drain_live.zig");
    _ = @import("close_drain_ops_test.zig");
}

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: *PhaseTracker,
    release_calls: usize = 0,
    close_calls: usize = 0,
    request_calls: usize = 0,
    release_phase: u8 = 255,
    close_phase: u8 = 255,
    request_phase: u8 = 255,
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    saw_canceled: bool = false,

    fn record(self: *Probe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const Probe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn release(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.release_phase = self.tracker.current;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.close_phase = self.tracker.current;
        self.record('C');
    }

    fn on_request(req: *Request) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.request_phase = self.tracker.current;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| self.saw_canceled = failure.kind == error.Canceled,
            .progress => self.saw_canceled = false,
        }
    }
};

const MemoryProbe = struct {
    handle: *Handle,
    request: *Request,
    buffer: []u8,
    release_calls: usize = 0,
    close_calls: usize = 0,
    request_calls: usize = 0,
    buffer_intact: bool = false,
    buffer_freed: bool = false,

    fn release(h: *Handle) void {
        const self: *MemoryProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        std.debug.assert(h == self.handle);
    }

    fn on_request(req: *Request) void {
        const self: *MemoryProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        std.debug.assert(req == self.request);
        self.buffer_intact = self.buffer.len == 64 and self.buffer[0] == 0x5A and
            self.buffer[63] == 0x5A;
    }

    fn close(h: *Handle) void {
        const self: *MemoryProbe = @ptrCast(@alignCast(h.userdata.?));
        std.debug.assert(h == self.handle);
        self.close_calls += 1;
        @memset(self.buffer, 0xDD);
        gpa.free(self.buffer);
        self.buffer_freed = true;
        @memset(std.mem.asBytes(self.request), 0xEE);
        gpa.destroy(self.request);
        @memset(std.mem.asBytes(self.handle), 0xCC);
        gpa.destroy(self.handle);
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = tracker,
    });
}

test "Close drain: zero-pending adopted close defers release and close to phase eight" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.release_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expectEqualStrings("RC", probe.order_slice());
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expect(!loop.alive());
}

test "Close drain: closing handle rejects bound request submission" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.close_handle(&h);

    var req: Request = undefined;
    req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try std.testing.expectError(error.Closing, loop.submit_request(&req));
    try std.testing.expectEqual(tempus.RequestState.idle, req.load_control_atomic().state);
    try std.testing.expectEqual(@as(u64, 0), req.hot.sequence);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!h.slot.is_valid());
}

test "Close drain: pending bound request drains before descriptor release" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 4 } });
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.request_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.release_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expect(!loop.alive());
}

test "Close drain: multiple bound requests drain and repeated close is rejected" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var reqs: [3]Request = undefined;
    for (&reqs) |*req| req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try loop.submit_request(&reqs[0]);
    try loop.submit_request(&reqs[1]);
    try loop.activate_request(&reqs[0]);
    try loop.activate_request(&reqs[1]);
    try loop.close_handle(&h);
    try std.testing.expectError(error.Closing, loop.close_handle(&h));
    try std.testing.expectError(error.Closing, loop.submit_request(&reqs[2]));
    try std.testing.expectEqual(tempus.RequestState.idle, reqs[2].load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 2), loop.handle_hot[h.slot.index].pending_ops);

    try loop.post_completion(io, &reqs[0], .{ .progress = .{ .amount = 1 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectError(error.Closing, loop.close_handle(&h));
    try std.testing.expectError(error.Closing, loop.submit_request(&reqs[2]));

    try loop.post_completion(io, &reqs[1], .{ .progress = .{ .amount = 2 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QQRC", probe.order_slice());
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expect(!loop.alive());
}

test "Close drain: cancel request on closing handle delivers Canceled then drains" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try loop.submit_request(&req);
    try loop.close_handle(&h);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_request(io, &req),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.saw_canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.release_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expect(!loop.alive());
}

test "Close drain: caller memory is freed and poisoned inside close callback" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);

    const h = try gpa.create(Handle);
    const req = try gpa.create(Request);
    const buf = try gpa.alloc(u8, 64);
    @memset(buf, 0x5A);
    var probe: MemoryProbe = .{ .handle = h, .request = req, .buffer = buf };
    h.init_in_place_with_release(.stream, MemoryProbe.close, MemoryProbe.release, &probe);
    req.init_in_place_on_handle(h, MemoryProbe.on_request, &probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.close_handle(h);
    try loop.post_completion(io, req, .{ .progress = .{ .amount = 7 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.buffer_freed);
    try std.testing.expect(!loop.alive());
}

test "Close drain: configured and owned backend initialization variants" {
    const events = [_]support.FakeEvent{
        .{ .token = 0x1111, .readable = true },
        .{ .token = 0x2222, .writable = true },
    };

    var clock: support.Clock = .{};
    var configured: Loop = undefined;
    try configured.init_in_place_with_backend_config(gpa, &clock, .{ .events = &events }, .{});
    defer configured.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), configured.backend.len);
    try std.testing.expectEqual(@as(u64, 0x1111), configured.backend.events[0].token);
    try std.testing.expectEqual(@as(u64, 0x2222), configured.backend.events[1].token);
    try std.testing.expectEqual(@as(u32, 16), configured.backend.poll_event_limit());
    configured.wake();
    try std.testing.expectEqual(@as(usize, 1), configured.backend.wake_count);

    var backend = try support.FakeBackend.init_with_config(gpa, .{ .events = &events });
    try backend.push(.{ .token = 0x3333, .readable = true });
    var owned: Loop = undefined;
    try owned.init_in_place_with_backend(gpa, &clock, backend, .{});
    defer owned.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), owned.backend.len);
    try std.testing.expectEqual(@as(u64, 0x3333), owned.backend.events[2].token);

    var invalid: Loop = undefined;
    try std.testing.expectError(error.InvalidArgument, invalid.init_in_place_with_backend_config(
        gpa,
        &clock,
        .{ .events = &events },
        .{ .op_capacity_max = 0 },
    ));
    try std.testing.expectError(error.InvalidArgument, invalid.init_in_place_with_backend_config(
        gpa,
        &clock,
        .{},
        .{ .poll_event_batch_max = 8 },
    ));
    const rejected = try support.FakeBackend.init(gpa);
    try std.testing.expectError(error.InvalidArgument, invalid.init_in_place_with_backend(
        gpa,
        &clock,
        rejected,
        .{ .timer_batch_max = 0 },
    ));

    var plain: Loop = undefined;
    try plain.init_in_place(gpa, &clock, .{});
    defer plain.deinit(gpa);
    try plain.run_now(io);
}

test "Close drain: owned backend deinit runs exactly once on init failures" {
    var clock: support.Clock = .{};

    var deinit_calls: usize = 0;
    const validation_backend = try support.FakeBackend.init_with_config(gpa, .{
        .deinit_calls = &deinit_calls,
    });
    var invalid: Loop = undefined;
    try std.testing.expectError(error.InvalidArgument, invalid.init_in_place_with_backend(
        gpa,
        &clock,
        validation_backend,
        .{ .timer_batch_max = 0 },
    ));
    try std.testing.expectEqual(@as(usize, 1), deinit_calls);

    deinit_calls = 0;
    try std.testing.expectError(error.InvalidArgument, invalid.init_in_place_with_backend_config(
        gpa,
        &clock,
        .{ .deinit_calls = &deinit_calls },
        .{ .poll_event_batch_max = 8 },
    ));
    try std.testing.expectEqual(@as(usize, 1), deinit_calls);

    deinit_calls = 0;
    const failing_backend = try support.FakeBackend.init_with_config(gpa, .{
        .deinit_calls = &deinit_calls,
    });
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, invalid.init_in_place_with_backend(
        failing.allocator(),
        &clock,
        failing_backend,
        .{},
    ));
    try std.testing.expectEqual(@as(usize, 1), deinit_calls);
}
