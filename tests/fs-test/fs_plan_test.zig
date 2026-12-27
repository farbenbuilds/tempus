const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const is_kqueue_target = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;
const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else
    tempus.LinuxLoop;
const Executor = tempus.ExecutorType(Loop);
const Fs = tempus.FsType(Loop);
const FsRequest = tempus.FsRequest;
const FsFile = tempus.FsFile;
const FsStat = tempus.FsStat;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.FsOp = null,
    plan: ?tempus.FsPlan = null,
    canceled: bool = false,
    phase: u8 = 255,
    tracker: ?*const PhaseTracker = null,
    thread_id: std.Thread.Id = 0,

    fn callback(req: *FsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.op = req.op();
        self.plan = req.plan();
        self.canceled = req.is_canceled();
        self.thread_id = std.Thread.getCurrentId();
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

const CancelProbe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,

    fn callback(req: *tempus.Request) void {
        const self: *CancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result;
    }
};

fn init_generic_loop(loop: *Loop, tracker: *PhaseTracker) !void {
    if (comptime builtin.os.tag == .linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .auto },
            .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = tracker },
        );
    } else if (comptime builtin.os.tag == .windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = tracker,
        });
    } else {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = tracker,
        });
    }
}

fn init_linux_loop(
    loop: *Loop,
    tracker: *PhaseTracker,
    preference: tempus.LinuxBackendPreference,
    config: tempus.LoopConfig,
) !void {
    if (comptime builtin.os.tag == .linux) {
        var merged = config;
        merged.phase_hook = PhaseTracker.hook;
        merged.phase_hook_context = tracker;
        loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = preference },
            merged,
        ) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
    } else {
        return error.SkipZigTest;
    }
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn begin(probe: *Probe, req: *FsRequest) void {
    probe.* = .{};
    req.init_in_place(Probe.callback, probe);
}

fn wait_request(loop: *Loop, probe: *Probe) !void {
    try support.wait_for(Loop, loop, io, probe, Probe.done, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

fn expect_progress(probe: *const Probe, expected: u64) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

test "Filesystem planning: forced epoll reads and writes on worker without replay" {
    if (comptime builtin.os.tag == .linux) {
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_linux_loop(&loop, &tracker, .force_epoll, .{});
        defer loop.deinit(gpa);
        try std.testing.expectEqual(tempus.BackendKind.epoll, loop.backend.active_kind());
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try temp_path(&tmp, "epoll.bin");
        defer gpa.free(path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var file: FsFile = FsFile.invalid;
        begin(&probe, &req);
        try fs.open(&req, path, .{ .read = true, .write = true, .create = true, .truncate = true }, &file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);

        begin(&probe, &req);
        try fs.write(&req, file, "epoll", 3);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 5);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(tempus.FsOp.write, probe.op.?);
        var buffer: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.read(&req, file, &buffer, 3);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 5);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqualStrings("epoll", buffer[0..5]);
        begin(&probe, &req);
        try fs.close(&req, file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
    }
}

test "Filesystem planning: ring direct reads writes and op-slot rollback" {
    if (comptime builtin.os.tag == .linux) {
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_linux_loop(&loop, &tracker, .force_io_uring, .{ .op_capacity_max = 1 });
        defer loop.deinit(gpa);
        try std.testing.expectEqual(tempus.BackendKind.io_uring, loop.backend.active_kind());
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try temp_path(&tmp, "ring.bin");
        defer gpa.free(path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var file: FsFile = FsFile.invalid;
        begin(&probe, &req);
        try fs.open(&req, path, .{ .read = true, .write = true, .create = true, .truncate = true }, &file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);

        begin(&probe, &req);
        try fs.write(&req, file, "ring", 2);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 4);
        try std.testing.expectEqual(tempus.FsPlan.direct, probe.plan.?);
        try std.testing.expectEqual(tempus.FsOp.write, probe.op.?);

        const pair = try platform.posix.Runtime.pipe_nonblocking();
        defer support.close_fd_quiet(pair[0]);
        defer support.close_fd_quiet(pair[1]);
        var dummy_probe: Probe = .{};
        var dummy_req: FsRequest = undefined;
        dummy_req.init_in_place(Probe.callback, &dummy_probe);
        try loop.submit_request(&dummy_req.work.request);
        try loop.activate_request(&dummy_req.work.request);
        try loop.submit_write(&dummy_req.work.request, pair[1], "x", 0);
        try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());

        var read_buffer: [8]u8 = @splat(0);
        begin(&probe, &req);
        try std.testing.expectError(error.QueueFull, fs.read(&req, file, &read_buffer, 0));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
        try std.testing.expectEqual(tempus.RequestState.idle, req.work.request.load_control_atomic().state);

        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), dummy_probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());

        begin(&probe, &req);
        try fs.read(&req, file, &read_buffer, 0);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 6);
        try std.testing.expectEqual(tempus.FsPlan.direct, probe.plan.?);
        try std.testing.expectEqualStrings("\x00\x00ring", read_buffer[0..6]);

        begin(&probe, &req);
        try fs.close(&req, file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
    }
}

test "Filesystem planning: deferred worker cancellation and backpressure retry" {
    if (comptime platform.is_posix or platform.is_windows) {
        var deferred = support.DeferredIo.init(gpa, io, .{});
        defer deferred.deinit();
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_generic_loop(&loop, &tracker);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, deferred.io(), .{ .concurrent_limit_max = 1 });
        var exec_cleaned = false;
        defer {
            if (!exec_cleaned) {
                exec.shutdown();
                exec.deinit(gpa);
            }
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const cancelled_path = try temp_path(&tmp, "cancelled");
        defer gpa.free(cancelled_path);
        const first_path = try temp_path(&tmp, "first");
        defer gpa.free(first_path);
        const second_path = try temp_path(&tmp, "second");
        defer gpa.free(second_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        begin(&probe, &req);
        try fs.mkdir(&req, cancelled_path, 0o755);
        try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fs.cancel(&req));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        const result = probe.result orelse return error.MissingResult;
        switch (result) {
            .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
            .progress => return error.ExpectedFailure,
        }
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
        var stat_out: FsStat = .{};
        const stat_result = platform.fs.stat(cancelled_path, &stat_out);
        switch (stat_result) {
            .failure => |failure| try std.testing.expectEqual(error.NotFound, failure.kind),
            .progress => return error.ExpectedFailure,
        }

        begin(&probe, &req);
        try fs.mkdir(&req, first_path, 0o755);
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        var second_probe: Probe = .{};
        var second_req: FsRequest = undefined;
        begin(&second_probe, &second_req);
        try std.testing.expectError(
            error.ConcurrencyUnavailable,
            fs.mkdir(&second_req, second_path, 0o755),
        );
        try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        try std.testing.expectEqual(tempus.RequestState.idle, second_req.work.request.load_control_atomic().state);

        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 0), exec.active_count());

        begin(&second_probe, &second_req);
        try fs.mkdir(&second_req, second_path, 0o755);
        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
        try expect_progress(&second_probe, 0);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());

        exec.shutdown();
        exec.deinit(gpa);
        exec_cleaned = true;
    }
}

test "Filesystem planning: gated worker defers result storage and callback to loop thread" {
    if (comptime platform.is_posix or platform.is_windows) {
        var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
        defer threaded.deinit();
        var entered: support.FutexGate = .{};
        var release: support.FutexGate = .{};
        var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_generic_loop(&loop, &tracker);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, gated.io(), .{ .concurrent_limit_max = 1 });
        var exec_cleaned = false;
        defer {
            release.open(io);
            if (!exec_cleaned) {
                exec.shutdown();
                exec.deinit(gpa);
            }
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "stat.bin", .data = "abcd" });
        const path = try temp_path(&tmp, "stat.bin");
        defer gpa.free(path);

        var stat_out: FsStat = .{ .size = 777 };
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        begin(&probe, &req);
        probe.tracker = &tracker;
        const loop_thread = std.Thread.getCurrentId();
        try fs.stat(&req, path, &stat_out);
        try std.testing.expect(entered.wait(io, timeout_ns));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u64, 777), stat_out.size);
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u64, 777), stat_out.size);

        release.open(io);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(@as(u64, 4), stat_out.size);
        try std.testing.expectEqual(tempus.FsFileKind.file, stat_out.kind);
        try std.testing.expectEqual(loop_thread, probe.thread_id);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());

        exec.shutdown();
        exec.deinit(gpa);
        exec_cleaned = true;
    }
}

test "Filesystem planning: shutdown drains gated queued worker as Canceled" {
    if (comptime platform.is_posix or platform.is_windows) {
        var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
        defer threaded.deinit();
        var entered: support.FutexGate = .{};
        var release: support.FutexGate = .{};
        var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_generic_loop(&loop, &tracker);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, gated.io(), .{ .concurrent_limit_max = 1 });
        var exec_cleaned = false;
        defer {
            release.open(io);
            if (!exec_cleaned) {
                exec.shutdown();
                exec.deinit(gpa);
            }
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try temp_path(&tmp, "drain");
        defer gpa.free(path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        begin(&probe, &req);
        try fs.mkdir(&req, path, 0o755);
        try std.testing.expect(entered.wait(io, timeout_ns));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);

        exec.shutdown();
        try std.testing.expectEqual(tempus.ExecutorLifecycle.stopped, exec.lifecycle());
        try std.testing.expectEqual(@as(u32, 0), exec.active_count());
        try std.testing.expect(req.is_canceled());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        const result = probe.result orelse return error.MissingResult;
        switch (result) {
            .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
            .progress => return error.ExpectedFailure,
        }
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
        var stat_out: FsStat = .{};
        const stat_result = platform.fs.stat(path, &stat_out);
        switch (stat_result) {
            .failure => |failure| try std.testing.expectEqual(error.NotFound, failure.kind),
            .progress => return error.ExpectedFailure,
        }

        exec.deinit(gpa);
        exec_cleaned = true;
    }
}

test "Filesystem planning: direct ring cancel reports Busy then explicit Canceled" {
    if (comptime builtin.os.tag == .linux) {
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_linux_loop(&loop, &tracker, .force_io_uring, .{});
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        const pair = try platform.posix.Runtime.pipe_nonblocking();
        defer support.close_fd_quiet(pair[0]);
        defer support.close_fd_quiet(pair[1]);
        const pipe_file = FsFile.from_posix(pair[0]);

        var buffer: [8]u8 = @splat(0);
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        begin(&probe, &req);
        try fs.read(&req, pipe_file, &buffer, 0);
        try std.testing.expectEqual(tempus.FsPlan.direct, req.plan());
        try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
        try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, fs.cancel(&req));

        var cancel_probe: CancelProbe = .{};
        var cancel_req: tempus.Request = undefined;
        cancel_req.init_in_place(CancelProbe.callback, &cancel_probe);
        try std.testing.expectEqual(
            tempus.RequestCancelOutcome.accepted,
            try fs.cancel_operation(&req, &cancel_req),
        );
        try loop.run(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expect(probe.canceled);
        const result = probe.result orelse return error.MissingResult;
        switch (result) {
            .failure => |failure| {
                try std.testing.expectEqual(error.Canceled, failure.kind);
                try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
                try std.testing.expect(failure.os.value != 0);
            },
            .progress => return error.ExpectedFailure,
        }
        try std.testing.expectEqual(@as(usize, 1), cancel_probe.calls);
        const cancel_result = cancel_probe.result orelse return error.MissingResult;
        switch (cancel_result) {
            .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
            .failure => return error.ExpectedProgress,
        }
        try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
    }
}
