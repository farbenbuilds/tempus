const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const is_kqueue = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;

fn check_slot_classes() !void {
    const types = tempus.platform.kqueue.types;
    const proc_slot: types.HotSlot = .{
        .token = 1,
        .generation = 1,
        .fd = 42,
        .interest = 0,
        .filters = types.proc_filter_bit,
        .state = types.slot_registered,
        .flags = 0,
    };
    const fd_slot: types.HotSlot = .{
        .token = 2,
        .generation = 1,
        .fd = 42,
        .interest = 0,
        .filters = types.read_filter_bit,
        .state = types.slot_registered,
        .flags = 0,
    };
    try std.testing.expect(types.slot_is_process(proc_slot));
    try std.testing.expect(!types.slot_is_process(fd_slot));
    try std.testing.expect(types.slot_conflicts_with_pid(proc_slot, 42));
    try std.testing.expect(!types.slot_conflicts_with_fd(proc_slot, 42));
    try std.testing.expect(types.slot_conflicts_with_fd(fd_slot, 42));
    try std.testing.expect(!types.slot_conflicts_with_pid(fd_slot, 42));
}

test "Process kqueue: process PID and descriptor duplicate classes stay disjoint" {
    if (comptime is_kqueue) try check_slot_classes();
}
