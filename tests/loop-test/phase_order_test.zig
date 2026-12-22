const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;

const Request = tempus.Request;

const Timer = tempus.Timer;

const Phase = tempus.LoopPhase;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);

const CancelOutcome = tempus.RequestCancelOutcome;

const PhaseHook = support.phase_recorder_hook(Phase);

const derive_timeout = tempus.loop.derive_poll_timeout_ns;

const is_alive_state = tempus.loop.is_alive_state;

const CountClose = struct {
    calls: usize = 0,
    tracker: ?*PhaseTracker = null,
    phase_seen: u8 = 255,

    fn callback(h: *Handle) void {
        const probe: *CountClose = @ptrCast(@alignCast(h.userdata.?));
        probe.calls += 1;
        if (probe.tracker) |tracker| probe.phase_seen = tracker.current;
    }
};

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const StopAtHook = struct {
    loop: *Loop,
    stop_phase: Phase = .check,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *StopAtHook = @ptrCast(@alignCast(context.?));
        if (phase == self.stop_phase) self.loop.stop();
    }
};

const TimerProbe = struct {
    loop: *Loop,
    io: ?std.Io = null,
    fired: usize = 0,
    close_calls: usize = 0,
    stop_on_fire: bool = false,
    reentrant: bool = false,
    run_error: ?tempus.Error = null,
    run_now_error: ?tempus.Error = null,

    fn on_timer(t: *Timer) void {
        const probe: *TimerProbe = @ptrCast(@alignCast(t.userdata.?));
        probe.fired += 1;
        if (probe.reentrant) {
            if (probe.loop.run(probe.io.?)) |_| {} else |err| probe.run_error = err;
            if (probe.loop.run_now(probe.io.?)) |_| {} else |err| probe.run_now_error = err;
        }
        if (probe.stop_on_fire) probe.loop.stop();
    }

    fn on_close(h: *Handle) void {
        const probe: *TimerProbe = @ptrCast(@alignCast(h.userdata.?));
        probe.close_calls += 1;
    }
};

const RequestEntry = struct {
    log: *RequestLog,
    id: u64 = 0,
    chain_to: ?*Request = null,
};

const RequestLog = struct {
    ids: [16]u64 = @splat(0),
    len: usize = 0,
    loop: ?*Loop = null,
    io: ?std.Io = null,
    post_error: ?tempus.Error = null,

    fn callback(req: *Request) void {
        const entry: *RequestEntry = @ptrCast(@alignCast(req.userdata.?));
        const log = entry.log;
        log.ids[log.len] = entry.id;
        log.len += 1;
        if (entry.chain_to) |next| log.post_from_callback(next) catch |err| {
            log.post_error = err;
        };
    }

    fn post_from_callback(self: *RequestLog, req: *Request) tempus.Error!void {
        return self.loop.?.post_completion(self.io.?, req, .{ .progress = .{ .amount = 7 } });
    }
};

fn init_request(req: *Request, entry: *RequestEntry, log: *RequestLog, id: u64) void {
    entry.* = .{ .log = log, .id = id };
    req.init_in_place(RequestLog.callback, entry);
}

fn init_recording_loop(loop: *Loop, clock: *support.Clock, recorder: *support.PhaseRecorder) !void {
    try loop.init_in_place(std.testing.allocator, clock, .{
        .phase_hook = PhaseHook.hook,
        .phase_hook_context = recorder,
    });
}

fn expect_phase_order(recorder: *const support.PhaseRecorder) !void {
    const expected = [8]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    try std.testing.expectEqual(@as(usize, expected.len), recorder.len);
    try std.testing.expect(std.mem.eql(u8, expected[0..], recorder.recorded[0..recorder.len]));
}

fn expect_ids(log: *const RequestLog, expected: []const u64) !void {
    try std.testing.expectEqual(expected.len, log.len);
    try std.testing.expect(std.mem.eql(u64, expected, log.ids[0..log.len]));
}

fn walk_count(loop: *const Loop) usize {
    var walk = loop.handle_walk();
    var count: usize = 0;
    while (walk.next() != null) : (count += 1) {}
    return count;
}

fn close_total(probes: []const CountClose) usize {
    var total: usize = 0;
    for (probes) |probe| total += probe.calls;
    return total;
}

test "Loop: config validation and in-place lifecycle" {
    const base: tempus.LoopConfig = .{};
    try base.validate();
    const invalid = [_]tempus.LoopConfig{
        .{ .handle_capacity_max = 0 },
        .{ .timer_capacity_max = 0 },
        .{ .completion_capacity_max = 0 },
        .{ .op_capacity_max = 0 },
        .{ .timer_batch_max = 0 },
        .{ .idle_batch_max = 0 },
        .{ .prepare_batch_max = 0 },
        .{ .poll_event_batch_max = 0 },
        .{ .completion_batch_max = 0 },
        .{ .check_batch_max = 0 },
        .{ .close_batch_max = 0 },
    };
    for (invalid) |item| try std.testing.expectError(error.InvalidArgument, item.validate());

    var clock: support.Clock = .{ .now_ns = 42 };
    var loop: Loop = undefined;
    const bad_init: tempus.LoopConfig = .{ .timer_batch_max = 0 };
    try std.testing.expectError(error.InvalidArgument, loop.init_in_place(std.testing.allocator, &clock, bad_init));

    try loop.init_in_place(std.testing.allocator, &clock, .{});
    defer loop.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 42), loop.now());
}

test "Loop: pure poll timeout and alive predicates" {
    try std.testing.expectEqual(@as(?u64, 0), derive_timeout(true, false, false, false, 50));
    try std.testing.expectEqual(@as(?u64, 0), derive_timeout(false, true, false, false, 50));
    try std.testing.expectEqual(@as(?u64, 0), derive_timeout(false, false, true, false, 50));
    try std.testing.expectEqual(@as(?u64, 0), derive_timeout(false, false, false, true, 50));
    try std.testing.expectEqual(@as(?u64, null), derive_timeout(false, false, false, false, null));
    try std.testing.expectEqual(@as(?u64, 0), derive_timeout(false, false, false, false, 0));
    try std.testing.expectEqual(@as(?u64, 75), derive_timeout(false, false, false, false, 75));

    try std.testing.expect(!is_alive_state(0, 0, 0));
    try std.testing.expect(is_alive_state(1, 0, 0));
    try std.testing.expect(is_alive_state(0, 1, 0));
    try std.testing.expect(is_alive_state(0, 0, 1));
}

test "Loop: run_now records eight phases and cached time updates" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var recorder: support.PhaseRecorder = .{};
    var loop: Loop = undefined;
    try init_recording_loop(&loop, &clock, &recorder);
    defer loop.deinit(std.testing.allocator);
    try loop.run_now(io);
    try expect_phase_order(&recorder);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);

    try clock.set(500);
    try std.testing.expectEqual(@as(u64, 0), loop.now());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u64, 500), loop.now());
    clock.advance(25);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u64, 525), loop.now());
}

test "Loop: stop from callbacks, reentrant entry, and run_now leak" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var recorder: support.PhaseRecorder = .{};
    var loop: Loop = undefined;
    try init_recording_loop(&loop, &clock, &recorder);
    defer loop.deinit(std.testing.allocator);
    var probe: TimerProbe = .{ .loop = &loop, .io = io, .stop_on_fire = true, .reentrant = true };
    var t: Timer = undefined;
    t.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, &probe);
    try loop.register_handle(&t.handle, false);
    try loop.timer_arm(&t, 0, 0);
    try loop.run(io);
    try expect_phase_order(&recorder);
    try std.testing.expectEqual(@as(usize, 1), probe.fired);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.run_error);
    try std.testing.expectEqual(@as(?tempus.Error, error.Busy), probe.run_now_error);

    recorder.len = 0;
    try loop.timer_arm(&t, 0, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.fired);

    try loop.timer_arm(&t, 0, 0);
    recorder.len = 0;
    try loop.run(io);
    try expect_phase_order(&recorder);
    try std.testing.expectEqual(@as(usize, 3), probe.fired);

    try loop.close_handle(&t.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Loop: poll timeout follows earliest timer and null alive state" {
    const io = std.testing.io;
    var clock: support.Clock = .{ .now_ns = 7 };
    var loop: Loop = undefined;
    var hook: StopAtHook = .{ .loop = &loop };
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .phase_hook = StopAtHook.hook,
        .phase_hook_context = &hook,
    });
    defer loop.deinit(std.testing.allocator);
    loop.ref();
    try loop.run(io);
    try std.testing.expect(loop.backend.last_timeout_ns == null);
    loop.unref();

    var probe: TimerProbe = .{ .loop = &loop };
    var t: Timer = undefined;
    t.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, &probe);
    try loop.register_handle(&t.handle, false);
    try loop.timer_arm(&t, 500, 0);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 500), loop.backend.last_timeout_ns);

    clock.advance(120);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 380), loop.backend.last_timeout_ns);

    try loop.close_handle(&t.handle);
    try loop.run_now(io);
}

test "Loop: poll timeout is zero for completions, closes, and stop" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    var hook: StopAtHook = .{ .loop = &loop };
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .phase_hook = StopAtHook.hook,
        .phase_hook_context = &hook,
        .completion_capacity_max = 4,
    });
    defer loop.deinit(std.testing.allocator);
    var log: RequestLog = .{ .loop = &loop, .io = io };
    var entry: RequestEntry = undefined;
    var req: Request = undefined;
    init_request(&req, &entry, &log, 1);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 5 } });
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try expect_ids(&log, &.{1});

    var probe: CountClose = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, CountClose.callback, &probe);
    try loop.register_handle(&h, false);
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    hook.stop_phase = .timers;
    loop.ref();
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    loop.unref();
}

test "Loop: alive rules and callbacks never run inline" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var recorder: support.PhaseRecorder = .{};
    var loop: Loop = undefined;
    try init_recording_loop(&loop, &clock, &recorder);
    defer loop.deinit(std.testing.allocator);
    try std.testing.expect(!loop.alive());
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 0), recorder.len);
    loop.ref();
    try std.testing.expect(loop.alive());
    loop.unref();
    try std.testing.expect(!loop.alive());

    var timer_probe: TimerProbe = .{ .loop = &loop };
    var t: Timer = undefined;
    t.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, &timer_probe);
    try loop.register_handle(&t.handle, false);
    try std.testing.expect(!loop.alive());
    try loop.timer_arm(&t, 100, 0);
    try std.testing.expect(loop.alive());
    try loop.handle_unref(&t.handle);
    try std.testing.expect(!loop.alive());
    try loop.handle_ref(&t.handle);
    try std.testing.expect(loop.alive());
    try loop.close_handle(&t.handle);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(usize, 0), timer_probe.close_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), timer_probe.close_calls);
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(usize, 0), timer_probe.fired);

    var log: RequestLog = .{ .loop = &loop, .io = io };
    var entries: [2]RequestEntry = undefined;
    var requests: [2]Request = undefined;
    init_request(&requests[0], &entries[0], &log, 20);
    init_request(&requests[1], &entries[1], &log, 21);
    try loop.submit_request(&requests[0]);
    try loop.submit_request(&requests[1]);
    try std.testing.expect(loop.alive());
    try loop.activate_request(&requests[0]);
    try loop.post_completion(io, &requests[0], .{ .progress = .{ .amount = 3 } });
    try std.testing.expectEqual(CancelOutcome.accepted, try loop.cancel_request(io, &requests[1]));
    switch (requests[1].result) {
        .failure => |failure| try std.testing.expectEqual(tempus.Error.Canceled, failure.kind),
        .progress => return error.ExpectedCanceledResult,
    }
    try std.testing.expectEqual(@as(usize, 0), log.len);
    try std.testing.expect(loop.alive());

    var close_probe: CountClose = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, CountClose.callback, &close_probe);
    try loop.register_handle(&h, false);
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), close_probe.calls);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try expect_ids(&log, &.{ 20, 21 });
    try std.testing.expectEqual(@as(usize, 1), close_probe.calls);
    try std.testing.expect(!loop.alive());
}

test "Loop: completions drain in bounded FIFO batches and defer posts" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .completion_capacity_max = 8,
        .completion_batch_max = 2,
    });
    defer loop.deinit(std.testing.allocator);
    var log: RequestLog = .{ .loop = &loop, .io = io };
    var requests: [5]Request = undefined;
    var entries: [5]RequestEntry = undefined;
    for (&requests, &entries, 0..) |*req, *entry, i| {
        init_request(req, entry, &log, @intCast(i));
        try loop.submit_request(req);
        try loop.activate_request(req);
        try loop.post_completion(io, req, .{ .progress = .{ .amount = @intCast(i) } });
    }
    try std.testing.expectEqual(@as(usize, 0), log.len);

    try loop.run_now(io);
    try expect_ids(&log, &.{ 0, 1 });
    try loop.run_now(io);
    try expect_ids(&log, &.{ 0, 1, 2, 3 });
    try loop.run_now(io);
    try expect_ids(&log, &.{ 0, 1, 2, 3, 4 });
    try loop.run_now(io);
    try expect_ids(&log, &.{ 0, 1, 2, 3, 4 });

    log = .{ .loop = &loop, .io = io };
    var deferred_requests: [2]Request = undefined;
    var deferred_entries: [2]RequestEntry = undefined;
    init_request(&deferred_requests[0], &deferred_entries[0], &log, 10);
    init_request(&deferred_requests[1], &deferred_entries[1], &log, 11);
    deferred_entries[0].chain_to = &deferred_requests[1];
    try loop.submit_request(&deferred_requests[0]);
    try loop.submit_request(&deferred_requests[1]);
    try loop.activate_request(&deferred_requests[0]);
    try loop.activate_request(&deferred_requests[1]);
    try loop.post_completion(io, &deferred_requests[0], .{ .progress = .{ .amount = 1 } });
    try loop.run_now(io);
    try expect_ids(&log, &.{10});
    try std.testing.expect(log.post_error == null);
    try loop.run_now(io);
    try expect_ids(&log, &.{ 10, 11 });
}

test "Loop: close waits for pending ops and batches close callbacks" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .handle_capacity_max = 8,
        .close_batch_max = 2,
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(std.testing.allocator);
    var probe: CountClose = .{ .tracker = &tracker };
    var h: Handle = undefined;
    h.init_in_place(.stream, CountClose.callback, &probe);
    try loop.register_handle(&h, false);
    try std.testing.expectEqual(@as(usize, 1), walk_count(&loop));
    try loop.handle_activate(&h);
    try loop.handle_begin_op(&h);
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(usize, 1), walk_count(&loop));

    try loop.handle_finish_op(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.phase_seen);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(!h.slot.is_valid());
    try std.testing.expectEqual(@as(usize, 0), walk_count(&loop));

    var probes: [5]CountClose = @splat(.{});
    var handles: [5]Handle = undefined;
    for (&handles, &probes) |*handle, *close_probe| {
        handle.init_in_place(.stream, CountClose.callback, close_probe);
        try loop.register_handle(handle, false);
    }
    try std.testing.expectEqual(@as(usize, 5), walk_count(&loop));

    for (&handles) |*handle| try loop.close_handle(handle);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), walk_count(&loop));
    try std.testing.expectEqual(@as(usize, 2), close_total(probes[0..]));
    try std.testing.expect(!handles[0].slot.is_valid());
    try std.testing.expect(handles[2].slot.is_valid());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), walk_count(&loop));
    try std.testing.expectEqual(@as(usize, 4), close_total(probes[0..]));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), walk_count(&loop));
    try std.testing.expectEqual(@as(usize, 5), close_total(probes[0..]));
    try std.testing.expect(!loop.alive());
    for (probes) |close_probe| try std.testing.expectEqual(@as(usize, 1), close_probe.calls);
}

test "Loop: handle capacity rejects extra registrations" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .handle_capacity_max = 2,
        .close_batch_max = 1,
    });
    defer loop.deinit(std.testing.allocator);
    var probes: [3]CountClose = @splat(.{});
    var handles: [3]Handle = undefined;
    for (&handles, &probes, 0..) |*h, *p, i| {
        h.init_in_place(.stream, CountClose.callback, p);
        if (i < 2) {
            try loop.register_handle(h, false);
        } else {
            try std.testing.expectError(error.QueueFull, loop.register_handle(h, false));
            try std.testing.expect(!h.slot.is_valid());
        }
    }
    try std.testing.expectEqual(@as(usize, 2), walk_count(&loop));

    try loop.close_handle(&handles[0]);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), walk_count(&loop));
    try std.testing.expect(!handles[0].slot.is_valid());
    try loop.close_handle(&handles[1]);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), walk_count(&loop));
    try std.testing.expectEqual(@as(usize, 0), probes[2].calls);
}

test "Loop: completion reservation and post_completion error safety" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{ .completion_capacity_max = 2 });
    defer loop.deinit(std.testing.allocator);
    var log: RequestLog = .{ .loop = &loop, .io = io };
    var entries: [3]RequestEntry = undefined;
    var requests: [3]Request = undefined;
    for (&requests, &entries, 0..) |*req, *entry, i| init_request(req, entry, &log, @intCast(i));

    const ignored_result: tempus.Result = .{ .progress = .{ .amount = 99 } };
    requests[2].result = .{ .progress = .{ .amount = 42 } };
    try std.testing.expectError(error.InvalidArgument, loop.post_completion(io, &requests[2], ignored_result));
    switch (requests[2].result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 42), progress.amount),
        .failure => return error.UnexpectedFailure,
    }

    try loop.submit_request(&requests[0]);
    try loop.submit_request(&requests[1]);
    try std.testing.expectError(error.QueueFull, loop.submit_request(&requests[2]));
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, requests[2].load_control_atomic().state);
    try std.testing.expectEqual(@as(u64, 0), requests[2].hot.sequence);

    try loop.activate_request(&requests[0]);
    try loop.post_completion(io, &requests[0], .{ .progress = .{ .amount = 1 } });
    try std.testing.expectEqual(CancelOutcome.accepted, try loop.cancel_request(io, &requests[1]));
    try std.testing.expectError(error.Canceled, loop.post_completion(io, &requests[1], ignored_result));
    switch (requests[1].result) {
        .failure => |failure| try std.testing.expectEqual(tempus.Error.Canceled, failure.kind),
        .progress => return error.ExpectedCanceledResult,
    }
    try std.testing.expectEqual(@as(usize, 0), log.len);
    try loop.run_now(io);
    try expect_ids(&log, &.{ 0, 1 });
    try std.testing.expect(!loop.alive());
}
