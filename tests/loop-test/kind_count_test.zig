const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const gpa = std.testing.allocator;
const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);

const all_kinds = [_]tempus.HandleKind{
    .none,
    .timer,
    .idle,
    .prepare,
    .check,
    .poll,
    .stream,
    .async,
    .process,
    .signal,
    .fs_poll,
    .fs_event,
};

const CloseProbe = struct {
    calls: usize = 0,

    fn on_close(h: *tempus.Handle) void {
        const self: *CloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.calls += 1;
    }
};

fn noop_timer(_: *tempus.Timer) void {}
fn noop_idle(_: *tempus.Idle) void {}
fn noop_prepare(_: *tempus.Prepare) void {}
fn noop_check(_: *tempus.Check) void {}
fn noop_poll(_: *tempus.Poll) void {}
fn noop_fs_poll(_: *tempus.FsPoll) void {}
fn noop_async(_: *tempus.Async) void {}
fn noop_process(_: *tempus.Process) void {}
fn noop_signal(_: *tempus.Signal) void {}
fn noop_fs_event(_: *tempus.FsEvent) void {}

fn set_count(counts: *[all_kinds.len]u32, kind: tempus.HandleKind, value: u32) void {
    counts[@intCast(@backingInt(kind))] = value;
}

fn expect_kind_counts(
    loop: *const FakeLoop,
    active: [all_kinds.len]u32,
    closing: [all_kinds.len]u32,
) !void {
    for (all_kinds, 0..) |kind, index| {
        try std.testing.expectEqual(active[index], loop.active_kind_count(kind));
        try std.testing.expectEqual(closing[index], loop.closing_kind_count(kind));
    }
}

const TrackedHandles = struct {
    timer: tempus.Timer = .{},
    idle: tempus.Idle = .{},
    prepare: tempus.Prepare = .{},
    check: tempus.Check = .{},
    poll: tempus.Poll = .{},
    stream: tempus.Handle = .{},
    async_handle: tempus.Async = .{},
    process_handle: tempus.Process = .{},
    signal_handle: tempus.Signal = .{},
    fs_poll: tempus.FsPoll = .{},
    fs_event: tempus.FsEvent = .{},

    fn init(self: *TrackedHandles, probe: *CloseProbe) void {
        self.timer.init_in_place(noop_timer, CloseProbe.on_close, probe);
        self.idle.init_in_place(noop_idle, CloseProbe.on_close, probe);
        self.prepare.init_in_place(noop_prepare, CloseProbe.on_close, probe);
        self.check.init_in_place(noop_check, CloseProbe.on_close, probe);
        self.poll.init_in_place(noop_poll, CloseProbe.on_close, probe);
        self.stream.init_in_place(.stream, CloseProbe.on_close, probe);
        self.async_handle.init_in_place(noop_async, CloseProbe.on_close, probe);
        self.process_handle.init_in_place(noop_process, CloseProbe.on_close, probe);
        self.signal_handle.init_in_place(noop_signal, CloseProbe.on_close, probe);
        self.fs_poll.init_in_place(noop_fs_poll, CloseProbe.on_close, probe);
        self.fs_event.init_in_place(noop_fs_event, CloseProbe.on_close, probe);
    }

    fn register(self: *TrackedHandles, loop: *FakeLoop) !void {
        try loop.register_handle(&self.timer.handle, false);
        try loop.register_handle(&self.idle.handle, false);
        try loop.register_handle(&self.prepare.handle, false);
        try loop.register_handle(&self.check.handle, false);
        try loop.register_handle(&self.poll.handle, false);
        try loop.register_handle(&self.stream, false);
        try loop.register_handle(&self.async_handle.handle, false);
        try loop.register_handle(&self.process_handle.handle, false);
        try loop.register_handle(&self.signal_handle.handle, false);
        try loop.register_handle(&self.fs_poll.handle, false);
        try loop.register_handle(&self.fs_event.handle, false);
    }

    fn activate(self: *TrackedHandles, loop: *FakeLoop) !void {
        try loop.timer_arm(&self.timer, 0, 0);
        try loop.idle_start(&self.idle);
        try loop.prepare_start(&self.prepare);
        try loop.check_start(&self.check);
        try loop.handle_activate(&self.poll.handle);
        try loop.handle_activate(&self.stream);
        try loop.async_start(&self.async_handle);
        try loop.handle_activate(&self.process_handle.handle);
        try loop.handle_activate(&self.signal_handle.handle);
        try loop.handle_activate(&self.fs_poll.handle);
        try loop.handle_activate(&self.fs_event.handle);
    }

    fn deactivate(self: *TrackedHandles, loop: *FakeLoop) !void {
        try loop.timer_stop(&self.timer);
        try loop.idle_stop(&self.idle);
        try loop.prepare_stop(&self.prepare);
        try loop.check_stop(&self.check);
        try loop.handle_deactivate(&self.poll.handle);
        try loop.handle_deactivate(&self.stream);
        try loop.async_stop(&self.async_handle);
        try loop.handle_deactivate(&self.process_handle.handle);
        try loop.handle_deactivate(&self.signal_handle.handle);
        try loop.handle_deactivate(&self.fs_poll.handle);
        try loop.handle_deactivate(&self.fs_event.handle);
    }

    fn close(self: *TrackedHandles, loop: *FakeLoop) !void {
        try loop.close_handle(&self.timer.handle);
        try loop.close_handle(&self.idle.handle);
        try loop.close_handle(&self.prepare.handle);
        try loop.close_handle(&self.check.handle);
        try loop.close_handle(&self.poll.handle);
        try loop.close_handle(&self.stream);
        try loop.close_handle(&self.async_handle.handle);
        try loop.close_handle(&self.process_handle.handle);
        try loop.close_handle(&self.signal_handle.handle);
        try loop.close_handle(&self.fs_poll.handle);
        try loop.close_handle(&self.fs_event.handle);
    }
};

fn active_all_ones() [all_kinds.len]u32 {
    var counts: [all_kinds.len]u32 = @splat(0);
    inline for (.{
        .timer,
        .idle,
        .prepare,
        .check,
        .poll,
        .stream,
        .async,
        .process,
        .signal,
        .fs_poll,
        .fs_event,
    }) |kind| {
        set_count(&counts, kind, 1);
    }
    return counts;
}

test "Loop: active and closing kind counts stay exact across lifecycle and re-register" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 16 });
    defer loop.deinit(gpa);

    var probe: CloseProbe = .{};
    var handles: TrackedHandles = .{};
    handles.init(&probe);

    const none: [all_kinds.len]u32 = @splat(0);
    const active_ones = active_all_ones();
    try expect_kind_counts(&loop, none, none);

    try handles.register(&loop);
    try expect_kind_counts(&loop, none, none);

    try handles.activate(&loop);
    try expect_kind_counts(&loop, active_ones, none);

    try handles.deactivate(&loop);
    try expect_kind_counts(&loop, none, none);

    try handles.activate(&loop);
    try expect_kind_counts(&loop, active_ones, none);

    try handles.close(&loop);
    try expect_kind_counts(&loop, none, active_ones);

    try loop.run_now(io);
    try expect_kind_counts(&loop, none, none);
    try std.testing.expectEqual(@as(usize, 11), probe.calls);

    handles.init(&probe);
    try handles.register(&loop);
    try expect_kind_counts(&loop, none, none);
    try handles.activate(&loop);
    try expect_kind_counts(&loop, active_ones, none);
    try handles.close(&loop);
    try expect_kind_counts(&loop, none, active_ones);
    try loop.run_now(io);
    try expect_kind_counts(&loop, none, none);
    try std.testing.expectEqual(@as(usize, 22), probe.calls);

    var idle: tempus.Idle = .{};
    idle.init_in_place(noop_idle, CloseProbe.on_close, &probe);
    try loop.register_handle(&idle.handle, false);
    try loop.close_handle(&idle.handle);
    var idle_closing = none;
    set_count(&idle_closing, .idle, 1);
    try expect_kind_counts(&loop, none, idle_closing);
    try loop.run_now(io);
    try expect_kind_counts(&loop, none, none);
    try std.testing.expectEqual(@as(usize, 23), probe.calls);
}

test "Loop: active to closing with pending op keeps active and closing kind counts exact" {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(gpa, &clock, .{ .handle_capacity_max = 4 });
    defer loop.deinit(gpa);

    var probe: CloseProbe = .{};
    var h: tempus.Handle = .{};
    h.init_in_place(.stream, CloseProbe.on_close, &probe);

    const none: [all_kinds.len]u32 = @splat(0);
    var stream_active: [all_kinds.len]u32 = @splat(0);
    set_count(&stream_active, .stream, 1);
    var stream_closing: [all_kinds.len]u32 = @splat(0);
    set_count(&stream_closing, .stream, 1);

    try loop.register_handle(&h, false);
    try expect_kind_counts(&loop, none, none);
    try loop.handle_activate(&h);
    try expect_kind_counts(&loop, stream_active, none);

    try loop.handle_begin_op(&h);
    try loop.close_handle(&h);
    try expect_kind_counts(&loop, none, stream_closing);
    try loop.run_now(io);
    try expect_kind_counts(&loop, none, stream_closing);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.handle_finish_op(&h);
    try expect_kind_counts(&loop, none, stream_closing);
    try loop.run_now(io);
    try expect_kind_counts(&loop, none, none);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}
