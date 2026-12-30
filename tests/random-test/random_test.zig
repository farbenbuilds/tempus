const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const native_supported = switch (builtin.target.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .windows => true,
    else => false,
};
const is_kqueue_target = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;
const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else
    tempus.LinuxLoop;
const Executor = tempus.ExecutorType(Loop);
const Random = tempus.RandomType(Loop);
const RandomRequest = tempus.RandomRequest;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const FakeState = struct {
    calls: usize = 0,
    worker_thread: std.Thread.Id = 0,
    live_storage: bool = false,
    freed_before_return: bool = false,
    failure: ?tempus.Failure = null,
    fill_byte: u8 = 0x5A,
    buffer_len_seen: usize = 0,
    blocking: bool = false,
    entered: ?*support.FutexGate = null,
    release: ?*support.FutexGate = null,
    gate_io: std.Io = io,
};

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    canceled: bool = false,
    bytes_filled: u64 = 0,
    phase: u8 = 255,
    thread_id: std.Thread.Id = 0,
    tracker: ?*const PhaseTracker = null,
    fake_state: ?*FakeState = null,
    fake_live_at_callback: bool = false,

    fn callback(req: *RandomRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.canceled = req.is_canceled();
        self.bytes_filled = req.bytes_filled();
        self.thread_id = std.Thread.getCurrentId();
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.fake_state) |state| self.fake_live_at_callback = state.live_storage;
    }

    fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

const FakeEntropy = struct {
    pub fn fill(req: *RandomRequest) tempus.Result {
        const probe: *Probe = @ptrCast(@alignCast(req.userdata.?));
        const state = probe.fake_state orelse return .{ .failure = .{ .kind = error.InvalidArgument } };
        state.calls += 1;
        state.worker_thread = std.Thread.getCurrentId();
        state.buffer_len_seen = req.buffer.len;
        state.live_storage = true;
        defer {
            state.live_storage = false;
            state.freed_before_return = true;
        }
        if (state.blocking) {
            if (state.entered) |entered| entered.open(state.gate_io);
            if (state.release) |release| {
                if (!release.wait(state.gate_io, timeout_ns)) return .{ .failure = .{ .kind = error.Timeout } };
            }
        }
        if (state.failure) |failure| return .{ .failure = failure };
        for (req.buffer) |*byte| byte.* = state.fill_byte;
        return .{ .progress = .{ .amount = @intCast(req.buffer.len) } };
    }
};

const FakeRandomDriver = tempus.RandomTypeWith(Loop, FakeEntropy);

const PartialState = struct {
    calls: usize = 0,
    fail_after: usize = std.math.maxInt(usize),
    max_chunk_seen: usize = 0,
    zero_progress: bool = false,
};

fn partial_read(state: *PartialState, buffer: []u8) platform.random.ReadOutcome {
    state.calls += 1;
    state.max_chunk_seen = @max(state.max_chunk_seen, buffer.len);
    if (state.calls > state.fail_after) {
        return .{ .failure = .{ .kind = error.EntropyUnavailable, .os = .{ .domain = .posix, .value = 11 } } };
    }
    if (state.zero_progress or buffer.len == 0) return .{ .progress = 0 };
    const amount = @min(buffer.len, @as(usize, 1));
    buffer[0] = @intCast(state.calls & 0xff);
    return .{ .progress = amount };
}

fn init_loop(loop: *Loop, tracker: *PhaseTracker) !void {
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

fn begin(probe: *Probe, req: *RandomRequest) void {
    probe.* = .{};
    req.init_in_place(Probe.callback, probe);
}

fn begin_fake(probe: *Probe, req: *RandomRequest, state: *FakeState) void {
    probe.* = .{ .fake_state = state };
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

fn expect_failure(probe: *const Probe, kind: tempus.Error) !tempus.Failure {
    const result = probe.result orelse return error.MissingResult;
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

test "Random: native entropy fills zero and boundary lengths" {
    if (comptime native_supported) {
        var tracker: PhaseTracker = .{};
        var loop: Loop = undefined;
        try init_loop(&loop, &tracker);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var random: Random = undefined;
        try random.init_in_place(&loop, &exec);

        const lengths = [_]usize{ 0, 1, 16, 256, 257, 512, 1024 };
        var buffer: [1040]u8 = undefined;
        var probe: Probe = .{};
        var req: RandomRequest = undefined;
        const loop_thread = std.Thread.getCurrentId();
        for (lengths) |len| {
            @memset(&buffer, 0xAA);
            begin(&probe, &req);
            probe.tracker = &tracker;
            try random.fill(&req, buffer[0..len]);
            try std.testing.expectEqual(@as(usize, 0), probe.calls);
            try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
            try wait_request(&loop, &probe);
            try expect_progress(&probe, len);
            try std.testing.expectEqual(@as(u64, @intCast(len)), probe.bytes_filled);
            try std.testing.expect(!probe.canceled);
            try std.testing.expectEqual(loop_thread, probe.thread_id);
            try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
            for (buffer[len..]) |guard| {
                try std.testing.expectEqual(@as(u8, 0xAA), guard);
            }
            if (len >= 256) {
                var changed = false;
                for (buffer[0..len]) |byte| {
                    if (byte != 0xAA) {
                        changed = true;
                        break;
                    }
                }
                try std.testing.expect(changed);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
    } else {
        return error.SkipZigTest;
    }
}

test "Random: deterministic seam fills buffers and preserves raw failures" {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var random: FakeRandomDriver = undefined;
    try random.init_in_place(&loop, &exec);

    var state: FakeState = .{ .fill_byte = 0x3C };
    var buffer: [32]u8 = @splat(0xAA);
    var probe: Probe = .{};
    var req: RandomRequest = undefined;
    begin_fake(&probe, &req, &state);
    try random.fill(&req, &buffer);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try wait_request(&loop, &probe);
    try expect_progress(&probe, buffer.len);
    try std.testing.expectEqual(@as(u64, 32), probe.bytes_filled);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x3C)), &buffer);
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expectEqual(@as(usize, 32), state.buffer_len_seen);
    try std.testing.expect(!state.live_storage);
    try std.testing.expect(state.freed_before_return);
    try std.testing.expect(!probe.fake_live_at_callback);

    state = .{ .failure = .{ .kind = error.EntropyUnavailable, .os = .{ .domain = .posix, .value = 5 } } };
    begin_fake(&probe, &req, &state);
    try random.fill(&req, buffer[0..16]);
    try wait_request(&loop, &probe);
    const failure = try expect_failure(&probe, error.EntropyUnavailable);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(@as(u32, 5), failure.os.value);
    try std.testing.expectEqual(@as(u64, 0), probe.bytes_filled);
    try std.testing.expect(!probe.fake_live_at_callback);

    state = .{ .fill_byte = 0x11 };
    probe = .{ .fake_state = &state };
    try random.fill(&req, buffer[0..4]);
    try wait_request(&loop, &probe);
    try expect_progress(&probe, 4);
    try std.testing.expectEqual(@as(u64, 4), probe.bytes_filled);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x11, 0x11, 0x11 }, buffer[0..4]);

    state = .{};
    probe = .{ .fake_state = &state };
    try random.fill(&req, buffer[0..0]);
    try wait_request(&loop, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(@as(u64, 0), probe.bytes_filled);
    try std.testing.expectEqual(@as(usize, 0), state.buffer_len_seen);
}

test "Random: chunked fill handles partial progress zero progress and failures" {
    var buffer: [5]u8 = @splat(0);
    var state: PartialState = .{};
    const result = platform.random.fill_chunked(2, &buffer, &state, partial_read);
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 5), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(usize, 5), state.calls);
    try std.testing.expectEqual(@as(usize, 2), state.max_chunk_seen);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, &buffer);

    state = .{ .fail_after = 2 };
    buffer = @splat(0);
    const failed = platform.random.fill_chunked(2, &buffer, &state, partial_read);
    switch (failed) {
        .failure => |failure| {
            try std.testing.expectEqual(error.EntropyUnavailable, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 11), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(@as(usize, 3), state.calls);

    state = .{ .zero_progress = true };
    buffer = @splat(0);
    const zero = platform.random.fill_chunked(0, &buffer, &state, partial_read);
    switch (zero) {
        .failure => |failure| {
            try std.testing.expectEqual(error.EntropyUnavailable, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(@as(usize, 1), state.calls);

    state = .{};
    var empty: [0]u8 = .{};
    const empty_result = platform.random.fill_chunked(2, &empty, &state, partial_read);
    switch (empty_result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(usize, 0), state.calls);
}

test "Random: gated worker keeps buffer and completion on loop thread" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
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
    var random: FakeRandomDriver = undefined;
    try random.init_in_place(&loop, &exec);

    var state: FakeState = .{ .fill_byte = 0x7E };
    var buffer: [8]u8 = @splat(0xAA);
    var probe: Probe = .{};
    var req: RandomRequest = undefined;
    begin_fake(&probe, &req, &state);
    probe.tracker = &tracker;
    const loop_thread = std.Thread.getCurrentId();
    try random.fill(&req, &buffer);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xAA)), &buffer);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xAA)), &buffer);

    release.open(io);
    try wait_request(&loop, &probe);
    try expect_progress(&probe, buffer.len);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0x7E)), &buffer);
    try std.testing.expectEqual(loop_thread, probe.thread_id);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(!probe.fake_live_at_callback);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    exec.shutdown();
    exec.deinit(gpa);
    exec_cleaned = true;
}

test "Random: queued cancel accepted active cancel busy and backpressure retry" {
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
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
    var random: FakeRandomDriver = undefined;
    try random.init_in_place(&loop, &exec);

    var state: FakeState = .{};
    var buffer: [8]u8 = @splat(0);
    var probe: Probe = .{};
    var req: RandomRequest = undefined;
    begin_fake(&probe, &req, &state);
    try random.fill(&req, &buffer);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, random.cancel(&req));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    const canceled_failure = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled_failure.os.domain);
    try std.testing.expectEqual(@as(u64, 0), probe.bytes_filled);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), &buffer);
    try std.testing.expectEqual(@as(usize, 0), state.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    probe = .{ .fake_state = &state };
    try random.fill(&req, &buffer);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    var second_probe: Probe = .{};
    var second_req: RandomRequest = undefined;
    begin_fake(&second_probe, &second_req, &state);
    try std.testing.expectError(error.ConcurrencyUnavailable, random.fill(&second_req, &buffer));
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, second_req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expect_progress(&probe, buffer.len);

    second_probe = .{ .fake_state = &state };
    try random.fill(&second_req, &buffer);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
    try expect_progress(&second_probe, buffer.len);
    exec.shutdown();
    exec.deinit(gpa);
    exec_cleaned = true;

    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var active_loop: Loop = undefined;
    try init_loop(&active_loop, &tracker);
    defer active_loop.deinit(gpa);
    var active_exec: Executor = undefined;
    try active_exec.init_in_place(gpa, &active_loop, threaded.io(), .{ .concurrent_limit_max = 1 });
    var active_cleaned = false;
    defer {
        release.open(threaded.io());
        if (!active_cleaned) {
            active_exec.shutdown();
            active_exec.deinit(gpa);
        }
    }
    var active_random: FakeRandomDriver = undefined;
    try active_random.init_in_place(&active_loop, &active_exec);
    state = .{
        .blocking = true,
        .entered = &entered,
        .release = &release,
        .gate_io = threaded.io(),
    };
    begin_fake(&probe, &req, &state);
    try active_random.fill(&req, &buffer);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(tempus.RequestState.active, req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, active_random.cancel(&req));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    release.open(threaded.io());
    try wait_request(&active_loop, &probe);
    try expect_progress(&probe, buffer.len);
    try std.testing.expect(!probe.canceled);
    active_exec.shutdown();
    active_exec.deinit(gpa);
    active_cleaned = true;
}

test "Random: admission rollback and shutdown drain" {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var probe: Probe = .{};
    var req: RandomRequest = undefined;
    begin(&probe, &req);
    var race: RaceContext = .{ .loop = &loop, .io = io };
    const outcome = try tempus.fs.admission.submit_and_activate(
        Loop,
        &loop,
        io,
        &req.work.request,
        RaceContext.before_advance,
        &race,
    );
    try std.testing.expectEqual(tempus.fs.admission.Outcome.completion_owned, outcome);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, race.outcome.?);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expect(req.is_canceled());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    _ = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    begin(&probe, &req);
    try loop.submit_request(&req.work.request);
    const owned = try tempus.fs.admission.resolve_failure(
        Loop,
        &loop,
        io,
        &req.work.request,
        error.QueueFull,
    );
    try std.testing.expect(!owned);
    try std.testing.expectEqual(tempus.RequestState.idle, req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var drain_loop: Loop = undefined;
    try init_loop(&drain_loop, &tracker);
    defer drain_loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &drain_loop, gated.io(), .{ .concurrent_limit_max = 1 });
    var exec_cleaned = false;
    defer {
        release.open(io);
        if (!exec_cleaned) {
            exec.shutdown();
            exec.deinit(gpa);
        }
    }
    var random: FakeRandomDriver = undefined;
    try random.init_in_place(&drain_loop, &exec);
    var state: FakeState = .{};
    var buffer: [8]u8 = @splat(0);
    begin_fake(&probe, &req, &state);
    try random.fill(&req, &buffer);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), drain_loop.pending_requests);
    exec.shutdown();
    try std.testing.expectEqual(tempus.ExecutorLifecycle.stopped, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expect(req.is_canceled());
    try drain_loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    _ = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), drain_loop.pending_requests);
    try std.testing.expect(!drain_loop.alive());
    exec.deinit(gpa);
    exec_cleaned = true;
}

const RaceContext = struct {
    loop: *Loop,
    io: std.Io,
    outcome: ?tempus.RequestCancelOutcome = null,

    fn before_advance(context: ?*anyopaque, req: *tempus.Request) void {
        const self: *RaceContext = @ptrCast(@alignCast(context.?));
        self.outcome = self.loop.cancel_request(self.io, req) catch null;
    }
};
