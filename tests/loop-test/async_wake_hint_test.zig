const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;
const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const Async = tempus.Async;
const Handle = tempus.Handle;

fn noop_async(_: *Async) void {}

const CloseProbe = struct {
    calls: usize = 0,

    fn close(h: *Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.calls += 1;
    }
};

const AsyncProbe = struct {
    calls: usize = 0,
    close_calls: usize = 0,

    fn callback(a: *Async) void {
        const self: *AsyncProbe = @ptrCast(@alignCast(a.userdata.?));
        self.calls += 1;
    }

    fn close(h: *Handle) void {
        const self: *AsyncProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Loop: saturated async batch keeps wake hint until pending backlog drains" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 16,
        .async_batch_max = 2,
    });
    defer loop.deinit(gpa);

    var probes: [3]AsyncProbe = @splat(.{});
    var handles: [3]Async = undefined;
    for (&handles, &probes) |*handle, *probe| {
        handle.init_in_place(AsyncProbe.callback, AsyncProbe.close, probe);
        try loop.register_handle(&handle.handle, false);
        try loop.async_start(handle);
        try handle.send();
    }
    try std.testing.expect(loop.async_wake_hint.load(.acquire));

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[0].calls);
    try std.testing.expectEqual(@as(usize, 1), probes[1].calls);
    try std.testing.expectEqual(@as(usize, 0), probes[2].calls);
    try std.testing.expect(loop.async_wake_hint.load(.acquire));

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probes[2].calls);
    try std.testing.expect(!loop.async_wake_hint.load(.acquire));

    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.calls);

    for (&handles) |*handle| {
        try loop.async_stop(handle);
        try loop.close_handle(&handle.handle);
    }
    try loop.run_now(io);
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Loop: async closing bitmap spans multiple 64-bit words" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{
        .handle_capacity_max = 130,
        .close_batch_max = 130,
    });
    defer loop.deinit(gpa);

    var close_probe: CloseProbe = .{};
    var handles: [66]Async = undefined;
    for (&handles) |*handle| {
        handle.init_in_place(noop_async, CloseProbe.close, &close_probe);
        try loop.register_handle(&handle.handle, false);
        try loop.async_start(handle);
    }
    for (&handles) |*handle| try loop.close_handle(&handle.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 66), close_probe.calls);
    try std.testing.expect(!loop.alive());
}

test "Loop: cross-thread async send publishes wake hint before loop iteration" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 16 });
    defer loop.deinit(gpa);

    var probe: AsyncProbe = .{};
    var handle: Async = undefined;
    handle.init_in_place(AsyncProbe.callback, AsyncProbe.close, &probe);
    try loop.register_handle(&handle.handle, false);
    try loop.async_start(&handle);
    try std.testing.expect(!loop.async_wake_hint.load(.acquire));

    var attempt: support.AsyncSendAttempt = .{ .target = &handle };
    const thread = try std.Thread.spawn(.{}, support.AsyncSendAttempt.run, .{&attempt});
    thread.join();
    try attempt.expect_ok();
    try std.testing.expect(loop.async_wake_hint.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), loop.backend.wake_count);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(!loop.async_wake_hint.load(.acquire));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    try loop.async_stop(&handle);
    try loop.close_handle(&handle.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

fn fields_share_cache_line(comptime T: type, comptime a: []const u8, comptime b: []const u8) bool {
    const line = tempus.layout.cache_line;
    const a_start = @offsetOf(T, a);
    const a_end = a_start + @sizeOf(@FieldType(T, a)) - 1;
    const b_start = @offsetOf(T, b);
    const b_end = b_start + @sizeOf(@FieldType(T, b)) - 1;
    return a_start / line <= b_end / line and b_start / line <= a_end / line;
}

test "Loop: async wake hint is isolated from loop hot fields in its own cache line" {
    const Hint = tempus.platform.wake_gate.WakeHint;
    const cache_line = tempus.layout.cache_line;
    try std.testing.expectEqual(@as(usize, cache_line), @sizeOf(Hint));
    try std.testing.expectEqual(@as(usize, cache_line), @alignOf(Hint));
    const hint_offset = @offsetOf(FakeLoop, "async_wake_hint");
    try std.testing.expectEqual(@as(usize, 0), hint_offset % cache_line);
    try std.testing.expectEqual(@as(usize, cache_line), @sizeOf(@FieldType(FakeLoop, "async_wake_hint")));
    try std.testing.expect(!fields_share_cache_line(FakeLoop, "async_wake_hint", "counters"));
    try std.testing.expect(!fields_share_cache_line(FakeLoop, "async_wake_hint", "pending_requests"));
    try std.testing.expect(!fields_share_cache_line(FakeLoop, "async_wake_hint", "iterating"));
}
