const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const ObserverLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);

const Handle = tempus.Handle;
const Check = tempus.Check;
const Idle = tempus.Idle;
const Timer = tempus.Timer;

fn noop_request(_: *tempus.Request) void {}
fn noop_close(_: *Handle) void {}

fn kind_bit_set(bits: []const u64, capacity: usize, kind: tempus.HandleKind, slot_index: usize) bool {
    const words = (capacity + 63) / 64;
    const base = @as(usize, @intCast(@backingInt(kind))) * words;
    const word = bits[base + (slot_index >> 6)];
    const mask: u64 = @as(u64, 1) << @intCast(slot_index & 63);
    return (word & mask) != 0;
}

fn active_bit_set(loop: anytype, kind: tempus.HandleKind, slot_index: usize) bool {
    return kind_bit_set(loop.active_bits, loop.handle_hot.len, kind, slot_index);
}

fn closing_bit_set(loop: anytype, kind: tempus.HandleKind, slot_index: usize) bool {
    return kind_bit_set(loop.closing_bits, loop.handle_hot.len, kind, slot_index);
}

const CloseProbe = struct {
    calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.calls += 1;
    }
};

const RotationProbe = struct {
    log: *[16]usize,
    len: *usize,
    index: usize,
    close_calls: usize = 0,

    fn check(c: *Check) void {
        const self: *RotationProbe = @ptrCast(@alignCast(c.userdata.?));
        if (self.len.* < self.log.len) {
            self.log[self.len.*] = self.index;
            self.len.* += 1;
        }
    }

    fn close(h: *Handle) void {
        const self: *RotationProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Loop: active kind bits track activation and close" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 16 });
    defer loop.deinit(gpa);

    var probe: CloseProbe = .{};
    var check: Check = .{};
    var idle: Idle = .{};
    var timer: Timer = .{};
    check.init_in_place(noop_check, CloseProbe.close, &probe);
    idle.init_in_place(noop_idle, CloseProbe.close, &probe);
    timer.init_in_place(noop_timer, CloseProbe.close, &probe);
    try loop.register_handle(&check.handle, false);
    try loop.register_handle(&idle.handle, false);
    try loop.register_handle(&timer.handle, false);
    const words = (loop.handle_hot.len + 63) / 64;
    try std.testing.expectEqual(
        @as(usize, tempus.handle.kind_count) * words,
        loop.active_bits.len,
    );
    try std.testing.expectEqual(loop.active_bits.len, loop.closing_bits.len);
    for (loop.active_bits) |word| try std.testing.expectEqual(@as(u64, 0), word);
    for (loop.closing_bits) |word| try std.testing.expectEqual(@as(u64, 0), word);

    try loop.check_start(&check);
    try loop.idle_start(&idle);
    try loop.timer_arm(&timer, 100, 0);
    const check_index = check.handle.slot.index;
    const idle_index = idle.handle.slot.index;
    const timer_index = timer.handle.slot.index;
    try std.testing.expect(active_bit_set(&loop, .check, check_index));
    try std.testing.expect(active_bit_set(&loop, .idle, idle_index));
    try std.testing.expect(active_bit_set(&loop, .timer, timer_index));

    try loop.check_stop(&check);
    try loop.idle_stop(&idle);
    try loop.timer_stop(&timer);
    try std.testing.expect(!active_bit_set(&loop, .check, check_index));
    try std.testing.expect(!active_bit_set(&loop, .idle, idle_index));
    try std.testing.expect(!active_bit_set(&loop, .timer, timer_index));

    try loop.check_start(&check);
    try loop.close_handle(&check.handle);
    try loop.close_handle(&idle.handle);
    try loop.close_handle(&timer.handle);
    try std.testing.expect(!active_bit_set(&loop, .check, check_index));
    try std.testing.expect(closing_bit_set(&loop, .check, check_index));
    try std.testing.expect(closing_bit_set(&loop, .idle, idle_index));
    try std.testing.expect(closing_bit_set(&loop, .timer, timer_index));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expect(!active_bit_set(&loop, .check, check_index));
    try std.testing.expect(!active_bit_set(&loop, .idle, idle_index));
    try std.testing.expect(!active_bit_set(&loop, .timer, timer_index));
    try std.testing.expect(!closing_bit_set(&loop, .check, check_index));
    try std.testing.expect(!closing_bit_set(&loop, .idle, idle_index));
    try std.testing.expect(!closing_bit_set(&loop, .timer, timer_index));
}

fn noop_check(_: *Check) void {}
fn noop_idle(_: *Idle) void {}
fn noop_timer(_: *Timer) void {}

test "Loop: active kind snapshot rotation wraps across sparse capacities" {
    var clock: support.Clock = .{};
    var loop: ObserverLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 16,
        .check_batch_max = 2,
    });
    defer loop.deinit(gpa);

    var log: [16]usize = @splat(0);
    var log_len: usize = 0;
    var probes: [5]RotationProbe = undefined;
    var checks: [5]Check = undefined;
    for (&checks, &probes, 0..) |*c, *p, index| {
        p.* = .{ .log = &log, .len = &log_len, .index = index };
        c.init_in_place(RotationProbe.check, RotationProbe.close, p);
        try loop.register_handle(&c.handle, false);
        try loop.check_start(c);
    }

    var step: usize = 0;
    while (step < 5) : (step += 1) try loop.run_now(io);
    const expected = [_]usize{ 0, 1, 2, 3, 4, 0, 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(usize, expected.len), log_len);
    try std.testing.expectEqualSlices(usize, expected[0..], log[0..log_len]);

    for (&checks) |*c| try loop.close_handle(&c.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

const AsyncHintProbe = struct {
    calls: usize = 0,
    close_calls: usize = 0,

    fn callback(a: *tempus.Async) void {
        const self: *AsyncHintProbe = @ptrCast(@alignCast(a.userdata.?));
        self.calls += 1;
    }

    fn close(h: *Handle) void {
        const self: *AsyncHintProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Loop: async wake hint follows coalesced pending sends" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 16 });
    defer loop.deinit(gpa);

    var probe: AsyncHintProbe = .{};
    var a: tempus.Async = .{};
    a.init_in_place(AsyncHintProbe.callback, AsyncHintProbe.close, &probe);
    try loop.register_handle(&a.handle, false);
    try loop.async_start(&a);
    try std.testing.expect(!loop.async_wake_hint.load(.acquire));

    try a.send();
    try a.send();
    try std.testing.expect(loop.async_wake_hint.load(.acquire));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(!loop.async_wake_hint.load(.acquire));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    try loop.async_stop(&a);
    try loop.close_handle(&a.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Loop: sparse multiword async rotation delivers pending handles once" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .async_batch_max = 3,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var probes: [70]AsyncHintProbe = @splat(.{});
    var handles: [70]tempus.Async = undefined;
    for (&handles, &probes) |*a, *probe| {
        a.init_in_place(AsyncHintProbe.callback, AsyncHintProbe.close, probe);
        try loop.register_handle(&a.handle, false);
        try loop.async_start(a);
    }
    const selected = [_]usize{ 1, 64, 66, 69 };
    for (selected) |index| try handles[index].send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[1].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[64].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[66].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[69].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[69].calls);
    try loop.run_now(io);
    for (selected) |index| try std.testing.expectEqual(@as(usize, 1), probes[index].calls);

    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Loop: sparse async rotation wraps across words with partial budget" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .async_batch_max = 2,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var probes: [70]AsyncHintProbe = @splat(.{});
    var handles: [70]tempus.Async = undefined;
    for (&handles, &probes) |*a, *probe| {
        a.init_in_place(AsyncHintProbe.callback, AsyncHintProbe.close, probe);
        try loop.register_handle(&a.handle, false);
        try loop.async_start(a);
    }
    for ([_]usize{ 2, 64, 69 }) |index| try handles[index].send();
    loop.async_cursor = 67;
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[69].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[2].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[64].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[64].calls);
    try loop.run_now(io);
    for ([_]usize{ 2, 64, 69 }) |index| try std.testing.expectEqual(@as(usize, 1), probes[index].calls);

    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Loop: async snapshot skips nonpending peers without consuming budget" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .async_batch_max = 2,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var probes: [70]AsyncHintProbe = @splat(.{});
    var handles: [70]tempus.Async = undefined;
    for (&handles, &probes) |*a, *probe| {
        a.init_in_place(AsyncHintProbe.callback, AsyncHintProbe.close, probe);
        try loop.register_handle(&a.handle, false);
        try loop.async_start(a);
    }
    const selected = [_]usize{ 1, 62, 63, 64, 65 };
    for (selected) |index| try handles[index].send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[1].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[62].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[63].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[0].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[61].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[63].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[64].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[65].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[65].calls);
    try loop.run_now(io);
    for (selected) |index| try std.testing.expectEqual(@as(usize, 1), probes[index].calls);
    for (0..70) |index| {
        var wanted = false;
        for (selected) |selected_index| wanted = wanted or selected_index == index;
        if (!wanted) try std.testing.expectEqual(@as(usize, 0), probes[index].calls);
    }

    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Loop: async snapshot masks partial last word and rotates past tail" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 70,
        .async_batch_max = 1,
        .close_batch_max = 70,
    });
    defer loop.deinit(gpa);

    var probes: [70]AsyncHintProbe = @splat(.{});
    var handles: [70]tempus.Async = undefined;
    for (&handles, &probes) |*a, *probe| {
        a.init_in_place(AsyncHintProbe.callback, AsyncHintProbe.close, probe);
        try loop.register_handle(&a.handle, false);
        try loop.async_start(a);
    }
    const selected = [_]usize{ 63, 64, 69 };
    for (selected) |index| try handles[index].send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[63].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[64].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[64].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[69].calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[69].calls);
    try loop.run_now(io);
    for (selected) |index| try std.testing.expectEqual(@as(usize, 1), probes[index].calls);
    try std.testing.expectEqual(@as(u32, 0), loop.async_cursor);

    for (&handles) |*a| try loop.close_handle(&a.handle);
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Observers: poll registry liveness counter matches slot lifecycle" {
    var registry: tempus.observers.PollRegistry(u32) = .{};
    try registry.init_in_place(gpa, 4);
    defer registry.deinit(gpa);

    var h: Handle = .{};
    h.init_in_place(.poll, noop_close, null);
    h.slot = .{ .index = 1, .generation = 1 };
    try std.testing.expectEqual(@as(u32, 0), registry.live_slots);
    try std.testing.expectEqual(@as(u32, 0), registry.active_count());
    try std.testing.expectEqual(@as(u32, 0), registry.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), registry.close_pending_count());
    try std.testing.expect(!registry.needs_cancel_retry());
    try std.testing.expect(!registry.needs_rearm());
    try std.testing.expect(!registry.descriptor_in_use(7, null));

    const slot = try registry.acquire(&h, 7, .{ .readable = true });
    slot.state = .armed;
    try std.testing.expectEqual(@as(u32, 1), registry.live_slots);
    try std.testing.expectEqual(@as(u32, 1), registry.active_count());
    try std.testing.expect(registry.descriptor_in_use(7, null));
    try std.testing.expectEqual(@as(u32, 0), registry.close_pending_count());

    slot.state = .delivered;
    try std.testing.expect(registry.needs_rearm());
    slot.state = .armed;

    slot.pending_cancel = true;
    slot.cancel_retry = true;
    try std.testing.expectEqual(@as(u32, 1), registry.pending_cancel_count());
    try std.testing.expect(registry.needs_cancel_retry());
    slot.pending_cancel = false;
    slot.cancel_retry = false;

    slot.close_op_held = true;
    try std.testing.expectEqual(@as(u32, 1), registry.close_pending_count());
    slot.close_op_held = false;
    registry.invalidate(slot);
    try std.testing.expectEqual(@as(u32, 0), registry.live_slots);
    try std.testing.expectEqual(@as(u32, 0), registry.active_count());
    try std.testing.expect(!registry.descriptor_in_use(7, null));
}

test "Loop: ops table liveness counter matches reservation lifecycle" {
    var table: tempus.loop.ops.Table = .{};
    try table.init_in_place(gpa, 4);
    defer table.deinit(gpa);
    var req: tempus.Request = undefined;
    req.init_in_place(noop_request, null);

    try std.testing.expectEqual(@as(u32, 0), table.live_slots);
    try std.testing.expectEqual(@as(u32, 0), table.active_count());
    try std.testing.expect(table.find_by_request(&req) == null);

    const first = try table.reserve();
    try std.testing.expectEqual(@as(u32, 1), table.live_slots);
    try std.testing.expectEqual(@as(u32, 1), table.active_count());
    table.abort(first);
    try std.testing.expectEqual(@as(u32, 0), table.live_slots);

    const second = try table.reserve();
    table.commit(second, &req, null);
    try std.testing.expectEqual(@as(u32, 1), table.live_slots);
    try std.testing.expectEqual(@as(u32, 0), table.find_by_request(&req).?);
    table.clear(second.index);
    try std.testing.expectEqual(@as(u32, 0), table.live_slots);
    try std.testing.expect(table.find_by_request(&req) == null);
}
