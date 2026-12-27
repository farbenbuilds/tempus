const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const gpa = std.testing.allocator;
const expect = std.testing.expect;

const Work = tempus.Work;
const WorkState = tempus.WorkState;
const WorkCancelOutcome = tempus.WorkCancelOutcome;
const Handle = tempus.Handle;
const Phase = tempus.loop.Phase;
const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Executor = tempus.ExecutorType(Loop);

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*PhaseTracker = null,
    result: tempus.Result = .{ .progress = .{ .amount = 0 } },
    work_calls: usize = 0,
    callback_calls: usize = 0,
    work_thread: ?std.Thread.Id = null,
    callback_thread: ?std.Thread.Id = null,
    callback_state: WorkState = .idle,
    callback_canceled: bool = false,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *Probe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const Probe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn perform(work: *Work) tempus.Result {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        self.work_calls += 1;
        self.work_thread = std.Thread.getCurrentId();
        return self.result;
    }

    fn completed(work: *Work) void {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        self.callback_calls += 1;
        self.callback_thread = std.Thread.getCurrentId();
        self.callback_state = work.state();
        self.callback_canceled = work.is_canceled();
        self.callback_progress = work.progress();
        self.callback_failure = work.failure();
        if (self.tracker) |tracker| self.callback_phase = tracker.current;
        self.record('W');
    }
};

const CloseProbe = struct {
    tracker: ?*PhaseTracker = null,
    work_probe: ?*Probe = null,
    close_calls: usize = 0,
    close_phase: u8 = 255,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
        if (self.work_probe) |probe| probe.record('C');
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, tracker: *PhaseTracker) !void {
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = tracker,
    });
}

fn init_work(work: *Work, probe: *Probe) void {
    work.init_in_place(Probe.perform, Probe.completed, probe);
}

test "Concurrency inline: submit_async runs work inline and defers callback to phase six" {
    var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    const loop_thread = std.Thread.getCurrentId();
    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 41 } },
    };
    var work: Work = undefined;
    init_work(&work, &probe);

    try exec.submit_async(&work);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqual(@as(?std.Thread.Id, loop_thread), probe.work_thread);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try expect(loop.backend.wake_count >= 1);
    try expect(!loop.completions.is_empty(io));
    try expect(loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(?std.Thread.Id, loop_thread), probe.callback_thread);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try expect(!probe.callback_canceled);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 41 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());

    exec.shutdown();
    exec.deinit(gpa);
}

test "Concurrency inline: consecutive submissions reuse one slot with advancing generation" {
    var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    const loop_thread = std.Thread.getCurrentId();
    var probe: Probe = .{ .tracker = &tracker };
    var work: Work = undefined;
    init_work(&work, &probe);

    probe.result = .{ .progress = .{ .amount = 7 } };
    try exec.submit_async(&work);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(u32, 1), exec.slot_generation(0));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(?std.Thread.Id, loop_thread), probe.work_thread);
    try std.testing.expectEqual(@as(?std.Thread.Id, loop_thread), probe.callback_thread);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 7 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 2), work.request.hot.generation);

    const raw_failure: tempus.Failure = .{
        .kind = error.Busy,
        .os = .{ .domain = .posix, .value = 13 },
    };
    probe.result = .{ .failure = raw_failure };
    try exec.submit_async(&work);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(u32, 2), exec.slot_generation(0));
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.callback_calls);
    try expect(probe.callback_progress == null);
    try std.testing.expectEqualDeep(@as(?tempus.Failure, raw_failure), probe.callback_failure);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 3), work.request.hot.generation);

    probe.result = .{ .progress = .{ .amount = 9 } };
    try exec.submit_async(&work);
    try std.testing.expectEqual(@as(u32, 3), exec.slot_generation(0));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.callback_calls);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 9 }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 4), work.request.hot.generation);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());
    try expect(loop.backend.wake_count >= 3);

    exec.shutdown();
    exec.deinit(gpa);
}

test "Concurrency inline: bound handle close drains inline work before phase eight close" {
    var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    var probe: Probe = .{
        .tracker = &tracker,
        .result = .{ .progress = .{ .amount = 8 } },
    };
    var close_probe: CloseProbe = .{ .tracker = &tracker, .work_probe = &probe };
    var h: Handle = undefined;
    h.init_in_place(.stream, CloseProbe.close, &close_probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);
    var work: Work = undefined;
    work.init_in_place_on_handle(&h, Probe.perform, Probe.completed, &probe);

    try exec.submit_async(&work);
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(WorkState.completing, work.state());
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());

    try loop.close_handle(&h);
    try std.testing.expectEqual(tempus.HandleState.closing, loop.handle_hot[h.slot.index].get_state());
    try std.testing.expectEqual(@as(usize, 0), close_probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.handle_hot[h.slot.index].pending_ops);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 1), close_probe.close_calls);
    try std.testing.expectEqualStrings("WC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), close_probe.close_phase);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = 8 }), probe.callback_progress);
    try expect(!h.slot.is_valid());
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());

    exec.shutdown();
    exec.deinit(gpa);
}

test "Concurrency inline: blocking submit rejects when concurrency is unavailable" {
    var threaded = std.Io.Threaded.init(gpa, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
    });
    defer threaded.deinit();
    const io = threaded.io();
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });

    var probe: Probe = .{ .result = .{ .progress = .{ .amount = 5 } } };
    var work: Work = undefined;
    init_work(&work, &probe);
    const generation_before = work.request.hot.generation;
    const sequence_before = work.request.hot.sequence;

    try std.testing.expectError(error.ConcurrencyUnavailable, exec.submit(&work));
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(generation_before, work.request.hot.generation);
    try std.testing.expectEqual(sequence_before, work.request.hot.sequence);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expectEqual(WorkCancelOutcome.none, work.cancel_outcome());
    try std.testing.expectEqual(@as(usize, 0), loop.backend.wake_count);
    try expect(!loop.alive());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.callback_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls);

    exec.shutdown();
    exec.deinit(gpa);
}
