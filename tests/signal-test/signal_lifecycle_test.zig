const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const gpa = std.testing.allocator;
const io = std.testing.io;

const FakeLoop = tempus.LoopType(support.FakeSignalBackend, *support.Clock);
const FakeExecutor = tempus.ExecutorType(FakeLoop);
const Signal = tempus.Signal;
const SignalKind = tempus.SignalKind;
const Handle = tempus.Handle;
const Signals = tempus.SignalType(FakeLoop);
const platform_signal = tempus.platform.signal;
const SigState = platform_signal.State;
const SigEvent = platform_signal.Event;
const SigStop = platform_signal.StopOutcome;
const SigNext = platform_signal.NextOutcome;

/// Fake backend wrapper with deterministic completed-stop faults for teardown tests.
const FaultSignalBackend = struct {
    pub const Event = tempus.ReadyEvent;
    inner: support.FakeSignalBackend,
    stop_retry_remaining: u32 = 0,
    stop_error_remaining: u32 = 0,
    retry_retry_remaining: u32 = 0,
    retry_error_remaining: u32 = 0,
    stop_attempts: u32 = 0,
    retry_attempts: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FaultSignalBackend {
        return .{ .inner = try support.FakeSignalBackend.init(allocator) };
    }
    pub fn deinit(self: *FaultSignalBackend) void {
        self.inner.deinit();
    }
    pub fn poll_event_limit(self: *const FaultSignalBackend) u32 {
        return self.inner.poll_event_limit();
    }
    pub fn poll(self: *FaultSignalBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        return self.inner.poll(timeout_ns);
    }
    pub fn wake(self: *FaultSignalBackend) void {
        self.inner.wake();
    }
    pub fn signal_validate(self: *FaultSignalBackend, kind: SignalKind) tempus.Error!void {
        return self.inner.signal_validate(kind);
    }
    pub fn signal_start(self: *FaultSignalBackend, state: *SigState, token: u64, kind: SignalKind) tempus.Result {
        return self.inner.signal_start(state, token, kind);
    }
    pub fn signal_stop(
        self: *FaultSignalBackend,
        state: *SigState,
        token: u64,
        completed: bool,
    ) tempus.Error!SigStop {
        self.stop_attempts += 1;
        if (self.stop_error_remaining > 0) {
            self.stop_error_remaining -= 1;
            return error.Busy;
        }
        if (self.stop_retry_remaining > 0) {
            self.stop_retry_remaining -= 1;
            return .cancel_retry;
        }
        return self.inner.signal_stop(state, token, completed);
    }
    pub fn signal_retry_cancel(self: *FaultSignalBackend, state: *SigState, token: u64) tempus.Error!SigStop {
        self.retry_attempts += 1;
        if (self.retry_error_remaining > 0) {
            self.retry_error_remaining -= 1;
            return error.Busy;
        }
        if (self.retry_retry_remaining > 0) {
            self.retry_retry_remaining -= 1;
            return .cancel_retry;
        }
        return self.inner.signal_stop(state, token, true);
    }
    pub fn signal_finish_stop(self: *FaultSignalBackend, state: *SigState, token: u64) void {
        self.inner.signal_finish_stop(state, token);
    }
    pub fn signal_rearm(self: *FaultSignalBackend, state: *SigState, token: u64) tempus.Result {
        return self.inner.signal_rearm(state, token);
    }
    pub fn signal_begin_delivery(
        self: *FaultSignalBackend,
        state: *SigState,
        token: u64,
        code: i32,
        flags: u16,
    ) void {
        self.inner.signal_begin_delivery(state, token, code, flags);
    }
    pub fn signal_next(
        self: *FaultSignalBackend,
        state: *SigState,
        token: u64,
        code: i32,
        flags: u16,
        event_out: *SigEvent,
    ) SigNext {
        return self.inner.signal_next(state, token, code, flags, event_out);
    }
};
const FaultLoop = tempus.LoopType(FaultSignalBackend, *support.Clock);
const FaultSignals = tempus.SignalType(FaultLoop);

fn init_fault(loop: *FaultLoop, clock: *support.Clock) !void {
    try loop.init_in_place_with_backend(gpa, clock, try FaultSignalBackend.init(gpa), .{});
}

fn init_fault_exec(exec: *tempus.ExecutorType(FaultLoop), loop: *FaultLoop) !void {
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 2 });
}

fn deinit_fault_exec(exec: *tempus.ExecutorType(FaultLoop)) void {
    exec.shutdown();
    exec.deinit(gpa);
}

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    phase: u8 = 255,
    close_calls: usize = 0,
    kinds: [20]SignalKind = @splat(.interrupt),
    counts: [20]u32 = @splat(0),
    last_kind: ?SignalKind = null,
    last_count: u32 = 0,
    last_event: ?tempus.SignalEvent = null,

    fn callback(watcher: *Signal) void {
        const self: *Probe = @ptrCast(@alignCast(watcher.userdata.?));
        self.last_event = watcher.last_event;
        self.last_kind = watcher.last_event.kind;
        self.last_count = watcher.last_event.count;
        if (self.calls < self.kinds.len) {
            self.kinds[self.calls] = watcher.last_event.kind;
            self.counts[self.calls] = watcher.last_event.count;
        }
        self.calls += 1;
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

const SeamSignals = tempus.SignalTypeWith(FakeLoop, support.FakeSignalBackend);

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    backend: support.FakeSignalBackend,
    tracker: *const PhaseTracker,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn init_fake_exec(exec: *FakeExecutor, loop: *FakeLoop) !void {
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 2 });
}

fn deinit_fake_exec(exec: *FakeExecutor) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn expect_failure(probe: *const Probe, kind: tempus.Error, domain: tempus.OsDomain, raw: u32) !void {
    const event = probe.last_event orelse return error.MissingEvent;
    switch (event.result) {
        .failure => |failure| {
            try std.testing.expectEqual(kind, failure.kind);
            try std.testing.expectEqual(domain, failure.os.domain);
            try std.testing.expectEqual(raw, failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

test "Signal: SignalTypeWith seam drives the deterministic backend" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);
    var signals: SeamSignals = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user2);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.start_calls);
    try loop.backend.inject_signal(watcher.token, 4);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(SignalKind.user2, probe.last_kind.?);
    try std.testing.expectEqual(@as(u32, 4), probe.last_count);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try signals.stop(&watcher);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: fake bounded delivery coalesces counts and respects turn budget" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);
    var signals: Signals = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .child);
    const token = watcher.token;
    var injected: usize = 0;
    while (injected < 18) : (injected += 1) {
        try loop.backend.inject_signal(token, @intCast(injected + 1));
    }
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 16), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), probe.counts[0]);
    try std.testing.expectEqual(@as(u32, 16), probe.counts[15]);
    try std.testing.expect(watcher.rearm_pending or watcher.state == .armed);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 18), probe.calls);
    try std.testing.expectEqual(@as(u32, 17), probe.counts[16]);
    try std.testing.expectEqual(@as(u32, 18), probe.counts[17]);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: fake rearm retry exhaustion and hard failure settle once" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);
    var signals: Signals = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    const token = watcher.token;
    loop.backend.fail_rearm_queue_full = 16;
    try loop.backend.inject_signal(token, 1);
    var attempts: usize = 0;
    while (probe.calls < 2 and attempts < 16) : (attempts += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try expect_failure(&probe, error.Busy, .none, 0);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());

    try signals.start(&watcher, .user2);
    loop.backend.fail_rearm_queue_full = 0;
    loop.backend.fail_rearm_failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try loop.backend.inject_signal(watcher.token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    try expect_failure(&probe, error.NotFound, .posix, 2);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: negative readiness failure settles once and deactivates" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);
    var signals: Signals = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    try loop.backend.inject_ready(watcher.token, -13);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expect_failure(&probe, error.Os, .posix, 13);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try loop.run_now(io);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: token decoder isolates signal process and fs_event markers" {
    const contract = tempus.platform.contract;
    const signal_codec = tempus.signal_driver.token_codec;
    const fs_codec = tempus.fs_event_driver.token_codec;
    const observer_flag = contract.TokenNamespace.observer_flag;
    const index: u32 = 5;
    const generation: u32 = 9;
    const signal_token = signal_codec.encode(index, generation);
    const fs_token = fs_codec.encode(index, generation);
    try std.testing.expect(signal_codec.decode(signal_token) != null);
    try std.testing.expect(fs_codec.decode(signal_token) == null);
    try std.testing.expect(fs_codec.decode(fs_token) != null);
    try std.testing.expect(signal_codec.decode(fs_token) == null);

    const process_token = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 30),
        generation,
    );
    try std.testing.expect(signal_codec.decode(process_token) == null);
    try std.testing.expect(fs_codec.decode(process_token) == null);
    const forged_signal = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 29) | (@as(u32, 1) << 30),
        generation,
    );
    try std.testing.expect(signal_codec.decode(forged_signal) == null);
    try std.testing.expect(fs_codec.decode(forged_signal) == null);
    const forged_signal_fs = contract.TokenNamespace.encode(
        observer_flag,
        index | (@as(u32, 1) << 29) | (@as(u32, 1) << 31),
        generation,
    );
    try std.testing.expect(signal_codec.decode(forged_signal_fs) == null);
    try std.testing.expect(fs_codec.decode(forged_signal_fs) == null);
    const max_index_token = signal_codec.encode(signal_codec.max_index, generation);
    const decoded = signal_codec.decode(max_index_token) orelse return error.MissingToken;
    try std.testing.expectEqual(signal_codec.max_index, decoded.index);
}

test "Signal: failure teardown retries stop busy and releases registration once" {
    var clock: support.Clock = .{};
    var loop: FaultLoop = undefined;
    try init_fault(&loop, &clock);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(FaultLoop) = undefined;
    try init_fault_exec(&exec, &loop);
    defer deinit_fault_exec(&exec);
    var signals: FaultSignals = undefined;
    try signals.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    const token = watcher.token;
    loop.backend.inner.fail_rearm_queue_full = 16;
    loop.backend.stop_retry_remaining = 1;
    loop.backend.retry_retry_remaining = 1;
    try loop.backend.inner.inject_signal(token, 1);
    var turns: usize = 0;
    while (probe.calls < 2 and turns < 24) : (turns += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try expect_failure(&probe, error.Busy, .none, 0);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.inner.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.inner.pending_cancel_count());
    try std.testing.expect(loop.backend.stop_attempts >= 1);
    try std.testing.expect(loop.backend.retry_attempts >= 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: failure delivery retries stop error before settling once" {
    var clock: support.Clock = .{};
    var loop: FaultLoop = undefined;
    try init_fault(&loop, &clock);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(FaultLoop) = undefined;
    try init_fault_exec(&exec, &loop);
    defer deinit_fault_exec(&exec);
    var signals: FaultSignals = undefined;
    try signals.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user2);
    const token = watcher.token;
    loop.backend.stop_error_remaining = 1;
    loop.backend.retry_error_remaining = 1;
    const raw_failure: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .posix, .value = 13 },
    };
    try loop.backend.inner.inject_result(token, .{ .failure = raw_failure });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.cancelling, watcher.state);
    try std.testing.expect(watcher.cancel_retry);
    try std.testing.expect(watcher.pending_failure != null);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.inner.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.cancelling, watcher.state);
    try std.testing.expect(watcher.cancel_retry);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expect_failure(&probe, error.Os, .posix, 13);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.inner.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: close drains deferred failure teardown and suppresses callback" {
    var clock: support.Clock = .{};
    var loop: FaultLoop = undefined;
    try init_fault(&loop, &clock);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(FaultLoop) = undefined;
    try init_fault_exec(&exec, &loop);
    defer deinit_fault_exec(&exec);
    var signals: FaultSignals = undefined;
    try signals.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    const token = watcher.token;
    loop.backend.stop_retry_remaining = 1;
    loop.backend.retry_retry_remaining = 1;
    const raw_failure: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try loop.backend.inner.inject_result(token, .{ .failure = raw_failure });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.cancelling, watcher.state);
    try std.testing.expect(watcher.cancel_retry);
    try loop.close_handle(&watcher.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(watcher.pending_failure == null);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(tempus.SignalStatus.cancelling, watcher.state);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.inner.active_count());
    try std.testing.expect(!loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

fn run_cancel_exhaustion(use_error: bool, close_only: bool, stop_each_turn: bool) !void {
    var clock: support.Clock = .{};
    var loop: FaultLoop = undefined;
    try init_fault(&loop, &clock);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(FaultLoop) = undefined;
    try init_fault_exec(&exec, &loop);
    defer deinit_fault_exec(&exec);
    var signals: FaultSignals = undefined;
    try signals.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    const max = std.math.maxInt(u32);
    if (use_error) {
        loop.backend.stop_error_remaining = max;
        loop.backend.retry_error_remaining = max;
    } else {
        loop.backend.stop_retry_remaining = max;
        loop.backend.retry_retry_remaining = max;
    }
    if (close_only) {
        try loop.close_handle(&watcher.handle);
    } else {
        const raw_failure: tempus.Failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = 2 },
        };
        try loop.backend.inner.inject_result(watcher.token, .{ .failure = raw_failure });
    }
    var turns: usize = 0;
    while (turns < 12 and probe.calls == 0 and probe.close_calls == 0 and watcher.state != .idle) : (turns += 1) {
        if (stop_each_turn and watcher.state == .cancelling) try signals.stop(&watcher);
        try loop.run_now(io);
    }
    try std.testing.expect(turns < 12);
    try std.testing.expectEqual(@as(u32, 8), loop.backend.retry_attempts);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.inner.finish_stop_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.inner.active_count());
    try std.testing.expect(watcher.last_failure() != null);
    try std.testing.expect(!tempus.signal_driver.has_pending_work(FaultLoop, &loop));
    if (stop_each_turn) {
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
        try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[watcher.handle.slot.index].get_state());
        try loop.close_handle(&watcher.handle);
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expect(!loop.alive());
        return;
    }
    if (close_only) {
        try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
        try std.testing.expect(!loop.alive());
        return;
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expect_failure(&probe, error.Os, .posix, 2);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: permanent cancel failure exhausts bounded retries and settles once" {
    try run_cancel_exhaustion(false, false, false);
    try run_cancel_exhaustion(true, false, false);
}

test "Signal: permanent cancel failure during close drains bounded and completes" {
    try run_cancel_exhaustion(false, true, false);
    try run_cancel_exhaustion(true, true, false);
}

test "Signal: repeated stop during cancel retries keeps bounded attempts" {
    try run_cancel_exhaustion(false, false, true);
    try run_cancel_exhaustion(true, false, true);
}
