const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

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
    try std.testing.expectError(
        error.Os,
        kqueue.types.add_vnode_filter(backend.kq_fd, &backend.config, 0, 0),
    );
    backend.config.test_fail_filter_bits = 0;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var state: platform.fs_event.State = .{ .watch_fd = pair[0] };
    const outcome = try platform.fs_event.retry_cancel(kqueue.KqueueBackend, &backend, &state, 0);
    try std.testing.expectEqual(platform.fs_event.StopOutcome.stopped, outcome);
    try std.testing.expect(!state.watch_fd.is_valid());
}

test "Platform kqueue fs event: vnode fault config and retry cancel cleanup" {
    if (comptime is_kqueue_target) try vnode_fault_and_retry_cancel_cleanup();
}
