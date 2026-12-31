const std = @import("std");

pub const DeferredIo = @import("support/deferred_io.zig").DeferredIo;
pub const GatedIo = @import("support/gated_io.zig").GatedIo;
pub const BlockingWakeBackend = @import("support/blocking_wake_backend.zig").BlockingWakeBackend;
pub const FakeObserverBackend = @import("support/observer_backend.zig").FakeObserverBackend;
pub const FakeFsEventBackend = @import("support/fs_event_backend.zig").FakeFsEventBackend;
pub const FakeProcessBackend = @import("support/process_backend.zig").FakeProcessBackend;
pub const FakeProcessSeam = @import("support/process_backend.zig").FakeProcessSeam;
pub const FakeProcessState = @import("support/process_backend.zig").FakeProcessState;
pub const FakeSignalBackend = @import("support/fake_signal_backend.zig").FakeSignalBackend;
pub const WriteOpsBackend = @import("support/ops_write_backend.zig").WriteOpsBackend;
pub const FakeStreamTransportState =
    @import("support/stream_transport.zig").FakeStreamTransportState;
pub const stream_fixture = @import("support/stream_fixture.zig");
pub const stream_stubs = @import("support/stream_stubs.zig");
pub const UnsupportedStreamBackend = stream_stubs.UnsupportedBackend;

/// Deterministic monotonic clock seam in nanoseconds.
pub const Clock = struct {
    now_ns: u64 = 0,

    pub fn now(self: *const Clock) u64 {
        return self.now_ns;
    }

    pub fn set(self: *Clock, value: u64) error{NonMonotonic}!void {
        if (value < self.now_ns) return error.NonMonotonic;
        self.now_ns = value;
    }

    pub fn advance(self: *Clock, delta_ns: u64) void {
        std.debug.assert(delta_ns <= std.math.maxInt(u64) - self.now_ns);
        self.now_ns += delta_ns;
    }
};

/// Manual gate tests open and close explicitly.
pub const ManualGate = struct {
    opened: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Release stores and acquire loads publish gate changes across test threads.
    pub fn open(self: *ManualGate) void {
        self.opened.store(true, .release);
    }

    pub fn close(self: *ManualGate) void {
        self.opened.store(false, .release);
    }

    pub fn is_open(self: *const ManualGate) bool {
        return self.opened.load(.acquire);
    }
};

/// Builds a request already in completing state for direct completion-queue tests.
pub fn init_completing_request(
    req: *@import("tempus").Request,
    callback: @import("tempus").RequestCallback,
    userdata: ?*anyopaque,
) void {
    const tempus = @import("tempus");
    req.init_in_place(callback, userdata);
    // Proof: init_in_place resets hot to idle, so transition_submit cannot return Busy.
    const submitted = tempus.request.transition_submit(req.hot, 1) catch unreachable;
    // Proof: submitted hot is in submitted state, which transition_activate accepts.
    const active = tempus.request.transition_activate(submitted.hot) catch unreachable;
    // Proof: active hot is in active state with no cancel flag, which transition_post_completion accepts.
    const completing = tempus.request.transition_post_completion(active.hot) catch unreachable;
    req.hot = completing.hot;
    req.store_control_atomic(completing.hot.get_control());
}

/// Best-effort thread yield: yield is advisory and callers bound retries by
/// deadline or attempt count, so a yield failure cannot affect correctness.
pub fn yield_quiet() void {
    // Best-effort: yield is advisory and all callers bound retries by count or deadline.
    std.Thread.yield() catch {};
}

/// Best-effort descriptor close for test teardown and setup `errdefer` cleanup.
/// Close errors are ignored to preserve the original test result or setup error;
/// the descriptor is not reused.
pub fn close_fd_quiet(fd: @import("tempus").platform.posix.Fd) void {
    @import("tempus").platform.posix.Runtime.close_fd(fd) catch {}; // Best-effort: not reused.
}

/// Best-effort teardown drain shared by loop fixtures. Drains may run from
/// setup `errdefer` paths, so loop errors are ignored to avoid masking the
/// original failure; loop `deinit` and leak checks still report leftover state.
pub fn pump_quiet(loop: anytype, steps: usize) void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        loop.run_now(std.testing.io) catch return; // Best-effort: deinit reports leftover state.
    }
}

/// Best-effort stream teardown, including setup `errdefer`. Errors cannot mask
/// the test result and `loop.deinit` still reports leaked handles.
pub fn close_stream_quiet(stream: anytype) void {
    stream.close() catch {}; // Best-effort: loop.deinit still reports leaked handles.
}

/// Best-effort listener teardown, including setup `errdefer`. Errors cannot mask
/// the test result and `loop.deinit` still reports leaked handles.
pub fn close_listener_quiet(listener: anytype) void {
    listener.close() catch {}; // Best-effort: loop.deinit still reports leaked handles.
}

/// Best-effort handle teardown; errors cannot mask the test result because
/// `loop.deinit` still reports leaked handles.
pub fn close_handle_quiet(loop: anytype, handle: *@import("tempus").Handle) void {
    loop.close_handle(handle) catch {}; // Best-effort: loop.deinit reports leaked handles.
}

/// Thread entry for one async send; records any error for the joining test.
pub const AsyncSendAttempt = struct {
    target: *@import("tempus").Async,
    error_value: ?@import("tempus").Error = null,

    pub fn run(self: *AsyncSendAttempt) void {
        self.target.send() catch |err| {
            self.error_value = err;
        };
    }

    pub fn expect_ok(self: *const AsyncSendAttempt) !void {
        try std.testing.expectEqual(@as(?@import("tempus").Error, null), self.error_value);
    }
};

/// Bounded recheck budget so a blocked test fails instead of hanging.
pub const WaitBudget = struct {
    remaining: usize,

    pub fn init(max_attempts: usize) WaitBudget {
        return .{ .remaining = max_attempts };
    }

    pub fn poll(self: *WaitBudget, gate: *const ManualGate) bool {
        while (self.remaining > 0) {
            self.remaining -= 1;
            if (gate.is_open()) return true;
        }
        return false;
    }
};

/// Cross-thread gate backed by a bounded std.Io futex wait.
pub const FutexGate = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn open(self: *FutexGate, io: std.Io) void {
        self.state.store(1, .release);
        io.futexWake(u32, &self.state.raw, 1);
    }

    pub fn is_open(self: *const FutexGate) bool {
        return self.state.load(.acquire) != 0;
    }

    /// Waits up to timeout_ns for the gate to open; returns false on timeout.
    pub fn wait(self: *FutexGate, io: std.Io, timeout_ns: u64) bool {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(timeout_ns));
        // Bounded by the monotonic deadline check below.
        while (!self.is_open()) {
            const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
            if (now_ns >= deadline_ns) return false;
            const remaining_ns: u64 = @intCast(deadline_ns - now_ns);
            const slice_ns: u64 = @min(remaining_ns, 100 * std.time.ns_per_ms);
            io.futexWaitTimeout(u32, &self.state.raw, 0, .{
                .duration = .{ .raw = .fromNanoseconds(@intCast(slice_ns)), .clock = .awake },
            }) catch |err| switch (err) {
                error.Canceled => return false,
            };
        }
        return true;
    }
};

/// Bounded watchdog thread that wakes the loop and records a timeout firing.
pub const Watchdog = struct {
    pub const WakeFn = *const fn (?*anyopaque) void;

    timeout_ns: u64 = 5 * std.time.ns_per_s,
    wake_context: ?*anyopaque = null,
    wake_fn: ?WakeFn = null,
    stop_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn start(
        self: *Watchdog,
        io: std.Io,
        timeout_ns: u64,
        wake_context: ?*anyopaque,
        wake_fn: WakeFn,
    ) !void {
        self.* = .{
            .timeout_ns = timeout_ns,
            .wake_context = wake_context,
            .wake_fn = wake_fn,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{ self, io });
    }

    fn mark_fired(self: *Watchdog) void {
        self.fired.store(true, .release);
        if (self.wake_fn) |wake_fn| wake_fn(self.wake_context);
    }

    fn run(self: *Watchdog, io: std.Io) void {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(self.timeout_ns));
        // Bounded by the deadline check below and stop_word polling.
        while (self.stop_word.load(.acquire) == 0) {
            const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
            if (now_ns >= deadline_ns) {
                if (self.stop_word.load(.acquire) == 0) {
                    self.mark_fired();
                }
                return;
            }

            const remaining_ns: u64 = @intCast(deadline_ns - now_ns);
            const slice_ns: u64 = @min(remaining_ns, 100 * std.time.ns_per_ms);
            io.futexWaitTimeout(u32, &self.stop_word.raw, 0, .{
                .duration = .{ .raw = .fromNanoseconds(@intCast(slice_ns)), .clock = .awake },
            }) catch |err| switch (err) {
                error.Canceled => return,
            };
        }
    }

    pub fn is_fired(self: *const Watchdog) bool {
        return self.fired.load(.acquire);
    }

    pub fn stop(self: *Watchdog, io: std.Io) void {
        self.stop_word.store(1, .release);
        io.futexWake(u32, &self.stop_word.raw, 1);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }
};

pub const FakeEvent = struct {
    token: u64,
    readable: bool = false,
    writable: bool = false,
};

/// Deterministic poll backend stub with a fixed event capacity.
pub const FakeBackend = struct {
    pub const Event = FakeEvent;

    pub const capacity = 16;

    pub const Config = struct {
        events: []const FakeEvent = &.{},
        deinit_calls: ?*usize = null,
    };

    events: [capacity]FakeEvent = undefined,
    len: usize = 0,
    polls: usize = 0,
    last_timeout_ns: ?u64 = null,
    has_last_timeout: bool = false,
    wake_count: usize = 0,
    deinit_calls: ?*usize = null,

    pub fn init(allocator: std.mem.Allocator) error{ OutOfMemory, QueueFull }!FakeBackend {
        return init_with_config(allocator, .{});
    }

    pub fn init_with_config(
        allocator: std.mem.Allocator,
        config: Config,
    ) error{ OutOfMemory, QueueFull }!FakeBackend {
        _ = allocator;
        var backend: FakeBackend = .{ .deinit_calls = config.deinit_calls };
        for (config.events) |event| try backend.push(event);
        return backend;
    }

    pub fn poll_event_limit(_: *const FakeBackend) u32 {
        return capacity;
    }

    pub fn deinit(self: *FakeBackend) void {
        if (self.deinit_calls) |calls| calls.* += 1;
        self.clear();
    }

    pub fn push(self: *FakeBackend, event: FakeEvent) error{QueueFull}!void {
        if (self.len == capacity) return error.QueueFull;
        self.events[self.len] = event;
        self.len += 1;
    }

    pub fn poll(self: *FakeBackend, timeout_ns: ?u64) error{OutOfMemory}![]const FakeEvent {
        self.last_timeout_ns = timeout_ns;
        self.has_last_timeout = true;
        self.polls += 1;
        return self.events[0..self.len];
    }

    pub fn wake(self: *FakeBackend) void {
        self.wake_count += 1;
    }

    pub fn clear(self: *FakeBackend) void {
        self.len = 0;
    }
};

/// Fake backend that blocks the posting worker in wake until released.
pub const GatedWakeBackend = struct {
    pub const Event = FakeEvent;
    pub const capacity = FakeBackend.capacity;

    inner: FakeBackend = .{},
    wake_entered: ?*FutexGate = null,
    wake_release: ?*ManualGate = null,
    wake_io: ?std.Io = null,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!@This() {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *@This()) void {
        self.inner.deinit();
    }

    pub fn poll_event_limit(_: *const @This()) u32 {
        return capacity;
    }

    pub fn poll(self: *@This(), timeout_ns: ?u64) error{OutOfMemory}![]const Event {
        return self.inner.poll(timeout_ns);
    }

    pub fn wake(self: *@This()) void {
        self.inner.wake();
        if (self.wake_entered) |gate| gate.open(self.wake_io.?);
        if (self.wake_release) |gate| {
            var attempts: usize = 0;
            while (!gate.is_open() and attempts < 20_000_000) : (attempts += 1) {
                yield_quiet();
            }
            std.debug.assert(gate.is_open());
        }
    }
};

/// Deterministic backend with full optional op hooks for driver and close tests.
pub const FakeOpsBackend = struct {
    pub const Event = @import("tempus").ReadyEvent;
    pub const Fd = u32;
    pub const Interest = @import("tempus").Interest;
    pub const capacity = 16;

    events: [capacity]Event = undefined,
    len: usize = 0,
    polls: usize = 0,
    last_timeout_ns: ?u64 = null,
    has_last_timeout: bool = false,
    saw_null_timeout: bool = false,
    wake_count: usize = 0,
    watch_calls: u32 = 0,
    submit_read_calls: u32 = 0,
    cancel_calls: u32 = 0,
    finish_calls: u32 = 0,
    last_token: u64 = 0,
    fail_watch: bool = false,
    fail_cancel_queue_full: u32 = 0,
    cancel_sets_pending: bool = false,
    auto_cancel_event: bool = true,
    cancel_returns_busy: bool = false,
    release_cancel_on_poll: bool = false,
    consume_on_poll: bool = false,
    pending_cancels: u32 = 0,
    canceled_os_value: u32 = @intCast(@backingInt(std.posix.E.CANCELED)),
    finish_fail: bool = false,
    finish_entered: ?*FutexGate = null,
    finish_release: ?*FutexGate = null,
    finish_io: ?std.Io = null,
    deinit_calls: ?*usize = null,

    pub fn init(allocator: std.mem.Allocator) @import("tempus").Error!FakeOpsBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeOpsBackend) void {
        if (self.deinit_calls) |calls| calls.* += 1;
    }

    pub fn poll_event_limit(_: *const FakeOpsBackend) u32 {
        return capacity;
    }

    pub fn push(self: *FakeOpsBackend, event: Event) @import("tempus").Error!void {
        if (self.len == capacity) return error.QueueFull;
        self.events[self.len] = event;
        self.len += 1;
    }

    pub fn watch_fd(self: *FakeOpsBackend, fd: Fd, interest: Interest, token: u64) @import("tempus").Error!void {
        _ = fd;
        _ = interest;
        self.watch_calls += 1;
        if (self.fail_watch) return error.QueueFull;
        self.last_token = token;
    }

    pub fn submit_read(
        self: *FakeOpsBackend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) @import("tempus").Error!void {
        _ = fd;
        _ = buf;
        _ = offset;
        self.submit_read_calls += 1;
        if (self.fail_watch) return error.QueueFull;
        self.last_token = token;
    }

    pub fn cancel_token(self: *FakeOpsBackend, token: u64) @import("tempus").Error!void {
        self.cancel_calls += 1;
        if (self.fail_cancel_queue_full > 0) {
            self.fail_cancel_queue_full -= 1;
            return error.QueueFull;
        }
        if (self.cancel_returns_busy) return error.Busy;
        if (self.cancel_sets_pending) self.pending_cancels += 1;
        if (self.auto_cancel_event) {
            var event: Event = .{ .token = token, .result_code = -@as(i32, @intCast(self.canceled_os_value)) };
            event.set_flags(.{ .canceled = true });
            try self.push(event);
        }
    }

    pub fn finish_token(self: *FakeOpsBackend, token: u64) @import("tempus").Error!void {
        _ = token;
        self.finish_calls += 1;
        if (self.finish_entered) |gate| gate.open(self.finish_io.?);
        if (self.finish_release) |gate| {
            const opened = gate.wait(self.finish_io.?, 2 * std.time.ns_per_s);
            std.debug.assert(opened);
        }
        if (self.finish_fail) return error.Os;
    }

    pub fn event_result(self: *const FakeOpsBackend, event: Event) @import("tempus").Result {
        if (event.get_flags().canceled) {
            const raw: u32 = if (event.result_code < 0)
                @intCast(-@as(i64, event.result_code))
            else
                self.canceled_os_value;
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }
        const raw: u32 = @intCast(-@as(i64, event.result_code));
        if (raw == self.canceled_os_value) {
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = raw },
        } };
    }

    pub fn pending_cancel_count(self: *const FakeOpsBackend) u32 {
        return self.pending_cancels;
    }

    pub fn poll(self: *FakeOpsBackend, timeout_ns: ?u64) @import("tempus").Error![]const Event {
        self.last_timeout_ns = timeout_ns;
        self.has_last_timeout = true;
        if (timeout_ns == null) self.saw_null_timeout = true;
        self.polls += 1;
        if (self.release_cancel_on_poll and self.pending_cancels > 0) {
            self.pending_cancels -= 1;
        }
        const result = self.events[0..self.len];
        if (self.consume_on_poll) self.len = 0;
        return result;
    }

    pub fn wake(self: *FakeOpsBackend) void {
        self.wake_count += 1;
    }
};

/// Default bounded wait for real backend events in integration-style fixtures.
pub const io_wait_timeout_ns: u64 = 10 * std.time.ns_per_s;

const wait_yield_attempts: usize = 8;
const wait_sleep_ns: u64 = std.time.ns_per_ms;

fn wait_pause(io: std.Io, attempt: usize) void {
    if (attempt < wait_yield_attempts) {
        yield_quiet();
        return;
    }
    const duration = std.Io.Duration.fromNanoseconds(@intCast(wait_sleep_ns));
    io.sleep(duration, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

/// Runs nonblocking loop ticks until a predicate observes progress, including
/// completions and close callbacks, bounded by a monotonic deadline. The
/// context stays generic and the predicate receives its concrete type.
pub fn wait_for(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    context: anytype,
    comptime predicate: fn (@TypeOf(context)) bool,
    timeout_ns: u64,
) !void {
    return wait_until(Loop, loop, io, context, predicate, null, timeout_ns);
}

/// Shared bounded wait loop for `wait_for` and readiness-injecting fixtures.
/// When present, `before_tick` runs with `context` before each loop tick.
pub fn wait_until(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    context: anytype,
    comptime predicate: fn (@TypeOf(context)) bool,
    comptime before_tick: ?fn (@TypeOf(context)) @import("tempus").Error!void,
    timeout_ns: u64,
) !void {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(timeout_ns));
    var attempt: usize = 0;
    // Bounded by the monotonic deadline check and loop-alive check below.
    while (true) : (attempt += 1) {
        if (before_tick) |tick| try tick(context);
        try loop.run_now(io);
        if (predicate(context)) return;
        if (!loop.alive()) return error.WaitIncomplete;
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return error.WaitTimeout;
        wait_pause(io, attempt);
    }
}

/// Bounded phase sequence captured by a test observation hook.
///
/// Phases are stored as their backing byte so support stays independent of the
/// tempus module and loop.Phase.
pub const PhaseRecorder = struct {
    pub const capacity = 64;

    recorded: [capacity]u8 = @splat(0),
    len: usize = 0,

    pub fn record(self: *PhaseRecorder, phase: u8) void {
        std.debug.assert(self.len < capacity);
        self.recorded[self.len] = phase;
        self.len += 1;
    }

    pub fn clear(self: *PhaseRecorder) void {
        self.len = 0;
    }
};

/// Builds a loop PhaseHook-compatible function for a concrete phase enum type.
pub fn phase_recorder_hook(comptime Phase: type) type {
    return struct {
        pub fn hook(context: ?*anyopaque, phase: Phase) void {
            std.debug.assert(context != null);
            const recorder: *PhaseRecorder = @ptrCast(@alignCast(context.?));
            recorder.record(@backingInt(phase));
        }
    };
}
