const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;

const Timer = tempus.Timer;

const Phase = tempus.LoopPhase;

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);

const TimerLog = struct {
    order: [16]u64 = @splat(0),
    len: usize = 0,
    current_phase: u8 = 255,
    close_calls: usize = 0,
    close_phase: u8 = 255,
    stop_loop: ?*Loop = null,
    stop_phase: u8 = 255,

    fn phase_hook(context: ?*anyopaque, phase: Phase) void {
        const log: *TimerLog = @ptrCast(@alignCast(context.?));
        log.current_phase = @backingInt(phase);
        if (log.stop_loop) |loop| {
            if (log.current_phase == log.stop_phase) loop.stop();
        }
    }

    fn record(self: *TimerLog, id: u64) void {
        std.debug.assert(self.len < self.order.len);
        self.order[self.len] = id;
        self.len += 1;
    }
};

const TimerEntry = struct {
    log: *TimerLog,
    id: u64 = 0,
    fired: usize = 0,
    last_phase: u8 = 255,
    loop: ?*Loop = null,
    stop_target: ?*Timer = null,
    stop_self_after: usize = 0,
    timer_error: ?tempus.Error = null,

    fn on_timer(t: *Timer) void {
        const entry: *TimerEntry = @ptrCast(@alignCast(t.userdata.?));
        entry.fired += 1;
        entry.last_phase = entry.log.current_phase;
        entry.log.record(entry.id);
        if (entry.stop_target) |target| {
            entry.stop_target = null;
            if (entry.loop.?.timer_stop(target)) |_| {} else |err| entry.timer_error = err;
        }
        if (entry.stop_self_after != 0 and entry.fired >= entry.stop_self_after) {
            if (entry.loop.?.timer_stop(t)) |_| {} else |err| entry.timer_error = err;
        }
    }

    fn on_close(h: *Handle) void {
        const entry: *TimerEntry = @ptrCast(@alignCast(h.userdata.?));
        entry.log.close_calls += 1;
        entry.log.close_phase = entry.log.current_phase;
    }
};

fn init_loop(loop: *Loop, clock: *support.Clock, log: *TimerLog) !void {
    try loop.init_in_place(std.testing.allocator, clock, .{
        .phase_hook = TimerLog.phase_hook,
        .phase_hook_context = log,
    });
}

fn init_and_register(loop: *Loop, t: *Timer, entry: *TimerEntry, log: *TimerLog, id: u64) !void {
    entry.* = .{ .log = log, .id = id };
    t.init_in_place(TimerEntry.on_timer, TimerEntry.on_close, entry);
    try loop.register_handle(&t.handle, false);
}

fn close_one(loop: *Loop, t: *Timer) !void {
    if (t.handle.slot.is_valid()) try loop.close_handle(&t.handle);
}

fn close_and_drain(loop: *Loop, timers: []Timer) !void {
    for (timers) |*t| try close_one(loop, t);
    try loop.run_now(std.testing.io);
}

fn close_and_drain_one(loop: *Loop, t: *Timer) !void {
    try close_one(loop, t);
    try loop.run_now(std.testing.io);
}

test "Timer loop: fires in deadline order with FIFO tie-break" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    var entries: [4]TimerEntry = undefined;
    var timers: [4]Timer = undefined;
    const ids = [4]u64{ 3, 1, 4, 2 };
    const timeouts = [4]u64{ 30, 10, 10, 20 };
    for (&timers, &entries, 0..) |*t, *e, i| {
        try init_and_register(&loop, t, e, &log, ids[i]);
        try loop.timer_arm(t, timeouts[i], 0);
    }

    try clock.set(100);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..4], &.{ 1, 4, 2, 3 }));
    for (entries) |entry| try std.testing.expectEqual(@as(u8, @backingInt(Phase.timers)), entry.last_phase);
    try close_and_drain(&loop, &timers);
}

test "Timer loop: repeating rearm preserves deadline phase and fires once per iteration" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    var entry: TimerEntry = undefined;
    var timer: Timer = undefined;
    try init_and_register(&loop, &timer, &entry, &log, 7);
    try loop.timer_arm(&timer, 0, 5);
    try std.testing.expectEqual(@as(u64, 0), timer.deadline_ns);
    try clock.set(100);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), entry.fired);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u64, 5), timer.deadline_ns);
    try std.testing.expect(timer.is_armed());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), entry.fired);
    try std.testing.expectEqual(@as(u64, 10), timer.deadline_ns);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), entry.fired);
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expectEqual(@as(u64, 15), timer.deadline_ns);
    try loop.timer_stop(&timer);
    try std.testing.expect(!timer.is_armed());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), entry.fired);
    try close_and_drain_one(&loop, &timer);
    try std.testing.expectEqual(@as(usize, 1), log.close_calls);
}

test "Timer loop: timer_stop before fire and inside callback cancels due timers" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    var entries: [2]TimerEntry = undefined;
    var timers: [2]Timer = undefined;
    try init_and_register(&loop, &timers[0], &entries[0], &log, 1);
    try init_and_register(&loop, &timers[1], &entries[1], &log, 2);
    try loop.timer_arm(&timers[0], 10, 0);
    try loop.timer_arm(&timers[1], 20, 0);
    try loop.timer_stop(&timers[0]);
    try std.testing.expect(!timers[0].is_armed());
    try clock.set(100);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u64, 2), log.order[0]);
    try close_and_drain(&loop, &timers);

    log.len = 0;
    try init_and_register(&loop, &timers[0], &entries[0], &log, 3);
    try init_and_register(&loop, &timers[1], &entries[1], &log, 4);
    entries[0].loop = &loop;
    entries[0].stop_target = &timers[1];
    try loop.timer_arm(&timers[0], 5, 0);
    try loop.timer_arm(&timers[1], 5, 0);
    try clock.set(200);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u64, 3), log.order[0]);
    try std.testing.expectEqual(@as(usize, 0), entries[1].fired);
    try std.testing.expect(!timers[1].is_armed());
    try std.testing.expect(entries[0].timer_error == null);
    try close_and_drain(&loop, &timers);

    log.len = 0;
    try init_and_register(&loop, &timers[0], &entries[0], &log, 5);
    entries[0].loop = &loop;
    entries[0].stop_self_after = 1;
    try loop.timer_arm(&timers[0], 0, 5);
    try clock.set(300);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), entries[0].fired);
    try std.testing.expect(!timers[0].is_armed());
    try std.testing.expect(entries[0].timer_error == null);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), entries[0].fired);
    try close_and_drain(&loop, timers[0..1]);
}

test "Timer loop: close_handle disarms armed timer before phase eight close" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    var entry: TimerEntry = undefined;
    var timer: Timer = undefined;
    try init_and_register(&loop, &timer, &entry, &log, 9);
    try loop.timer_arm(&timer, 10, 0);
    try loop.close_handle(&timer.handle);
    try std.testing.expect(!timer.is_armed());
    try std.testing.expectEqual(@as(usize, 0), log.close_calls);
    try clock.set(100);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), entry.fired);
    try std.testing.expectEqual(@as(usize, 0), log.len);
    try std.testing.expectEqual(@as(usize, 1), log.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), log.close_phase);
}

test "Timer loop: boundary clocks fire immediately and saturate at maxInt" {
    const io = std.testing.io;
    const max = std.math.maxInt(u64);
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    var entry: TimerEntry = undefined;
    var timer: Timer = undefined;
    try init_and_register(&loop, &timer, &entry, &log, 1);
    try loop.timer_arm(&timer, 0, 0);
    try std.testing.expectEqual(@as(u64, 0), timer.deadline_ns);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), entry.fired);
    try close_and_drain_one(&loop, &timer);

    log.len = 0;
    try clock.set(max - 10);
    loop.update_time();
    try init_and_register(&loop, &timer, &entry, &log, 2);
    try loop.timer_arm(&timer, max, 0);
    try std.testing.expectEqual(max, timer.deadline_ns);
    log.stop_loop = &loop;
    log.stop_phase = @backingInt(Phase.check);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 10), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), entry.fired);
    log.stop_loop = null;
    try close_and_drain_one(&loop, &timer);

    log.len = 0;
    try clock.set(max);
    loop.update_time();
    try init_and_register(&loop, &timer, &entry, &log, 3);
    try loop.timer_arm(&timer, 0, 10);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), entry.fired);
    try std.testing.expectEqual(max, timer.deadline_ns);
    try std.testing.expect(timer.is_armed());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), entry.fired);
    try std.testing.expectEqual(max, timer.deadline_ns);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), entry.fired);
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try loop.timer_stop(&timer);
    try close_and_drain_one(&loop, &timer);
}

test "Timer loop: poll timeout equals remaining time to earliest timer" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &clock, &log);
    defer loop.deinit(std.testing.allocator);
    log.stop_loop = &loop;
    log.stop_phase = @backingInt(Phase.check);
    var entries: [2]TimerEntry = undefined;
    var timers: [2]Timer = undefined;
    try init_and_register(&loop, &timers[0], &entries[0], &log, 1);
    try init_and_register(&loop, &timers[1], &entries[1], &log, 2);
    try loop.timer_arm(&timers[0], 100, 0);
    try loop.timer_arm(&timers[1], 40, 0);

    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 40), loop.backend.last_timeout_ns);

    clock.advance(25);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 15), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), log.len);
    log.stop_loop = null;
    try close_and_drain(&loop, &timers);
}

test "Timer loop: timer_arm rejects capacity overflow and closing handles" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .timer_capacity_max = 2,
        .phase_hook = TimerLog.phase_hook,
        .phase_hook_context = &log,
    });
    defer loop.deinit(std.testing.allocator);
    var entries: [3]TimerEntry = undefined;
    var timers: [3]Timer = undefined;
    for (&timers, &entries, 0..) |*t, *e, i| {
        try init_and_register(&loop, t, e, &log, @intCast(i + 1));
    }

    try loop.timer_arm(&timers[0], 100, 0);
    try loop.timer_arm(&timers[1], 200, 0);
    try std.testing.expectError(error.QueueFull, loop.timer_arm(&timers[2], 50, 0));
    try std.testing.expect(!timers[2].is_armed());
    try loop.timer_stop(&timers[1]);
    try std.testing.expect(!timers[1].is_armed());
    try loop.timer_arm(&timers[2], 50, 0);
    try std.testing.expect(timers[2].is_armed());

    try loop.close_handle(&timers[0].handle);
    try std.testing.expectError(error.Closing, loop.timer_arm(&timers[0], 5, 0));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), log.close_calls);
    try std.testing.expect(!timers[0].handle.slot.is_valid());
    try std.testing.expect(loop.alive());

    try loop.timer_stop(&timers[2]);
    try std.testing.expect(!loop.alive());
    try close_and_drain(&loop, &timers);
    try std.testing.expectEqual(@as(usize, 3), log.close_calls);
}

test "Timer loop: timer_batch_max bounds due timers per iteration" {
    const io = std.testing.io;
    var clock: support.Clock = .{};
    var log: TimerLog = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{
        .timer_batch_max = 2,
        .phase_hook = TimerLog.phase_hook,
        .phase_hook_context = &log,
    });
    defer loop.deinit(std.testing.allocator);
    var entries: [4]TimerEntry = undefined;
    var timers: [4]Timer = undefined;
    for (&timers, &entries, 0..) |*t, *e, i| {
        try init_and_register(&loop, t, e, &log, @intCast(i + 1));
        try loop.timer_arm(t, @intCast((i + 1) * 10), 0);
    }

    try clock.set(100);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..2], &.{ 1, 2 }));
    try std.testing.expectEqual(@as(usize, 0), entries[2].fired);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), log.len);
    try std.testing.expect(std.mem.eql(u64, log.order[0..4], &.{ 1, 2, 3, 4 }));
    try std.testing.expectEqual(@as(usize, 1), entries[2].fired);
    try std.testing.expectEqual(@as(usize, 1), entries[3].fired);
    try close_and_drain(&loop, &timers);
}
