const std = @import("std");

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

    fn run(self: *Watchdog, io: std.Io) void {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(self.timeout_ns));
        while (self.stop_word.load(.acquire) == 0) {
            const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
            if (now_ns >= deadline_ns) {
                if (self.stop_word.load(.acquire) == 0) {
                    self.fired.store(true, .release);
                    if (self.wake_fn) |wake_fn| wake_fn(self.wake_context);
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

/// Bounded phase sequence captured by a test observation hook.
///
/// Phases are stored as their backing byte so support stays independent of the
/// tempus module and loop.Phase.
pub const PhaseRecorder = struct {
    pub const capacity = 64;

    recorded: [capacity]u8 = @splat(0),
    len: usize = 0,

    pub fn record(self: *PhaseRecorder, phase: anytype) void {
        std.debug.assert(self.len < capacity);
        self.recorded[self.len] = @backingInt(phase);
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
            recorder.record(phase);
        }
    };
}
