const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

pub const gpa = std.testing.allocator;
pub const io = std.testing.io;
pub const timeout_ns = support.io_wait_timeout_ns;

pub const FakeLoop = tempus.LoopType(support.FakeProcessBackend, *support.Clock);
pub const FakeExecutor = tempus.ExecutorType(FakeLoop);
pub const FakeProcess = tempus.ProcessTypeWith(FakeLoop, support.FakeProcessSeam);
pub const Process = tempus.Process;
pub const Handle = tempus.Handle;

/// Wraps the fake process backend and makes a successful arm request worker wait.
pub const ArmWorkerWaitBackend = struct {
    inner: support.FakeProcessBackend,

    pub const Event = support.FakeProcessBackend.Event;

    pub fn init(allocator: std.mem.Allocator) tempus.Error!@This() {
        return .{ .inner = try support.FakeProcessBackend.init(allocator) };
    }

    pub fn deinit(self: *@This()) void {
        self.inner.deinit();
    }

    pub fn poll_event_limit(self: *@This()) u32 {
        return self.inner.poll_event_limit();
    }

    pub fn poll(self: *@This(), timeout: ?u64) tempus.Error![]const Event {
        return self.inner.poll(timeout);
    }

    pub fn wake(self: *@This()) void {
        self.inner.wake();
    }

    pub fn push(self: *@This(), event: Event) tempus.Error!void {
        return self.inner.push(event);
    }

    pub fn process_arm(
        self: *@This(),
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) tempus.Result {
        const result = self.inner.process_arm(state, token, ctx);
        if (result == .progress) state.worker_wait = true;
        return result;
    }

    pub fn process_stop(
        self: *@This(),
        state: *tempus.platform.process.State,
        token: u64,
        completed: bool,
        ctx: ?*anyopaque,
    ) tempus.Error!tempus.platform.process.StopOutcome {
        return self.inner.process_stop(state, token, completed, ctx);
    }

    pub fn process_retry_cancel(
        self: *@This(),
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) tempus.Error!tempus.platform.process.StopOutcome {
        return self.inner.process_retry_cancel(state, token, ctx);
    }

    pub fn process_finish_stop(
        self: *@This(),
        state: *tempus.platform.process.State,
        token: u64,
        ctx: ?*anyopaque,
    ) void {
        self.inner.process_finish_stop(state, token, ctx);
    }

    pub fn process_reap(
        self: *@This(),
        state: *tempus.platform.process.State,
        wait_result: ?tempus.Result,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return self.inner.process_reap(state, wait_result, ctx);
    }

    pub fn process_terminate(
        self: *@This(),
        state: *tempus.platform.process.State,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return self.inner.process_terminate(state, ctx);
    }

    pub fn process_kill(
        self: *@This(),
        state: *tempus.platform.process.State,
        signal: ?u32,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return self.inner.process_kill(state, signal, ctx);
    }

    pub fn process_discard(self: *@This(), state: *tempus.platform.process.State, ctx: ?*anyopaque) void {
        self.inner.process_discard(state, ctx);
    }

    pub fn process_relinquish(self: *@This(), state: *tempus.platform.process.State, ctx: ?*anyopaque) void {
        self.inner.process_relinquish(state, ctx);
    }

    pub fn process_event_result(self: *@This(), event: Event, ctx: ?*anyopaque) tempus.Result {
        return self.inner.process_event_result(event, ctx);
    }

    pub fn process_decode_exit(
        self: *@This(),
        result: tempus.Result,
        ctx: ?*anyopaque,
    ) tempus.ProcessExitStatus {
        return self.inner.process_decode_exit(result, ctx);
    }

    pub fn process_wait(
        state: *tempus.platform.process.State,
        flags: *const tempus.platform.process.WaitFlags,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return support.FakeProcessBackend.process_wait(state, flags, ctx);
    }
};

pub const ArmWaitLoop = tempus.LoopType(ArmWorkerWaitBackend, *support.Clock);
pub const ArmWaitExecutor = tempus.ExecutorType(ArmWaitLoop);
pub const ArmWaitProcess = tempus.ProcessTypeWith(ArmWaitLoop, support.FakeProcessSeam);

pub const ArmWaitContext = struct {
    fake: support.FakeProcessState = .{ .use_worker_wait = false },
    executor: ?*ArmWaitExecutor = null,
    dummy: tempus.Work = .{},
};

fn arm_wait_context(ctx: ?*anyopaque) *ArmWaitContext {
    return @ptrCast(@alignCast(ctx.?));
}

/// Fake seam that saturates the executor during adopt before worker wait submit.
pub const SaturatingSeam = struct {
    fn dummy_worker(_: *tempus.Work) tempus.Result {
        return .{ .progress = .{ .amount = 0 } };
    }

    fn dummy_complete(_: *tempus.Work) void {}

    pub fn validate(comptime Loop: type, loop: *Loop, ctx: ?*anyopaque) tempus.Error!void {
        return support.FakeProcessSeam.validate(Loop, loop, &arm_wait_context(ctx).fake);
    }

    pub fn validate_spawn(
        executable: []const u8,
        argv: []const []const u8,
        scratch: []const u8,
    ) tempus.Error!void {
        return support.FakeProcessSeam.validate_spawn(executable, argv, scratch);
    }

    pub fn spawn(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        executable: []const u8,
        argv: []const []const u8,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return support.FakeProcessSeam.spawn(Loop, state, executable, argv, scratch, &arm_wait_context(ctx).fake);
    }

    pub fn adopt(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        id: tempus.ProcessNativeId,
        scratch: []u8,
        ctx: ?*anyopaque,
    ) tempus.Result {
        const context = arm_wait_context(ctx);
        const result = support.FakeProcessSeam.adopt(Loop, state, id, scratch, &context.fake);
        if (result == .progress) {
            if (context.executor) |executor| {
                context.dummy.init_in_place(dummy_worker, dummy_complete, null);
                executor.submit(&context.dummy) catch |err| {
                    return .{ .failure = .{ .kind = err } };
                };
            }
        }
        return result;
    }

    pub fn needs_worker_wait(state: *const tempus.platform.process.State) bool {
        return support.FakeProcessSeam.needs_worker_wait(state);
    }

    pub fn wait(
        comptime Loop: type,
        state: *tempus.platform.process.State,
        flags: *const tempus.platform.process.WaitFlags,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return support.FakeProcessSeam.wait(Loop, state, flags, &arm_wait_context(ctx).fake);
    }

    pub fn kill(
        comptime Loop: type,
        loop: *Loop,
        state: *tempus.platform.process.State,
        signal: ?u32,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return support.FakeProcessSeam.kill(Loop, loop, state, signal, &arm_wait_context(ctx).fake);
    }

    pub fn terminate(
        comptime Loop: type,
        loop: *Loop,
        state: *tempus.platform.process.State,
        ctx: ?*anyopaque,
    ) tempus.Result {
        return support.FakeProcessSeam.terminate(Loop, loop, state, &arm_wait_context(ctx).fake);
    }
};

pub const ArmWaitSaturatingProcess = tempus.ProcessTypeWith(ArmWaitLoop, SaturatingSeam);

pub const PhaseTracker = struct {
    current: u8 = 255,

    pub fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

pub const Probe = struct {
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    close_calls: usize = 0,
    close_phase: u8 = 255,
    phase: u8 = 255,
    result: ?tempus.Result = null,
    exit: tempus.ProcessExitStatus = .{},
    spawned: bool = false,
    thread_id: std.Thread.Id = 0,
    close_thread_id: std.Thread.Id = 0,

    pub fn callback(process: *Process) void {
        const self: *Probe = @ptrCast(@alignCast(process.userdata.?));
        self.calls += 1;
        self.result = process.result();
        self.exit = process.exit_status();
        self.spawned = process.last_event.spawned;
        self.thread_id = std.Thread.getCurrentId();
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    pub fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.close_thread_id = std.Thread.getCurrentId();
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    pub fn calls_reached(self: *const Probe) bool {
        return self.calls >= 1;
    }

    pub fn closes_reached(self: *const Probe) bool {
        return self.close_calls >= 1;
    }
};

pub fn noop_callback(_: *Process) void {}

pub fn noop_close(_: *Handle) void {}

/// Prints the typed raw failure before unwrapping progress to keep CI diagnostics actionable.
pub fn expect_progress(result: tempus.Result, expected: u64) !void {
    switch (result) {
        .failure => |failure| {
            std.debug.print(
                "expected progress {d}, got failure {s} raw {s}:{d}\n",
                .{ expected, @errorName(failure.kind), @tagName(failure.os.domain), failure.os.value },
            );
            return error.UnexpectedProcessFailure;
        },
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
    }
}

pub fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    tracker: *const PhaseTracker,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, .{}, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

pub fn init_fake_exec(exec: *FakeExecutor, loop: *FakeLoop, executor_io: std.Io, limit: u32) !void {
    try exec.init_in_place(gpa, loop, executor_io, .{ .concurrent_limit_max = limit });
}

pub fn deinit_fake_exec(exec: *FakeExecutor) void {
    exec.shutdown();
    exec.deinit(gpa);
}

pub fn init_driver(driver: *FakeProcess, loop: *FakeLoop, exec: *FakeExecutor) !void {
    try driver.init_in_place(loop, exec);
}

pub fn setup_process(
    process: *Process,
    probe: *Probe,
    driver: *FakeProcess,
    fake: *support.FakeProcessState,
    loop: *FakeLoop,
    exec: *FakeExecutor,
    scratch: []u8,
) !void {
    process.init_in_place(Probe.callback, Probe.close, probe);
    process.seam_data = fake;
    try loop.register_handle(&process.handle, false);
    _ = driver;
    _ = exec;
    _ = scratch;
}

pub fn spawn_default(process: *Process, driver: *FakeProcess, scratch: []u8) !void {
    try driver.spawn(process, .{ .executable = "fake-proc", .argv = &.{"fake-proc"} }, scratch);
}

pub fn wait_armed(loop: *FakeLoop, process: *Process) !void {
    try support.wait_for(FakeLoop, loop, io, process, armed, timeout_ns);
}

pub fn armed(process: *const Process) bool {
    return process.state == .watching and !process.native.worker_wait;
}

pub fn wait_callback(loop: *FakeLoop, probe: *Probe) !void {
    try support.wait_for(FakeLoop, loop, io, probe, Probe.calls_reached, timeout_ns);
}
