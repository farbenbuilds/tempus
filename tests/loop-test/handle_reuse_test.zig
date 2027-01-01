const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;
const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Handle = tempus.Handle;

const HandleProbe = struct {
    close_calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *HandleProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn init_handle(handle: *Handle, probe: *HandleProbe) void {
    handle.init_in_place(.stream, HandleProbe.close, probe);
}

test "Loop: handle slots reuse most recently freed slot with fresh generation" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 4 });
    defer loop.deinit(gpa);

    var probes: [6]HandleProbe = @splat(.{});
    var handles: [6]Handle = undefined;
    for (&handles, &probes) |*handle, *probe| init_handle(handle, probe);

    for (handles[0..4], 0..) |*handle, index| {
        try loop.register_handle(handle, false);
        try std.testing.expectEqual(@as(u32, @intCast(index)), handle.slot.index);
    }
    const closed_middle = handles[1].slot;
    const closed_tail = handles[3].slot;
    try loop.close_handle(&handles[1]);
    try loop.close_handle(&handles[3]);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[1].close_calls);
    try std.testing.expectEqual(@as(usize, 1), probes[3].close_calls);
    try std.testing.expect(!handles[1].slot.is_valid());
    try std.testing.expect(!handles[3].slot.is_valid());

    try loop.register_handle(&handles[4], false);
    try std.testing.expectEqual(closed_tail.index, handles[4].slot.index);
    try std.testing.expect(handles[4].slot.generation != closed_tail.generation);
    try std.testing.expect(handles[4].slot.is_valid());

    try loop.register_handle(&handles[5], false);
    try std.testing.expectEqual(closed_middle.index, handles[5].slot.index);
    try std.testing.expect(handles[5].slot.generation != closed_middle.generation);
    try std.testing.expect(handles[5].slot.is_valid());

    for (&handles) |*handle| {
        if (handle.slot.is_valid()) try loop.close_handle(handle);
    }
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Loop: handle walk unlinks head, middle, and tail and keeps order" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 4 });
    defer loop.deinit(gpa);

    var probes: [4]HandleProbe = @splat(.{});
    var handles: [4]Handle = undefined;
    for (&handles, &probes) |*handle, *probe| {
        init_handle(handle, probe);
        try loop.register_handle(handle, false);
    }
    var walk = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, &handles[3]), walk.next());
    try std.testing.expectEqual(@as(?*Handle, &handles[2]), walk.next());
    try std.testing.expectEqual(@as(?*Handle, &handles[1]), walk.next());
    try std.testing.expectEqual(@as(?*Handle, &handles[0]), walk.next());
    try std.testing.expectEqual(@as(?*Handle, null), walk.next());

    try loop.close_handle(&handles[3]);
    try loop.close_handle(&handles[1]);
    try loop.close_handle(&handles[0]);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[3].close_calls);
    try std.testing.expectEqual(@as(usize, 1), probes[1].close_calls);
    try std.testing.expectEqual(@as(usize, 1), probes[0].close_calls);
    try std.testing.expectEqual(@as(usize, 0), probes[2].close_calls);
    var remaining = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, &handles[2]), remaining.next());
    try std.testing.expectEqual(@as(?*Handle, null), remaining.next());

    try loop.register_handle(&handles[3], false);
    var relinked = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, &handles[3]), relinked.next());
    try std.testing.expectEqual(@as(?*Handle, &handles[2]), relinked.next());
    try std.testing.expectEqual(@as(?*Handle, null), relinked.next());

    try loop.close_handle(&handles[3]);
    try loop.close_handle(&handles[2]);
    try loop.run_now(io);
    var empty = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, null), empty.next());
    try std.testing.expect(!loop.alive());
}

test "Loop: failed registration leaves every free slot reusable" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 1 });
    defer loop.deinit(gpa);

    var invalid: Handle = .{};
    try std.testing.expectError(error.InvalidArgument, loop.register_handle(&invalid, false));
    try std.testing.expect(!invalid.slot.is_valid());
    var empty = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, null), empty.next());

    var probes: [2]HandleProbe = @splat(.{});
    var adopted: Handle = undefined;
    init_handle(&adopted, &probes[0]);
    try std.testing.expectError(error.InvalidArgument, loop.register_handle(&adopted, true));
    try std.testing.expect(!adopted.slot.is_valid());
    empty = loop.handle_walk();
    try std.testing.expectEqual(@as(?*Handle, null), empty.next());

    var first: Handle = undefined;
    init_handle(&first, &probes[1]);
    try loop.register_handle(&first, false);
    try std.testing.expectEqual(@as(u32, 0), first.slot.index);
    try std.testing.expectError(error.QueueFull, loop.register_handle(&invalid, false));
    try loop.close_handle(&first);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[1].close_calls);

    var second: Handle = undefined;
    init_handle(&second, &probes[0]);
    try loop.register_handle(&second, false);
    try std.testing.expectEqual(@as(u32, 0), second.slot.index);
    try loop.close_handle(&second);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}
