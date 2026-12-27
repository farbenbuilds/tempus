const std = @import("std");
const support = @import("support");
const fake = @import("../support/fake_stream_backend.zig");

fn wait_ready(ready: *bool) bool {
    return ready.*;
}

test "Support: injected clock advances deterministically" {
    var clock: support.Clock = .{};
    try std.testing.expectEqual(@as(u64, 0), clock.now());
    clock.advance(25);
    try std.testing.expectEqual(@as(u64, 25), clock.now());
    try clock.set(100);
    try std.testing.expectEqual(@as(u64, 100), clock.now());
    try std.testing.expectError(error.NonMonotonic, clock.set(99));
    try std.testing.expectEqual(@as(u64, 100), clock.now());
    try clock.set(100);
    clock.advance(7);
    try std.testing.expectEqual(@as(u64, 107), clock.now());
}

test "Support: manual gate opens, closes, and honors bounded waits" {
    var gate: support.ManualGate = .{};
    try std.testing.expect(!gate.is_open());
    var closed_budget = support.WaitBudget.init(3);
    try std.testing.expect(!closed_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 0), closed_budget.remaining);

    gate.open();
    try std.testing.expect(gate.is_open());
    var open_budget = support.WaitBudget.init(3);
    try std.testing.expect(open_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 2), open_budget.remaining);

    gate.close();
    try std.testing.expect(!gate.is_open());
    var reopen_budget = support.WaitBudget.init(2);
    try std.testing.expect(!reopen_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 0), reopen_budget.remaining);
}

test "Support: fake backend records bounded deterministic events and timeouts" {
    var backend = try support.FakeBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expect(!backend.has_last_timeout);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(null)).len);
    try std.testing.expect(backend.has_last_timeout);
    try std.testing.expect(backend.last_timeout_ns == null);
    try std.testing.expectEqual(@as(usize, 1), backend.polls);

    var index: usize = 0;
    while (index < support.FakeBackend.capacity) : (index += 1) {
        try backend.push(.{
            .token = index,
            .readable = index % 2 == 0,
            .writable = index % 3 == 0,
        });
    }
    try std.testing.expectError(error.QueueFull, backend.push(.{ .token = 999 }));

    const events = try backend.poll(250);
    try std.testing.expectEqual(@as(usize, support.FakeBackend.capacity), events.len);
    for (events, 0..) |event, i| {
        try std.testing.expectEqual(@as(u64, i), event.token);
        try std.testing.expectEqual(i % 2 == 0, event.readable);
        try std.testing.expectEqual(i % 3 == 0, event.writable);
    }
    try std.testing.expectEqual(@as(?u64, 250), backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), backend.polls);

    backend.clear();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(?u64, 0), backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 3), backend.polls);
    try std.testing.expectEqual(@as(usize, 0), backend.wake_count);
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 2), backend.wake_count);
}

test "Support: fixture hooks expose concrete parameter types" {
    const tempus = @import("tempus");
    const contract = tempus.platform.contract;
    const stubs = support.stream_stubs;
    const AcceptState = stubs.AcceptState;
    const SendState = stubs.SendState;
    const RecvState = stubs.RecvState;
    const Backend = fake.FakeStreamBackend;
    const Socket = stubs.Socket;
    const E = tempus.Error;

    const record: fn (*support.PhaseRecorder, u8) void = support.PhaseRecorder.record;
    _ = record;
    const supports_direct: fn (*const Backend) bool = Backend.stream_supports_direct;
    _ = supports_direct;
    const supports_kind: fn (*const Backend, contract.StreamOp) bool =
        Backend.stream_supports_kind;
    _ = supports_kind;
    const submit_accept: fn (*Backend, *Socket, *AcceptState, u64) E!void =
        Backend.stream_submit_accept;
    _ = submit_accept;
    const submit_connect: fn (*Backend, *Socket, *const anyopaque, u32, u64) E!void =
        Backend.stream_submit_connect;
    _ = submit_connect;
    const submit_send: fn (*Backend, *Socket, []const u8, u64) E!void =
        Backend.stream_submit_send;
    _ = submit_send;
    const submit_recv: fn (*Backend, *Socket, []u8, u64) E!void =
        Backend.stream_submit_recv;
    _ = submit_recv;
    const submit_sendmsg: fn (*Backend, *Socket, *SendState, []const u8, u64) E!void =
        Backend.stream_submit_sendmsg;
    _ = submit_sendmsg;
    const submit_recvmsg: fn (*Backend, *Socket, *RecvState, []const u8, u64) E!contract.DatagramSubmitOutcome =
        Backend.stream_submit_recvmsg;
    _ = submit_recvmsg;
    const watch: fn (*Backend, *Socket, contract.Interest, u64) E!void =
        Backend.stream_watch;
    _ = watch;
    const rearm: fn (*Backend, u64, contract.Interest) E!void =
        Backend.stream_rearm;
    _ = rearm;
    const cancel: fn (*Backend, u64) E!void = Backend.stream_cancel;
    _ = cancel;
    const finish: fn (*Backend, u64) E!void = Backend.stream_finish;
    _ = finish;
    const inject: fn (*Backend, u64, contract.Interest) E!void = Backend.inject;
    _ = inject;
}

test "Support: unsupported stream backend stubs expose concrete parameter types" {
    const tempus = @import("tempus");
    const contract = tempus.platform.contract;
    const stubs = support.stream_stubs;
    const AcceptState = stubs.AcceptState;
    const SendState = stubs.SendState;
    const RecvState = stubs.RecvState;
    const Socket = stubs.Socket;
    const E = tempus.Error;
    const Backend = struct {
        pub const Fd = u32;
        pub const Interest = tempus.Interest;
    };
    const Unsupported = support.UnsupportedStreamBackend(Backend);

    const watch_fd: fn (*Backend, Backend.Fd, Backend.Interest, u64) E!void =
        Unsupported.watch_fd;
    _ = watch_fd;
    const submit_read: fn (*Backend, Backend.Fd, []u8, u64, u64) E!void =
        Unsupported.submit_read;
    _ = submit_read;
    const cancel_token: fn (*Backend, u64) E!void = Unsupported.noop_token;
    _ = cancel_token;
    const submit_accept: fn (*Backend, *Socket, *AcceptState, u64) E!void =
        Unsupported.stream_submit_accept;
    _ = submit_accept;
    const submit_connect: fn (*Backend, *Socket, *const anyopaque, u32, u64) E!void =
        Unsupported.stream_submit_connect;
    _ = submit_connect;
    const submit_recv: fn (*Backend, *Socket, []u8, u64) E!void =
        Unsupported.stream_submit_recv;
    _ = submit_recv;
    const submit_sendmsg: fn (*Backend, *Socket, *SendState, []const u8, u64) E!void =
        Unsupported.stream_submit_sendmsg;
    _ = submit_sendmsg;
    const submit_recvmsg: fn (*Backend, *Socket, *RecvState, []const u8, u64) E!contract.DatagramSubmitOutcome =
        Unsupported.stream_submit_recvmsg;
    _ = submit_recvmsg;
    const watch: fn (*Backend, *Socket, contract.Interest, u64) E!void =
        Unsupported.stream_watch;
    _ = watch;
    const rearm: fn (*Backend, u64, contract.Interest) E!void =
        Unsupported.stream_rearm;
    _ = rearm;
}

test "Support: wait helpers accept typed contexts and share bounded ticks" {
    const tempus = @import("tempus");
    const Loop = tempus.LoopType(fake.FakeStreamBackend, *support.Clock);
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{});
    defer loop.deinit(std.testing.allocator);

    var ready = true;
    try support.wait_for(Loop, &loop, std.testing.io, &ready, wait_ready, 0);

    const InjectProbe = struct {
        backend: *fake.FakeStreamBackend,

        fn observed(probe: *@This()) bool {
            return probe.backend.inject_calls >= 1;
        }
    };
    var probe: InjectProbe = .{ .backend = &loop.backend };
    try loop.backend.inject_readable_until(
        Loop,
        &loop,
        std.testing.io,
        1,
        &probe,
        InjectProbe.observed,
        support.io_wait_timeout_ns,
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.inject_calls);
}

test "Support: phase recorder captures a bounded backing-byte sequence" {
    const TestPhase = enum(u8) { first = 0, second = 1 };
    const Hook = support.phase_recorder_hook(TestPhase);
    var recorder: support.PhaseRecorder = .{};
    Hook.hook(&recorder, .first);
    Hook.hook(&recorder, .second);
    try std.testing.expectEqual(@as(usize, 2), recorder.len);
    try std.testing.expectEqual(@as(u8, 0), recorder.recorded[0]);
    try std.testing.expectEqual(@as(u8, 1), recorder.recorded[1]);
    recorder.clear();
    try std.testing.expectEqual(@as(usize, 0), recorder.len);
}

fn wait_flag_set(flag: *bool) bool {
    return flag.*;
}

test "Support: wait_for observes immediate predicate with zero poll timeout and no handles" {
    const tempus = @import("tempus");
    const Loop = tempus.LoopType(support.FakeOpsBackend, *support.Clock);
    var clock: support.Clock = .{};
    const backend: support.FakeOpsBackend = .{ .pending_cancels = 1 };
    var loop: Loop = undefined;
    try loop.init_in_place_with_backend(std.testing.allocator, &clock, backend, .{});
    defer loop.deinit(std.testing.allocator);
    var ready = true;
    try support.wait_for(Loop, &loop, std.testing.io, &ready, wait_flag_set, 0);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expect(!loop.alive());
}

const WaitCloseContext = struct {
    closed: bool = false,

    fn on_check(_: *@import("tempus").Check) void {}

    fn on_close(h: *@import("tempus").Handle) void {
        const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
        self.closed = true;
    }
};

fn wait_closed(context: *WaitCloseContext) bool {
    return context.closed;
}

test "Support: wait_for observes close-phase predicate on the same tick" {
    const tempus = @import("tempus");
    const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(std.testing.allocator, &clock, .{});
    defer loop.deinit(std.testing.allocator);
    var context: WaitCloseContext = .{};
    var check: tempus.Check = undefined;
    check.init_in_place(WaitCloseContext.on_check, WaitCloseContext.on_close, &context);
    try loop.register_handle(&check.handle, false);
    try loop.close_handle(&check.handle);
    try support.wait_for(
        Loop,
        &loop,
        std.testing.io,
        &context,
        wait_closed,
        support.io_wait_timeout_ns,
    );
    try std.testing.expect(context.closed);
    try std.testing.expectEqual(@as(?u64, 0), loop.backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.polls);
    try std.testing.expect(!loop.alive());
}
