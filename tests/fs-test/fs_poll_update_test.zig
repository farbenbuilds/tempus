const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const FakeLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);
const FsPoll = tempus.FsPoll;
const Poll = tempus.Poll;
const Handle = tempus.Handle;

const FsProbe = struct {
    loop: *FakeLoop,
    calls: usize = 0,
    close_calls: usize = 0,
    ready: tempus.Interest = .{},
    pending_update: ?tempus.Interest = null,
    update_error: ?tempus.Error = null,

    fn callback(p: *FsPoll) void {
        const self: *FsProbe = @ptrCast(@alignCast(p.userdata.?));
        self.calls += 1;
        self.ready = p.last_event.interest;
        if (self.pending_update) |interest| {
            self.pending_update = null;
            self.loop.fs_poll_update(p, interest) catch |err| {
                self.update_error = err;
            };
        }
    }

    fn close(h: *Handle) void {
        const self: *FsProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

const CloseProbe = struct {
    close_calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    backend: support.FakeObserverBackend,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{});
}

fn noop_poll(_: *Poll) void {}

fn noop_fs_poll(_: *FsPoll) void {}

fn wait_one_close(probe: *CloseProbe) bool {
    return probe.close_calls == 1;
}

fn wait_two_closes(probe: *CloseProbe) bool {
    return probe.close_calls == 2;
}

test "Filesystem poll update: delivered rearm rejection preserves old interest and retries" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{});
    defer loop.deinit(gpa);
    var probe: FsProbe = .{ .loop = &loop };
    var poll: FsPoll = undefined;
    poll.init_in_place(FsProbe.callback, FsProbe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.fs_poll_start(&poll, 31, .{ .readable = true });
    const token = loop.backend.token_for_fd(31).?;
    probe.pending_update = .{ .writable = true };
    loop.backend.fail_update_queue_full = 2;
    try loop.backend.inject(token, .{ .readable = true });

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(?tempus.Error, error.QueueFull), probe.update_error);
    try std.testing.expect(poll.interest.readable);
    try std.testing.expect(!poll.interest.writable);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expect(loop.backend.interest_for_fd(31).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(31).?.writable);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(poll.interest.readable);
    try std.testing.expect(!poll.interest.writable);
    try std.testing.expect(loop.backend.interest_for_fd(31).?.readable);
    try loop.backend.inject(token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.ready.writable);
    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
}

test "Filesystem poll update: failure after cancel restores old interest with fresh token" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .persistent_mode = false });
    defer loop.deinit(gpa);
    var probe: FsProbe = .{ .loop = &loop };
    var poll: FsPoll = undefined;
    poll.init_in_place(FsProbe.callback, FsProbe.close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.fs_poll_start(&poll, 32, .{ .readable = true });
    const old_token = loop.backend.token_for_fd(32).?;
    loop.backend.fail_watch_queue_full = 1;

    try std.testing.expectError(error.QueueFull, loop.fs_poll_update(&poll, .{ .writable = true }));
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    const restored_token = loop.backend.token_for_fd(32).?;
    try std.testing.expect(restored_token != old_token);
    try std.testing.expect(poll.interest.readable);
    try std.testing.expect(!poll.interest.writable);
    try std.testing.expect(loop.backend.interest_for_fd(32).?.readable);
    try std.testing.expect(!loop.backend.interest_for_fd(32).?.writable);

    try loop.backend.inject(old_token, .{ .readable = true });
    try loop.backend.inject(restored_token, .{ .readable = true });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.ready.readable);
    try std.testing.expect(!probe.ready.writable);
    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
}

test "Filesystem poll update: duplicate descriptor rejects Poll and FsPoll before side effects" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{});
    defer loop.deinit(gpa);
    var close_probe: CloseProbe = .{};
    var poll: Poll = undefined;
    poll.init_in_place(noop_poll, CloseProbe.close, &close_probe);
    var fs_poll: FsPoll = undefined;
    fs_poll.init_in_place(noop_fs_poll, CloseProbe.close, &close_probe);
    try loop.register_handle(&poll.handle, false);
    try loop.register_handle(&fs_poll.handle, false);
    try loop.poll_start(&poll, 33, .{ .readable = true });
    const first_register_calls = loop.backend.register_calls;

    try std.testing.expectError(
        error.AlreadyExists,
        loop.fs_poll_start(&fs_poll, 33, .{ .writable = true }),
    );
    try std.testing.expectEqual(first_register_calls, loop.backend.register_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try std.testing.expect(!fs_poll.interest.readable);
    try std.testing.expect(!fs_poll.interest.writable);

    try loop.poll_stop(&poll);
    try loop.fs_poll_start(&fs_poll, 33, .{ .readable = true });
    const fs_register_calls = loop.backend.register_calls;
    try std.testing.expectError(
        error.AlreadyExists,
        loop.poll_start(&poll, 33, .{ .writable = true }),
    );
    try std.testing.expectEqual(fs_register_calls, loop.backend.register_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);

    try loop.fs_poll_stop(&fs_poll);
    try loop.poll_start(&poll, 33, .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.close_handle(&poll.handle);
    try loop.close_handle(&fs_poll.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), close_probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Filesystem poll update: close drain releases descriptor for reuse" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .persistent_mode = false });
    defer loop.deinit(gpa);
    var close_probe: CloseProbe = .{};
    var first: FsPoll = undefined;
    first.init_in_place(noop_fs_poll, CloseProbe.close, &close_probe);
    try loop.register_handle(&first.handle, false);
    try loop.fs_poll_start(&first, 34, .{ .readable = true });
    try loop.close_handle(&first.handle);
    try support.wait_for(FakeLoop, &loop, io, &close_probe, wait_one_close, timeout_ns);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);

    var second: Poll = undefined;
    second.init_in_place(noop_poll, CloseProbe.close, &close_probe);
    try loop.register_handle(&second.handle, false);
    try loop.poll_start(&second, 34, .{ .writable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_registrations);
    try loop.close_handle(&second.handle);
    try support.wait_for(FakeLoop, &loop, io, &close_probe, wait_two_closes, timeout_ns);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_registrations);
    try std.testing.expect(!loop.alive());
}

fn run_live_duplicate(comptime Loop: type, loop: *Loop) !void {
    var pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    var close_probe: CloseProbe = .{};
    var poll: Poll = undefined;
    poll.init_in_place(noop_poll, CloseProbe.close, &close_probe);
    var fs_poll: FsPoll = undefined;
    fs_poll.init_in_place(noop_fs_poll, CloseProbe.close, &close_probe);
    try loop.register_handle(&poll.handle, false);
    try loop.register_handle(&fs_poll.handle, false);
    try loop.poll_start(&poll, pair[0], .{ .readable = true });

    try std.testing.expectError(
        error.AlreadyExists,
        loop.fs_poll_start(&fs_poll, pair[0], .{ .readable = true }),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try loop.poll_stop(&poll);
    try loop.fs_poll_start(&fs_poll, pair[0], .{ .readable = true });
    try std.testing.expectError(
        error.AlreadyExists,
        loop.poll_start(&poll, pair[0], .{ .readable = true }),
    );
    try loop.close_handle(&fs_poll.handle);
    try loop.close_handle(&poll.handle);
    try support.wait_for(Loop, loop, io, &close_probe, wait_two_closes, timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), close_probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try posix.Runtime.close_fd(pair[0]);
    pair[0] = posix.Fd.invalid;
}

fn run_linux_duplicate(preference: tempus.LinuxBackendPreference) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var loop: tempus.LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = preference },
        .{},
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    try run_live_duplicate(tempus.LinuxLoop, &loop);
}

test "Filesystem poll update live: duplicate descriptor rejects across kinds on epoll" {
    if (comptime platform.is_linux) try run_linux_duplicate(.force_epoll);
}

test "Filesystem poll update live: duplicate descriptor rejects across kinds on io_uring" {
    if (comptime platform.is_linux) try run_linux_duplicate(.force_io_uring);
}

test "Filesystem poll update live: duplicate descriptor rejects across kinds on kqueue" {
    if (comptime platform.is_kqueue) {
        var loop: tempus.KqueueLoop = undefined;
        try loop.init_in_place(gpa, posix.MonotonicClock{}, .{});
        defer loop.deinit(gpa);
        try run_live_duplicate(tempus.KqueueLoop, &loop);
    }
}
