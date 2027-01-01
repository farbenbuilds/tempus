const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;
const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Handle = tempus.Handle;
const Timer = tempus.Timer;

const TimerLog = struct {
    order: [32]u64 = @splat(0),
    len: usize = 0,
    close_calls: usize = 0,

    fn record(self: *TimerLog, id: u64) void {
        std.debug.assert(self.len < self.order.len);
        self.order[self.len] = id;
        self.len += 1;
    }
};

const TimerProbe = struct {
    log: *TimerLog,
    id: u64,
    loop: *FakeLoop,
    fired: usize = 0,
    quota: usize = 1,
    rearm_zero: bool = false,
    close_calls: usize = 0,

    fn on_timer(t: *Timer) void {
        const self: *TimerProbe = @ptrCast(@alignCast(t.userdata.?));
        self.fired += 1;
        self.log.record(self.id);
        if (self.rearm_zero and self.fired < self.quota) {
            // Best-effort: the test asserts the timer rearmed below.
            self.loop.timer_arm(t, 0, 0) catch {};
        }
    }

    fn on_close(h: *Handle) void {
        const self: *TimerProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.log.close_calls += 1;
    }
};

test "Timer loop: zero-delay arms and callback rearms use the immediate FIFO path" {
    var clock: support.Clock = .{ .now_ns = 100 };
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 8,
        .timer_capacity_max = 8,
        .timer_batch_max = 4,
    });
    defer loop.deinit(gpa);

    var probes: [4]TimerProbe = undefined;
    var timers: [4]Timer = undefined;
    for (&timers, &probes, 0..) |*timer, *probe, index| {
        probe.* = .{
            .log = &log,
            .id = @intCast(index + 1),
            .loop = &loop,
            .quota = 2,
            .rearm_zero = true,
        };
        timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, probe);
        try loop.register_handle(&timer.handle, false);
        try loop.timer_arm(timer, 0, 0);
    }
    const armed = loop.metrics().timer;
    try std.testing.expectEqual(@as(u64, 4), armed.arms);
    try std.testing.expectEqual(@as(u64, 4), armed.immediate_arms);
    try std.testing.expectEqual(@as(u64, 0), armed.sift_up_steps);
    try std.testing.expectEqual(@as(u64, 0), armed.sift_down_steps);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..4], &.{ 1, 2, 3, 4 }));
    const after_first = loop.metrics().timer;
    try std.testing.expectEqual(@as(u64, 8), after_first.arms);
    try std.testing.expectEqual(@as(u64, 8), after_first.immediate_arms);
    try std.testing.expectEqual(@as(u64, 4), after_first.pops);
    try std.testing.expectEqual(@as(u64, 0), after_first.sift_up_steps);
    try std.testing.expectEqual(@as(u64, 0), after_first.sift_down_steps);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 8), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..8], &.{ 1, 2, 3, 4, 1, 2, 3, 4 }));
    const after_second = loop.metrics().timer;
    try std.testing.expectEqual(@as(u64, 8), after_second.arms);
    try std.testing.expectEqual(@as(u64, 8), after_second.immediate_arms);
    try std.testing.expectEqual(@as(u64, 8), after_second.pops);
    try std.testing.expectEqual(@as(u64, 0), after_second.sift_down_steps);
    for (&timers) |*timer| try std.testing.expect(!timer.is_armed());

    for (&timers) |*timer| try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), log.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Timer loop: immediate pending timers merge with heap by deadline and sequence" {
    var clock: support.Clock = .{ .now_ns = 10 };
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 8,
        .timer_capacity_max = 8,
        .timer_batch_max = 8,
    });
    defer loop.deinit(gpa);

    var probes: [3]TimerProbe = undefined;
    var timers: [3]Timer = undefined;
    for (&timers, &probes, 0..) |*timer, *probe, index| {
        probe.* = .{ .log = &log, .id = @intCast(index + 1), .loop = &loop };
        timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, probe);
        try loop.register_handle(&timer.handle, false);
    }
    // Heap timer at deadline 15, then pending timers at deadline 10 and 15.
    try loop.timer_arm(&timers[0], 5, 0);
    try loop.timer_arm(&timers[1], 0, 0);
    try clock.set(15);
    loop.update_time();
    try loop.timer_arm(&timers[2], 0, 0);
    const armed = loop.metrics().timer;
    try std.testing.expectEqual(@as(u64, 2), armed.immediate_arms);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), log.len);
    // Timer 1 fires at 15 sequence 2, timer 2 at 15 sequence 3, timer 3 at 15 sequence 4? Wait.
    try std.testing.expect(std.mem.eql(u64, log.order[0..3], &.{ 2, 1, 3 }));

    for (&timers) |*timer| try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Timer heap: pending rearm moves to the heap and sequence wrap stays FIFO" {
    var heap: tempus.TimerHeap = .{};
    try heap.init_in_place(gpa, 4);
    defer heap.deinit(gpa);
    var timers: [2]Timer = undefined;
    for (&timers, 0..) |*timer, index| {
        timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, null);
        timer.handle.slot = .{ .index = @intCast(index + 1), .generation = 1 };
    }
    try heap.arm_at_now(&timers[0], 10, 0, 10);
    try heap.arm_at_now(&timers[1], 10, 0, 10);
    try std.testing.expectEqual(@as(u64, 2), heap.counters.immediate_arms);
    heap.rearm(&timers[0], 11, 0);
    try std.testing.expectEqual(@as(u64, 2), heap.count());
    try std.testing.expectEqual(@as(u64, 1), heap.counters.rearms);
    const first = heap.pop_due(10) orelse return error.ExpectedTimer;
    try std.testing.expect(first == &timers[1]);
    try std.testing.expect(heap.pop_due(10) == null);
    const second = heap.pop_due(11) orelse return error.ExpectedTimer;
    try std.testing.expect(second == &timers[0]);
    try std.testing.expect(heap.is_empty());

    heap.sequence_next = std.math.maxInt(u64);
    try heap.arm_at_now(&timers[0], 20, 0, 20);
    try heap.arm_at_now(&timers[1], 20, 0, 20);
    try std.testing.expectEqual(@as(u64, 4), heap.counters.immediate_arms);
    const wrapped_first = heap.pop_due(20) orelse return error.ExpectedTimer;
    try std.testing.expect(wrapped_first == &timers[0]);
    const wrapped_second = heap.pop_due(20) orelse return error.ExpectedTimer;
    try std.testing.expect(wrapped_second == &timers[1]);
}

test "Timer loop: rearming a pending immediate timer preserves sequence order" {
    var clock: support.Clock = .{ .now_ns = 100 };
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 4,
        .timer_capacity_max = 4,
    });
    defer loop.deinit(gpa);

    var probes: [2]TimerProbe = undefined;
    var timers: [2]Timer = undefined;
    for (&timers, &probes, 0..) |*timer, *probe, index| {
        probe.* = .{ .log = &log, .id = @intCast(index + 1), .loop = &loop };
        timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, probe);
        try loop.register_handle(&timer.handle, false);
    }
    try loop.timer_arm(&timers[0], 0, 0);
    try loop.timer_arm(&timers[1], 0, 0);
    try loop.timer_arm(&timers[0], 0, 0);
    try std.testing.expectEqual(@as(u64, 1), loop.metrics().timer.rearms);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..2], &.{ 2, 1 }));
    for (&timers) |*timer| try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Timer loop: stopping or closing an immediate timer removes it before fire" {
    var clock: support.Clock = .{ .now_ns = 50 };
    var log: TimerLog = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 8,
        .timer_capacity_max = 8,
    });
    defer loop.deinit(gpa);

    var probes: [3]TimerProbe = undefined;
    var timers: [3]Timer = undefined;
    for (&timers, &probes, 0..) |*timer, *probe, index| {
        probe.* = .{ .log = &log, .id = @intCast(index + 1), .loop = &loop };
        timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, probe);
        try loop.register_handle(&timer.handle, false);
        try loop.timer_arm(timer, 0, 0);
    }
    try loop.timer_stop(&timers[0]);
    try std.testing.expect(!timers[0].is_armed());
    try loop.close_handle(&timers[1].handle);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u64, 3), log.order[0]);
    try std.testing.expectEqual(@as(usize, 0), probes[0].fired);
    try std.testing.expectEqual(@as(usize, 0), probes[1].fired);
    try std.testing.expectEqual(@as(usize, 1), probes[1].close_calls);

    try loop.close_handle(&timers[0].handle);
    try loop.close_handle(&timers[2].handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), log.close_calls);
    try std.testing.expect(!loop.alive());
}
