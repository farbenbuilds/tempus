const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;
const ring = if (platform.is_linux) platform.io_uring else struct {};
const state_mod = platform.io_uring_state;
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
const teardown_cycles: usize = 32;

fn open_ring(gpa: std.mem.Allocator, config: ring.Config) !ring.IoUringBackend {
    return ring.IoUringBackend.init_with_config(gpa, config) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
}

fn expected_sleep_wake_syscalls(backend: *const ring.IoUringBackend) u64 {
    return switch (backend.wake_mode_for_test()) {
        .read_in_ring => 1,
        .poll_add_drain => 2,
    };
}

fn pass_backend(backend: ring.IoUringBackend) ring.IoUringBackend {
    return backend;
}

fn move_into_frame(backend: ring.IoUringBackend) ring.IoUringBackend {
    const local = backend;
    return pass_backend(local);
}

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
    backend: *ring.IoUringBackend,
    observed_sleep: std.atomic.Value(bool) = .init(false),

    fn run(self: *SleepingWaker) void {
        if (!wait_for_sleeping(&self.backend.wake_gate)) return;
        self.observed_sleep.store(true, .release);
        self.backend.wake();
    }
};

const BurstProducer = struct {
    backend: *ring.IoUringBackend,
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
    backend: *ring.IoUringBackend,
    fired: *std.atomic.Value(bool),

    fn wake(context: ?*anyopaque) void {
        const self: *BurstWatchdog = @ptrCast(@alignCast(context.?));
        self.fired.store(true, .release);
        self.backend.wake();
    }
};

const TeardownWorker = struct {
    counting: *support.CountingAllocator,
    done: *std.atomic.Value(bool),
    failed: *std.atomic.Value(bool),

    fn run(self: *TeardownWorker) void {
        var cycle: usize = 0;
        // Bounded by the fixed teardown cycle count.
        while (cycle < teardown_cycles) : (cycle += 1) {
            var backend = ring.IoUringBackend.init_with_config(self.counting.allocator(), .{}) catch {
                // Any init failure here is reported to the waiting test thread.
                self.failed.store(true, .release);
                break;
            };
            backend.deinit();
        }
        self.done.store(true, .release);
    }
};

fn awake_wake_suppression() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    try std.testing.expect(backend.state.wake_armed);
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
    try std.testing.expectEqual(@as(u32, 0), backend.state.in_flight_timeouts);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    try std.testing.expect(backend.state.wake_armed);
    const polled = backend.metrics();
    try std.testing.expectEqual(@as(u64, wake_burst), polled.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), polled.wake_syscalls);
}

fn sleeping_wake_trigger() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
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
    try std.testing.expect(!backend.state.wake_armed);
    const m = backend.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
    try std.testing.expectEqual(expected_sleep_wake_syscalls(&backend), m.wake_syscalls);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
    try std.testing.expect(backend.state.wake_armed);
}

fn burst_contention() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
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

fn finite_timeout_exits_gate_awake() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    _ = try backend.poll(0);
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
}

fn immediate_teardown_watchdog() !void {
    var probe = try open_ring(std.testing.allocator, .{});
    probe.deinit();

    var counting = support.CountingAllocator.init(std.heap.page_allocator);
    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var worker: TeardownWorker = .{
        .counting = &counting,
        .done = &done,
        .failed = &failed,
    };
    const thread = try std.Thread.spawn(.{}, TeardownWorker.run, .{&worker});
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, @intCast(watchdog_timeout_ns));
    // Bounded by the teardown deadline below.
    while (!done.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return error.TeardownWatchdogExpired;
        const slice = std.Io.Duration.fromNanoseconds(1_000_000);
        io.sleep(slice, .awake) catch |err| switch (err) {
            error.Canceled => {},
        };
    }
    thread.join();
    try std.testing.expect(!failed.load(.acquire));
    const snapshot = counting.snapshot();
    try std.testing.expect(snapshot.alloc_calls > 0);
    try std.testing.expectEqual(snapshot.alloc_calls, snapshot.free_calls);
    try std.testing.expectEqual(@as(usize, 0), snapshot.live_bytes);
}

fn value_move_zero_leaks() !void {
    var counting = support.CountingAllocator.init(std.testing.allocator);
    const first = ring.IoUringBackend.init_with_config(counting.allocator(), .{}) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const after_init = counting.snapshot();
    const wake_buf = first.wake_buf;
    var moved = move_into_frame(first);
    var deinited = false;
    defer if (!deinited) moved.deinit();
    try std.testing.expectEqual(wake_buf, moved.wake_buf);
    try std.testing.expect(@intFromPtr(moved.wake_buf) != @intFromPtr(&moved));
    try std.testing.expect(moved.state.wake_armed);

    _ = try moved.poll(0);
    moved.wake();
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    _ = try moved.poll(waiting_timeout_ns);
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    try std.testing.expect(elapsed_ns < std.time.ns_per_s);
    try std.testing.expect(!moved.wake_gate.is_sleeping_for_test());
    const m = moved.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
    try std.testing.expectEqual(@as(u64, 0), m.wake_syscalls);
    try std.testing.expect(counting.is_zero_since(after_init));
    moved.deinit();
    deinited = true;
    const after_deinit = counting.snapshot();
    try std.testing.expectEqual(@as(usize, 0), after_deinit.live_bytes);
    try std.testing.expectEqual(after_deinit.alloc_calls, after_deinit.free_calls);
}

fn probed_wake_mode_selected() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const mode = backend.wake_mode_for_test();
    try std.testing.expect(mode == .read_in_ring or mode == .poll_add_drain);
    try std.testing.expect(backend.state.wake_armed);
}

test "Platform io_uring: awake wake burst is gate-suppressed and forces nonblocking poll" {
    if (comptime platform.is_linux) try awake_wake_suppression();
}

test "Platform io_uring: init probe selects a wake mode with an armed wake SQE" {
    if (comptime platform.is_linux) try probed_wake_mode_selected();
}

test "Platform io_uring: sleeping wake drains via armed read without drain syscall" {
    if (comptime platform.is_linux) try sleeping_wake_trigger();
}

test "Platform io_uring: multi-producer burst coalesces and never loses a wake" {
    if (comptime platform.is_linux) try burst_contention();
}

fn submit_error_exits_gate_awake() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    _ = try backend.poll(0);
    const pipe = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pipe[1]);
    const bogus_fd = pipe[0].value;
    try platform.posix.Runtime.close_fd(pipe[0]);
    const saved_fd = backend.ring.fd;
    backend.ring.fd = bogus_fd;
    try std.testing.expectError(error.InvalidArgument, backend.poll(waiting_timeout_ns));
    backend.ring.fd = saved_fd;
    try std.testing.expect(!backend.wake_gate.is_sleeping_for_test());
    try std.testing.expectEqual(wake_gate.State.awake, backend.wake_gate.current_state());
}

test "Platform io_uring: finite timeout poll exit leaves wake gate awake" {
    if (comptime platform.is_linux) try finite_timeout_exits_gate_awake();
}

test "Platform io_uring: submit error exits sleep and leaves wake gate awake" {
    if (comptime platform.is_linux) try submit_error_exits_gate_awake();
}

test "Platform io_uring: immediate init and deinit cancels armed wake within watchdog" {
    if (comptime platform.is_linux) try immediate_teardown_watchdog();
}

test "Platform io_uring: backend value moves preserve wake buffer with zero leaks" {
    if (comptime platform.is_linux) try value_move_zero_leaks();
}

fn nonblocking_submit_error_preserves_notified() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    backend.wake();
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
    const pipe = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pipe[1]);
    const bogus_fd = pipe[0].value;
    try platform.posix.Runtime.close_fd(pipe[0]);
    const saved_fd = backend.ring.fd;
    defer backend.ring.fd = saved_fd;
    backend.ring.fd = bogus_fd;
    _ = try backend.submit_nop(0x77);
    try std.testing.expectError(error.InvalidArgument, backend.poll(0));
    try std.testing.expectEqual(wake_gate.State.notified, backend.wake_gate.current_state());
}

test "Platform io_uring: nonblocking submit error preserves notified gate state" {
    if (comptime platform.is_linux) try nonblocking_submit_error_preserves_notified();
}

fn wake_error_keeps_ready_completions() !void {
    const gpa = std.testing.allocator;
    var backend = try open_ring(gpa, .{});
    defer backend.deinit();
    const original_wake_fd = backend.wake_fd;
    defer backend.wake_fd = original_wake_fd;
    backend.state.wake_armed = false;
    backend.state.wake_generation = state_mod.OpId.next_generation(backend.state.wake_generation);
    const pipe = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pipe[1]);
    const bogus_fd = pipe[0].value;
    try platform.posix.Runtime.close_fd(pipe[0]);
    backend.wake_fd = bogus_fd;
    const token: u64 = 0x4e4f50;
    _ = try backend.submit_nop(token);
    const events = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(token, events[0].token);
    try std.testing.expect(!backend.state.wake_armed);
}

test "Platform io_uring: wake error never drops already-classified ready completions" {
    if (comptime platform.is_linux) try wake_error_keeps_ready_completions();
}
