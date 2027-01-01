const std = @import("std");

const fake_backends = @import("support/fake_backends.zig");

pub const CountingAllocator = @import("support/counting_allocator.zig").CountingAllocator;
pub const CountingBacking = @import("support/counting_allocator.zig").CountingBacking;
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
pub const tcp_session = @import("support/tcp_session.zig");
pub const stream_transport = @import("support/stream_transport.zig");
pub const FakeStreamTransportState = stream_transport.FakeStreamTransportState;
pub const stream_fixture = @import("support/stream_fixture.zig");
pub const stream_stubs = @import("support/stream_stubs.zig");
pub const UnsupportedStreamBackend = stream_stubs.UnsupportedBackend;
pub const FakeEvent = fake_backends.FakeEvent;
pub const FakeBackend = fake_backends.FakeBackend;
pub const GatedWakeBackend = fake_backends.GatedWakeBackend;
pub const FakeOpsBackend = fake_backends.FakeOpsBackend;
pub const ManualGate = fake_backends.ManualGate;
pub const FutexGate = fake_backends.FutexGate;

/// Best-effort thread yield preserved as a support helper for existing tests.
pub fn yield_quiet() void {
    fake_backends.yield_quiet();
}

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

/// Retries an operation rejected before acceptance with ConcurrencyUnavailable.
/// Each attempt validates rejected state before returning that error; other
/// errors propagate immediately. The wait is bounded by the caller timeout.
pub fn retry_backpressure(
    io: std.Io,
    timeout_ns: u64,
    context: anytype,
    comptime attempt: fn (@TypeOf(context)) anyerror!void,
) !void {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(timeout_ns));
    var tries: usize = 0;
    // Bounded by the monotonic deadline check below.
    while (true) : (tries += 1) {
        attempt(context) catch |err| switch (err) {
            error.ConcurrencyUnavailable => {
                if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
                    return error.BackpressureTimeout;
                }
                wait_pause(io, tries);
                continue;
            },
            else => return err,
        };
        return;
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
