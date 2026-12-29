const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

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

    try backend.finish_token(token);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectError(
        error.InvalidArgument,
        backend.reopen_completed_slot(token, .fs_event, 1),
    );
}

test "Platform IOCP fs event: rearm reopens completed slot after submit failure" {
    if (comptime is_windows_target) try run_reopen_completed_slot();
}
