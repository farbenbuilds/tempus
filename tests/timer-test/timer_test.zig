const std = @import("std");
const tempus = @import("tempus");

const handle = tempus.handle;

const timer = tempus.timer;

const Timer = tempus.Timer;

const TimerHeap = tempus.TimerHeap;

const TimerHotEntry = tempus.TimerHotEntry;

fn noop_timer_callback(_: *Timer) void {}

fn noop_close_callback(_: *tempus.Handle) void {}

fn init_timer(t: *Timer, slot_index: u32, slot_generation: u32) void {
    t.init_in_place(noop_timer_callback, noop_close_callback, null);
    t.handle.slot = .{ .index = slot_index, .generation = slot_generation };
}

fn timer_hot(slot_index: u32) !handle.HotRecord {
    const slot: handle.SlotId = .{ .index = slot_index, .generation = 3 };
    const transition = try handle.transition_register(.{}, slot, .timer, false);
    return transition.hot;
}

fn heap_ordered(parent: TimerHotEntry, child: TimerHotEntry, next_sequence: u64) bool {
    if (parent.deadline_ns != child.deadline_ns) return parent.deadline_ns < child.deadline_ns;
    if (parent.sequence == child.sequence) return true;
    // Age relative to the next sequence is a strict total order over u64.
    return (next_sequence -% parent.sequence) > (next_sequence -% child.sequence);
}

fn expect_heap_invariants(heap: *const TimerHeap) !void {
    try std.testing.expect(heap.len <= heap.capacity_max);
    var i: u32 = 0;
    while (i < heap.len) : (i += 1) {
        const entry_timer = heap.timers[i] orelse return error.NullTimerInHeap;
        try std.testing.expectEqual(i, entry_timer.heap_index);
        try std.testing.expectEqual(entry_timer.handle.slot.index, heap.entries[i].slot_index);
        try std.testing.expectEqual(entry_timer.handle.slot.generation, heap.entries[i].generation);
        if (i == 0) continue;
        const parent_index = (i - 1) / 2;
        try std.testing.expect(heap_ordered(heap.entries[parent_index], heap.entries[i], heap.sequence_next));
    }

    var tail: u32 = heap.len;
    while (tail < heap.capacity_max) : (tail += 1) {
        try std.testing.expect(heap.timers[tail] == null);
    }
}

const Probe = struct {
    calls: usize = 0,

    fn timer_callback(t: *Timer) void {
        const probe: *Probe = @ptrCast(@alignCast(t.userdata.?));
        probe.calls += 1;
    }

    fn close_callback(h: *tempus.Handle) void {
        const probe: *Probe = @ptrCast(@alignCast(h.userdata.?));
        probe.calls += 1;
    }
};

test "Timer: HotEntry layout matches the fixed 24-byte hot record" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(TimerHotEntry));
    try std.testing.expect(@alignOf(TimerHotEntry) >= 4);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(TimerHotEntry, "deadline_ns"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(TimerHotEntry, "sequence"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(TimerHotEntry, "slot_index"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(TimerHotEntry, "generation"));
}

test "Timer: init_in_place resets caller-owned fields and EffectSet tracks bits" {
    var marker: usize = 17;
    var t: Timer = undefined;
    var previous_timer: Timer = .{};
    var next_timer: Timer = .{};
    t.deadline_ns = 99;
    t.repeat_ns = 88;
    t.sequence = 77;
    t.heap_index = 4;
    t.pending_prev = &previous_timer;
    t.pending_next = &next_timer;
    t.pending_queued = true;
    t.callback = null;
    t.userdata = null;
    t.handle.slot = .{ .index = 2, .generation = 5 };

    t.init_in_place(noop_timer_callback, noop_close_callback, &marker);
    try std.testing.expect(t.callback == noop_timer_callback);
    const raw = t.userdata orelse return error.MissingUserdata;
    const recovered: *usize = @ptrCast(@alignCast(raw));
    try std.testing.expectEqual(@as(*usize, &marker), recovered);
    try std.testing.expectEqual(@as(u64, 0), t.deadline_ns);
    try std.testing.expectEqual(@as(u64, 0), t.repeat_ns);
    try std.testing.expectEqual(@as(u64, 0), t.sequence);
    try std.testing.expectEqual(timer.no_index, t.heap_index);
    try std.testing.expect(t.pending_prev == null);
    try std.testing.expect(t.pending_next == null);
    try std.testing.expect(!t.pending_queued);
    try std.testing.expect(!t.is_armed());
    try std.testing.expectEqual(handle.HandleKind.timer, t.handle.kind);
    try std.testing.expectEqualDeep(handle.SlotId.invalid, t.handle.slot);

    var effects = timer.EffectSet.empty;
    try std.testing.expect(effects.is_empty());
    try std.testing.expect(!effects.has(.heap_arm));
    effects.add(.heap_arm);
    effects.add(.invoke_timer_callback);
    try std.testing.expect(!effects.is_empty());
    try std.testing.expect(effects.has(.heap_arm));
    try std.testing.expect(effects.has(.invoke_timer_callback));
    try std.testing.expect(!effects.has(.heap_rearm));
    try std.testing.expect(!effects.has(.heap_disarm));
    try std.testing.expect(!effects.has(.deactivate_handle));
}

test "Timer: heap init rejects zero capacity and sequence advances with wrap" {
    var heap: TimerHeap = .{};
    try std.testing.expectError(error.InvalidArgument, heap.init_in_place(std.testing.allocator, 0));
    try heap.init_in_place(std.testing.allocator, 3);
    defer heap.deinit(std.testing.allocator);
    try std.testing.expect(heap.is_empty());
    try std.testing.expectEqual(@as(u32, 0), heap.count());
    try std.testing.expectEqual(@as(u32, 3), heap.capacity());
    try std.testing.expect(heap.peek_deadline_ns() == null);
    try std.testing.expect(heap.next_timeout_ns(10) == null);
    try std.testing.expect(heap.pop_due(10) == null);
    try std.testing.expectEqual(@as(u64, 1), heap.next_sequence());
    try std.testing.expectEqual(@as(u64, 2), heap.next_sequence());

    heap.sequence_next = std.math.maxInt(u64);
    try std.testing.expectEqual(std.math.maxInt(u64), heap.next_sequence());
    try std.testing.expectEqual(@as(u64, 0), heap.next_sequence());
    try std.testing.expectEqual(@as(u64, 1), heap.next_sequence());
}

test "Timer: heap orders by deadline regardless of insertion order" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 5);
    defer heap.deinit(std.testing.allocator);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    var t2: Timer = undefined;
    var t3: Timer = undefined;
    var t4: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);
    init_timer(&t2, 3, 1);
    init_timer(&t3, 4, 1);
    init_timer(&t4, 5, 1);

    try heap.arm(&t0, 50, 0);
    try heap.arm(&t1, 10, 0);
    try heap.arm(&t2, 30, 0);
    try heap.arm(&t3, 10, 0);
    try heap.arm(&t4, 20, 0);
    try std.testing.expectEqual(@as(u32, 5), heap.count());
    try std.testing.expectEqual(@as(?u64, 10), heap.peek_deadline_ns());
    try expect_heap_invariants(&heap);

    const expected = [_]*Timer{ &t1, &t3, &t4, &t2, &t0 };
    for (expected) |want| {
        const got = heap.pop_due(100) orelse return error.ExpectedDueTimer;
        try std.testing.expect(got == want);
        try std.testing.expectEqual(timer.no_index, got.heap_index);
    }
    try std.testing.expect(heap.is_empty());
    try expect_heap_invariants(&heap);
}

test "Timer: identical deadlines keep FIFO order across sequence wrap" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 2);
    defer heap.deinit(std.testing.allocator);
    var older: Timer = undefined;
    var newer: Timer = undefined;
    init_timer(&older, 1, 1);
    init_timer(&newer, 2, 1);

    heap.sequence_next = std.math.maxInt(u64);
    try heap.arm(&older, 75, 0);
    try std.testing.expectEqual(std.math.maxInt(u64), older.sequence);
    try heap.arm(&newer, 75, 0);
    try std.testing.expectEqual(@as(u64, 0), newer.sequence);
    try expect_heap_invariants(&heap);
    const first = heap.pop_due(75) orelse return error.ExpectedDueTimer;
    try std.testing.expect(first == &older);
    const second = heap.pop_due(75) orelse return error.ExpectedDueTimer;
    try std.testing.expect(second == &newer);
    try expect_heap_invariants(&heap);
}

test "Timer: rearm moves armed timers in place without extra capacity" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 3);
    defer heap.deinit(std.testing.allocator);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    var t2: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);
    init_timer(&t2, 3, 1);

    try heap.arm(&t0, 40, 0);
    try heap.arm(&t1, 10, 0);
    try heap.arm(&t2, 20, 0);
    try expect_heap_invariants(&heap);

    try heap.arm(&t0, 5, 100);
    try std.testing.expectEqual(@as(u32, 3), heap.count());
    try std.testing.expectEqual(@as(?u64, 5), heap.peek_deadline_ns());
    try std.testing.expectEqual(@as(u64, 100), t0.repeat_ns);
    try std.testing.expectEqual(@as(u64, 4), t0.sequence);
    try expect_heap_invariants(&heap);

    heap.rearm(&t2, 50, 7);
    try std.testing.expectEqual(@as(u32, 3), heap.count());
    try std.testing.expectEqual(@as(u64, 5), t2.sequence);
    try std.testing.expectEqual(@as(u64, 7), t2.repeat_ns);
    try expect_heap_invariants(&heap);

    const order = [_]*Timer{ &t0, &t1, &t2 };
    for (order) |want| {
        const got = heap.pop_due(100) orelse return error.ExpectedDueTimer;
        try std.testing.expect(got == want);
    }
    try std.testing.expect(heap.is_empty());
}

test "Timer: disarm removes middle entries idempotently and frees capacity" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 5);
    defer heap.deinit(std.testing.allocator);
    var timers: [5]Timer = undefined;
    const deadlines = [_]u64{ 10, 20, 30, 40, 50 };
    for (&timers, 0..) |*t, i| {
        init_timer(t, @intCast(i + 1), 1);
        try heap.arm(t, deadlines[i], 0);
    }

    try std.testing.expect(heap.disarm(&timers[2]));
    try std.testing.expect(!timers[2].is_armed());
    try std.testing.expectEqual(timer.no_index, timers[2].heap_index);
    try std.testing.expectEqual(@as(u32, 4), heap.count());
    try std.testing.expect(!heap.disarm(&timers[2]));
    try expect_heap_invariants(&heap);
    try std.testing.expect(heap.disarm(&timers[0]));
    try std.testing.expect(heap.disarm(&timers[4]));
    try std.testing.expectEqual(@as(u32, 2), heap.count());
    try std.testing.expectEqual(@as(?u64, 20), heap.peek_deadline_ns());
    try expect_heap_invariants(&heap);

    try heap.arm(&timers[2], 15, 0);
    try std.testing.expectEqual(@as(?u64, 15), heap.peek_deadline_ns());
    try expect_heap_invariants(&heap);

    var extra: Timer = undefined;
    init_timer(&extra, 6, 1);
    try heap.arm(&extra, 25, 0);
    try std.testing.expectEqual(@as(u32, 4), heap.count());
    try expect_heap_invariants(&heap);

    const expected = [_]*Timer{ &timers[2], &timers[1], &extra, &timers[3] };
    for (expected) |want| {
        const got = heap.pop_due(100) orelse return error.ExpectedDueTimer;
        try std.testing.expect(got == want);
    }
}

test "Timer: disarm_handle finds a timer by handle address and reports misses" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 4);
    defer heap.deinit(std.testing.allocator);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    var unknown: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);
    init_timer(&unknown, 3, 1);
    try heap.arm(&t0, 30, 0);
    try heap.arm(&t1, 10, 0);

    try std.testing.expect(!heap.disarm_handle(&unknown.handle));
    try std.testing.expectEqual(@as(u32, 2), heap.count());
    try std.testing.expect(heap.disarm_handle(&t0.handle));
    try std.testing.expect(!t0.is_armed());
    try std.testing.expect(t1.is_armed());
    try std.testing.expect(!heap.disarm_handle(&t0.handle));
    try std.testing.expectEqual(@as(u32, 1), heap.count());
    try expect_heap_invariants(&heap);
    try std.testing.expect(heap.disarm(&t1));
}

test "Timer: full heap rejects new timers without arming them" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 2);
    defer heap.deinit(std.testing.allocator);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    var t2: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);
    init_timer(&t2, 3, 1);
    try heap.arm(&t0, 10, 0);
    try heap.arm(&t1, 20, 0);

    try std.testing.expectError(error.QueueFull, heap.arm(&t2, 5, 3));
    try std.testing.expect(!t2.is_armed());
    try std.testing.expectEqual(timer.no_index, t2.heap_index);
    try std.testing.expectEqual(@as(u64, 0), t2.deadline_ns);
    try std.testing.expectEqual(@as(u64, 0), t2.repeat_ns);
    try std.testing.expectEqual(@as(u64, 0), t2.sequence);
    try std.testing.expectEqual(@as(u32, 2), heap.count());
    try expect_heap_invariants(&heap);

    try std.testing.expect(heap.disarm(&t0));
    try heap.arm(&t2, 5, 3);
    try std.testing.expect(t2.is_armed());
    try std.testing.expectEqual(@as(u64, 3), t2.sequence);
    try std.testing.expectEqual(@as(?u64, 5), heap.peek_deadline_ns());
    try expect_heap_invariants(&heap);
    try std.testing.expect(heap.disarm(&t2));
    try std.testing.expect(heap.disarm(&t1));
    try std.testing.expect(heap.is_empty());
}

test "Timer: next_timeout_ns and pop_due honor deadline boundaries" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 4);
    defer heap.deinit(std.testing.allocator);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    var t2: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);
    init_timer(&t2, 3, 1);
    try heap.arm(&t0, 10, 0);
    try heap.arm(&t1, 20, 0);
    try heap.arm(&t2, 300, 0);

    try std.testing.expectEqual(@as(?u64, 6), heap.next_timeout_ns(4));
    try std.testing.expectEqual(@as(?u64, 0), heap.next_timeout_ns(10));
    try std.testing.expectEqual(@as(?u64, 0), heap.next_timeout_ns(99));
    try std.testing.expect(heap.pop_due(9) == null);

    const first = heap.pop_due(10) orelse return error.ExpectedDueTimer;
    try std.testing.expect(first == &t0);
    try std.testing.expectEqual(@as(?u64, 10), heap.next_timeout_ns(10));
    const second = heap.pop_due(20) orelse return error.ExpectedDueTimer;
    try std.testing.expect(second == &t1);
    try std.testing.expect(heap.pop_due(20) == null);
    try std.testing.expectEqual(@as(?u64, 280), heap.next_timeout_ns(20));
    const third = heap.pop_due(300) orelse return error.ExpectedDueTimer;
    try std.testing.expect(third == &t2);
    try std.testing.expect(heap.peek_deadline_ns() == null);
    try std.testing.expect(heap.next_timeout_ns(300) == null);
}

test "Timer: transition_arm activates idle and rearms active timers" {
    const idle = try timer_hot(1);
    const armed = try timer.transition_arm(idle, 1000, 50, 0, 7);
    try std.testing.expectEqual(@as(u64, 1050), armed.deadline_ns);
    try std.testing.expectEqual(@as(u64, 0), armed.repeat_ns);
    try std.testing.expectEqual(@as(u64, 7), armed.sequence);
    try std.testing.expect(armed.effects.has(.heap_arm));
    try std.testing.expect(!armed.effects.has(.heap_rearm));
    try std.testing.expectEqual(handle.State.active, armed.handle_transition.hot.get_state());
    try std.testing.expectEqual(@as(i8, 1), armed.handle_transition.alive_delta);
    try std.testing.expect(armed.handle_transition.effects.is_empty());

    const rearmed = try timer.transition_arm(armed.handle_transition.hot, 2000, 25, 100, 8);
    try std.testing.expectEqual(@as(u64, 2025), rearmed.deadline_ns);
    try std.testing.expectEqual(@as(u64, 100), rearmed.repeat_ns);
    try std.testing.expectEqual(@as(u64, 8), rearmed.sequence);
    try std.testing.expect(rearmed.effects.has(.heap_rearm));
    try std.testing.expect(!rearmed.effects.has(.heap_arm));
    try std.testing.expectEqual(handle.State.active, rearmed.handle_transition.hot.get_state());
    try std.testing.expectEqual(@as(i8, 0), rearmed.handle_transition.alive_delta);
}

test "Timer: transition_arm rejects non-timer, unused, closing, and closed handles" {
    const idle = try timer_hot(1);
    try std.testing.expectError(error.InvalidArgument, timer.transition_arm(.{}, 0, 10, 0, 1));
    const stream_slot: handle.SlotId = .{ .index = 2, .generation = 3 };
    const stream_hot = (try handle.transition_register(.{}, stream_slot, .stream, false)).hot;
    try std.testing.expectError(error.InvalidArgument, timer.transition_arm(stream_hot, 0, 10, 0, 1));
    const closing = (try handle.transition_request_close(idle)).hot;
    try std.testing.expectError(error.Closing, timer.transition_arm(closing, 0, 10, 0, 1));
    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.Closing, timer.transition_arm(closed, 0, 10, 0, 1));
}

test "Timer: transition_fire deactivates one-shots and rearms repeats" {
    const idle = try timer_hot(1);
    const active = (try handle.transition_activate(idle)).hot;
    const one_shot = try timer.transition_fire(active, 500, 0, 9);
    try std.testing.expect(one_shot.next_deadline_ns == null);
    try std.testing.expectEqual(@as(u64, 9), one_shot.next_sequence);
    try std.testing.expect(one_shot.effects.has(.invoke_timer_callback));
    try std.testing.expect(one_shot.effects.has(.deactivate_handle));
    try std.testing.expect(!one_shot.effects.has(.heap_rearm));
    const deactivated = one_shot.handle_transition orelse return error.MissingHandleTransition;
    try std.testing.expectEqual(handle.State.idle, deactivated.hot.get_state());
    try std.testing.expectEqual(@as(i8, -1), deactivated.alive_delta);

    const repeat_one = try timer.transition_fire(active, 500, 125, 10);
    try std.testing.expectEqual(@as(?u64, 625), repeat_one.next_deadline_ns);
    try std.testing.expectEqual(@as(u64, 10), repeat_one.next_sequence);
    try std.testing.expect(repeat_one.handle_transition == null);
    try std.testing.expect(repeat_one.effects.has(.heap_rearm));
    try std.testing.expect(repeat_one.effects.has(.invoke_timer_callback));
    try std.testing.expect(!repeat_one.effects.has(.deactivate_handle));

    const repeat_two = try timer.transition_fire(active, repeat_one.next_deadline_ns.?, 125, 11);
    try std.testing.expectEqual(@as(?u64, 750), repeat_two.next_deadline_ns);
    try std.testing.expectEqual(@as(u64, 11), repeat_two.next_sequence);
}

test "Timer: transition_fire rejects inactive, non-timer, and closing handles" {
    const idle = try timer_hot(1);
    try std.testing.expectError(error.InvalidArgument, timer.transition_fire(.{}, 0, 0, 1));
    try std.testing.expectError(error.InvalidArgument, timer.transition_fire(idle, 0, 0, 1));
    const stream_slot: handle.SlotId = .{ .index = 2, .generation = 3 };
    const stream_hot = (try handle.transition_register(.{}, stream_slot, .stream, false)).hot;
    const active_stream = (try handle.transition_activate(stream_hot)).hot;
    try std.testing.expectError(error.InvalidArgument, timer.transition_fire(active_stream, 0, 0, 1));
    const closing = (try handle.transition_request_close(idle)).hot;
    try std.testing.expectError(error.Closing, timer.transition_fire(closing, 0, 0, 1));
    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.Closing, timer.transition_fire(closed, 0, 0, 1));
}

test "Timer: transition_disarm is idempotent and deactivates active handles" {
    const idle = try timer_hot(1);
    const active = (try handle.transition_activate(idle)).hot;
    const armed_active = try timer.transition_disarm(active, true);
    try std.testing.expect(armed_active.effects.has(.heap_disarm));
    try std.testing.expect(armed_active.effects.has(.deactivate_handle));
    const deactivated = armed_active.handle_transition orelse return error.MissingHandleTransition;
    try std.testing.expectEqual(handle.State.idle, deactivated.hot.get_state());
    try std.testing.expectEqual(@as(i8, -1), deactivated.alive_delta);

    const already_idle = try timer.transition_disarm(idle, true);
    try std.testing.expect(already_idle.effects.has(.heap_disarm));
    try std.testing.expect(!already_idle.effects.has(.deactivate_handle));
    try std.testing.expect(already_idle.handle_transition == null);

    const unarmed_active = try timer.transition_disarm(active, false);
    try std.testing.expect(unarmed_active.effects.is_empty());
    try std.testing.expect(unarmed_active.handle_transition == null);
    const unarmed_idle = try timer.transition_disarm(idle, false);
    try std.testing.expect(unarmed_idle.effects.is_empty());
    try std.testing.expect(unarmed_idle.handle_transition == null);

    try std.testing.expectError(error.InvalidArgument, timer.transition_disarm(.{}, true));
    const stream_slot: handle.SlotId = .{ .index = 2, .generation = 3 };
    const stream_hot = (try handle.transition_register(.{}, stream_slot, .stream, false)).hot;
    try std.testing.expectError(error.InvalidArgument, timer.transition_disarm(stream_hot, true));
}

test "Timer: transition_disarm rejects closing, closed, and unused handles" {
    const idle = try timer_hot(1);
    const closing = (try handle.transition_request_close(idle)).hot;
    const closed = (try handle.transition_complete_close(closing)).hot;
    for ([_]bool{ false, true }) |armed| {
        try std.testing.expectError(error.Closing, timer.transition_disarm(closing, armed));
        try std.testing.expectError(error.Closing, timer.transition_disarm(closed, armed));
        try std.testing.expectError(error.InvalidArgument, timer.transition_disarm(.{}, armed));
    }

    const unused_timer: handle.HotRecord = .{ .kind = @backingInt(handle.HandleKind.timer) };
    try std.testing.expectEqual(handle.State.unused, unused_timer.get_state());
    try std.testing.expectEqual(handle.HandleKind.timer, unused_timer.get_kind());
    for ([_]bool{ false, true }) |armed| {
        try std.testing.expectError(error.InvalidArgument, timer.transition_disarm(unused_timer, armed));
    }
}

test "Timer: boundary deadlines saturate without wrap or panic" {
    const max = std.math.maxInt(u64);
    const idle = try timer_hot(1);
    const near = try timer.transition_arm(idle, max - 10, 5, 0, 1);
    try std.testing.expectEqual(max - 5, near.deadline_ns);
    const at_max = try timer.transition_arm(idle, max, 10, 100, 2);
    try std.testing.expectEqual(max, at_max.deadline_ns);
    const from_one = try timer.transition_arm(idle, 1, max, 0, 3);
    try std.testing.expectEqual(max, from_one.deadline_ns);
    const immediate = try timer.transition_arm(idle, 0, 0, 0, 4);
    try std.testing.expectEqual(@as(u64, 0), immediate.deadline_ns);
    const repeat = try timer.transition_fire(at_max.handle_transition.hot, at_max.deadline_ns, at_max.repeat_ns, 5);
    try std.testing.expectEqual(@as(?u64, max), repeat.next_deadline_ns);
    try std.testing.expect(repeat.effects.has(.heap_rearm));
    const saturating = try timer.transition_fire(near.handle_transition.hot, near.deadline_ns, 100, 6);
    try std.testing.expectEqual(@as(?u64, max), saturating.next_deadline_ns);
}

test "Timer: heap boundary clocks fire at zero and maxInt deadlines" {
    var heap: TimerHeap = .{};
    try heap.init_in_place(std.testing.allocator, 4);
    defer heap.deinit(std.testing.allocator);
    const max = std.math.maxInt(u64);
    var t0: Timer = undefined;
    var t1: Timer = undefined;
    init_timer(&t0, 1, 1);
    init_timer(&t1, 2, 1);

    try heap.arm(&t0, 0, 0);
    const immediate = heap.pop_due(0) orelse return error.ExpectedDueTimer;
    try std.testing.expect(immediate == &t0);

    try heap.arm(&t1, max, 125);
    try std.testing.expectEqual(@as(?u64, 10), heap.next_timeout_ns(max - 10));
    try std.testing.expectEqual(@as(?u64, 0), heap.next_timeout_ns(max));
    try std.testing.expect(heap.pop_due(max - 1) == null);
    heap.rearm(&t1, max, 125);
    const at_max = heap.pop_due(max) orelse return error.ExpectedDueTimer;
    try std.testing.expect(at_max == &t1);
    try std.testing.expect(heap.is_empty());
}

test "Timer: pure transitions request effects without invoking callbacks" {
    var probe: Probe = .{};
    var t: Timer = undefined;
    t.init_in_place(Probe.timer_callback, Probe.close_callback, &probe);
    const idle = try timer_hot(1);
    const armed = try timer.transition_arm(idle, 100, 10, 5, 1);
    const fired = try timer.transition_fire(armed.handle_transition.hot, armed.deadline_ns, armed.repeat_ns, 2);
    const disarmed = try timer.transition_disarm(armed.handle_transition.hot, true);

    try std.testing.expect(armed.effects.has(.heap_arm));
    try std.testing.expect(fired.effects.has(.invoke_timer_callback));
    try std.testing.expect(disarmed.effects.has(.heap_disarm));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(t.callback == Probe.timer_callback);
}
