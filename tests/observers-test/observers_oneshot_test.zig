const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Poll = tempus.Poll;
const Loop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);
const Phase = tempus.LoopPhase;
const io = std.testing.io;
const gpa = std.testing.allocator;

const Tracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *Tracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: *const Tracker,
    loop: *Loop,
    calls: usize = 0,
    close_calls: usize = 0,
    phase: u8 = 255,
    close_phase: u8 = 255,
    stop_self: bool = false,
    ready: tempus.Interest = .{},

    fn callback(p: *Poll) void {
        const self: *Probe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.phase = self.tracker.current;
        self.ready = p.last_event.interest;
        if (self.stop_self) self.loop.poll_stop(p) catch {}; // Best-effort: test asserts stop state.
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.close_phase = self.tracker.current;
    }
};

const StopAtCheck = struct {
    loop: *Loop,
    tracker: ?*Tracker = null,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *StopAtCheck = @ptrCast(@alignCast(context.?));
        if (self.tracker) |tracker| tracker.current = @backingInt(phase);
        if (phase == .check) self.loop.stop();
    }
};

fn idle_noop(_: *tempus.Idle) void {}

fn idle_close(_: *Handle) void {}

test "Observers: active idle handle keeps the poll timeout at zero" {
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    var stop_hook: StopAtCheck = .{ .loop = &loop };
    try loop.init_in_place_with_backend(gpa, &clock, .{ .persistent_mode = false }, .{
        .phase_hook = StopAtCheck.hook,
        .phase_hook_context = &stop_hook,
    });
    defer loop.deinit(gpa);

    var idle: tempus.Idle = undefined;
    idle.init_in_place(idle_noop, idle_close, null);
    try loop.register_handle(&idle.handle, false);
    try loop.idle_start(&idle);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try loop.close_handle(&idle.handle);
    try loop.run_now(io);
}

test "Observers: poll and operation token namespaces are disjoint" {
    const token_flag = 1 << 63;
    try std.testing.expectEqual(@as(u64, token_flag), tempus.PollTokenFlag);
    const poll_token = tempus.observers.encode_token(7, 11);
    const request_token = tempus.loop.ops.Token.encode(7, 11);
    try std.testing.expect((poll_token & token_flag) != 0);
    try std.testing.expect((request_token & token_flag) == 0);
    try std.testing.expect(poll_token != request_token);
}

fn init_oneshot_loop(
    loop: *Loop,
    clock: *support.Clock,
    tracker: *const Tracker,
    config: support.FakeObserverBackend,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, config, .{
        .phase_hook = Tracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

test "Observers: one-shot poll rearms after readiness and ignores stale stop events" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    try init_oneshot_loop(&loop, &clock, &tracker, .{ .persistent_mode = false });
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker, .loop = &loop };
    var p: Poll = undefined;
    p.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&p.handle, false);
    try loop.poll_start(&p, 3, .{ .readable = true });
    const token = loop.backend.token_for_fd(3).?;
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.poll)), probe.phase);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    probe.stop_self = true;
    try loop.backend.inject(token, .{ .writable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.ready.writable);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    try loop.close_handle(&p.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(!loop.alive());
}

test "Observers: one-shot poll accepted cancel does not force zero poll timeout" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var stop_hook: StopAtCheck = .{ .loop = &loop, .tracker = &tracker };
    try loop.init_in_place_with_backend(gpa, &clock, .{ .persistent_mode = false }, .{
        .phase_hook = StopAtCheck.hook,
        .phase_hook_context = &stop_hook,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker, .loop = &loop };
    var p: Poll = undefined;
    p.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&p.handle, false);
    try loop.poll_start(&p, 6, .{ .readable = true });
    try loop.close_handle(&p.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.run(io);
    try std.testing.expectEqual(@as(?u64, null), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(!loop.alive());
}

test "Observers: one-shot poll close waits for cancel retry before close callback" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    try init_oneshot_loop(&loop, &clock, &tracker, .{
        .persistent_mode = false,
        .fail_cancel_queue_full = 2,
    });
    defer loop.deinit(gpa);

    var probe: Probe = .{ .tracker = &tracker, .loop = &loop };
    var p: Poll = undefined;
    p.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&p.handle, false);
    try loop.poll_start(&p, 5, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.close_handle(&p.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());

    try loop.backend.inject(0, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}
