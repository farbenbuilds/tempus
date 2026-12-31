const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const gpa = std.testing.allocator;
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

fn check_non_esrch_attach_failure() !void {
    const kqueue = tempus.platform.kqueue;
    var backend = try kqueue.KqueueBackend.init_with_config(gpa, .{
        .max_registrations = 4,
        .event_batch_max = 8,
    });
    defer backend.deinit();
    const pair = try tempus.platform.posix.Runtime.pipe_nonblocking();
    const saved_kq_fd = backend.kq_fd;
    backend.kq_fd = pair[0];
    defer {
        backend.kq_fd = saved_kq_fd;
        support.close_fd_quiet(pair[0]);
        support.close_fd_quiet(pair[1]);
    }
    var state: tempus.platform.process.State = .{ .pid = 1_000_000_001 };
    const result = tempus.platform.process.arm(kqueue.KqueueBackend, &backend, &state, 0x77, null);
    switch (result) {
        .failure => |value| try std.testing.expect(value.kind != error.NotFound),
        .progress => return error.ExpectedAttachFailure,
    }
    try std.testing.expect(!state.reaped);
    try std.testing.expect(!state.early_exit);
    try std.testing.expect(!state.worker_wait);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

test "Process kqueue: non-ESRCH attach failure preserves state without waitpid" {
    if (comptime is_kqueue) try check_non_esrch_attach_failure();
}

fn check_registration_miss_classification() !void {
    const classify = tempus.platform.process.is_registration_miss;
    const enoent: tempus.Failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 2 },
    };
    try std.testing.expect(!classify(enoent));
    const not_found_without_raw: tempus.Failure = .{ .kind = error.NotFound };
    try std.testing.expect(!classify(not_found_without_raw));
    const esrch: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .posix, .value = 3 },
    };
    try std.testing.expect(classify(esrch));
    const non_posix_esrch: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = .windows, .value = 3 },
    };
    try std.testing.expect(!classify(non_posix_esrch));
}

test "Process kqueue: registration miss classification requires raw POSIX ESRCH" {
    if (comptime is_kqueue) try check_registration_miss_classification();
}
