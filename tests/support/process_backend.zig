const std = @import("std");
const tempus = @import("tempus");

/// Shared deterministic process state referenced through `Process.seam_data`.
///
/// The loop backend implements loop-side platform hooks and the seam type
/// implements worker-side spawn/adopt/kill calls; both read this caller state.
pub const FakeProcessState = struct {
    supported: bool = true,
    use_worker_wait: bool = false,
    spawn_calls: u32 = 0,
    spawn_thread: std.Thread.Id = 0,
    spawn_failure: ?tempus.Failure = null,
    adopt_calls: u32 = 0,
    adopt_failure: ?tempus.Failure = null,
    adopt_early_exit: bool = false,
    adopt_exit_code: u32 = 3,
    arm_calls: u32 = 0,
    arm_failure: ?tempus.Failure = null,
    arm_early_exit: bool = false,
    stop_calls: u32 = 0,
    stop_async_cancel: bool = false,
    stop_failure: ?tempus.Error = null,
    stop_cancel_retry_once: bool = false,
    stop_cancel_retry_calls: u32 = 0,
    pending_cancels: u32 = 0,
    retry_cancel_calls: u32 = 0,
    finish_stop_calls: u32 = 0,
    reap_calls: u32 = 0,
    reap_failure: ?tempus.Failure = null,
    reap_would_block_once: bool = false,
    reap_would_block_always: bool = false,
    discard_calls: u32 = 0,
    relinquish_calls: u32 = 0,
    wait_calls: u32 = 0,
    wait_failure: ?tempus.Failure = null,
    wait_failure_times: u32 = 0,
    exit_code: u32 = 7,
    kill_calls: u32 = 0,
    kill_signals: [16]u32 = @splat(0),
    kill_signal_len: u32 = 0,
    kill_failure: ?tempus.Failure = null,
    terminate_calls: u32 = 0,
    terminate_failure: ?tempus.Failure = null,
    terminate_failure_always: ?tempus.Failure = null,
    active_registrations: u32 = 0,
    next_pid: u32 = 1000,
    last_arm_token: u64 = 0,

    pub fn record_signal(self: *FakeProcessState, signal: u32) void {
        if (self.kill_signal_len < self.kill_signals.len) {
            self.kill_signals[self.kill_signal_len] = signal;
            self.kill_signal_len += 1;
        }
    }
};

fn fake_from_ctx(ctx: ?*anyopaque) ?*FakeProcessState {
    const raw = ctx orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn failure(kind: tempus.Error) tempus.Failure {
    return .{ .kind = kind };
}

fn fake_wait(
    state: *tempus.platform.process.State,
    flags: *const tempus.platform.process.WaitFlags,
    ctx: ?*anyopaque,
) tempus.Result {
    _ = state;
    const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
    fake.wait_calls += 1;
    if (fake.wait_failure) |value| {
        if (fake.wait_failure_times == 0) return .{ .failure = value };
        fake.wait_failure_times -= 1;
        if (fake.wait_failure_times == 0) fake.wait_failure = null;
        return .{ .failure = value };
    }
    if (!flags.terminate_on_stop and (flags.stop.load(.acquire) or flags.cancel.load(.acquire))) {
        return .{ .failure = failure(error.Canceled) };
    }
    if (flags.lifecycle) |lifecycle| {
        if (lifecycle.load(.acquire) != 0) {
            if (!flags.terminate_on_stop) return .{ .failure = failure(error.Canceled) };
            fake.terminate_calls += 1;
        }
    }
    return .{ .progress = .{ .amount = fake.exit_code } };
}

/// Deterministic process seam for ProcessTypeWith worker operations.
pub const FakeProcessSeam = struct {
    pub fn validate(comptime Loop: type, loop: *Loop, ctx: ?*anyopaque) tempus.Error!void {
        _ = loop;
        const fake = fake_from_ctx(ctx) orelse return error.InvalidArgument;
        if (!fake.supported) return error.NotSupported;
    }

    pub fn validate_spawn(executable: []const u8, argv: []const []const u8, scratch: []const u8) tempus.Error!void {
        return tempus.platform.process.validate_spawn(executable, argv, scratch);
    }

    pub fn spawn(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        executable: []const u8,
        argv: []const []const u8,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = Loop;
        _ = executable;
        _ = argv;
        _ = scratch;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.spawn_calls += 1;
        fake.spawn_thread = std.Thread.getCurrentId();
        if (fake.spawn_failure) |value| {
            fake.spawn_failure = null;
            return .{ .failure = value };
        }
        fake.next_pid += 1;
        const pid = fake.next_pid;
        state.* = .{};
        state.pid = @intCast(pid);
        state.process_id = pid;
        state.worker_wait = fake.use_worker_wait;
        state.fd = if (fake.use_worker_wait) -1 else 42;
        return .{ .progress = .{ .amount = pid } };
    }

    pub fn adopt(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        id: tempus.ProcessNativeId,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = Loop;
        _ = scratch;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.adopt_calls += 1;
        if (fake.adopt_failure) |value| {
            fake.adopt_failure = null;
            return .{ .failure = value };
        }
        const pid = if (id.pid != 0) id.pid else blk: {
            fake.next_pid += 1;
            break :blk fake.next_pid;
        };
        state.* = .{};
        state.pid = @intCast(pid);
        state.process_id = pid;
        state.worker_wait = fake.use_worker_wait;
        state.fd = if (fake.use_worker_wait) -1 else 43;
        if (fake.adopt_early_exit) {
            state.early_exit = true;
            state.reaped = true;
            state.early_status = fake.adopt_exit_code;
        }
        return .{ .progress = .{ .amount = pid } };
    }

    pub fn needs_worker_wait(state: *const tempus.platform.process.State) bool {
        return state.worker_wait or state.early_exit;
    }

    pub fn wait(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        flags: *const tempus.platform.process.WaitFlags,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = Loop;
        return fake_wait(state, flags, ctx);
    }

    pub fn kill(
        comptime Loop: type,
        loop: *Loop,
        state: *tempus.platform.process.State,
        signal: ?u32,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = loop;
        _ = state;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.kill_calls += 1;
        fake.record_signal(signal orelse 9);
        if (fake.kill_failure) |value| {
            fake.kill_failure = null;
            return .{ .failure = value };
        }
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn terminate(
        comptime Loop: type,
        loop: *Loop,
        state: *tempus.platform.process.State,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = loop;
        _ = state;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.terminate_calls += 1;
        if (fake.terminate_failure_always) |value| return .{ .failure = value };
        if (fake.terminate_failure) |value| {
            fake.terminate_failure = null;
            return .{ .failure = value };
        }
        return .{ .progress = .{ .amount = 0 } };
    }
};

/// Deterministic loop backend plus process platform hooks.
pub const FakeProcessBackend = struct {
    pub const Event = tempus.ReadyEvent;
    const capacity = 16;

    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    polls: u32 = 0,
    wake_calls: u32 = 0,
    last_timeout_ns: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeProcessBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeProcessBackend) void {
        self.* = .{};
    }

    pub fn poll_event_limit(_: *const FakeProcessBackend) u32 {
        return capacity;
    }

    pub fn push(self: *FakeProcessBackend, event: Event) tempus.Error!void {
        if (self.event_len >= capacity) return error.QueueFull;
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    pub fn poll(self: *FakeProcessBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(self: *FakeProcessBackend) void {
        self.wake_calls += 1;
    }

    pub fn process_arm(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = self;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.arm_calls += 1;
        if (fake.arm_failure) |value| {
            fake.arm_failure = null;
            return .{ .failure = value };
        }
        if (fake.arm_early_exit) {
            state.reaped = true;
            state.early_exit = true;
            state.early_status = fake.exit_code;
            state.watching = false;
            return .{ .progress = .{ .amount = 0 } };
        }
        fake.active_registrations += 1;
        fake.last_arm_token = token;
        state.watching = true;
        state.token = token;
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn process_stop(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        token: u64,
        completed: bool,
        ctx: ?*anyopaque,
    ) tempus.Error!tempus.platform.process.StopOutcome {
        _ = self;
        _ = token;
        const fake = fake_from_ctx(ctx) orelse return error.InvalidArgument;
        fake.stop_calls += 1;
        if (fake.stop_failure) |err| {
            fake.stop_failure = null;
            return err;
        }
        if (!completed and state.pid != 0) {
            if (fake.stop_cancel_retry_once) {
                fake.stop_cancel_retry_once = false;
                return .cancel_retry;
            }
            if (fake.stop_async_cancel) {
                fake.pending_cancels += 1;
                return .cancelling;
            }
        }
        if (state.watching) {
            state.watching = false;
            if (fake.active_registrations > 0) fake.active_registrations -= 1;
        }
        return .stopped;
    }

    pub fn process_retry_cancel(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) tempus.Error!tempus.platform.process.StopOutcome {
        _ = self;
        _ = token;
        const fake = fake_from_ctx(ctx) orelse return error.InvalidArgument;
        fake.retry_cancel_calls += 1;
        if (fake.stop_cancel_retry_calls > 0) {
            fake.stop_cancel_retry_calls -= 1;
            return .cancel_retry;
        }
        if (state.watching) {
            state.watching = false;
            if (fake.active_registrations > 0) fake.active_registrations -= 1;
        }
        return .stopped;
    }

    pub fn process_finish_stop(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) void {
        _ = self;
        _ = token;
        const fake = fake_from_ctx(ctx) orelse return;
        fake.finish_stop_calls += 1;
        if (fake.pending_cancels > 0) fake.pending_cancels -= 1;
        if (state.watching) {
            state.watching = false;
            if (fake.active_registrations > 0) fake.active_registrations -= 1;
        }
    }

    pub fn process_reap(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        wait_result: ?tempus.Result,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = self;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.reap_calls += 1;
        if (wait_result) |result| {
            switch (result) {
                .progress => return result,
                .failure => |value| {
                    if (fake.reap_failure) |override| {
                        fake.reap_failure = null;
                        return .{ .failure = override };
                    }
                    return .{ .failure = value };
                },
            }
        }
        if (fake.reap_would_block_always) return .{ .failure = failure(error.WouldBlock) };
        if (fake.reap_would_block_once) {
            fake.reap_would_block_once = false;
            return .{ .failure = failure(error.WouldBlock) };
        }
        if (fake.reap_failure) |value| {
            fake.reap_failure = null;
            return .{ .failure = value };
        }
        if (state.early_exit) return .{ .progress = .{ .amount = state.early_status } };
        return .{ .progress = .{ .amount = fake.exit_code } };
    }

    pub fn process_terminate(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = self;
        _ = state;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.terminate_calls += 1;
        if (fake.terminate_failure_always) |value| return .{ .failure = value };
        if (fake.terminate_failure) |value| {
            fake.terminate_failure = null;
            return .{ .failure = value };
        }
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn process_kill(
        self: *FakeProcessBackend,
        state: *tempus.platform.process.State,
        signal: ?u32,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = self;
        _ = state;
        const fake = fake_from_ctx(ctx) orelse return .{ .failure = failure(error.InvalidArgument) };
        fake.kill_calls += 1;
        fake.record_signal(signal orelse 9);
        if (fake.kill_failure) |value| {
            fake.kill_failure = null;
            return .{ .failure = value };
        }
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn process_discard(self: *FakeProcessBackend, state: *tempus.platform.process.State, ctx: ?*anyopaque) void {
        _ = self;
        const fake = fake_from_ctx(ctx) orelse return;
        fake.discard_calls += 1;
        state.* = .{};
    }

    pub fn process_relinquish(self: *FakeProcessBackend, state: *tempus.platform.process.State, ctx: ?*anyopaque) void {
        _ = self;
        const fake = fake_from_ctx(ctx) orelse return;
        fake.relinquish_calls += 1;
        state.* = .{};
    }

    pub fn process_event_result(
        self: *FakeProcessBackend,
        event: Event,
        ctx: ?*anyopaque,
    ) tempus.Result {
        _ = self;
        _ = ctx;
        if (event.result_code >= 0) return .{ .progress = .{ .amount = 0 } };
        const magnitude: u32 = @intCast(-@as(i64, event.result_code));
        return .{ .failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = magnitude } } };
    }

    pub fn process_decode_exit(
        self: *FakeProcessBackend,
        result: tempus.Result,
        ctx: ?*anyopaque,
    ) tempus.ProcessExitStatus {
        _ = self;
        _ = ctx;
        return switch (result) {
            .progress => |progress| .{ .code = @truncate(progress.amount), .signal = 0 },
            .failure => .{},
        };
    }

    pub fn process_wait(
        state: *tempus.platform.process.State,
        flags: *const tempus.platform.process.WaitFlags,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return fake_wait(state, flags, ctx);
    }
};
