const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const audit_cases = @import("fs_event_windows_cases.zig");
const protocol_cases = @import("fs_event_windows_protocol_cases.zig");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) tempus.platform.windows else struct {};

fn run_reopen_completed_slot() !void {
    var backend = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 1 });
    defer backend.deinit();
    const token: u64 = 0x55;
    const slot = try backend.reserve_slot(token, .fs_event, 0x1234);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectError(
        error.Busy,
        backend.reopen_completed_slot(token, .fs_event, 0x1234),
    );

    slot.state = @backingInt(windows.OpState.completed);
    const reopened = try backend.reopen_completed_slot(token, .fs_event, 0x5678);
    try std.testing.expectEqual(slot, reopened);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@backingInt(windows.OpState.active), reopened.state);
    try std.testing.expectEqual(@as(usize, 0x5678), reopened.handle_value);
    try std.testing.expectEqual(token, reopened.token);

    backend.restore_completed_slot(reopened);
    try std.testing.expectEqual(@backingInt(windows.OpState.completed), reopened.state);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    const retried = try backend.reopen_completed_slot(token, .fs_event, 0x9abc);
    try std.testing.expectEqual(reopened, retried);
    try std.testing.expectEqual(@as(usize, 0x9abc), retried.handle_value);
    backend.restore_completed_slot(retried);

    try backend.finish_token(token);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectError(
        error.InvalidArgument,
        backend.reopen_completed_slot(token, .fs_event, 1),
    );
}

fn raw_bind_failure() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root);
    var buffer: [64]u8 align(4) = undefined;
    var state: platform.fs_event.State = .{};
    const prepared = platform.fs_event.prepare(windows.IocpBackend, &state, root, .{}, &buffer);
    switch (prepared) {
        .progress => {},
        .failure => |failure| return failure.kind,
    }

    var owner = try windows.IocpBackend.init(gpa);
    defer owner.deinit();
    var foreign = try windows.IocpBackend.init(gpa);
    defer foreign.deinit();
    defer platform.fs_event.discard(windows.IocpBackend, &state);
    try owner.bind_handle(&state.bound);

    const result = platform.fs_event.start(windows.IocpBackend, &foreign, &state, 0x77, &buffer);
    const failure = switch (result) {
        .failure => |value| value,
        .progress => return error.ExpectedBindFailure,
    };
    try std.testing.expectEqual(error.Busy, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
    try std.testing.expectEqual(windows.sys.error_invalid_parameter, failure.os.value);

    var invalid_state: platform.fs_event.State = .{};
    const invalid_result = platform.fs_event.start(
        windows.IocpBackend,
        &foreign,
        &invalid_state,
        0x78,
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

test "Platform IOCP fs event: rearm reopens completed slot after submit failure" {
    if (comptime is_windows_target) try run_reopen_completed_slot();
}

test "Platform IOCP fs event: bind failure preserves raw Windows code" {
    if (comptime is_windows_target) try raw_bind_failure();
}

test "Platform IOCP fs event: buffer bounds file rejection and invalid buffers" {
    if (comptime is_windows_target) try protocol_cases.run_platform_validation();
}

test "Platform IOCP fs event: completion parsing maps records and rejects malformed buffers" {
    if (comptime is_windows_target) try protocol_cases.run_completion_parsing();
}

test "Filesystem event live: windows recursive watcher delivers nested changes" {
    if (comptime is_windows_target) try audit_cases.run_live_recursive();
}

test "Filesystem event live: windows second delivery rearms" {
    if (comptime is_windows_target) try audit_cases.run_live_rearm();
}

test "Filesystem event live: windows stop restart rejects stale tokens" {
    if (comptime is_windows_target) try audit_cases.run_live_stop_restart();
}

test "Filesystem event live: windows active cancel and close drain silently" {
    if (comptime is_windows_target) try audit_cases.run_live_cancel_close();
}

test "Filesystem event live: windows file rejection prepares off loop" {
    if (comptime is_windows_target) try audit_cases.run_live_file_rejected();
}

test "Filesystem event live: windows invalid buffers reject before submit" {
    if (comptime is_windows_target) try audit_cases.run_live_invalid_buffers();
}
