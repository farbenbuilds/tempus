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
