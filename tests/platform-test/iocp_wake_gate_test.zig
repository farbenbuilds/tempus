const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;
const wake_gate = platform.wake_gate;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) platform.windows else struct {};
const WindowsLoop = if (is_windows_target)
    tempus.LoopType(platform.windows.Backend, platform.windows.MonotonicClock)
else
    void;
const io = std.testing.io;

const waiting_timeout_ns: u64 = 5 * std.time.ns_per_s;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;
const wake_burst: u32 = 8;
const wake_repeats: u32 = 4;
const producer_count: usize = 4;
const awake_iterations: usize = 256;
const blocking_rounds: usize = 4;
const blocking_iterations_per_round: usize = 64;
const awake_total: u32 = @intCast(producer_count * awake_iterations);
const blocking_total: u32 = @intCast(producer_count * blocking_rounds * blocking_iterations_per_round);
const burst_total: u32 = awake_total + blocking_total;
const wake_calls_total: u64 = @as(u64, burst_total) * wake_repeats;

fn pause_wait(attempt: usize) void {
    if (attempt < 8) {
        support.yield_quiet();
        return;
    }
    io.sleep(std.Io.Duration.fromNanoseconds(std.time.ns_per_ms), .awake) catch {}; // Best-effort pause.
}

fn wait_for_sleeping(gate: *const wake_gate.WakeGate) bool {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, @intCast(waiting_timeout_ns));
    var attempt: usize = 0;
    // Bounded by the sleeping-gate deadline below.
    while (!gate.is_sleeping_for_test()) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return false;
        pause_wait(attempt);
        attempt += 1;
    }
    return true;
}

fn wait_for_release(
    progress: *const std.atomic.Value(u32),
    target: u32,
    fired: *const std.atomic.Value(bool),
) bool {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, @intCast(waiting_timeout_ns));
    var attempt: usize = 0;
    // Bounded by the round-release deadline below.
    while (progress.load(.acquire) < target) {
        if (fired.load(.acquire)) return false;
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return false;
        pause_wait(attempt);
        attempt += 1;
    }
    return true;
}

const SleepingWaker = struct {
    backend: *windows.IocpBackend,
    observed_sleep: std.atomic.Value(bool) = .init(false),

    fn run(self: *SleepingWaker) void {
        if (!wait_for_sleeping(&self.backend.wake_gate)) return;
        self.observed_sleep.store(true, .release);
        self.backend.wake();
    }
};

const AwakeProducer = struct {
    backend: *windows.IocpBackend,
    published: *std.atomic.Value(u32),

    fn run(self: *AwakeProducer) void {
        var iteration: usize = 0;
        // Bounded by the fixed per-producer awake-burst count.
        while (iteration < awake_iterations) : (iteration += 1) {
            _ = self.published.fetchAdd(1, .release);
            var repeat: u32 = 0;
            // Back-to-back wakes collapse into the notified gate with no OS wake.
            while (repeat < wake_repeats) : (repeat += 1) self.backend.wake();
        }
    }
};

const RoundReleaser = struct {
    backend: *windows.IocpBackend,
    round_release: *std.atomic.Value(u32),
    completed: *std.atomic.Value(u32),
    fired: *const std.atomic.Value(bool),

    fn run(self: *RoundReleaser) void {
        var round: usize = 0;
        // Bounded by the fixed blocking-sleep contention round count.
        while (round < blocking_rounds) : (round += 1) {
            if (!self.wait_round_ready(@intCast(round * producer_count))) return;
            self.round_release.store(@intCast(round + 1), .release);
        }
    }

    fn wait_round_ready(self: *RoundReleaser, completed_target: u32) bool {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(waiting_timeout_ns));
        var attempt: usize = 0;
        var completed_seen = false;
        // Bounded by the round-ready deadline and fired flag below.
        while (true) {
            if (self.fired.load(.acquire)) return false;
            const completed_now = self.completed.load(.acquire) >= completed_target;
            if (completed_now and self.backend.wake_gate.is_sleeping_for_test()) return true;
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return false;
            if (completed_now != completed_seen) {
                completed_seen = completed_now;
                attempt = 0;
            }
            pause_wait(attempt);
            attempt += 1;
        }
    }
};

const BlockingProducer = struct {
    backend: *windows.IocpBackend,
    published: *std.atomic.Value(u32),
    completed: *std.atomic.Value(u32),
    round_release: *std.atomic.Value(u32),
    fired: *const std.atomic.Value(bool),

    fn run(self: *BlockingProducer) void {
        var round: usize = 0;
        // Bounded by the fixed blocking-sleep contention round count.
        while (round < blocking_rounds) : (round += 1) {
            // All producers start only after the releaser observed sleep, so
            // the first producer wake must issue a gate-admitted OS syscall.
            const target: u32 = @intCast(round + 1);
            if (!wait_for_release(self.round_release, target, self.fired)) return;
            var iteration: usize = 0;
            // Bounded by the fixed per-round iteration count.
            while (iteration < blocking_iterations_per_round) : (iteration += 1) {
                _ = self.published.fetchAdd(1, .release);
                var repeat: u32 = 0;
                // Bounded repeated wakes coalesce after the admitted sleeping wake.
                while (repeat < wake_repeats) : (repeat += 1) self.backend.wake();
            }
            _ = self.completed.fetchAdd(1, .release);
        }
    }
};

const BurstWatchdog = struct {
    backend: *windows.IocpBackend,
    fired: *std.atomic.Value(bool),

    fn wake(context: ?*anyopaque) void {
        const self: *BurstWatchdog = @ptrCast(@alignCast(context.?));
        self.fired.store(true, .release);
        self.backend.wake();
    }
};

fn awake_wake_suppression() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    const initial = backend.metrics();
    try std.testing.expectEqual(@as(u64, 0), initial.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), initial.wake_syscalls);

    var index: u32 = 0;
    // Bounded by the fixed wake burst count.
    while (index < wake_burst) : (index += 1) backend.wake();
    const suppressed = backend.metrics();
    try std.testing.expectEqual(@as(u64, wake_burst), suppressed.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), suppressed.wake_syscalls);
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());

    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const events = try backend.poll(waiting_timeout_ns);
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    try std.testing.expectEqual(@as(usize, 0), events.len);
    try std.testing.expect(elapsed_ns < std.time.ns_per_s);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    const polled = backend.metrics();
    try std.testing.expectEqual(@as(u64, wake_burst), polled.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), polled.wake_syscalls);
    try std.testing.expectEqual(@as(u64, 1), polled.poll_calls);
    try std.testing.expect(polled.poll_syscalls >= 1);
    try std.testing.expectEqual(@as(u64, 0), polled.ready_events);
    try std.testing.expectEqual(polled.poll_syscalls + polled.wake_syscalls, polled.syscalls);
}

fn sleeping_wake_trigger() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var waker: SleepingWaker = .{ .backend = &backend };
    const thread = try std.Thread.spawn(.{}, SleepingWaker.run, .{&waker});
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const events = backend.poll(waiting_timeout_ns) catch |err| {
        thread.join();
        return err;
    };
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    thread.join();
    try std.testing.expect(waker.observed_sleep.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
    try std.testing.expect(elapsed_ns < std.time.ns_per_s);
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    const m = backend.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
    try std.testing.expectEqual(@as(u64, 1), m.wake_syscalls);
    try std.testing.expect(m.poll_syscalls >= 1);
    try std.testing.expectEqual(m.poll_syscalls + m.wake_syscalls, m.syscalls);

    const drained = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 0), drained.len);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
}

fn awake_burst_phase(
    backend: *windows.IocpBackend,
    published: *std.atomic.Value(u32),
    fired: *std.atomic.Value(bool),
) !void {
    const before = backend.metrics();
    var workers: [producer_count]AwakeProducer = undefined;
    for (&workers) |*worker| {
        worker.* = .{ .backend = backend, .published = published };
    }
    var threads: [producer_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, AwakeProducer.run, .{&workers[spawned]});
    }

    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, @intCast(waiting_timeout_ns));
    var observed: u32 = 0;
    var attempt: usize = 0;
    var poll_error: ?tempus.Error = null;
    // Bounded by the monotonic deadline and shared completion condition below.
    while (observed < awake_total) {
        if (fired.load(.acquire)) break;
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) break;
        // Nonblocking polls keep the gate awake so every producer burst coalesces.
        _ = backend.poll(0) catch |err| {
            poll_error = err;
            break;
        };
        const current = published.load(.acquire);
        if (current > observed) {
            observed = current;
            attempt = 0;
        }
        if (observed >= awake_total) break;
        pause_wait(attempt);
        attempt += 1;
    }
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    if (poll_error) |err| return err;
    try std.testing.expect(!fired.load(.acquire));
    try std.testing.expectEqual(awake_total, observed);
    try std.testing.expectEqual(awake_total, published.load(.acquire));
    const after = backend.metrics();
    try std.testing.expectEqual(
        @as(u64, @intCast(awake_total)) * wake_repeats,
        after.wake_calls - before.wake_calls,
    );
    // The loop never blocks in this phase, so the gate cannot admit a syscall.
    try std.testing.expectEqual(@as(u64, 0), after.wake_syscalls - before.wake_syscalls);
}

fn blocking_burst_phase(
    backend: *windows.IocpBackend,
    published: *std.atomic.Value(u32),
    completed: *std.atomic.Value(u32),
    fired: *std.atomic.Value(bool),
) !void {
    const before = backend.metrics();
    var round_release = std.atomic.Value(u32).init(0);
    var workers: [producer_count]BlockingProducer = undefined;
    for (&workers) |*worker| {
        worker.* = .{
            .backend = backend,
            .published = published,
            .completed = completed,
            .round_release = &round_release,
            .fired = fired,
        };
    }
    var threads: [producer_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, BlockingProducer.run, .{&workers[spawned]});
    }
    var releaser: RoundReleaser = .{
        .backend = backend,
        .round_release = &round_release,
        .completed = completed,
        .fired = fired,
    };
    const releaser_thread = try std.Thread.spawn(.{}, RoundReleaser.run, .{&releaser});

    var poll_error: ?tempus.Error = null;
    var round: usize = 0;
    // Bounded by the fixed blocking round count.
    while (round < blocking_rounds) : (round += 1) {
        if (fired.load(.acquire)) break;
        _ = backend.poll(waiting_timeout_ns) catch |err| {
            poll_error = err;
            break;
        };
        // Wait for every producer to finish this round before sleeping again.
        const round_target: u32 = @intCast((round + 1) * producer_count);
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(waiting_timeout_ns));
        var attempt: usize = 0;
        // Bounded by the round-completion deadline below.
        while (completed.load(.acquire) < round_target) {
            if (fired.load(.acquire)) break;
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) break;
            pause_wait(attempt);
            attempt += 1;
        }
        if (completed.load(.acquire) < round_target) break;
        // Clear any pending notification from the round tail before sleeping.
        _ = backend.poll(0) catch |err| {
            poll_error = err;
            break;
        };
    }
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    releaser_thread.join();
    if (poll_error) |err| return err;
    try std.testing.expect(!fired.load(.acquire));
    const expected_completions: u32 = @intCast(producer_count * blocking_rounds);
    try std.testing.expectEqual(expected_completions, completed.load(.acquire));
    try std.testing.expectEqual(burst_total, published.load(.acquire));
    const after = backend.metrics();
    const calls_delta = after.wake_calls - before.wake_calls;
    const syscalls_delta = after.wake_syscalls - before.wake_syscalls;
    try std.testing.expectEqual(
        @as(u64, @intCast(blocking_total)) * wake_repeats,
        calls_delta,
    );
    // Each sleeping round admits at least one OS wake; the rest are suppressed.
    try std.testing.expect(syscalls_delta >= @as(u64, @intCast(blocking_rounds)));
    try std.testing.expect(syscalls_delta <= calls_delta);
}

fn burst_contention() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var published = std.atomic.Value(u32).init(0);
    var completed = std.atomic.Value(u32).init(0);
    var fired = std.atomic.Value(bool).init(false);
    var watch: BurstWatchdog = .{ .backend = &backend, .fired = &fired };
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &watch, BurstWatchdog.wake);
    defer watchdog.stop(io);

    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    try awake_burst_phase(&backend, &published, &fired);
    // Consume any tail notification so the first blocking poll enters sleep.
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try blocking_burst_phase(&backend, &published, &completed, &fired);
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    watchdog.stop(io);

    try std.testing.expect(!fired.load(.acquire));
    try std.testing.expect(elapsed_ns < watchdog_timeout_ns);
    try std.testing.expectEqual(burst_total, published.load(.acquire));
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    const m = backend.metrics();
    try std.testing.expectEqual(wake_calls_total, m.wake_calls);
    try std.testing.expect(m.wake_syscalls >= @as(u64, @intCast(blocking_rounds)));
    try std.testing.expect(m.wake_syscalls < m.wake_calls);
    try std.testing.expectEqual(m.poll_syscalls + m.wake_syscalls, m.syscalls);
}

fn leftover_wake_packet_drain() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    windows.sys.post_wake(backend.port);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    const before = backend.metrics();

    const events = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 0), events.len);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    const after = backend.metrics();
    try std.testing.expectEqual(before.wake_calls, after.wake_calls);
    try std.testing.expectEqual(before.wake_syscalls, after.wake_syscalls);
    try std.testing.expectEqual(before.poll_calls + 1, after.poll_calls);
    try std.testing.expectEqual(before.poll_syscalls + 1, after.poll_syscalls);
    try std.testing.expectEqual(@as(u64, 0), after.ready_events);
    try std.testing.expectEqual(after.poll_syscalls + after.wake_syscalls, after.syscalls);

    // Repeated nonblocking polls after a drained leftover packet stay empty.
    var cycles: usize = 0;
    while (cycles < 4) : (cycles += 1) {
        const polled = try backend.poll(0);
        try std.testing.expectEqual(@as(usize, 0), polled.len);
        try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    }
}

fn wait_error_exits_gate_awake() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    const saved_port = backend.port;
    backend.port = std.os.windows.INVALID_HANDLE_VALUE;
    defer backend.port = saved_port;
    const result = backend.poll(waiting_timeout_ns);
    const err = if (result) |_| return error.ExpectedWaitError else |value| value;
    try std.testing.expect(err == error.InvalidArgument or err == error.Os);
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
}

fn nonblocking_wait_error_preserves_notified() !void {
    const gpa = std.testing.allocator;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    backend.wake();
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
    const saved_port = backend.port;
    backend.port = std.os.windows.INVALID_HANDLE_VALUE;
    defer backend.port = saved_port;
    const result = backend.poll(0);
    const err = if (result) |_| return error.ExpectedWaitError else |value| value;
    try std.testing.expect(err == error.InvalidArgument or err == error.Os);
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
}

fn loop_metrics_smoke() !void {
    const gpa = std.testing.allocator;
    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);
    var waker: SleepingWaker = .{ .backend = &loop.backend };
    const thread = try std.Thread.spawn(.{}, SleepingWaker.run, .{&waker});
    const events = loop.backend.poll(waiting_timeout_ns) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(waker.observed_sleep.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
    const snapshot = loop.metrics();
    try std.testing.expectEqual(@as(u64, 1), snapshot.backend.poll_calls);
    try std.testing.expect(snapshot.backend.poll_syscalls >= 1);
    try std.testing.expectEqual(@as(u64, 1), snapshot.backend.wake_calls);
    try std.testing.expectEqual(@as(u64, 1), snapshot.backend.wake_syscalls);
    try std.testing.expectEqual(
        snapshot.backend.poll_syscalls + snapshot.backend.wake_syscalls,
        snapshot.backend.syscalls,
    );
}

test "Platform IOCP wake gate: awake wake burst is suppressed and forces nonblocking poll" {
    if (comptime is_windows_target) try awake_wake_suppression();
}

test "Platform IOCP wake gate: sleeping wake posts a packet and wakes blocking poll" {
    if (comptime is_windows_target) try sleeping_wake_trigger();
}

test "Platform IOCP wake gate: multi-producer burst coalesces and never loses a wake" {
    if (comptime is_windows_target) try burst_contention();
}

test "Platform IOCP wake gate: leftover wake packet drains without events or spinning" {
    if (comptime is_windows_target) try leftover_wake_packet_drain();
}

test "Platform IOCP wake gate: wait error exits sleep and leaves the gate awake" {
    if (comptime is_windows_target) try wait_error_exits_gate_awake();
}

test "Platform IOCP wake gate: nonblocking wait error preserves notified state" {
    if (comptime is_windows_target) try nonblocking_wait_error_preserves_notified();
}

test "Platform IOCP wake gate: WindowsLoop metrics surface backend counters" {
    if (comptime is_windows_target) try loop_metrics_smoke();
}
