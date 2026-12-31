const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const gpa = std.testing.allocator;
const io = std.testing.io;

const FakeLoop = tempus.LoopType(support.FakeSignalBackend, *support.Clock);
const FakeExecutor = tempus.ExecutorType(FakeLoop);
const Signal = tempus.Signal;
const SignalEvent = tempus.SignalEvent;
const SignalKind = tempus.SignalKind;
const Handle = tempus.Handle;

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
    close_phase: u8 = 255,
    last_event: ?SignalEvent = null,
    kinds: [20]SignalKind = @splat(.interrupt),
    counts: [20]u32 = @splat(0),
    saw_failure: bool = false,
    expected_calls: usize = 0,
    expected_closes: usize = 0,
    driver: ?*Signals = null,
    watcher: ?*Signal = null,
    stop_in_callback: bool = false,
    close_in_callback: bool = false,

    fn callback(watcher: *Signal) void {
        const self: *Probe = @ptrCast(@alignCast(watcher.userdata.?));
        self.last_event = watcher.last_event;
        switch (watcher.last_event.result) {
            .failure => self.saw_failure = true,
            .progress => {},
        }
        if (self.calls < self.kinds.len) {
            self.kinds[self.calls] = watcher.last_event.kind;
            self.counts[self.calls] = watcher.last_event.count;
        }
        self.calls += 1;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.stop_in_callback) {
            if (self.driver) |driver| driver.stop(watcher) catch unreachable; // Invariant: watcher is active.
        }
        if (self.close_in_callback) {
            if (self.watcher) |target| {
                const driver = self.driver orelse unreachable; // Invariant: test driver is assigned.
                driver.loop.close_handle(&target.handle) catch unreachable; // Invariant: handle registered.
            }
        }
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn calls_reached(self: *const Probe) bool {
        return self.calls >= self.expected_calls;
    }

    fn closes_reached(self: *const Probe) bool {
        return self.close_calls >= self.expected_closes;
    }
};

const Signals = tempus.SignalType(FakeLoop);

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

fn noop_callback(_: *Signal) void {}

fn noop_close(_: *Handle) void {}

test "Signal: root and platform exports expose the signal watcher surface" {
    try std.testing.expect(@hasDecl(tempus, "signal"));
    try std.testing.expect(@hasDecl(tempus, "Signal"));
    try std.testing.expect(@hasDecl(tempus, "SignalKind"));
    try std.testing.expect(@hasDecl(tempus, "SignalType"));
    try std.testing.expect(@hasDecl(tempus, "SignalTypeWith"));
    try std.testing.expect(@hasDecl(tempus, "SignalEvent"));
    try std.testing.expect(@hasDecl(tempus, "SignalStatus"));
    try std.testing.expect(@hasDecl(tempus, "SignalOptions"));
    try std.testing.expect(@hasDecl(tempus, "SignalScope"));
    try std.testing.expect(@hasDecl(tempus, "SignalPlan"));
    try std.testing.expect(@hasDecl(tempus, "SignalCapabilities"));
    try std.testing.expect(@hasDecl(tempus, "signal_executor_fallback_supported"));
    try std.testing.expect(@hasDecl(tempus, "LinuxSignal"));
    try std.testing.expect(@hasDecl(tempus, "KqueueSignal"));
    try std.testing.expect(@hasDecl(tempus, "WindowsSignal"));
    try std.testing.expect(@hasDecl(tempus.platform, "signal"));
    try std.testing.expect(tempus.Signal == tempus.signal.Signal);
    try std.testing.expect(tempus.SignalKind == tempus.signal.Kind);
    try std.testing.expect(tempus.SignalEvent == tempus.signal.Event);
    try std.testing.expect(tempus.SignalType == tempus.signal.SignalType);
    try std.testing.expect(tempus.SignalTypeWith == tempus.signal.SignalTypeWith);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.Signal, "handle"));
    try std.testing.expect(@hasDecl(tempus.platform.signal, "NativeBackend"));
    try std.testing.expect(@hasDecl(tempus.platform.signal, "test_deliver_console"));

    var watcher: Signal = undefined;
    watcher.init_in_place(noop_callback, noop_close, null);
    try std.testing.expectEqual(tempus.HandleKind.signal, watcher.handle.kind);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expect(!watcher.is_active());
}

test "Signal: fake validation rejects unsupported kinds and bad inputs" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .supported = false }, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);
    var signals: Signals = undefined;
    try signals.init_in_place(&loop, &exec);

    var probe: Probe = .{ .tracker = &tracker };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    try std.testing.expectError(error.InvalidArgument, signals.start(&watcher, .user1));
    try loop.register_handle(&watcher.handle, false);
    watcher.callback = null;
    try std.testing.expectError(error.InvalidArgument, signals.start(&watcher, .user1));
    watcher.callback = Probe.callback;
    try std.testing.expectError(error.NotSupported, signals.start(&watcher, .user1));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.validate_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expect(!loop.alive());
}

test "Signal: fake delivery rearm ordering and failure preserve raw codes" {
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

    var probe: Probe = .{ .tracker = &tracker, .driver = &signals };
    var watcher: Signal = undefined;
    watcher.init_in_place(Probe.callback, Probe.close, &probe);
    probe.watcher = &watcher;
    try loop.register_handle(&watcher.handle, false);
    try signals.start(&watcher, .user1);
    try std.testing.expectEqual(tempus.SignalStatus.armed, watcher.state);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.start_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    const token = watcher.token;
    try std.testing.expect(token != 0);

    try loop.backend.inject_signal(token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(SignalKind.user1, probe.last_event.?.kind);
    try std.testing.expectEqual(@as(u32, 1), probe.last_event.?.count);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.rearm_calls);
    try std.testing.expectEqual(tempus.SignalStatus.armed, watcher.state);

    loop.backend.fail_rearm_queue_full = 1;
    try loop.backend.inject_signal(token, 3);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u32, 3), probe.last_event.?.count);
    try std.testing.expect(watcher.rearm_pending);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.rearm_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(!watcher.rearm_pending);
    try std.testing.expectEqual(@as(u32, 3), loop.backend.rearm_calls);

    const raw_failure: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .posix, .value = 13 },
    };
    try loop.backend.inject_result(token, .{ .failure = raw_failure });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try expect_failure(&probe, error.Os, .posix, 13);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());

    try signals.start(&watcher, .user1);
    const restarted_token = watcher.token;
    try std.testing.expect(restarted_token != token);
    loop.backend.next_failure = raw_failure;
    try loop.backend.inject_signal(restarted_token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    try expect_failure(&probe, error.Os, .posix, 13);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[watcher.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());

    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expect(!loop.alive());
}

test "Signal: fake stop and restart reject stale tokens and forged markers" {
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
    const first_token = watcher.token;
    const first_generation = watcher.generation;
    const contract = tempus.platform.contract;
    const observer_flag = contract.TokenNamespace.observer_flag;
    const slot_index = watcher.handle.slot.index;
    const fs_event_token = contract.TokenNamespace.encode(
        observer_flag,
        slot_index | (@as(u32, 1) << 31),
        first_generation,
    );
    const process_token = contract.TokenNamespace.encode(
        observer_flag,
        slot_index | (@as(u32, 1) << 30),
        first_generation,
    );
    const both_markers_token = contract.TokenNamespace.encode(
        observer_flag,
        slot_index | (@as(u32, 1) << 30) | (@as(u32, 1) << 29),
        first_generation,
    );
    try loop.backend.inject_ready(fs_event_token, 0);
    try loop.backend.inject_ready(process_token, 0);
    try loop.backend.inject_ready(both_markers_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try signals.stop(&watcher);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try loop.backend.inject_ready(first_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try signals.start(&watcher, .user1);
    const second_token = watcher.token;
    try std.testing.expect(first_token != second_token);
    try std.testing.expectEqual(first_generation + 2, watcher.generation);
    try loop.backend.inject_ready(first_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.inject_signal(second_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(SignalKind.user1, probe.last_event.?.kind);

    try loop.close_handle(&watcher.handle);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try loop.backend.inject_ready(second_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "Signal: fake cancel retry and close drain order callbacks once" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .async_cancel = true, .fail_cancel_queue_full = 2 }, &tracker);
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
    try signals.start(&watcher, .user2);
    const token = watcher.token;
    try loop.close_handle(&watcher.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try std.testing.expect(watcher.cancel_retry);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(watcher.cancel_retry);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(!watcher.cancel_retry);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try std.testing.expect(loop.alive());

    try loop.backend.inject_cancel_complete(token);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());

    try loop.backend.inject_ready(token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Signal: fake start failure rolls back and preserves raw codes" {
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

    loop.backend.fail_start_error = error.AccessDenied;
    try std.testing.expectError(error.AccessDenied, signals.start(&watcher, .user1));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[watcher.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    loop.backend.fail_start_failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try std.testing.expectError(error.NotFound, signals.start(&watcher, .user1));
    const recorded = watcher.last_failure() orelse return error.MissingStartFailure;
    try std.testing.expectEqual(error.NotFound, recorded.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, recorded.os.domain);
    try std.testing.expectEqual(@as(u32, 2), recorded.os.value);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher.state);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.close_handle(&watcher.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Signal: fake duplicate ownership and reentrant stop and close callbacks" {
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

    var probe_a: Probe = .{ .tracker = &tracker, .stop_in_callback = true, .driver = &signals };
    var watcher_a: Signal = undefined;
    watcher_a.init_in_place(Probe.callback, Probe.close, &probe_a);
    probe_a.watcher = &watcher_a;
    var probe_b: Probe = .{ .tracker = &tracker };
    var watcher_b: Signal = undefined;
    watcher_b.init_in_place(Probe.callback, Probe.close, &probe_b);
    try loop.register_handle(&watcher_a.handle, false);
    try loop.register_handle(&watcher_b.handle, false);

    try signals.start(&watcher_a, .user1);
    try std.testing.expectError(error.AlreadyExists, signals.start(&watcher_b, .user1));
    try signals.start(&watcher_b, .user2);
    const token_a = watcher_a.token;
    try loop.backend.inject_signal(token_a, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe_a.calls);
    try std.testing.expectEqual(tempus.SignalStatus.idle, watcher_a.state);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.rearm_calls);
    try std.testing.expect(loop.alive());

    try signals.start(&watcher_a, .user1);
    try std.testing.expect(watcher_a.token != token_a);
    probe_a.stop_in_callback = false;
    probe_a.close_in_callback = true;
    const token_restart = watcher_a.token;
    try loop.backend.inject_signal(token_restart, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe_a.calls);
    try std.testing.expectEqual(@as(usize, 1), probe_a.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe_a.close_phase);
    try std.testing.expectEqual(tempus.HandleState.active, loop.handle_hot[watcher_b.handle.slot.index].get_state());
    try loop.close_handle(&watcher_b.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe_b.close_calls);
    try std.testing.expect(!loop.alive());
}
