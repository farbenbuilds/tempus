const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const audit_cases = @import("fs_event_live_cases.zig");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const FakeLoop = tempus.LoopType(support.FakeFsEventBackend, *support.Clock);
const FakeExecutor = tempus.ExecutorType(FakeLoop);
const FsEvent = tempus.FsEvent;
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
    target_calls: usize = 1,
    result: ?tempus.Result = null,
    phase: u8 = 255,
    close_calls: usize = 0,
    close_target: usize = 1,
    close_phase: u8 = 255,

    fn callback(event: *FsEvent) void {
        const self: *Probe = @ptrCast(@alignCast(event.userdata.?));
        self.calls += 1;
        self.result = event.last_event.result;
        if (self.tracker) |tracker| self.phase = tracker.current;
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn calls_reached(self: *const Probe) bool {
        return self.calls >= self.target_calls;
    }

    fn closes_reached(self: *const Probe) bool {
        return self.close_calls >= self.close_target;
    }
};

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    backend: support.FakeFsEventBackend,
    tracker: *const PhaseTracker,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn init_exec(exec: *FakeExecutor, loop: *FakeLoop, executor_io: std.Io, limit: u32) !void {
    try exec.init_in_place(gpa, loop, executor_io, .{ .concurrent_limit_max = limit });
}

fn deinit_exec(exec: *FakeExecutor) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn started(event: *FsEvent) bool {
    return event.state == tempus.fs_event.Status.armed;
}

fn wait_started(loop: *FakeLoop, event: *FsEvent) !void {
    try support.wait_for(FakeLoop, loop, io, event, started, timeout_ns);
}

fn start_event_retry(
    loop: *FakeLoop,
    event: *FsEvent,
    exec: *FakeExecutor,
    path: []const u8,
    buffer: []u8,
    calls: *const usize,
) !void {
    try audit_cases.start_event_with_retry(FakeLoop, FakeExecutor, loop, event, exec, path, buffer, calls, timeout_ns);
}

fn expect_failure(probe: *const Probe, kind: tempus.Error, domain: tempus.OsDomain, raw: u32) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(kind, failure.kind);
            try std.testing.expectEqual(domain, failure.os.domain);
            try std.testing.expectEqual(raw, failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

test "Filesystem event hardening: backpressure rejects second start before acceptance" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_exec(&exec);

    var first_probe: Probe = .{};
    var second_probe: Probe = .{};
    var first: FsEvent = undefined;
    var second: FsEvent = undefined;
    first.init_in_place(Probe.callback, Probe.close, &first_probe);
    second.init_in_place(Probe.callback, Probe.close, &second_probe);
    try loop.register_handle(&first.handle, false);
    try loop.register_handle(&second.handle, false);
    var first_buffer: [1024]u8 = undefined;
    var second_buffer: [1024]u8 = undefined;
    try loop.fs_event_start(&first, &exec, "first", &first_buffer, .{});
    try std.testing.expectEqual(tempus.fs_event.Status.preparing, first.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expect(loop.alive());

    try std.testing.expectError(
        error.ConcurrencyUnavailable,
        loop.fs_event_start(&second, &exec, "second", &second_buffer, .{}),
    );
    try std.testing.expectEqual(tempus.fs_event.Status.idle, second.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(
        tempus.HandleState.idle,
        loop.handle_hot[second.handle.slot.index].get_state(),
    );

    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.fs_event.Status.armed, first.state);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.start_calls);
    try std.testing.expectEqual(std.Thread.getCurrentId(), loop.backend.start_thread);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(usize, 0), first_probe.calls);

    try loop.fs_event_stop(&first);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&first.handle);
    try loop.close_handle(&second.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), first_probe.close_calls);
    try std.testing.expectEqual(@as(usize, 1), second_probe.close_calls);
}

test "Filesystem event hardening: stop and close drain pending start races" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, deferred.io(), 1);
    defer deinit_exec(&exec);

    var buffer: [1024]u8 = undefined;
    var stop_probe: Probe = .{ .tracker = &tracker };
    var stop_event: FsEvent = undefined;
    stop_event.init_in_place(Probe.callback, Probe.close, &stop_probe);
    try loop.register_handle(&stop_event.handle, false);
    try loop.fs_event_start(&stop_event, &exec, "stop", &buffer, .{});
    try loop.fs_event_stop(&stop_event);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, stop_event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), stop_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    var race_probe: Probe = .{ .tracker = &tracker };
    var race_event: FsEvent = undefined;
    race_event.init_in_place(Probe.callback, Probe.close, &race_probe);
    try loop.register_handle(&race_event.handle, false);
    try loop.fs_event_start(&race_event, &exec, "stop-race", &buffer, .{});
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.fs_event_stop(&race_event);
    try loop.run_now(io);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, race_event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), race_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    var close_probe: Probe = .{ .tracker = &tracker };
    var close_event: FsEvent = undefined;
    close_event.init_in_place(Probe.callback, Probe.close, &close_probe);
    try loop.register_handle(&close_event.handle, false);
    try loop.fs_event_start(&close_event, &exec, "close", &buffer, .{});
    try loop.close_handle(&close_event.handle);
    try std.testing.expectEqual(@as(usize, 0), close_probe.close_calls);
    try std.testing.expect(loop.alive());
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), close_probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), close_probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), close_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    var close_race_probe: Probe = .{ .tracker = &tracker };
    var close_race_event: FsEvent = undefined;
    close_race_event.init_in_place(Probe.callback, Probe.close, &close_race_probe);
    try loop.register_handle(&close_race_event.handle, false);
    try loop.fs_event_start(&close_race_event, &exec, "close-race", &buffer, .{});
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.close_handle(&close_race_event.handle);
    try std.testing.expectEqual(@as(usize, 0), close_race_probe.close_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), close_race_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), close_race_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    try loop.close_handle(&stop_event.handle);
    try loop.close_handle(&race_event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), stop_probe.close_calls);
    try std.testing.expectEqual(@as(usize, 1), race_probe.close_calls);
}

test "Filesystem event hardening: gated worker proves offload before registration" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, gated.io(), 1);
    var exec_cleaned = false;
    defer {
        release.open(io);
        if (!exec_cleaned) deinit_exec(&exec);
    }

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [1024]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "gated", &buffer, .{});
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(tempus.fs_event.Status.preparing, event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.start_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(loop.alive());

    release.open(io);
    try wait_started(&loop, &event);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.start_calls);
    try std.testing.expectEqual(std.Thread.getCurrentId(), loop.backend.start_thread);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    try loop.fs_event_stop(&event);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try loop.close_handle(&event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
    deinit_exec(&exec);
    exec_cleaned = true;
}

test "Filesystem event hardening: start failure rolls back and preserves raw codes" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, io, 1);
    defer deinit_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [1024]u8 = undefined;

    loop.backend.fail_start_error = error.AccessDenied;
    try loop.fs_event_start(&event, &exec, "typed", &buffer, .{});
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try expect_failure(&probe, error.AccessDenied, .none, 0);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    probe.target_calls = 2;
    loop.backend.fail_start_failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try loop.fs_event_start(&event, &exec, "raw", &buffer, .{});
    try support.wait_for(FakeLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try expect_failure(&probe, error.NotFound, .posix, 2);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());

    try start_event_retry(&loop, &event, &exec, "restart", &buffer, &probe.calls);
    try wait_started(&loop, &event);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try loop.fs_event_stop(&event);
    try loop.close_handle(&event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Filesystem event hardening: rearm hard failure and retry exhaustion settle" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, io, 1);
    defer deinit_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [1024]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "watched", &buffer, .{});
    try wait_started(&loop, &event);
    const token = event.token;

    loop.backend.fail_rearm_failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try loop.backend.inject_change(token, .{ .flags = .{ .modify = true }, .path = "alpha" });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try expect_failure(&probe, error.NotFound, .posix, 2);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());

    try start_event_retry(&loop, &event, &exec, "watched", &buffer, &probe.calls);
    try wait_started(&loop, &event);
    const retry_token = event.token;
    probe.target_calls = 4;
    loop.backend.fail_rearm_queue_full = 8;
    try loop.backend.inject_change(retry_token, .{ .flags = .{ .create = true }, .path = "beta" });
    var attempts: usize = 0;
    while (probe.calls < 4 and attempts < 16) : (attempts += 1) {
        try loop.run_now(io);
        support.yield_quiet();
    }
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    try expect_failure(&probe, error.Busy, .none, 0);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Filesystem event hardening: cancel race and backend next failure preserve raw codes" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .async_cancel = true }, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, io, 1);
    defer deinit_exec(&exec);

    var cancel_probe: Probe = .{ .tracker = &tracker };
    var cancel_event: FsEvent = undefined;
    cancel_event.init_in_place(Probe.callback, Probe.close, &cancel_probe);
    try loop.register_handle(&cancel_event.handle, false);
    var buffer: [1024]u8 = undefined;
    try loop.fs_event_start(&cancel_event, &exec, "cancel", &buffer, .{});
    try wait_started(&loop, &cancel_event);
    const cancel_token = cancel_event.token;
    try loop.close_handle(&cancel_event.handle);
    try std.testing.expectEqual(tempus.fs_event.Status.cancelling, cancel_event.state);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try loop.backend.inject_ready(cancel_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), cancel_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), cancel_probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), cancel_probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());

    var failure_probe: Probe = .{ .tracker = &tracker };
    var failure_event: FsEvent = undefined;
    failure_event.init_in_place(Probe.callback, Probe.close, &failure_probe);
    try loop.register_handle(&failure_event.handle, false);
    try loop.fs_event_start(&failure_event, &exec, "next-failure", &buffer, .{});
    try wait_started(&loop, &failure_event);
    const failure_token = failure_event.token;
    loop.backend.next_failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try loop.backend.inject_ready(failure_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), failure_probe.calls);
    try expect_failure(&failure_probe, error.NotFound, .posix, 2);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, failure_event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[failure_event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&failure_event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), cancel_probe.close_calls);
}

test "Filesystem event hardening: readiness during cancel retry releases registration" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .async_cancel = true, .fail_cancel_queue_full = 2 }, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_exec(&exec, &loop, io, 1);
    defer deinit_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [1024]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "cancel-retry", &buffer, .{});
    try wait_started(&loop, &event);
    const token = event.token;
    try loop.close_handle(&event.handle);
    try std.testing.expectEqual(tempus.fs_event.Status.cancelling, event.state);
    try std.testing.expect(event.cancel_retry);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());

    try loop.backend.inject_ready(token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.finish_stop_calls);
    try std.testing.expect(!loop.alive());
}

fn run_linux_start_registration_failure() !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var backend = try platform.linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer backend.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "regular.bin", .{ .read = true });
    defer file.close(io);

    var state: platform.fs_event.State = .{ .fd = .{ .value = file.handle } };
    var buffer: [4096]u8 = undefined;
    const result = platform.fs_event.start(platform.linux.Backend, &backend, &state, 0x99, &buffer);
    const failure = switch (result) {
        .failure => |value| value,
        .progress => return error.ExpectedRegistrationFailure,
    };
    try std.testing.expectEqual(error.AccessDenied, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.PERM))),
        failure.os.value,
    );

    var invalid_state: platform.fs_event.State = .{};
    const invalid_result = platform.fs_event.start(
        platform.linux.Backend,
        &backend,
        &invalid_state,
        0x9a,
        &buffer,
    );
    const invalid_failure = switch (invalid_result) {
        .failure => |value| value,
        .progress => return error.ExpectedValidationFailure,
    };
    try std.testing.expectEqual(error.InvalidArgument, invalid_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, invalid_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), invalid_failure.os.value);
}

test "Filesystem event hardening: linux registration failure preserves raw errno" {
    if (comptime platform.is_linux) try run_linux_start_registration_failure();
}

fn run_linux_prepare_failure() !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = .auto },
        .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = &tracker },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.LinuxLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    const missing = ".zig-cache/tmp/tempus-missing-fs-event-path";
    try loop.fs_event_start(&event, &exec, missing, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    const raw: u32 = @intCast(@backingInt(std.posix.E.NOENT));
    try expect_failure(&probe, error.NotFound, .posix, raw);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Filesystem event hardening: linux prepare failure delivers raw errno" {
    if (comptime platform.is_linux) try run_linux_prepare_failure();
}

test "Filesystem event hardening: linux inotify records split revoked once" {
    if (comptime platform.is_linux) try audit_cases.run_linux_inotify_records();
}

test "Filesystem event live: linux epoll file rename stays live" {
    if (comptime platform.is_linux) try audit_cases.run_linux_file_rename(.force_epoll);
}

test "Filesystem event live: linux io_uring file rename stays live" {
    if (comptime platform.is_linux) try audit_cases.run_linux_file_rename(.force_io_uring);
}
