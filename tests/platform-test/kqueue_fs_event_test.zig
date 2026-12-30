const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");
const audit_cases = @import("fs_event_kqueue_cases.zig");

const platform = tempus.platform;
const posix = platform.posix;
const gpa = std.testing.allocator;

const is_kqueue_os = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const is_kqueue_target = is_kqueue_os and @sizeOf(usize) >= 8;
const kqueue = if (is_kqueue_os) platform.kqueue else struct {};

fn vnode_fault_and_retry_cancel_cleanup() !void {
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .test_fail_filter_bits = kqueue.types.vnode_filter_bit,
    });
    defer backend.deinit();
    const fault_pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(fault_pair[1]);
    var fault_state: platform.fs_event.State = .{ .watch_fd = fault_pair[0] };
    var buffer: [1]u8 = .{0};
    const result = platform.fs_event.start(kqueue.KqueueBackend, &backend, &fault_state, 0x61, &buffer);
    const failure = switch (result) {
        .failure => |value| value,
        .progress => return error.ExpectedRegistrationFailure,
    };
    try std.testing.expectEqual(error.Os, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), failure.os.value);
    platform.fs_event.discard(kqueue.KqueueBackend, &fault_state);
    try std.testing.expect(!fault_state.watch_fd.is_valid());
    backend.config.test_fail_filter_bits = 0;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var state: platform.fs_event.State = .{ .watch_fd = pair[0] };
    const outcome = try platform.fs_event.retry_cancel(kqueue.KqueueBackend, &backend, &state, 0);
    try std.testing.expectEqual(platform.fs_event.StopOutcome.stopped, outcome);
    try std.testing.expect(!state.watch_fd.is_valid());
}

fn vnode_raw_registration_failure() !void {
    var backend = try kqueue.KqueueBackend.init(gpa);
    defer backend.deinit();
    var state: platform.fs_event.State = .{ .watch_fd = .{ .value = std.math.maxInt(i32) } };
    var buffer: [1]u8 = .{0};
    const result = platform.fs_event.start(kqueue.KqueueBackend, &backend, &state, 0x66, &buffer);
    const failure = switch (result) {
        .failure => |value| value,
        .progress => return error.ExpectedRegistrationFailure,
    };
    try std.testing.expectEqual(error.Os, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    try std.testing.expectEqual(
        @as(u32, @intCast(@backingInt(std.posix.E.BADF))),
        failure.os.value,
    );
    platform.fs_event.discard(kqueue.KqueueBackend, &state);
    try std.testing.expect(!state.watch_fd.is_valid());

    var invalid_state: platform.fs_event.State = .{};
    const invalid_result = platform.fs_event.start(
        kqueue.KqueueBackend,
        &backend,
        &invalid_state,
        0x67,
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

test "Platform kqueue fs event: vnode fault config and retry cancel cleanup" {
    if (comptime is_kqueue_target) try vnode_fault_and_retry_cancel_cleanup();
}

test "Platform kqueue fs event: registration failure preserves raw errno" {
    if (comptime is_kqueue_target) try vnode_raw_registration_failure();
}

test "Platform kqueue fs event: vnode note mapping covers revoked and combined notes" {
    if (comptime is_kqueue_target) try audit_cases.run_kqueue_mapping();
}

test "Platform kqueue fs event: delivery failure lifecycle and restart" {
    if (comptime is_kqueue_target) try audit_cases.run_kqueue_delivery_and_lifecycle();
}

test "Filesystem event live: kqueue directory watch rearms and restarts" {
    if (comptime is_kqueue_target) try audit_cases.run_live_directory_restart();
}

test "Filesystem event live: kqueue file rename and delete stay live" {
    if (comptime is_kqueue_target) try audit_cases.run_live_file_rename_delete();
}

test "Filesystem event live: kqueue close armed watcher drains silently" {
    if (comptime is_kqueue_target) try audit_cases.run_live_close_armed();
}
