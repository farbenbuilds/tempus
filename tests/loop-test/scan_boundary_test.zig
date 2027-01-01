const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;

const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const ObserverLoop = tempus.LoopType(support.FakeObserverBackend, *support.Clock);

const Check = tempus.Check;
const Handle = tempus.Handle;
const HandleKind = tempus.HandleKind;

fn kind_bit_set(bits: []const u64, capacity: usize, kind: HandleKind, slot_index: usize) bool {
    const words = (capacity + 63) / 64;
    const base = @as(usize, @intCast(@backingInt(kind))) * words;
    const word = bits[base + (slot_index >> 6)];
    const mask: u64 = @as(u64, 1) << @intCast(slot_index & 63);
    return (word & mask) != 0;
}

fn active_bit_set(loop: anytype, kind: HandleKind, slot_index: usize) bool {
    return kind_bit_set(loop.active_bits, loop.handle_hot.len, kind, slot_index);
}

fn closing_bit_set(loop: anytype, kind: HandleKind, slot_index: usize) bool {
    return kind_bit_set(loop.closing_bits, loop.handle_hot.len, kind, slot_index);
}

const CheckProbe = struct {
    log: *[16]usize,
    len: *usize,
    index: usize,
    close_calls: usize = 0,

    fn check(c: *Check) void {
        const self: *CheckProbe = @ptrCast(@alignCast(c.userdata.?));
        if (self.len.* < self.log.len) {
            self.log[self.len.*] = self.index;
            self.len.* += 1;
        }
    }

    fn close(h: *Handle) void {
        const self: *CheckProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn noop_check(_: *Check) void {}
fn noop_close(_: *Handle) void {}

const CloseProbe = struct {
    close_calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Loop: active and closing kind bits span 64-bit words across lifecycle" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .check_batch_max = 1,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var close_probe: CloseProbe = .{};
    var checks: [130]Check = undefined;
    for (&checks) |*check| {
        check.init_in_place(noop_check, CloseProbe.close, &close_probe);
        try loop.register_handle(&check.handle, false);
    }
    const sparse = [_]usize{ 0, 63, 64, 65, 129 };
    for (sparse) |index| {
        try loop.check_start(&checks[index]);
        try std.testing.expect(active_bit_set(&loop, .check, index));
    }
    try std.testing.expect(!active_bit_set(&loop, .check, 1));
    try std.testing.expect(!active_bit_set(&loop, .check, 62));
    try std.testing.expect(!active_bit_set(&loop, .check, 66));
    try std.testing.expect(!active_bit_set(&loop, .check, 128));

    try loop.check_stop(&checks[64]);
    try std.testing.expect(!active_bit_set(&loop, .check, 64));
    try std.testing.expect(active_bit_set(&loop, .check, 63));
    try std.testing.expect(active_bit_set(&loop, .check, 65));

    for (&checks) |*check| try loop.close_handle(&check.handle);
    for (sparse) |index| {
        try std.testing.expect(!active_bit_set(&loop, .check, index));
        try std.testing.expect(closing_bit_set(&loop, .check, index));
    }
    try loop.run_now(io);
    for (sparse) |index| {
        try std.testing.expect(!closing_bit_set(&loop, .check, index));
    }
    try std.testing.expectEqual(@as(usize, 130), close_probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Loop: check rotation crosses word boundaries and wraps on aligned ends" {
    var clock: support.Clock = .{};
    var loop: ObserverLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .check_batch_max = 1,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var log: [16]usize = @splat(0);
    var log_len: usize = 0;
    var checks: [66]Check = undefined;
    var probes: [66]CheckProbe = undefined;
    for (&checks, &probes, 0..) |*check, *probe, index| {
        probe.* = .{ .log = &log, .len = &log_len, .index = index };
        check.init_in_place(CheckProbe.check, CheckProbe.close, probe);
        try loop.register_handle(&check.handle, false);
    }
    for ([_]usize{ 63, 64, 65 }) |index| try loop.check_start(&checks[index]);

    var step: usize = 0;
    while (step < 6) : (step += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 6), log_len);
    try std.testing.expectEqualSlices(usize, &.{ 63, 64, 65, 63, 64, 65 }, log[0..6]);

    try loop.check_stop(&checks[64]);
    try loop.check_stop(&checks[65]);
    step = 0;
    while (step < 2) : (step += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 8), log_len);
    try std.testing.expectEqualSlices(usize, &.{ 63, 64, 65, 63, 64, 65, 63, 63 }, log[0..8]);

    for (&checks) |*check| try loop.close_handle(&check.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}

test "Loop: check rotation masks partial last word and wraps full capacity" {
    var clock: support.Clock = .{};
    var loop: ObserverLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .check_batch_max = 1,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var log: [16]usize = @splat(0);
    var log_len: usize = 0;
    var checks: [130]Check = undefined;
    var probes: [130]CheckProbe = undefined;
    for (&checks, &probes, 0..) |*check, *probe, index| {
        probe.* = .{ .log = &log, .len = &log_len, .index = index };
        check.init_in_place(CheckProbe.check, CheckProbe.close, probe);
        try loop.register_handle(&check.handle, false);
    }
    for ([_]usize{ 0, 127, 129 }) |index| try loop.check_start(&checks[index]);

    var step: usize = 0;
    while (step < 4) : (step += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), log_len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 127, 129, 0 }, log[0..4]);

    try loop.check_stop(&checks[0]);
    try loop.check_stop(&checks[129]);
    step = 0;
    while (step < 2) : (step += 1) try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 6), log_len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 127, 129, 0, 127, 127 }, log[0..6]);

    for (&checks) |*check| try loop.close_handle(&check.handle);
    try loop.run_now(io);
    try std.testing.expect(!loop.alive());
}
