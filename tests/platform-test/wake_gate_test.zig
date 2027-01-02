const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const wake_gate = tempus.platform.wake_gate;
const State = wake_gate.State;
const WakeGate = wake_gate.WakeGate;
const WakeMetrics = wake_gate.WakeMetrics;
const WakeHint = wake_gate.WakeHint;
const Counter = std.atomic.Value(wake_gate.AtomicCounter);
const io = std.testing.io;

const producer_count: usize = 4;
const producer_iterations: usize = 256;
const stress_total: u32 = @intCast(producer_count * producer_iterations);
const start_timeout_ns: u64 = 5 * std.time.ns_per_s;
const watchdog_timeout_ns: u64 = 10 * std.time.ns_per_s;
const wait_timeout_ns: u64 = 20 * std.time.ns_per_s;

const zero_counter: Counter = .init(0);

const SharedSlots = struct {
    slots: [producer_count]Counter = @splat(zero_counter),

    fn count(self: *SharedSlots, index: usize) *Counter {
        return &self.slots[index];
    }
};

const PaddedCounter = struct {
    count: Counter align(std.atomic.cache_line) = .init(0),
    padding: [std.atomic.cache_line - @sizeOf(Counter)]u8 = @splat(0),
};

const PaddedSlots = struct {
    slots: [producer_count]PaddedCounter = @splat(.{}),

    fn count(self: *PaddedSlots, index: usize) *Counter {
        return &self.slots[index].count;
    }
};

const Contention = struct {
    gate: WakeGate = .{},
    published: std.atomic.Value(u32) = .init(0),
    waiter: std.atomic.Value(u32) = .init(0),
    timed_out: std.atomic.Value(bool) = .init(false),
    io: std.Io,
};

const WatchdogWake = struct {
    fn wake(context: ?*anyopaque) void {
        const contention: *Contention = @ptrCast(@alignCast(context.?));
        contention.timed_out.store(true, .release);
        _ = contention.waiter.fetchAdd(1, .seq_cst);
        contention.io.futexWake(u32, &contention.waiter.raw, 1);
    }
};

fn StressWorker(comptime Slots: type) type {
    return struct {
        contention: *Contention,
        slots: *Slots,
        start: *support.FutexGate,
        errors: *std.atomic.Value(u32),
        index: usize,

        fn run(self: *@This()) void {
            if (!self.start.wait(self.contention.io, start_timeout_ns)) {
                _ = self.errors.fetchAdd(1, .acq_rel);
                return;
            }
            const counter = self.slots.count(self.index);
            var iteration: usize = 0;
            while (iteration < producer_iterations) : (iteration += 1) {
                _ = counter.fetchAdd(1, .release);
                _ = self.contention.published.fetchAdd(1, .release);
                if (self.contention.gate.notify()) {
                    _ = self.contention.waiter.fetchAdd(1, .seq_cst);
                    self.contention.io.futexWake(u32, &self.contention.waiter.raw, 1);
                }
            }
        }
    };
}

fn consume_published(contention: *Contention, total: u32) !void {
    var consumed: u32 = 0;
    while (consumed < total) {
        if (contention.timed_out.load(.acquire)) return error.WatchdogFired;
        const available = contention.published.load(.acquire);
        if (available > consumed) {
            consumed = available;
            continue;
        }
        const epoch = contention.waiter.load(.seq_cst);
        if (!contention.gate.enter_sleep()) continue;
        contention.io.futexWaitTimeout(u32, &contention.waiter.raw, epoch, .{
            .duration = .{ .raw = .fromNanoseconds(@intCast(wait_timeout_ns)), .clock = .awake },
        }) catch |err| switch (err) {
            error.Canceled => {},
        };
        contention.gate.exit_sleep();
    }
}

fn run_contention_stress(comptime Slots: type, slots: *Slots) !void {
    const Worker = StressWorker(Slots);
    var contention: Contention = .{ .io = io };
    var start: support.FutexGate = .{};
    var errors = std.atomic.Value(u32).init(0);
    var workers: [producer_count]Worker = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{
            .contention = &contention,
            .slots = slots,
            .start = &start,
            .errors = &errors,
            .index = index,
        };
    }
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &contention, WatchdogWake.wake);
    defer watchdog.stop(io);
    var threads: [producer_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, Worker.run, .{&workers[spawned]});
    }
    start.open(io);
    try consume_published(&contention, stress_total);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    try std.testing.expectEqual(@as(u32, 0), errors.load(.acquire));
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(!contention.timed_out.load(.acquire));
    try std.testing.expectEqual(stress_total, contention.published.load(.acquire));
    try std.testing.expect(!contention.gate.is_sleeping_for_test());
    for (0..producer_count) |index| {
        try std.testing.expectEqual(
            @as(wake_gate.AtomicCounter, @intCast(producer_iterations)),
            slots.count(index).load(.acquire),
        );
    }
}

test "WakeGate: pure transition table covers every state and event pair" {
    const states = [_]State{ .awake, .notified, .sleeping };
    const notify_expected = [_]wake_gate.NotifyOutcome{
        .{ .next = .notified, .wake_required = false },
        .{ .next = .notified, .wake_required = false },
        .{ .next = .notified, .wake_required = true },
    };
    const sleep_expected = [_]wake_gate.SleepOutcome{
        .{ .next = .sleeping, .may_block = true, .reentrant = false },
        .{ .next = .awake, .may_block = false, .reentrant = false },
        .{ .next = .sleeping, .may_block = false, .reentrant = true },
    };
    const exit_expected = [_]wake_gate.ExitSleepOutcome{
        .{ .next = .awake, .valid = false },
        .{ .next = .notified, .valid = true },
        .{ .next = .awake, .valid = true },
    };
    const consume_expected = [_]wake_gate.ConsumeAwakeOutcome{
        .{ .next = .awake, .consumed = false },
        .{ .next = .awake, .consumed = true },
        .{ .next = .sleeping, .consumed = false },
    };
    for (states, 0..) |state, index| {
        const notified = wake_gate.transition_notify(state);
        try std.testing.expectEqual(notify_expected[index].next, notified.next);
        try std.testing.expectEqual(notify_expected[index].wake_required, notified.wake_required);
        const sleep = wake_gate.transition_enter_sleep(state);
        try std.testing.expectEqual(sleep_expected[index].next, sleep.next);
        try std.testing.expectEqual(sleep_expected[index].may_block, sleep.may_block);
        try std.testing.expectEqual(sleep_expected[index].reentrant, sleep.reentrant);
        const exited = wake_gate.transition_exit_sleep(state);
        try std.testing.expectEqual(exit_expected[index].next, exited.next);
        try std.testing.expectEqual(exit_expected[index].valid, exited.valid);
        const consumed = wake_gate.transition_consume_awake(state);
        try std.testing.expectEqual(consume_expected[index].next, consumed.next);
        try std.testing.expectEqual(consume_expected[index].consumed, consumed.consumed);
    }
    try std.testing.expectEqual(@as(u8, 0), @backingInt(State.awake));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(State.notified));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(State.sleeping));
}

test "WakeGate: atomic transitions coalesce notifications and downgrade sleep" {
    var gate: WakeGate = .{};
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(!gate.is_sleeping_for_test());
    try std.testing.expect(!gate.consume_awake());
    try std.testing.expect(!gate.notify());
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(!gate.enter_sleep());
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(gate.enter_sleep());
    try std.testing.expect(gate.is_sleeping_for_test());
    try std.testing.expect(gate.notify());
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(!gate.notify());
    try std.testing.expectEqual(State.notified, gate.current_state());
    gate.exit_sleep();
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(gate.consume_awake());
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(!gate.consume_awake());
    try std.testing.expect(!gate.notify());
    try std.testing.expect(gate.consume_awake());
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(!gate.consume_awake());
    try std.testing.expect(gate.enter_sleep());
    gate.exit_sleep();
    try std.testing.expectEqual(State.awake, gate.current_state());
}

test "WakeGate: exit_sleep preserves unobserved notification for later entry or consume" {
    var gate: WakeGate = .{};
    try std.testing.expect(gate.enter_sleep());
    try std.testing.expect(gate.notify());
    gate.exit_sleep();
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(!gate.enter_sleep());
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(!gate.notify());
    try std.testing.expectEqual(State.notified, gate.current_state());
    gate.exit_sleep();
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(gate.consume_awake());
    try std.testing.expectEqual(State.awake, gate.current_state());
}

test "WakeGate: exit_sleep CAS failure preserves racing notification" {
    var gate: WakeGate = .{};
    try std.testing.expect(gate.enter_sleep());
    gate.exit_sleep_cas_race_for_test();
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(!gate.is_sleeping_for_test());
    try std.testing.expect(gate.consume_awake());
    try std.testing.expectEqual(State.awake, gate.current_state());

    try std.testing.expect(gate.enter_sleep());
    gate.exit_sleep();
    try std.testing.expectEqual(State.awake, gate.current_state());
    try std.testing.expect(gate.enter_sleep());
    try std.testing.expect(gate.notify());
    gate.exit_sleep();
    try std.testing.expectEqual(State.notified, gate.current_state());
    try std.testing.expect(gate.consume_awake());
}

test "WakeMetrics: atomic counters accumulate and read back" {
    var metrics: WakeMetrics = .{};
    try std.testing.expectEqual(@as(usize, std.atomic.cache_line), @sizeOf(WakeMetrics));
    try std.testing.expectEqual(@as(usize, std.atomic.cache_line), @alignOf(WakeMetrics));
    try std.testing.expectEqual(@as(u64, 0), metrics.load_calls());
    try std.testing.expectEqual(@as(u64, 0), metrics.load_syscalls());
    metrics.record_call();
    metrics.record_call();
    metrics.record_syscalls(0);
    metrics.record_syscalls(3);
    try std.testing.expectEqual(@as(u64, 2), metrics.load_calls());
    try std.testing.expectEqual(@as(u64, 3), metrics.load_syscalls());
}

test "WakeHint: set, clear, and is_set map to the atomic pending word" {
    var hint: WakeHint = .{};
    try std.testing.expectEqual(@as(usize, std.atomic.cache_line), @sizeOf(WakeHint));
    try std.testing.expectEqual(@as(usize, std.atomic.cache_line), @alignOf(WakeHint));
    try std.testing.expect(!hint.is_set());
    hint.set();
    try std.testing.expect(hint.is_set());
    try std.testing.expect(hint.load(.acquire));
    hint.store(false, .release);
    try std.testing.expect(!hint.is_set());
    hint.store(true, .release);
    try std.testing.expect(hint.load(.acquire));
    hint.clear();
    try std.testing.expect(!hint.is_set());
}

test "WakeGate: layout proofs pin full cache-line records and offsets" {
    const cache_line = std.atomic.cache_line;
    const layout = tempus.layout;
    try std.testing.expectEqual(cache_line, layout.wake_gate_layout.size);
    try std.testing.expectEqual(cache_line, layout.wake_gate_layout.align_value);
    try std.testing.expectEqual(cache_line, @sizeOf(WakeGate));
    try std.testing.expectEqual(cache_line, @alignOf(WakeGate));
    try std.testing.expectEqual(layout.wake_gate_layout.state_offset, @offsetOf(WakeGate, "state"));
    try std.testing.expectEqual(layout.wake_gate_layout.padding_offset, @offsetOf(WakeGate, "padding"));
    try std.testing.expectEqual(cache_line, layout.wake_metrics_layout.size);
    try std.testing.expectEqual(cache_line, layout.wake_metrics_layout.align_value);
    try std.testing.expectEqual(
        layout.wake_metrics_layout.wake_calls_offset,
        @offsetOf(WakeMetrics, "wake_calls"),
    );
    try std.testing.expectEqual(
        layout.wake_metrics_layout.wake_syscalls_offset,
        @offsetOf(WakeMetrics, "wake_syscalls"),
    );
    try std.testing.expectEqual(
        layout.wake_metrics_layout.padding_offset,
        @offsetOf(WakeMetrics, "padding"),
    );
    try std.testing.expectEqual(cache_line, layout.wake_hint_layout.size);
    try std.testing.expectEqual(cache_line, layout.wake_hint_layout.align_value);
    try std.testing.expectEqual(layout.wake_hint_layout.pending_offset, @offsetOf(WakeHint, "pending"));
    try std.testing.expectEqual(layout.wake_hint_layout.padding_offset, @offsetOf(WakeHint, "padding"));
    var gates = [_]WakeGate{ .{}, .{} };
    const first = @intFromPtr(&gates[0]);
    const second = @intFromPtr(&gates[1]);
    try std.testing.expectEqual(@as(usize, 0), first % cache_line);
    try std.testing.expectEqual(@as(usize, 0), second % cache_line);
    try std.testing.expectEqual(@as(usize, cache_line), second - first);
    var metrics = [_]WakeMetrics{ .{}, .{} };
    try std.testing.expectEqual(
        @as(usize, cache_line),
        @intFromPtr(&metrics[1]) - @intFromPtr(&metrics[0]),
    );
    var hints = [_]WakeHint{ .{}, .{} };
    try std.testing.expectEqual(
        @as(usize, cache_line),
        @intFromPtr(&hints[1]) - @intFromPtr(&hints[0]),
    );
}

test "WakeGate: multi-producer shared-line slot contention never loses wakes" {
    var slots: SharedSlots align(std.atomic.cache_line) = .{};
    const base = @intFromPtr(slots.count(0));
    const last = @intFromPtr(slots.count(producer_count - 1));
    try std.testing.expectEqual(@as(usize, 0), base % std.atomic.cache_line);
    try std.testing.expect(last - base < std.atomic.cache_line);
    try run_contention_stress(SharedSlots, &slots);
}

test "WakeGate: multi-producer padded slot contention never loses wakes" {
    var slots: PaddedSlots align(std.atomic.cache_line) = .{};
    const cache_line = std.atomic.cache_line;
    try std.testing.expectEqual(@as(usize, cache_line), @sizeOf(PaddedCounter));
    try std.testing.expectEqual(@as(usize, cache_line), @alignOf(PaddedCounter));
    const base = @intFromPtr(slots.count(0));
    for (0..producer_count) |index| {
        const address = @intFromPtr(slots.count(index));
        try std.testing.expectEqual(@as(usize, 0), address % cache_line);
        try std.testing.expectEqual(base + index * cache_line, address);
    }
    try run_contention_stress(PaddedSlots, &slots);
}
