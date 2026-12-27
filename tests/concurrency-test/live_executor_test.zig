const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const testing_io = std.testing.io;
const expect = std.testing.expect;

const Work = tempus.Work;
const WorkState = tempus.WorkState;
const Phase = tempus.loop.Phase;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const kqueue_supported = platform.is_kqueue and @sizeOf(usize) >= 8;
const KqueueLoop = if (kqueue_supported) tempus.KqueueLoop else void;
const WindowsLoop = if (platform.is_windows) tempus.WindowsLoop else void;

fn PollTrackerType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        current: u8 = 255,
        poll_gate: ?*support.FutexGate = null,
        poll_entered: std.atomic.Value(bool) = .init(false),
        watchdog: ?*support.Watchdog = null,
        loop: ?*Loop = null,
        io: std.Io = testing_io,

        pub fn hook(context: ?*anyopaque, phase: Phase) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.current = @backingInt(phase);
            if (self.watchdog) |watchdog| {
                if (watchdog.is_fired()) {
                    if (self.loop) |target| target.stop();
                    return;
                }
            }
            if (phase == .poll and !self.poll_entered.swap(true, .acq_rel)) {
                if (self.poll_gate) |gate| gate.open(self.io);
            }
        }
    };
}

fn WakeLoop(comptime Loop: type) type {
    return struct {
        fn wake(context: ?*anyopaque) void {
            const loop: *Loop = @ptrCast(@alignCast(context.?));
            loop.wake();
        }
    };
}

const Releaser = struct {
    poll_gate: *support.FutexGate,
    poll_entered: *const std.atomic.Value(bool),
    release: *support.FutexGate,
    gate_opened: bool = false,
    saw_poll: bool = false,

    fn run(self: *Releaser) void {
        self.gate_opened = self.poll_gate.wait(testing_io, watchdog_timeout_ns);
        if (!self.gate_opened) return;
        self.saw_poll = self.poll_entered.load(.acquire);
        self.release.open(testing_io);
    }
};

const LiveProbe = struct {
    current_phase: *const u8,
    result: tempus.Result,
    entered: *support.FutexGate,
    release: *support.FutexGate,
    loop_thread: std.Thread.Id,
    work_calls: std.atomic.Value(usize) = .init(0),
    callback_calls: std.atomic.Value(usize) = .init(0),
    worker_thread: ?std.Thread.Id = null,
    callback_thread: ?std.Thread.Id = null,
    callback_state: WorkState = .idle,
    callback_progress: ?tempus.Progress = null,
    callback_failure: ?tempus.Failure = null,
    callback_phase: u8 = 255,

    fn perform(work: *Work) tempus.Result {
        const self: *LiveProbe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.work_calls.fetchAdd(1, .acq_rel);
        self.worker_thread = std.Thread.getCurrentId();
        self.entered.open(testing_io);
        const opened = self.release.wait(testing_io, watchdog_timeout_ns);
        std.debug.assert(opened);
        return self.result;
    }

    fn completed(work: *Work) void {
        const self: *LiveProbe = @ptrCast(@alignCast(work.userdata.?));
        _ = self.callback_calls.fetchAdd(1, .acq_rel);
        self.callback_thread = std.Thread.getCurrentId();
        self.callback_state = work.state();
        self.callback_progress = work.progress();
        self.callback_failure = work.failure();
        self.callback_phase = self.current_phase.*;
    }
};

fn live_case(
    comptime Loop: type,
    comptime Executor: type,
    loop: *Loop,
    tracker: *PollTrackerType(Loop),
    io: std.Io,
    expected_progress: u64,
) !void {
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var poll_gate: support.FutexGate = .{};
    tracker.poll_gate = &poll_gate;
    tracker.poll_entered.store(false, .release);
    tracker.loop = loop;
    tracker.io = testing_io;

    var watchdog: support.Watchdog = .{};
    try watchdog.start(testing_io, watchdog_timeout_ns, loop, WakeLoop(Loop).wake);
    defer watchdog.stop(testing_io);
    tracker.watchdog = &watchdog;

    var exec: Executor = undefined;
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 1 });
    var exec_cleaned = false;
    defer {
        release.open(testing_io);
        if (!exec_cleaned) {
            exec.shutdown();
            exec.deinit(gpa);
        }
    }

    const loop_thread = std.Thread.getCurrentId();
    var probe: LiveProbe = .{
        .current_phase = &tracker.current,
        .result = .{ .progress = .{ .amount = expected_progress } },
        .entered = &entered,
        .release = &release,
        .loop_thread = loop_thread,
    };
    var work: Work = undefined;
    work.init_in_place(LiveProbe.perform, LiveProbe.completed, &probe);

    try exec.submit(&work);
    try expect(entered.wait(testing_io, watchdog_timeout_ns));

    var releaser: Releaser = .{
        .poll_gate = &poll_gate,
        .poll_entered = &tracker.poll_entered,
        .release = &release,
    };
    const helper = try std.Thread.spawn(.{}, Releaser.run, .{&releaser});
    var joined = false;
    defer if (!joined) helper.join();

    try loop.run(io);
    helper.join();
    joined = true;
    watchdog.stop(testing_io);
    try expect(!watchdog.is_fired());
    try expect(releaser.gate_opened);
    try expect(releaser.saw_poll);
    try expect(tracker.poll_entered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), probe.work_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), probe.callback_calls.load(.acquire));
    const worker_thread = probe.worker_thread orelse return error.MissingWorkerThread;
    const callback_thread = probe.callback_thread orelse return error.MissingCallbackThread;
    try expect(worker_thread != loop_thread);
    try std.testing.expectEqual(loop_thread, callback_thread);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.callback_phase);
    try std.testing.expectEqual(WorkState.callback, probe.callback_state);
    try std.testing.expectEqualDeep(@as(?tempus.Progress, .{ .amount = expected_progress }), probe.callback_progress);
    try expect(probe.callback_failure == null);
    try std.testing.expectEqual(WorkState.idle, work.state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try expect(!loop.alive());

    exec.shutdown();
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    exec.deinit(gpa);
    exec_cleaned = true;
}

fn run_linux_live(comptime preference: tempus.LinuxBackendPreference) !void {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var tracker: PollTrackerType(LinuxLoop) = .{};
    var loop: LinuxLoop = undefined;
    const config: tempus.LoopConfig = .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    };
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = preference },
        config,
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => {
            if (preference == .force_io_uring) return error.SkipZigTest;
            return err;
        },
        else => return err,
    };
    defer loop.deinit(gpa);
    switch (preference) {
        .auto => try expect(
            loop.backend.active_kind() == .io_uring or loop.backend.active_kind() == .epoll,
        ),
        .force_epoll => try std.testing.expectEqual(tempus.BackendKind.epoll, loop.backend.active_kind()),
        .force_io_uring => try std.testing.expectEqual(tempus.BackendKind.io_uring, loop.backend.active_kind()),
    }
    try live_case(LinuxLoop, tempus.LinuxExecutor, &loop, &tracker, threaded.io(), 64);
}

fn run_kqueue_live() !void {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var tracker: PollTrackerType(KqueueLoop) = .{};
    var loop: KqueueLoop = undefined;
    try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    try live_case(KqueueLoop, tempus.KqueueExecutor, &loop, &tracker, threaded.io(), 66);
}

fn run_windows_live() !void {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const clock = try platform.windows.MonotonicClock.init();
    var tracker: PollTrackerType(WindowsLoop) = .{};
    var loop: WindowsLoop = undefined;
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    try live_case(WindowsLoop, tempus.WindowsExecutor, &loop, &tracker, threaded.io(), 65);
}

test "Concurrency live: windows IOCP blocking poll wakes on executor completion" {
    if (comptime platform.is_windows) try run_windows_live();
}

test "Concurrency live: linux auto blocking poll wakes on executor completion" {
    if (comptime platform.is_linux) try run_linux_live(.auto);
}

test "Concurrency live: linux epoll blocking poll wakes on executor completion" {
    if (comptime platform.is_linux) try run_linux_live(.force_epoll);
}

test "Concurrency live: linux io_uring blocking poll wakes on executor completion" {
    if (comptime platform.is_linux) try run_linux_live(.force_io_uring);
}

test "Concurrency live: kqueue blocking poll wakes on executor completion" {
    if (comptime kqueue_supported) try run_kqueue_live();
}
