const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

pub const gpa = std.testing.allocator;
pub const testing_io = std.testing.io;
pub const expect = std.testing.expect;

pub const Work = tempus.Work;
pub const WorkState = tempus.WorkState;
pub const WorkCancelOutcome = tempus.WorkCancelOutcome;
pub const Phase = tempus.loop.Phase;
pub const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
pub const Executor = tempus.ExecutorType(Loop);

pub const wait_timeout_ns: u64 = 5 * std.time.ns_per_s;
pub const wait_sleep_ns: u64 = std.time.ns_per_ms;
pub const wait_yield_attempts: usize = 8;
pub const gate_timeout_ns: u64 = 2 * std.time.ns_per_s;
pub const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

pub const PhaseTracker = struct {
    current: u8 = 255,

    pub fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

pub const Env = struct {
    clock: support.Clock = .{},
    tracker: PhaseTracker = .{},
    loop: Loop = undefined,
    exec: Executor = undefined,

    pub fn init(self: *Env, io: std.Io, limit: u32) !void {
        try self.loop.init_in_place(gpa, &self.clock, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = &self.tracker,
        });
        self.exec.init_in_place(gpa, &self.loop, io, .{ .concurrent_limit_max = limit }) catch |err| {
            self.loop.deinit(gpa);
            return err;
        };
    }

    pub fn deinit(self: *Env) void {
        self.exec.shutdown();
        self.exec.deinit(gpa);
        self.loop.deinit(gpa);
    }
};

fn all_equal(slice: []const u8, value: u8) bool {
    for (slice) |byte| {
        if (byte != value) return false;
    }
    return true;
}

pub const Probe = struct {
    tracker: ?*PhaseTracker = null,
    result: tempus.Result = .{ .progress = .{ .amount = 0 } },
    buffer: []u8 = &.{},
    fill: u8 = 0,
    entered: ?*support.FutexGate = null,
    release: ?*support.FutexGate = null,
    cancel_exec: ?*Executor = null,
    cancel_target: ?*Work = null,
    callback_cancel_exec: ?*Executor = null,
    callback_cancel_target: ?*Work = null,
    work_calls: std.atomic.Value(usize) = .init(0),
    callback_calls: std.atomic.Value(usize) = .init(0),
    active_cancel_outcome: ?WorkCancelOutcome = null,
    callback_cancel_outcome: ?WorkCancelOutcome = null,
    callback_state: WorkState = .idle,
    callback_canceled: bool = false,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,
    buffer_intact: bool = false,

    pub fn perform(work: *Work) tempus.Result {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.work_calls.fetchAdd(1, .acq_rel);
        if (self.entered) |gate| gate.open(testing_io);
        if (self.release) |gate| {
            const opened = gate.wait(testing_io, watchdog_timeout_ns);
            std.debug.assert(opened);
        }
        if (self.buffer.len > 0) @memset(self.buffer, self.fill);
        if (self.cancel_exec) |exec| {
            if (self.cancel_target) |target| self.active_cancel_outcome = exec.cancel_work(target);
        }
        return self.result;
    }

    pub fn completed(work: *Work) void {
        const self: *Probe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.callback_calls.fetchAdd(1, .acq_rel);
        self.callback_state = work.state();
        self.callback_canceled = work.is_canceled();
        self.callback_progress = work.progress();
        self.callback_failure = work.failure();
        if (self.tracker) |tracker| self.callback_phase = tracker.current;
        if (self.callback_cancel_exec) |exec| {
            if (self.callback_cancel_target) |target| {
                self.callback_cancel_outcome = exec.cancel_work(target);
            }
        }
        if (self.buffer.len > 0) {
            const expected: u8 = if (self.work_calls.load(.acquire) == 1) self.fill else 0;
            self.buffer_intact = all_equal(self.buffer, expected);
            gpa.free(self.buffer);
            self.buffer = &.{};
        }
    }
};

pub fn make_probe(tracker: *PhaseTracker, buffer: []u8, fill: u8, amount: u64) Probe {
    return .{
        .tracker = tracker,
        .result = .{ .progress = .{ .amount = amount } },
        .buffer = buffer,
        .fill = fill,
    };
}

pub fn init_work(work: *Work, probe: *Probe) void {
    work.init_in_place(Probe.perform, Probe.completed, probe);
}

pub fn allocate_buffer() ![]u8 {
    const buffer = try gpa.alloc(u8, 16);
    @memset(buffer, 0);
    return buffer;
}

pub fn expect_canceled(probe: *const Probe, calls: usize) !void {
    try std.testing.expectEqual(calls, probe.callback_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), probe.work_calls.load(.acquire));
    try expect(probe.callback_canceled);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try std.testing.expectEqualDeep(@as(?tempus.Failure, .{ .kind = error.Canceled }), probe.callback_failure);
    try expect(probe.callback_progress == null);
    try expect(probe.buffer_intact);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
}

pub fn wait_deadline_ns(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(wait_timeout_ns));
}

pub fn wait_expired(io: std.Io, deadline_ns: i96) bool {
    return std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns;
}

pub fn wait_pause(io: std.Io, attempt: usize) void {
    if (attempt < wait_yield_attempts) {
        support.yield_quiet();
        return;
    }
    const duration = std.Io.Duration.fromNanoseconds(@intCast(wait_sleep_ns));
    io.sleep(duration, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

pub fn wait_for_active_zero(exec: *const Executor, io: std.Io) !void {
    const deadline_ns = wait_deadline_ns(io);
    var attempt: usize = 0;
    // Bounded by the monotonic deadline check below.
    while (true) : (attempt += 1) {
        if (exec.active_count() == 0) return;
        if (wait_expired(io, deadline_ns)) return error.ActiveTimeout;
        wait_pause(io, attempt);
    }
}

pub fn wait_for_callback(
    loop: *Loop,
    io: std.Io,
    calls: *const std.atomic.Value(usize),
    expected: usize,
) !void {
    const deadline_ns = wait_deadline_ns(io);
    var attempt: usize = 0;
    // Bounded by the monotonic deadline check below.
    while (true) : (attempt += 1) {
        try loop.run_now(io);
        if (calls.load(.acquire) >= expected) return;
        if (wait_expired(io, deadline_ns)) return error.CallbackTimeout;
        wait_pause(io, attempt);
    }
}

pub fn wake_loop(context: ?*anyopaque) void {
    const loop: *Loop = @ptrCast(@alignCast(context.?));
    loop.wake();
}
