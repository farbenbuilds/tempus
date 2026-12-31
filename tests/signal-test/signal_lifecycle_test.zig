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
