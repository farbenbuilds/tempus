const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const is_linux = builtin.os.tag == .linux;
const is_windows = builtin.os.tag == .windows;
const linux = std.os.linux;

fn linux_get_mask() linux.sigset_t {
    var current = linux.sigemptyset();
    const rc = linux.sigprocmask(linux.SIG.BLOCK, null, &current);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return current;
}

fn linux_set_mask(mask: *const linux.sigset_t) !void {
    const rc = linux.sigprocmask(linux.SIG.SETMASK, mask, null);
    if (linux.errno(rc) != .SUCCESS) return error.Os;
}

fn linux_set_blocked(sig: linux.SIG, blocked: bool) !void {
    var current = linux_get_mask();
    if (blocked) {
        linux.sigaddset(&current, sig);
    } else {
        linux.sigdelset(&current, sig);
    }
    try linux_set_mask(&current);
}

fn linux_blocked(sig: linux.SIG) bool {
    const current = linux_get_mask();
    return linux.sigismember(&current, sig);
}

fn linux_pending(sig: linux.SIG) bool {
    var pending = linux.sigemptyset();
    const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return linux.sigismember(&pending, sig);
}

fn linux_masks_equal(a: *const linux.sigset_t, b: *const linux.sigset_t) bool {
    var number: u32 = 1;
    while (number < linux.NSIG) : (number += 1) {
        const sig: linux.SIG = @fromBackingInt(@truncate(number));
        if (linux.sigismember(a, sig) != linux.sigismember(b, sig)) return false;
    }
    return true;
}

fn linux_send_self(sig: linux.SIG) !void {
    const rc = linux.tgkill(linux.getpid(), linux.gettid(), sig);
    if (linux.errno(rc) != .SUCCESS) return error.Os;
}

fn linux_send_process(sig: linux.SIG) !void {
    const rc = linux.kill(linux.getpid(), sig);
    if (linux.errno(rc) != .SUCCESS) return error.Os;
}

fn linux_consume_pending(sig: linux.SIG) !void {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    const flags: u32 = @intCast(linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
    const raw_fd = linux.signalfd(-1, &mask, flags);
    const fd_errno = linux.errno(raw_fd);
    if (fd_errno != .SUCCESS) return error.Os;
    const fd: linux.fd_t = @intCast(raw_fd);
    defer {
        const close_rc = linux.close(fd);
        std.debug.assert(linux.errno(close_rc) == .SUCCESS or linux.errno(close_rc) == .INTR);
    }
    var info: linux.signalfd_siginfo = undefined;
    const bytes: [*]u8 = @ptrCast(&info);
    const raw = linux.read(fd, bytes, @sizeOf(linux.signalfd_siginfo));
    if (linux.errno(raw) != .SUCCESS or raw != @sizeOf(linux.signalfd_siginfo)) return error.Os;
}

fn linux_owner_lanes() !void {
    const owner = platform.signal.linux_owner;
    try owner.claim_bit(31);
    defer owner.release_bit(31);
    try owner.claim_bit(32);
    defer owner.release_bit(32);
    try std.testing.expectError(error.AlreadyExists, owner.claim_bit(31));
    try std.testing.expectError(error.AlreadyExists, owner.claim_bit(32));
    owner.release_bit(31);
    try owner.claim_bit(31);
    try std.testing.expectError(error.AlreadyExists, owner.claim_bit(32));
    owner.release_bit(31);
    owner.release_bit(32);
    try owner.claim_bit(31);
    try owner.claim_bit(32);
    owner.release_bit(31);
    owner.release_bit(32);
}

test "Platform signal: linux owner 32-bit lanes keep signal claims disjoint" {
    if (comptime is_linux) try linux_owner_lanes();
}

fn init_linux_backend(max_registrations: u32) !platform.linux.Backend {
    return platform.linux.Backend.init_with_config(gpa, .{
        .preference = .force_epoll,
        .epoll = .{ .max_registrations = max_registrations },
    });
}

fn linux_capacity_rejection_restores_setup() !void {
    const original = linux_get_mask();
    defer linux_set_mask(&original) catch {}; // Best-effort test mask restoration.
    var baseline = original;
    linux.sigdelset(&baseline, .USR1);
    try linux_set_mask(&baseline);

    var backend = try init_linux_backend(1);
    defer backend.deinit();
    const pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    defer support.close_fd_quiet(pair[0]);
    const registration = try backend.register_fd(pair[0], .{ .readable = true }, 0x111);
    var registered = true;
    defer if (registered) {
        backend.unregister_fd(registration) catch {}; // Best-effort cleanup; deinit still asserts drain.
    };

    var state: platform.signal.State = .{};
    const rejected = platform.signal.start(platform.linux.Backend, &backend, &state, 0x222, .user1);
    const failure = switch (rejected) {
        .failure => |value| value,
        .progress => return error.ExpectedRegistrationFailure,
    };
    try std.testing.expectEqual(error.QueueFull, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expect(!state.fd.is_valid());
    try std.testing.expect(!linux_blocked(.USR1));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));
    try backend.unregister_fd(registration);
    registered = false;
}

fn linux_pending_rejection_preserves_pending() !void {
    const original = linux_get_mask();
    defer {
        if (linux_pending(.USR2)) {
            linux_consume_pending(.USR2) catch {}; // Best-effort cleanup before restoring the mask.
        }
        linux_set_mask(&original) catch {}; // Best-effort restoration of the caller's original mask.
    }
    try linux_set_mask(&original);
    try linux_set_blocked(.USR2, true);
    const baseline = linux_get_mask();
    try linux_send_self(.USR2);
    try std.testing.expect(linux_pending(.USR2));

    var backend = try init_linux_backend(2);
    defer backend.deinit();
    var state: platform.signal.State = .{};
    const rejected_pending = platform.signal.start(
        platform.linux.Backend,
        &backend,
        &state,
        0x223,
        .user2,
    );
    const pending_failure = switch (rejected_pending) {
        .failure => |value| value,
        .progress => return error.ExpectedPendingRejection,
    };
    try std.testing.expectEqual(error.AlreadyExists, pending_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, pending_failure.os.domain);
    try std.testing.expect(!state.fd.is_valid());
    try std.testing.expect(linux_pending(.USR2));
    try std.testing.expect(linux_blocked(.USR2));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));

    try linux_consume_pending(.USR2);
    try std.testing.expect(!linux_pending(.USR2));
    const accepted = platform.signal.start(platform.linux.Backend, &backend, &state, 0x224, .user2);
    switch (accepted) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    const outcome = try platform.signal.stop(platform.linux.Backend, &backend, &state, 0x224, true);
    try std.testing.expectEqual(platform.signal.StopOutcome.stopped, outcome);
    try std.testing.expect(linux_blocked(.USR2));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));
}

test "Platform signal: linux capacity rejection restores mask and pending rejection preserves it" {
    if (comptime is_linux) {
        try linux_capacity_rejection_restores_setup();
        try linux_pending_rejection_preserves_pending();
    }
}

fn linux_mask_ownership_preserves_unrelated() !void {
    const original = linux_get_mask();
    defer linux_set_mask(&original) catch {}; // Best-effort test mask restoration.

    var baseline = original;
    linux.sigaddset(&baseline, .PIPE);
    linux.sigaddset(&baseline, .USR2);
    linux.sigdelset(&baseline, .USR1);
    try linux_set_mask(&baseline);

    var backend = try init_linux_backend(8);
    defer backend.deinit();
    var state: platform.signal.State = .{};
    const started = platform.signal.start(platform.linux.Backend, &backend, &state, 0x301, .user1);
    switch (started) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expect(linux_blocked(.USR1));
    try std.testing.expect(linux_blocked(.PIPE));
    try std.testing.expect(linux_blocked(.USR2));
    _ = try platform.signal.stop(platform.linux.Backend, &backend, &state, 0x301, true);
    try std.testing.expect(!linux_blocked(.USR1));
    try std.testing.expect(linux_blocked(.PIPE));
    try std.testing.expect(linux_blocked(.USR2));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));

    var preblocked = baseline;
    linux.sigaddset(&preblocked, .USR2);
    try linux_set_mask(&preblocked);
    const started_pre = platform.signal.start(platform.linux.Backend, &backend, &state, 0x302, .user2);
    switch (started_pre) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expect(linux_blocked(.USR2));
    _ = try platform.signal.stop(platform.linux.Backend, &backend, &state, 0x302, true);
    try std.testing.expect(linux_blocked(.USR2));
    try std.testing.expect(linux_masks_equal(&preblocked, &linux_get_mask()));
}

test "Platform signal: linux mask ownership preserves unrelated bits and SIGPIPE" {
    if (comptime is_linux) try linux_mask_ownership_preserves_unrelated();
}

fn linux_duplicate_and_stop_drain() !void {
    const original = linux_get_mask();
    defer {
        if (linux_pending(.USR1)) {
            linux_consume_pending(.USR1) catch {}; // Best-effort cleanup before restoring the mask.
        }
        linux_set_mask(&original) catch {}; // Best-effort restoration of the caller's original mask.
    }
    var baseline = original;
    linux.sigdelset(&baseline, .USR1);
    linux.sigdelset(&baseline, .USR2);
    try linux_set_mask(&baseline);

    var backend_a = try init_linux_backend(4);
    defer backend_a.deinit();
    var backend_b = try init_linux_backend(4);
    defer backend_b.deinit();
    var state_a: platform.signal.State = .{};
    var state_b: platform.signal.State = .{};
    const start_a = platform.signal.start(platform.linux.Backend, &backend_a, &state_a, 0x401, .user1);
    switch (start_a) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expect(linux_blocked(.USR1));

    const duplicate = platform.signal.start(platform.linux.Backend, &backend_b, &state_b, 0x402, .user1);
    const failure = switch (duplicate) {
        .failure => |value| value,
        .progress => return error.ExpectedDuplicateFailure,
    };
    try std.testing.expectEqual(error.AlreadyExists, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expect(!state_b.fd.is_valid());
    try std.testing.expect(linux_blocked(.USR1));

    const start_b = platform.signal.start(platform.linux.Backend, &backend_b, &state_b, 0x403, .user2);
    switch (start_b) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expect(linux_blocked(.USR2));
    _ = try platform.signal.stop(platform.linux.Backend, &backend_a, &state_a, 0x401, true);
    try std.testing.expect(!linux_blocked(.USR1));
    try std.testing.expect(linux_blocked(.USR2));
    _ = try platform.signal.stop(platform.linux.Backend, &backend_b, &state_b, 0x403, true);
    try std.testing.expect(!linux_blocked(.USR2));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));

    const restart = platform.signal.start(platform.linux.Backend, &backend_a, &state_a, 0x404, .user1);
    switch (restart) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try linux_send_self(.USR1);
    try std.testing.expect(linux_pending(.USR1));
    _ = try platform.signal.stop(platform.linux.Backend, &backend_a, &state_a, 0x404, true);
    try std.testing.expect(!linux_pending(.USR1));
    try std.testing.expect(!linux_blocked(.USR1));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));
}

test "Platform signal: linux duplicate ownership and stop drains self signal" {
    if (comptime is_linux) try linux_duplicate_and_stop_drain();
}

fn linux_process_scope_stop_drains_and_owner() !void {
    const original = linux_get_mask();
    defer {
        if (linux_pending(.USR1)) {
            linux_consume_pending(.USR1) catch {}; // Best-effort cleanup before restoring the mask.
        }
        linux_set_mask(&original) catch {}; // Best-effort restoration of the caller's original mask.
    }
    var baseline = original;
    linux.sigaddset(&baseline, .USR1);
    try linux_set_mask(&baseline);

    var backend = try init_linux_backend(4);
    defer backend.deinit();
    var state: platform.signal.State = .{};
    try platform.signal.fallback_claim(.user1);
    const conflict = platform.signal.start(platform.linux.Backend, &backend, &state, 0x451, .user1);
    const conflict_failure = switch (conflict) {
        .failure => |value| value,
        .progress => return error.ExpectedUnifiedOwnerConflict,
    };
    try std.testing.expectEqual(error.AlreadyExists, conflict_failure.kind);
    try std.testing.expect(!state.fd.is_valid());
    platform.signal.fallback_release(.user1);

    const started = platform.signal.start(platform.linux.Backend, &backend, &state, 0x452, .user1);
    switch (started) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectError(error.AlreadyExists, platform.signal.fallback_claim(.user1));
    try linux_send_process(.USR1);
    try std.testing.expect(linux_pending(.USR1));
    const outcome = try platform.signal.stop(platform.linux.Backend, &backend, &state, 0x452, true);
    try std.testing.expectEqual(platform.signal.StopOutcome.stopped, outcome);
    try std.testing.expect(!linux_pending(.USR1));
    try std.testing.expect(linux_blocked(.USR1));
    try std.testing.expect(linux_masks_equal(&baseline, &linux_get_mask()));
}

test "Platform signal: linux process scope drains stop before delivery and shares owner" {
    if (comptime is_linux) try linux_process_scope_stop_drains_and_owner();
}

fn windows_console_registry_lifecycle() !void {
    const windows = platform.windows;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var state: platform.signal.State = .{};
    try std.testing.expectError(
        error.NotSupported,
        platform.signal.validate(windows.IocpBackend, &backend, .user1),
    );
    const unsupported = platform.signal.start(windows.IocpBackend, &backend, &state, 0x501, .user1);
    const unsupported_failure = switch (unsupported) {
        .failure => |value| value,
        .progress => return error.ExpectedValidationFailure,
    };
    try std.testing.expectEqual(error.NotSupported, unsupported_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, unsupported_failure.os.domain);

    const started = platform.signal.start(windows.IocpBackend, &backend, &state, 0x502, .interrupt);
    switch (started) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    try std.testing.expect(!platform.signal.test_deliver_console(.user1));
    try std.testing.expectEqual(
        @as(?u32, 1),
        platform.signal.collect_pending(windows.IocpBackend, &backend, &state),
    );
    var event: platform.signal.Event = .{};
    platform.signal.begin_delivery(windows.IocpBackend, &backend, &state, 0x502, 1, 0);
    const outcome = platform.signal.next_event(windows.IocpBackend, &backend, &state, 0x502, 1, 0, &event);
    switch (outcome) {
        .event => {},
        else => return error.ExpectedEvent,
    }
    try std.testing.expectEqual(platform.signal.Kind.interrupt, event.kind);
    try std.testing.expectEqual(@as(u32, 1), event.count);

    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    try std.testing.expectEqual(
        @as(?u32, 2),
        platform.signal.collect_pending(windows.IocpBackend, &backend, &state),
    );
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.stop(windows.IocpBackend, &backend, &state, 0x502, true),
    );
    try std.testing.expect(!platform.signal.test_deliver_console(.interrupt));
    try std.testing.expectEqual(
        @as(?u32, null),
        platform.signal.collect_pending(windows.IocpBackend, &backend, &state),
    );
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.stop(windows.IocpBackend, &backend, &state, 0x502, true),
    );
    var replacement: platform.signal.State = .{};
    const restarted = platform.signal.start(windows.IocpBackend, &backend, &replacement, 0x503, .interrupt);
    switch (restarted) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.stop(windows.IocpBackend, &backend, &state, 0x502, true),
    );
    try std.testing.expect(platform.signal.test_deliver_console(.interrupt));
    try std.testing.expectEqual(
        @as(?u32, 1),
        platform.signal.collect_pending(windows.IocpBackend, &backend, &replacement),
    );
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.stop(windows.IocpBackend, &backend, &replacement, 0x503, true),
    );

    var states: [16]platform.signal.State = @splat(.{});
    var started_count: usize = 0;
    while (started_count < 16) : (started_count += 1) {
        const result = platform.signal.start(
            windows.IocpBackend,
            &backend,
            &states[started_count],
            0x600 + started_count,
            .console_break,
        );
        switch (result) {
            .progress => {},
            .failure => |value| return value.kind,
        }
    }
    var overflow_state: platform.signal.State = .{};
    const overflow = platform.signal.start(windows.IocpBackend, &backend, &overflow_state, 0x700, .console_break);
    const overflow_failure = switch (overflow) {
        .failure => |value| value,
        .progress => return error.ExpectedRegistryFull,
    };
    try std.testing.expectEqual(error.QueueFull, overflow_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, overflow_failure.os.domain);
    while (started_count > 0) {
        started_count -= 1;
        _ = try platform.signal.stop(
            windows.IocpBackend,
            &backend,
            &states[started_count],
            0x600 + started_count,
            true,
        );
    }
    try std.testing.expect(!platform.signal.test_deliver_console(.console_break));
}

test "Platform signal: windows console handler body publishes and drains bounded slots" {
    if (comptime is_windows) try windows_console_registry_lifecycle();
}

const ConsoleStress = struct {
    stop: *std.atomic.Value(bool),

    fn run(self: ConsoleStress) void {
        var iterations: usize = 0;
        while (!self.stop.load(.acquire) and iterations < 200_000) : (iterations += 1) {
            _ = platform.signal.test_deliver_console(.interrupt);
            std.Thread.yield() catch {}; // Best-effort scheduling hint in the stress sender.
        }
    }
};

fn windows_console_concurrent_stress() !void {
    const windows = platform.windows;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var stop_sender = std.atomic.Value(bool).init(false);
    var sender_joined = false;
    const sender = try std.Thread.spawn(.{}, ConsoleStress.run, .{ConsoleStress{ .stop = &stop_sender }});
    defer if (!sender_joined) {
        stop_sender.store(true, .release);
        sender.join();
    };

    var iteration: usize = 0;
    while (iteration < 100) : (iteration += 1) {
        var state: platform.signal.State = .{};
        var starts: usize = 0;
        while (starts < 8) : (starts += 1) {
            const started = platform.signal.start(
                windows.IocpBackend,
                &backend,
                &state,
                0x900 + iteration,
                .interrupt,
            );
            switch (started) {
                .progress => break,
                .failure => |failure| {
                    try std.testing.expectEqual(error.Busy, failure.kind);
                    std.Thread.yield() catch {}; // Best-effort retry after bounded lock contention.
                },
            }
        }
        try std.testing.expect(state.generation != 0);
        _ = try backend.poll(0);
        var stops: usize = 0;
        while (stops < 2048) : (stops += 1) {
            const result = platform.signal.stop(
                windows.IocpBackend,
                &backend,
                &state,
                0x900 + iteration,
                true,
            );
            const outcome = result catch |err| {
                try std.testing.expectEqual(error.Busy, err);
                std.Thread.yield() catch {}; // Best-effort retry while the handler is quiescing.
                continue;
            };
            try std.testing.expectEqual(platform.signal.StopOutcome.stopped, outcome);
            break;
        }
        try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), state.slot_index);
    }
    stop_sender.store(true, .release);
    sender.join();
    sender_joined = true;
    try std.testing.expect(!platform.signal.test_deliver_console(.interrupt));
}

test "Platform signal: windows concurrent handler stress drains without stale access" {
    if (comptime is_windows) try windows_console_concurrent_stress();
}
