const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const epoll = if (platform.is_linux) platform.epoll else struct {};
const wake_gate = platform.wake_gate;
const io = std.testing.io;

const waiting_timeout_ns: u64 = 5 * std.time.ns_per_s;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;
const wake_burst: u32 = 8;
const wake_repeats: u32 = 4;
const producer_count: usize = 4;
const producer_iterations: usize = 512;
const burst_total: u32 = @intCast(producer_count * producer_iterations);
const wake_calls_total: u64 = @as(u64, burst_total) * wake_repeats;

fn wait_for_sleeping(gate: *const wake_gate.WakeGate) bool {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, @intCast(waiting_timeout_ns));
    // Bounded by the sleeping-gate deadline below.
    while (!gate.is_sleeping_for_test()) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return false;
        support.yield_quiet();
    }
    return true;
}

const SleepingWaker = struct {
    backend: *epoll.EpollBackend,
    observed_sleep: std.atomic.Value(bool) = .init(false),

    fn run(self: *SleepingWaker) void {
        if (!wait_for_sleeping(&self.backend.wake_gate)) return;
        self.observed_sleep.store(true, .release);
        self.backend.wake();
    }
};

const BurstProducer = struct {
    backend: *epoll.EpollBackend,
    published: *std.atomic.Value(u32),

    fn run(self: *BurstProducer) void {
        var iteration: usize = 0;
        // Bounded by the fixed per-producer iteration count.
        while (iteration < producer_iterations) : (iteration += 1) {
            _ = self.published.fetchAdd(1, .release);
            var repeat: u32 = 0;
            // Bounded repeated wakes coalesce while the loop stays awake.
            while (repeat < wake_repeats) : (repeat += 1) self.backend.wake();
        }
    }
};

const BurstWatchdog = struct {
    backend: *epoll.EpollBackend,
    fired: *std.atomic.Value(bool),

    fn wake(context: ?*anyopaque) void {
        const self: *BurstWatchdog = @ptrCast(@alignCast(context.?));
        self.fired.store(true, .release);
        self.backend.wake();
    }
};

fn awake_wake_suppression() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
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
}

fn sleeping_wake_trigger() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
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
    const m = backend.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
    try std.testing.expect(m.wake_syscalls >= 1);
}

fn burst_contention() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    var published = std.atomic.Value(u32).init(0);
    var fired = std.atomic.Value(bool).init(false);
    var watch: BurstWatchdog = .{ .backend = &backend, .fired = &fired };
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &watch, BurstWatchdog.wake);
    defer watchdog.stop(io);

    var workers: [producer_count]BurstProducer = undefined;
    for (&workers) |*worker| {
        worker.* = .{ .backend = &backend, .published = &published };
    }
    var threads: [producer_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, BurstProducer.run, .{&workers[spawned]});
    }

    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    var observed: u32 = 0;
    var cycles: usize = 0;
    const max_cycles: usize = burst_total * 8 + 64;
    var poll_error: ?tempus.Error = null;
    // Bounded by the cycle cap and shared completion condition below.
    while (observed < burst_total and cycles < max_cycles) : (cycles += 1) {
        if (fired.load(.acquire)) break;
        // Nonblocking polls keep the gate awake so every producer burst coalesces.
        _ = backend.poll(0) catch |err| {
            poll_error = err;
            break;
        };
        const current = published.load(.acquire);
        if (current > observed) observed = current;
        support.yield_quiet();
    }
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    watchdog.stop(io);

    if (poll_error) |err| return err;
    try std.testing.expect(!fired.load(.acquire));
    try std.testing.expect(elapsed_ns < watchdog_timeout_ns);
    try std.testing.expectEqual(burst_total, published.load(.acquire));
    try std.testing.expectEqual(burst_total, observed);
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    const m = backend.metrics();
    try std.testing.expectEqual(wake_calls_total, m.wake_calls);
    try std.testing.expect(m.wake_syscalls < m.wake_calls);
}

fn poll_exits_leave_gate_awake() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    const canceled = try backend.register_fd(pair[0], .{ .readable = true }, 0x41);
    try backend.cancel(canceled);
    const canceled_events = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled_events.len);
    try std.testing.expect(canceled_events[0].get_flags().canceled);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());

    _ = try backend.poll(1_000_000);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    backend.wake();
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
    _ = try backend.poll(0);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    const m = backend.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), m.wake_syscalls);
    const epoll_ctl_calls = m.register_calls + m.update_calls + m.cancel_calls +
        m.finish_calls + m.unregister_calls;
    try std.testing.expectEqual(epoll_ctl_calls, m.syscalls - m.poll_syscalls - m.wake_syscalls);
}

test "Platform epoll: awake wake burst is gate-suppressed and forces nonblocking poll" {
    if (comptime platform.is_linux) try awake_wake_suppression();
}

test "Platform epoll: sleeping wake issues an eventfd write and wakes blocking poll" {
    if (comptime platform.is_linux) try sleeping_wake_trigger();
}

test "Platform epoll: multi-producer burst coalesces and never loses a wake" {
    if (comptime platform.is_linux) try burst_contention();
}

fn wait_error_exits_gate_awake() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    _ = try backend.poll(0);
    const saved_fd = backend.epoll_fd;
    backend.epoll_fd = -1;
    try std.testing.expectError(error.Os, backend.poll(waiting_timeout_ns));
    backend.epoll_fd = saved_fd;
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
}

test "Platform epoll: deferred cancel and timeout poll exits leave gate awake" {
    if (comptime platform.is_linux) try poll_exits_leave_gate_awake();
}

test "Platform epoll: wait error exits sleep and leaves wake gate awake" {
    if (comptime platform.is_linux) try wait_error_exits_gate_awake();
}

fn nonblocking_wait_error_preserves_notified() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    backend.wake();
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
    const saved_fd = backend.epoll_fd;
    backend.epoll_fd = -1;
    defer backend.epoll_fd = saved_fd;
    try std.testing.expectError(error.Os, backend.poll(0));
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
}

test "Platform epoll: nonblocking wait error preserves notified gate state" {
    if (comptime platform.is_linux) try nonblocking_wait_error_preserves_notified();
}
