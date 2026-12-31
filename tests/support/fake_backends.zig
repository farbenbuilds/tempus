const std = @import("std");
const tempus = @import("tempus");

/// Best-effort thread yield: yield is advisory and callers bound retries by
/// deadline or attempt count, so a yield failure cannot affect correctness.
pub fn yield_quiet() void {
    // Best-effort: yield is advisory and all callers bound retries by count or deadline.
    std.Thread.yield() catch {};
}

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
    pub const Event = tempus.ReadyEvent;
    pub const Fd = u32;
    pub const Interest = tempus.Interest;
    pub const capacity = 16;

    events: [capacity]Event = undefined,
    len: usize = 0,
    polls: usize = 0,
    ready_events: u64 = 0,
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

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeOpsBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeOpsBackend) void {
        if (self.deinit_calls) |calls| calls.* += 1;
    }

    pub fn poll_event_limit(_: *const FakeOpsBackend) u32 {
        return capacity;
    }

    pub fn push(self: *FakeOpsBackend, event: Event) tempus.Error!void {
        if (self.len == capacity) return error.QueueFull;
        self.events[self.len] = event;
        self.len += 1;
    }

    pub fn watch_fd(self: *FakeOpsBackend, fd: Fd, interest: Interest, token: u64) tempus.Error!void {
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
    ) tempus.Error!void {
        _ = fd;
        _ = buf;
        _ = offset;
        self.submit_read_calls += 1;
        if (self.fail_watch) return error.QueueFull;
        self.last_token = token;
    }

    pub fn cancel_token(self: *FakeOpsBackend, token: u64) tempus.Error!void {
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

    pub fn finish_token(self: *FakeOpsBackend, token: u64) tempus.Error!void {
        _ = token;
        self.finish_calls += 1;
        if (self.finish_entered) |gate| gate.open(self.finish_io.?);
        if (self.finish_release) |gate| {
            const opened = gate.wait(self.finish_io.?, 2 * std.time.ns_per_s);
            std.debug.assert(opened);
        }
        if (self.finish_fail) return error.Os;
    }

    pub fn event_result(self: *const FakeOpsBackend, event: Event) tempus.Result {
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

    pub fn poll(self: *FakeOpsBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.last_timeout_ns = timeout_ns;
        self.has_last_timeout = true;
        if (timeout_ns == null) self.saw_null_timeout = true;
        self.polls += 1;
        if (self.release_cancel_on_poll and self.pending_cancels > 0) {
            self.pending_cancels -= 1;
        }
        const result = self.events[0..self.len];
        self.ready_events += @as(u64, @intCast(result.len));
        if (self.consume_on_poll) self.len = 0;
        return result;
    }

    pub fn wake(self: *FakeOpsBackend) void {
        self.wake_count += 1;
    }

    pub fn metrics(self: *const FakeOpsBackend) tempus.metrics.BackendCounters {
        const poll_calls: u64 = @intCast(self.polls);
        const wake_calls: u64 = @intCast(self.wake_count);
        const register_calls: u64 = self.watch_calls;
        const submit_syscalls: u64 = self.submit_read_calls;
        const cancel_calls: u64 = self.cancel_calls;
        const finish_calls: u64 = self.finish_calls;
        return .{
            .poll_calls = poll_calls,
            .poll_syscalls = poll_calls,
            .ready_events = self.ready_events,
            .wake_calls = wake_calls,
            .wake_syscalls = wake_calls,
            .submit_syscalls = submit_syscalls,
            .register_calls = register_calls,
            .cancel_calls = cancel_calls,
            .finish_calls = finish_calls,
            .syscalls = poll_calls + wake_calls + register_calls + submit_syscalls +
                cancel_calls + finish_calls,
        };
    }
};
