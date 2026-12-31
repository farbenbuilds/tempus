const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const is_kqueue_target = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @sizeOf(usize) >= 8,
    else => false,
};
const kqueue = if (is_kqueue_target) platform.kqueue else struct {};
const c = std.c;

fn init_backend(max_registrations: u32) !kqueue.KqueueBackend {
    return kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = max_registrations,
        .event_batch_max = 8,
    });
}

fn kqueue_lifecycle() !void {
    var backend = try init_backend(2);
    defer backend.deinit();
    var state_a: platform.signal.State = .{};
    var state_b: platform.signal.State = .{};
    var state_c: platform.signal.State = .{};
    const started_a = platform.signal.start(kqueue.KqueueBackend, &backend, &state_a, 0x11, .user1);
    switch (started_a) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    const duplicate = platform.signal.start(kqueue.KqueueBackend, &backend, &state_b, 0x12, .user1);
    const duplicate_failure = switch (duplicate) {
        .failure => |value| value,
        .progress => return error.ExpectedDuplicateFailure,
    };
    try std.testing.expectEqual(error.AlreadyExists, duplicate_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, duplicate_failure.os.domain);
    try std.testing.expect(!state_b.registration.is_valid());

    const token_conflict = platform.signal.start(kqueue.KqueueBackend, &backend, &state_b, 0x11, .user2);
    const token_failure = switch (token_conflict) {
        .failure => |value| value,
        .progress => return error.ExpectedTokenConflict,
    };
    try std.testing.expectEqual(error.AlreadyExists, token_failure.kind);
    const started_b = platform.signal.start(kqueue.KqueueBackend, &backend, &state_b, 0x13, .user2);
    switch (started_b) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());
    const full = platform.signal.start(kqueue.KqueueBackend, &backend, &state_c, 0x14, .quit);
    const full_failure = switch (full) {
        .failure => |value| value,
        .progress => return error.ExpectedCapacityFailure,
    };
    try std.testing.expectEqual(error.QueueFull, full_failure.kind);
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.stop(kqueue.KqueueBackend, &backend, &state_b, 0x13, true),
    );
    try std.testing.expect(!state_b.registration.is_valid());
    const started_c = platform.signal.start(kqueue.KqueueBackend, &backend, &state_c, 0x14, .quit);
    switch (started_c) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend, &state_a, 0x11, true);
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend, &state_c, 0x14, true);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    const reused = platform.signal.start(kqueue.KqueueBackend, &backend, &state_a, 0x15, .user1);
    switch (reused) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend, &state_a, 0x15, true);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

test "Platform signal kqueue: duplicate token capacity and slot release" {
    if (comptime is_kqueue_target) try kqueue_lifecycle();
}

fn kqueue_rollback() !void {
    var backend = try init_backend(2);
    defer backend.deinit();
    backend.config.test_fail_filter_bits = kqueue.types.signal_filter_bit;
    var state: platform.signal.State = .{};
    const add_failed = platform.signal.start(kqueue.KqueueBackend, &backend, &state, 0x21, .user1);
    const add_failure = switch (add_failed) {
        .failure => |value| value,
        .progress => return error.ExpectedAddFailure,
    };
    try std.testing.expectEqual(error.Os, add_failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, add_failure.os.domain);
    try std.testing.expect(!state.registration.is_valid());
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    backend.config.test_fail_filter_bits = 0;

    const started = platform.signal.start(kqueue.KqueueBackend, &backend, &state, 0x22, .user1);
    switch (started) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    backend.config.test_fail_remove_bits = kqueue.types.signal_filter_bit;
    try std.testing.expectError(
        error.Os,
        platform.signal.stop(kqueue.KqueueBackend, &backend, &state, 0x22, true),
    );
    try std.testing.expect(state.registration.is_valid());
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    backend.config.test_fail_remove_bits = 0;
    try std.testing.expectEqual(
        platform.signal.StopOutcome.stopped,
        try platform.signal.retry_cancel(kqueue.KqueueBackend, &backend, &state, 0x22),
    );
    try std.testing.expect(!state.registration.is_valid());
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

test "Platform signal kqueue: add and remove fault rollback preserves registration" {
    if (comptime is_kqueue_target) try kqueue_rollback();
}

fn kqueue_finish_stop_cleanup() !void {
    const original_usr1 = get_action(.USR1);
    defer set_action(.USR1, &original_usr1);
    const dfl = default_action();
    set_action(.USR1, &dfl);

    var backend = try init_backend(2);
    defer backend.deinit();
    var state: platform.signal.State = .{};
    const started = platform.signal.start(kqueue.KqueueBackend, &backend, &state, 0x23, .user1);
    switch (started) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    backend.config.test_fail_remove_bits = kqueue.types.signal_filter_bit;
    try std.testing.expectError(
        error.Os,
        platform.signal.stop(kqueue.KqueueBackend, &backend, &state, 0x23, true),
    );
    try std.testing.expect(state.registration.is_valid());
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    platform.signal.finish_stop(kqueue.KqueueBackend, &backend, &state, 0x23);
    try std.testing.expect(!state.registration.is_valid());
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    const current = get_action(.USR1);
    try std.testing.expect(actions_match(&current, &dfl));
}

test "Platform signal kqueue: finish stop releases slot and guard after permanent remove fault" {
    if (comptime is_kqueue_target) try kqueue_finish_stop_cleanup();
}

fn get_action(sig: c.SIG) c.Sigaction {
    var action: c.Sigaction = undefined;
    std.debug.assert(c.sigaction(sig, null, &action) == 0);
    return action;
}

fn set_action(sig: c.SIG, action: *const c.Sigaction) void {
    std.debug.assert(c.sigaction(sig, action, null) == 0);
}

fn default_action() c.Sigaction {
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler.handler = c.SIG.DFL;
    action.mask = std.posix.sigemptyset();
    action.flags = 0;
    return action;
}

fn custom_handler(_: c.SIG) callconv(.c) void {}

fn actions_match(a: *const c.Sigaction, b: *const c.Sigaction) bool {
    if (a.handler.handler != b.handler.handler) return false;
    if (a.flags != b.flags) return false;
    return std.mem.eql(u8, std.mem.asBytes(&a.mask), std.mem.asBytes(&b.mask));
}

fn kqueue_dispositions() !void {
    const original_usr1 = get_action(.USR1);
    const original_usr2 = get_action(.USR2);
    const original_chld = get_action(.CHLD);
    defer set_action(.USR1, &original_usr1);
    defer set_action(.USR2, &original_usr2);
    defer set_action(.CHLD, &original_chld);

    const dfl = default_action();
    set_action(.USR1, &dfl);
    var custom = default_action();
    custom.handler.handler = custom_handler;
    set_action(.USR2, &custom);
    set_action(.CHLD, &dfl);

    var backend_a = try init_backend(4);
    defer backend_a.deinit();
    var backend_b = try init_backend(4);
    defer backend_b.deinit();
    var state_a: platform.signal.State = .{};
    var state_b: platform.signal.State = .{};
    const started_a = platform.signal.start(kqueue.KqueueBackend, &backend_a, &state_a, 0x31, .user1);
    switch (started_a) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    var current = get_action(.USR1);
    try std.testing.expectEqual(c.SIG.IGN, current.handler.handler);
    const started_b = platform.signal.start(kqueue.KqueueBackend, &backend_b, &state_b, 0x32, .user1);
    switch (started_b) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    current = get_action(.USR1);
    try std.testing.expectEqual(c.SIG.IGN, current.handler.handler);
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend_a, &state_a, 0x31, true);
    current = get_action(.USR1);
    try std.testing.expectEqual(c.SIG.IGN, current.handler.handler);
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend_b, &state_b, 0x32, true);
    current = get_action(.USR1);
    try std.testing.expect(actions_match(&current, &dfl));

    var state_c: platform.signal.State = .{};
    const started_c = platform.signal.start(kqueue.KqueueBackend, &backend_a, &state_c, 0x33, .user2);
    switch (started_c) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    current = get_action(.USR2);
    try std.testing.expectEqual(custom.handler.handler, current.handler.handler);
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend_a, &state_c, 0x33, true);
    current = get_action(.USR2);
    try std.testing.expectEqual(custom.handler.handler, current.handler.handler);

    var state_d: platform.signal.State = .{};
    const started_d = platform.signal.start(kqueue.KqueueBackend, &backend_a, &state_d, 0x34, .child);
    switch (started_d) {
        .progress => {},
        .failure => |value| return value.kind,
    }
    current = get_action(.CHLD);
    try std.testing.expectEqual(c.SIG.DFL, current.handler.handler);
    _ = try platform.signal.stop(kqueue.KqueueBackend, &backend_a, &state_d, 0x34, true);
    current = get_action(.CHLD);
    try std.testing.expect(actions_match(&current, &dfl));
}

test "Platform signal kqueue: disposition guard ignores defaults restores and preserves custom" {
    if (comptime is_kqueue_target) try kqueue_dispositions();
}
