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
    ready: tempus.Interest = .{},
    pending_update: ?tempus.Interest = null,
    update_calls: usize = 0,
    update_error: ?tempus.Error = null,

    fn callback(p: *Poll) void {
        const self: *Probe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.phase = self.tracker.current;
        self.ready = p.last_event.interest;
        if (self.pending_update) |interest| {
            self.pending_update = null;
            self.update_calls += 1;
            self.loop.poll_update(p, interest) catch |err| {
                self.update_error = err;
            };
        }
    }

    fn close(h: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn init_loop(
    loop: *Loop,
    clock: *support.Clock,
    tracker: *const Tracker,
    backend: support.FakeObserverBackend,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = Tracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn setup(
    loop: *Loop,
    clock: *support.Clock,
    tracker: *const Tracker,
    backend: support.FakeObserverBackend,
    probe: *Probe,
    poll: *Poll,
    fd: u32,
) !void {
    try init_loop(loop, clock, tracker, backend);
    probe.* = .{ .tracker = tracker, .loop = loop };
    poll.init_in_place(Probe.callback, Probe.close, probe);
    try loop.register_handle(&poll.handle, false);
    try loop.poll_start(poll, fd, .{ .readable = true });
}

test "Observers: double close during one-shot poll cancel keeps drain safe" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{
        .persistent_mode = false,
        .fail_cancel_queue_full = 1,
    }, &probe, &p, 11);
    defer loop.deinit(gpa);

    try loop.close_handle(&p.handle);
    try std.testing.expectError(error.Closing, loop.close_handle(&p.handle));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
}

test "Observers: one-shot rearm QueueFull stays recoverable through poll_start" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{ .persistent_mode = false }, &probe, &p, 12);
    defer loop.deinit(gpa);
    const token = loop.backend.token_for_fd(12).?;
    loop.backend.fail_watch_queue_full = 1;
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.poll_start(&p, 12, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: persistent rearm update_fd QueueFull retries next turn" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &probe, &p, 13);
    defer loop.deinit(gpa);
    const token = loop.backend.token_for_fd(13).?;
    loop.backend.fail_update_queue_full = 1;
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: exhausted rearm rolls back to recoverable idle handle" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{ .persistent_mode = false }, &probe, &p, 14);
    defer loop.deinit(gpa);
    const token = loop.backend.token_for_fd(14).?;
    loop.backend.fail_watch_queue_full = 1 << 20;
    try loop.backend.inject(token, .{ .readable = true });
    var attempts: usize = 0;
    var saw_error = false;
    while (attempts < 32) : (attempts += 1) {
        loop.run_now(io) catch |err| {
            try std.testing.expectEqual(error.QueueFull, err);
            saw_error = true;
            break;
        };
    }
    try std.testing.expect(saw_error);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    const hot = try loop.validated_hot(&p.handle);
    try std.testing.expectEqual(tempus.HandleState.idle, hot.get_state());
    loop.backend.fail_watch_queue_full = 0;
    try loop.poll_start(&p, 14, .{ .readable = true });
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: armed one-shot update cancels old before registering new" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{ .persistent_mode = false }, &probe, &p, 15);
    defer loop.deinit(gpa);
    const old_token = loop.backend.token_for_fd(15).?;
    loop.backend.fail_cancel_queue_full = 1;
    try std.testing.expectError(error.QueueFull, loop.poll_start(&p, 15, .{ .writable = true }));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expectEqual(old_token, loop.backend.token_for_fd(15).?);

    try loop.poll_start(&p, 15, .{ .writable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const new_token = loop.backend.token_for_fd(15).?;
    try std.testing.expect(new_token != old_token);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.inject(old_token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.inject(new_token, .{ .writable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.writable);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: poll_stop leaves registration intact when handle is busy" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &probe, &p, 16);
    defer loop.deinit(gpa);
    try loop.handle_begin_op(&p.handle);
    try std.testing.expectError(error.Busy, loop.poll_stop(&p));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const hot = try loop.validated_hot(&p.handle);
    try std.testing.expectEqual(tempus.HandleState.active, hot.get_state());
    try loop.handle_finish_op(&p.handle);
    try loop.poll_stop(&p);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: rearm rollback with pending op preserves registration and error" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &probe, &p, 17);
    defer loop.deinit(gpa);
    const token = loop.backend.token_for_fd(17).?;
    try loop.handle_begin_op(&p.handle);
    loop.backend.fail_update_queue_full = 1 << 20;
    try loop.backend.inject(token, .{ .readable = true });
    var attempts: usize = 0;
    var saw_error = false;
    while (attempts < 32) : (attempts += 1) {
        loop.run_now(io) catch |err| {
            try std.testing.expectEqual(error.QueueFull, err);
            saw_error = true;
            break;
        };
    }
    try std.testing.expect(saw_error);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const hot = try loop.validated_hot(&p.handle);
    try std.testing.expectEqual(tempus.HandleState.active, hot.get_state());
    try std.testing.expect(loop.poll_registry.find_handle(&p.handle) != null);
    try loop.handle_finish_op(&p.handle);
    loop.backend.fail_update_queue_full = 0;
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: persistent delivered poll_update rejection preserves old interest and retries" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &probe, &p, 18);
    defer loop.deinit(gpa);
    const token = loop.backend.token_for_fd(18).?;
    probe.pending_update = .{ .writable = true };
    loop.backend.fail_update_queue_full = 2;
    try loop.backend.inject(token, .{ .readable = true });

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.update_calls);
    try std.testing.expectEqual(@as(?tempus.Error, error.QueueFull), probe.update_error);
    try std.testing.expect(p.interest.readable);
    try std.testing.expect(!p.interest.writable);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expect(loop.backend.interest_for_fd(18).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(18).?.writable);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(p.interest.readable);
    try std.testing.expect(!p.interest.writable);
    try std.testing.expect(loop.backend.interest_for_fd(18).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(18).?.writable);
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.ready.writable);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: one-shot poll_update failure after cancel restores old interest and fresh token" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{ .persistent_mode = false }, &probe, &p, 19);
    defer loop.deinit(gpa);
    const old_token = loop.backend.token_for_fd(19).?;
    loop.backend.fail_watch_queue_full = 1;

    try std.testing.expectError(error.QueueFull, loop.poll_update(&p, .{ .writable = true }));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const restored_token = loop.backend.token_for_fd(19).?;
    try std.testing.expect(restored_token != old_token);
    try std.testing.expect(p.interest.readable);
    try std.testing.expect(!p.interest.writable);
    try std.testing.expect(loop.backend.interest_for_fd(19).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(19).?.writable);

    try loop.backend.inject(old_token, .{ .readable = true });
    try loop.backend.inject(restored_token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.ready.writable);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

test "Observers: one-shot poll_update restore failure retries original interest only" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var probe: Probe = undefined;
    var p: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{ .persistent_mode = false }, &probe, &p, 20);
    defer loop.deinit(gpa);
    const old_token = loop.backend.token_for_fd(20).?;
    loop.backend.fail_watch_queue_full = 2;

    try std.testing.expectError(error.QueueFull, loop.poll_update(&p, .{ .writable = true }));
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(p.interest.readable);
    try std.testing.expect(!p.interest.writable);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const retried_token = loop.backend.token_for_fd(20).?;
    try std.testing.expect(retried_token != old_token);
    try std.testing.expect(loop.backend.interest_for_fd(20).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(20).?.writable);
    try loop.backend.inject(old_token, .{ .readable = true });
    try loop.backend.inject(retried_token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.ready.writable);
    try loop.close_handle(&p.handle);
    try loop.run_now(io);
}

const RequestProbe = struct {
    calls: usize = 0,

    fn callback(req: *tempus.Request) void {
        const self: *RequestProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
    }
};

test "Observers: rearm error in first poll event still processes second observer" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var first_probe: Probe = undefined;
    var second_probe: Probe = undefined;
    var first: Poll = undefined;
    var second: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &first_probe, &first, 21);
    defer loop.deinit(gpa);
    second_probe = .{ .tracker = &tracker, .loop = &loop };
    second.init_in_place(Probe.callback, Probe.close, &second_probe);
    try loop.register_handle(&second.handle, false);
    try loop.poll_start(&second, 22, .{ .readable = true });
    const first_token = loop.backend.token_for_fd(21).?;
    const second_token = loop.backend.token_for_fd(22).?;
    loop.backend.fail_update_errors = 1;
    try loop.backend.inject(first_token, .{ .readable = true });
    try loop.backend.inject(second_token, .{ .readable = true });

    try std.testing.expectError(error.Os, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.close_handle(&first.handle);
    try loop.close_handle(&second.handle);
    try loop.run_now(io);
}

test "Observers: rearm error in observer event still processes same-batch op event" {
    var clock: support.Clock = .{};
    var tracker: Tracker = .{};
    var loop: Loop = undefined;
    var poll_probe: Probe = undefined;
    var poll: Poll = undefined;
    try setup(&loop, &clock, &tracker, .{}, &poll_probe, &poll, 23);
    defer loop.deinit(gpa);
    const poll_token = loop.backend.token_for_fd(23).?;

    var handle: Handle = undefined;
    handle.init_in_place(.stream, struct {
        fn close(_: *Handle) void {}
    }.close, null);
    try loop.register_handle(&handle, false);
    try loop.handle_activate(&handle);
    var request_probe: RequestProbe = .{};
    var req: tempus.Request = undefined;
    req.init_in_place_on_handle(&handle, RequestProbe.callback, &request_probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.watch_fd(&req, 24, .{ .readable = true });
    const op_token = loop.backend.last_token;
    try std.testing.expect((op_token & tempus.PollTokenFlag) == 0);

    loop.backend.fail_update_errors = 1;
    try loop.backend.inject(poll_token, .{ .readable = true });
    try loop.backend.push(op_token, .{}, .{}, 4);
    try std.testing.expectError(error.Os, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 1), poll_probe.calls);
    try std.testing.expectEqual(@as(usize, 1), request_probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    try loop.close_handle(&poll.handle);
    try loop.close_handle(&handle);
    try loop.run_now(io);
}
