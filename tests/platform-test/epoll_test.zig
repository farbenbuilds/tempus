const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const epoll = if (platform.is_linux) platform.epoll else struct {};

const linux = if (platform.is_linux) platform.linux else struct {};

const LinuxLoop = if (platform.is_linux) tempus.LoopType(platform.linux.Backend, posix.MonotonicClock) else void;

fn unregister_quiet(backend: *epoll.EpollBackend, id: contract.RegistrationId) void {
    // Best-effort test cleanup: deinit asserts that no active registrations remain.
    backend.unregister_fd(id) catch {};
}

fn unregister_linux_quiet(backend: *linux.Backend, id: contract.RegistrationId) void {
    // Best-effort test cleanup: deinit asserts that no active registrations remain.
    backend.unregister_fd(id) catch {};
}

fn drain_cancels_quiet(backend: *epoll.EpollBackend) void {
    // Best-effort test cleanup: deinit asserts that no deferred cancels remain.
    var attempts: usize = 0;
    while (backend.pending_cancel_count() > 0 and attempts < 64) : (attempts += 1) {
        _ = backend.poll(0) catch return;
    }
}

fn drain_linux_cancels_quiet(backend: *linux.Backend) void {
    // Best-effort test cleanup: deinit asserts that no deferred cancels remain.
    var attempts: usize = 0;
    while (backend.pending_cancel_count() > 0 and attempts < 64) : (attempts += 1) {
        _ = backend.poll(0) catch return;
    }
}

fn wake_worker(
    backend: *linux.Backend,
    gate: *support.ManualGate,
    gate_observed: *std.atomic.Value(bool),
) void {
    var budget = support.WaitBudget.init(16);
    const opened = budget.poll(gate);
    // Release store publishes the observation; the main thread acquires it after join.
    gate_observed.store(opened, .release);
    backend.wake();
}

fn pipe_readiness_and_hangup() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    var write_fd = pair[1];
    defer if (write_fd.is_valid()) support.close_fd_quiet(write_fd);

    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x11);
    defer unregister_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const written = try posix.Runtime.write_nonblocking(write_fd, "a");
    try std.testing.expectEqual(@as(usize, 1), written.progress);
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0x11), ready[0].token);
    try std.testing.expect(ready[0].get_interest().readable);
    try std.testing.expect(!ready[0].get_flags().canceled);
    try std.testing.expectEqual(@as(i32, 0), ready[0].result_code);

    var buffer: [4]u8 = @splat(0);
    const read = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expectEqual(@as(usize, 1), read.progress);

    try posix.Runtime.close_fd(write_fd);
    write_fd = .invalid;
    const hangup = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), hangup.len);
    try std.testing.expect(hangup[0].get_interest().hangup);

    try backend.unregister_fd(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn tcp_loopback_readiness() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 8);
    const bound = try posix.Runtime.getsockname(listener);

    const listener_id = try backend.register_fd(listener, .{ .readable = true }, 0x21);
    defer unregister_quiet(&backend, listener_id);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    const client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(client);
    _ = try posix.Runtime.connect_nonblocking(client, &bound);

    var listener_ready: ?contract.ReadyEvent = null;
    var attempts: usize = 0;
    while (attempts < 100 and listener_ready == null) : (attempts += 1) {
        const events = try backend.poll(1_000_000);
        if (events.len > 0) listener_ready = events[0];
    }

    const accepted = listener_ready orelse return error.ExpectedListenerReadable;
    try std.testing.expectEqual(@as(u64, 0x21), accepted.token);
    try std.testing.expect(accepted.get_interest().readable);

    const peer = try posix.Runtime.accept_nonblocking(listener);
    defer support.close_fd_quiet(peer);

    const client_id = try backend.register_fd(client, .{ .writable = true }, 0x22);
    defer unregister_quiet(&backend, client_id);
    const writable_events = try backend.poll(0);
    var client_writable = false;
    for (writable_events) |event| {
        if (event.token == 0x22 and event.get_interest().writable) client_writable = true;
    }
    try std.testing.expect(client_writable);

    const peer_id = try backend.register_fd(peer, .{ .readable = true }, 0x23);
    defer unregister_quiet(&backend, peer_id);
    const sent = try posix.Runtime.send_nonblocking(client, "ping");
    try std.testing.expectEqual(@as(usize, 4), sent.progress);
    var peer_ready: ?contract.ReadyEvent = null;
    attempts = 0;
    while (attempts < 100 and peer_ready == null) : (attempts += 1) {
        const events = try backend.poll(1_000_000);
        for (events) |candidate| {
            if (candidate.token == 0x23) peer_ready = candidate;
        }
    }

    const readable = peer_ready orelse return error.ExpectedPeerReadable;
    try std.testing.expect(readable.get_interest().readable);
    var buffer: [8]u8 = @splat(0);
    const received = try posix.Runtime.recv_nonblocking(peer, &buffer);
    try std.testing.expectEqual(@as(usize, 4), received.progress);
    try std.testing.expectEqualStrings("ping", buffer[0..4]);

    try backend.unregister_fd(listener_id);
    try backend.unregister_fd(client_id);
    try backend.unregister_fd(peer_id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn drain_wake_events() !void {
    var backend = try epoll.EpollBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn cross_thread_wake() !void {
    var backend = try linux.Backend.init(std.testing.allocator);
    defer backend.deinit();
    var gate: support.ManualGate = .{};
    // Open before spawn so the worker deterministically observes the gate first.
    gate.open();
    var gate_observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &backend, &gate, &gate_observed });
    const events = backend.poll(null) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(gate_observed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

fn poll_timeouts() !void {
    var backend = try epoll.EpollBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(2_000_000)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(1)).len);
}

fn rearm_and_update_interest() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);

    const oneshot: contract.Interest = .{ .readable = true, .oneshot = true };
    const read_id = try backend.register_fd(pair[0], oneshot, 0x31);
    defer unregister_quiet(&backend, read_id);
    const written = try posix.Runtime.write_nonblocking(pair[1], "ab");
    try std.testing.expectEqual(@as(usize, 2), written.progress);

    const first = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(first[0].get_interest().readable);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    try backend.update_fd(read_id, .{ .readable = true });
    const second = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(second[0].get_interest().readable);
    var buffer: [2]u8 = @splat(0);
    const read = try posix.Runtime.read_nonblocking(pair[0], &buffer);
    try std.testing.expectEqual(@as(usize, 2), read.progress);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try backend.unregister_fd(read_id);

    const other = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(other[0]);
    defer support.close_fd_quiet(other[1]);
    const write_id = try backend.register_fd(other[1], .{ .writable = true }, 0x32);
    defer unregister_quiet(&backend, write_id);
    const writable = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), writable.len);
    try std.testing.expect(writable[0].get_interest().writable);
    try backend.update_fd(write_id, .{ .writable = true, .oneshot = true });
    const changed = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expect(changed[0].get_interest().writable);
    try std.testing.expectEqual(@as(u64, 0x32), changed[0].token);
    try backend.unregister_fd(write_id);
}

fn duplicate_tokens_rejected() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    defer drain_cancels_quiet(&backend);
    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);

    const first = try backend.register_fd(p1[0], .{ .readable = true }, 0x91);
    defer unregister_quiet(&backend, first);
    try std.testing.expectError(
        error.AlreadyExists,
        backend.register_fd(p2[0], .{ .readable = true }, 0x91),
    );
    try backend.unregister_fd(first);

    const pending = try backend.register_fd(p1[0], .{ .readable = true }, 0x92);
    try backend.cancel(pending);
    try std.testing.expectError(
        error.AlreadyExists,
        backend.register_fd(p2[0], .{ .readable = true }, 0x92),
    );
    const canceled = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    const reused = try backend.register_fd(p2[0], .{ .readable = true }, 0x92);
    try backend.unregister_fd(reused);
}

fn cancel_deferred_translation() !void {
    var backend = try epoll.EpollBackend.init(std.testing.allocator);
    defer backend.deinit();
    defer drain_cancels_quiet(&backend);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const id = try backend.register_fd(pair[0], .{ .readable = true }, 0x41);
    defer unregister_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());

    try backend.cancel(id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    try std.testing.expectError(error.InvalidArgument, backend.cancel(id));
    try std.testing.expectError(error.InvalidArgument, backend.unregister_fd(id));
    try std.testing.expectError(error.InvalidArgument, backend.update_fd(id, .{ .readable = true }));

    const events = try backend.poll(null);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u64, 0x41), events[0].token);
    const flags = events[0].get_flags();
    try std.testing.expect(flags.canceled);
    try std.testing.expect(!flags.more);
    const expected_code = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED)));
    try std.testing.expectEqual(expected_code, events[0].result_code);
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
}

fn stale_generation_and_close() !void {
    const gpa = std.testing.allocator;
    var backend = try epoll.EpollBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var read_fd = pair[0];
    defer if (read_fd.is_valid()) support.close_fd_quiet(read_fd);

    const first_id = try backend.register_fd(read_fd, .{ .readable = true }, 0x61);
    defer unregister_quiet(&backend, first_id);
    try backend.unregister_fd(first_id);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());

    const second_id = try backend.register_fd(read_fd, .{ .readable = true }, 0x62);
    defer unregister_quiet(&backend, second_id);
    try std.testing.expect(!second_id.eql(first_id));
    try std.testing.expect(second_id.generation != first_id.generation);
    try std.testing.expectError(error.InvalidArgument, backend.update_fd(first_id, .{ .writable = true }));
    try std.testing.expectError(error.InvalidArgument, backend.unregister_fd(first_id));
    try std.testing.expectError(error.InvalidArgument, backend.cancel(first_id));

    try std.testing.expectError(
        error.InvalidArgument,
        backend.close_fd_after_unregister(second_id, posix.Fd.invalid),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        backend.close_fd_after_unregister(second_id, pair[1]),
    );
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());

    try backend.close_fd_after_unregister(second_id, read_fd);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.Os, posix.Runtime.read_nonblocking(read_fd, &buffer));
    read_fd = .invalid;
}

fn bounded_capacity_and_batch() !void {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgument, (epoll.Config{ .max_registrations = 0 }).validate());
    const too_many: u32 = (1 << 24) + 1;
    try std.testing.expectError(error.InvalidArgument, (epoll.Config{ .max_registrations = too_many }).validate());
    try std.testing.expectError(error.InvalidArgument, (epoll.Config{ .event_batch_max = 0 }).validate());
    try (epoll.Config{ .max_registrations = 1 << 24 }).validate();
    try (epoll.Config{}).validate();

    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);
    const p3 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p3[0]);
    defer support.close_fd_quiet(p3[1]);

    var limited = try epoll.EpollBackend.init_with_config(gpa, .{ .max_registrations = 2, .event_batch_max = 1 });
    defer limited.deinit();
    try std.testing.expectError(error.InvalidArgument, limited.register_fd(posix.Fd.invalid, .{ .readable = true }, 0));
    try std.testing.expectError(error.InvalidArgument, limited.register_fd(p3[0], .{}, 0));
    const id1 = try limited.register_fd(p1[0], .{ .readable = true }, 0x71);
    defer unregister_quiet(&limited, id1);
    const id2 = try limited.register_fd(p2[0], .{ .readable = true }, 0x72);
    defer unregister_quiet(&limited, id2);
    try std.testing.expectError(error.QueueFull, limited.register_fd(p3[0], .{ .readable = true }, 0x73));
    try std.testing.expectEqual(@as(u32, 2), limited.active_count());

    _ = try posix.Runtime.write_nonblocking(p1[1], "a");
    _ = try posix.Runtime.write_nonblocking(p2[1], "b");
    const first = try limited.poll(0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    const first_token = first[0].token;
    const second = try limited.poll(0);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(first_token != second[0].token);
    try limited.unregister_fd(id1);
    try limited.unregister_fd(id2);

    var queued = try epoll.EpollBackend.init_with_config(gpa, .{ .max_registrations = 2, .event_batch_max = 1 });
    defer queued.deinit();
    defer drain_cancels_quiet(&queued);
    const qa = try queued.register_fd(p1[0], .{ .readable = true }, 0x74);
    defer unregister_quiet(&queued, qa);
    const qb = try queued.register_fd(p2[0], .{ .readable = true }, 0x75);
    defer unregister_quiet(&queued, qb);
    try queued.cancel(qa);
    try queued.cancel(qb);
    try std.testing.expectEqual(@as(u32, 2), queued.pending_cancel_count());
    try std.testing.expectError(error.QueueFull, queued.register_fd(p3[0], .{ .readable = true }, 0x76));
    const cancel_first = try queued.poll(null);
    try std.testing.expectEqual(@as(usize, 1), cancel_first.len);
    try std.testing.expectEqual(@as(u64, 0x74), cancel_first[0].token);
    try std.testing.expect(cancel_first[0].get_flags().canceled);
    const cancel_second = try queued.poll(null);
    try std.testing.expectEqual(@as(usize, 1), cancel_second.len);
    try std.testing.expectEqual(@as(u64, 0x75), cancel_second[0].token);
    try std.testing.expect(cancel_second[0].get_flags().canceled);
    const reused = try queued.register_fd(p3[0], .{ .readable = true }, 0x76);
    defer unregister_quiet(&queued, reused);
    try queued.unregister_fd(reused);
}

fn backend_selection_and_loop() !void {
    const gpa = std.testing.allocator;
    var auto_backend = try linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer auto_backend.deinit();
    try std.testing.expectEqual(contract.BackendKind.epoll, auto_backend.active_kind());
    try std.testing.expectEqual(@as(u32, 0), auto_backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), auto_backend.pending_cancel_count());

    var forced_epoll = try linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer forced_epoll.deinit();
    try std.testing.expectEqual(contract.BackendKind.epoll, forced_epoll.active_kind());

    try std.testing.expectError(
        error.NotSupported,
        linux.Backend.init_with_config(gpa, .{
            .preference = .force_io_uring,
            .probe_override = .{ .status = .unavailable },
        }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        linux.Backend.init_with_config(gpa, .{ .epoll = .{ .max_registrations = 0 } }),
    );

    var loop: LinuxLoop = undefined;
    try loop.init_in_place(gpa, posix.MonotonicClock{}, .{});
    defer loop.deinit(gpa);
    try std.testing.expect(loop.now() > 0);
    try loop.run_now(std.testing.io);
}

fn linux_backend_forwarding() !void {
    const gpa = std.testing.allocator;
    var backend = try linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer backend.deinit();
    defer drain_linux_cancels_quiet(&backend);
    const pair = try posix.Runtime.pipe_nonblocking();
    var read_fd = pair[0];
    defer if (read_fd.is_valid()) support.close_fd_quiet(read_fd);
    defer support.close_fd_quiet(pair[1]);

    const id = try backend.register_fd(read_fd, .{ .readable = true }, 0x81);
    defer unregister_linux_quiet(&backend, id);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    _ = try posix.Runtime.write_nonblocking(pair[1], "z");
    const ready = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), ready.len);
    try std.testing.expectEqual(@as(u64, 0x81), ready[0].token);
    try backend.update_fd(id, .{ .readable = true });
    try backend.cancel(id);
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    const canceled = try backend.poll(0);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    try std.testing.expect(canceled[0].get_flags().canceled);

    const id2 = try backend.register_fd(read_fd, .{ .readable = true }, 0x82);
    defer unregister_linux_quiet(&backend, id2);
    try backend.close_fd_after_unregister(id2, read_fd);
    read_fd = .invalid;
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

test "Platform epoll: pipe readiness and hangup after write end closes" {
    if (comptime platform.is_linux) {
        try pipe_readiness_and_hangup();
    }
}

test "Platform epoll: loopback TCP listener and peer readiness" {
    if (comptime platform.is_linux) {
        try tcp_loopback_readiness();
    }
}

test "Platform epoll: eventfd wake coalesces and never emits a ready event" {
    if (comptime platform.is_linux) {
        try drain_wake_events();
    }
}

test "Platform epoll: cross-thread wake unblocks poll(null)" {
    if (comptime platform.is_linux) {
        try cross_thread_wake();
    }
}

test "Platform epoll: zero and finite timeouts return cleanly" {
    if (comptime platform.is_linux) {
        try poll_timeouts();
    }
}

test "Platform epoll: oneshot rearm and interest update change readiness" {
    if (comptime platform.is_linux) {
        try rearm_and_update_interest();
    }
}

test "Platform epoll: duplicate tokens are rejected including pending cancels" {
    if (comptime platform.is_linux) {
        try duplicate_tokens_rejected();
    }
}

test "Platform epoll: cancel defers a canceled ready event until poll" {
    if (comptime platform.is_linux) {
        try cancel_deferred_translation();
    }
}

test "Platform epoll: stale generations are rejected and close waits for unregister" {
    if (comptime platform.is_linux) {
        try stale_generation_and_close();
    }
}

test "Platform epoll: config bounds, event batch, and cancel queue stay bounded" {
    if (comptime platform.is_linux) {
        try bounded_capacity_and_batch();
    }
}

test "Platform linux: backend selector picks epoll and integrates with loop" {
    if (comptime platform.is_linux) {
        try backend_selection_and_loop();
    }
}

test "Platform linux: backend forwards register, update, cancel, and close" {
    if (comptime platform.is_linux) {
        try linux_backend_forwarding();
    }
}

test "Platform epoll: metrics count cancel, finish, unregister, wake, and drain once" {
    if (comptime platform.is_linux) {
        const gpa = std.testing.allocator;
        var backend = try epoll.EpollBackend.init(gpa);
        defer backend.deinit();
        const pair = try posix.Runtime.pipe_nonblocking();
        defer support.close_fd_quiet(pair[0]);
        defer support.close_fd_quiet(pair[1]);

        const canceled = try backend.register_fd(pair[0], .{ .readable = true }, 0x31);
        try backend.update_fd(canceled, .{ .readable = true, .writable = true });
        try backend.cancel(canceled);
        _ = try backend.poll(0);
        _ = try backend.register_fd(pair[1], .{ .readable = true }, 0x32);
        try backend.finish_token_strict(0x32);
        const removed = try backend.register_fd(pair[0], .{ .readable = true }, 0x33);
        try backend.unregister_fd(removed);
        backend.wake();
        _ = try backend.poll(0);

        const m = backend.metrics();
        try std.testing.expectEqual(@as(u64, 3), m.register_calls);
        try std.testing.expectEqual(@as(u64, 1), m.update_calls);
        try std.testing.expectEqual(@as(u64, 1), m.cancel_calls);
        try std.testing.expectEqual(@as(u64, 1), m.finish_calls);
        try std.testing.expectEqual(@as(u64, 1), m.unregister_calls);
        try std.testing.expectEqual(@as(u64, 1), m.deferred_cancels);
        // An awake-level wake is gate-suppressed, so waking and polling here
        // issues no eventfd write or drain read syscall.
        try std.testing.expectEqual(@as(u64, 1), m.wake_calls);
        try std.testing.expectEqual(@as(u64, 0), m.wake_syscalls);
        const epoll_ctl_calls = m.register_calls + m.update_calls + m.cancel_calls +
            m.finish_calls + m.unregister_calls;
        try std.testing.expectEqual(
            epoll_ctl_calls,
            m.syscalls - m.poll_syscalls - m.wake_syscalls,
        );
    }
}
