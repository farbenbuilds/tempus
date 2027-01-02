//! Linux epoll persistent idle-wait reclamation under independent capacities.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else void;
const LinuxStream = if (platform.is_linux) tempus.TcpStreamType(LinuxLoop) else void;

const IdleCtx = struct {
    loop: *LinuxLoop = undefined,
    stream: *LinuxStream = undefined,
    read_calls: usize = 0,
    close_calls: usize = 0,
    result: ?tempus.Result = null,
    active_zero_at_close: bool = false,
    socket_valid_at_close: bool = true,

    fn on_read(req: *LinuxStream.ReadRequest) void {
        const self: *IdleCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
        self.result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *IdleCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.socket_valid_at_close = self.stream.core.transport.socket.is_valid();
    }
};

const IdleFixture = struct {
    pair: socket_pair.Pair = .{ .client = .invalid, .peer = .invalid },
    loop: *LinuxLoop = undefined,
    stream: LinuxStream = undefined,
    ctx: IdleCtx = .{},
    req: LinuxStream.ReadRequest = undefined,
    buf: [1]u8 = .{0},
    stream_initialized: bool = false,
    closed: bool = false,

    fn setup(self: *IdleFixture, loop: *LinuxLoop, cancel_and_drain: bool) !void {
        self.loop = loop;
        self.pair = try socket_pair.open();
        self.ctx = .{ .loop = loop, .stream = &self.stream };
        try self.stream.init_adopted_in_place(
            loop,
            io,
            self.pair.client,
            .{},
            IdleCtx.on_close,
            &self.ctx,
        );
        self.stream_initialized = true;
        self.pair.client = .invalid;
        try self.stream.start(false);
        self.req.init_in_place(IdleCtx.on_read, &self.ctx);
        try self.stream.read(&self.req, &self.buf);
        if (cancel_and_drain) {
            try std.testing.expectEqual(
                tempus.RequestCancelOutcome.accepted,
                try self.stream.cancel(&self.req.request),
            );
            try loop.run_now(io);
            try std.testing.expectEqual(@as(usize, 1), self.ctx.read_calls);
            try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
        }
    }

    fn close(self: *IdleFixture) !void {
        if (self.closed) return;
        try self.stream.close();
        var step: usize = 0;
        while (step < 32 and self.ctx.close_calls == 0) : (step += 1) {
            try self.loop.run_now(io);
        }
        try std.testing.expectEqual(@as(usize, 1), self.ctx.close_calls);
        try std.testing.expect(!self.ctx.socket_valid_at_close);
        self.pair.close();
        self.closed = true;
    }

    fn cleanup(self: *IdleFixture) void {
        if (self.closed) return;
        if (self.stream_initialized) {
            support.close_stream_quiet(&self.stream);
            support.pump_quiet(self.loop, 32);
        }
        self.pair.close();
        self.closed = true;
    }
};

fn init_loop(loop: *LinuxLoop, stream_capacity: u32, epoll_registrations: u32) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{
            .preference = .force_epoll,
            .epoll = .{
                .max_registrations = epoll_registrations,
                .event_batch_max = 64,
            },
        },
        .{
            .handle_capacity_max = 8,
            .completion_capacity_max = 16,
            .stream_op_capacity_max = stream_capacity,
            .poll_event_batch_max = 64,
            .completion_batch_max = 16,
            .close_batch_max = 16,
        },
    );
}

fn wait_slot_limit_reclaims_idle_registration() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 2, 8);
    defer loop.deinit(gpa);
    var fixtures: [3]IdleFixture = .{ .{}, .{}, .{} };
    defer for (&fixtures) |*fixture| fixture.cleanup();

    for (&fixtures) |*fixture| try fixture.setup(&loop, true);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.active_count());
    try std.testing.expect(loop.metrics().backend.finish_calls >= 1);
    try std.testing.expect(loop.metrics().backend.register_calls >= 3);
    for (&fixtures) |*fixture| try fixture.close();
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

fn epoll_registration_limit_reclaims_idle_registration() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 8, 2);
    defer loop.deinit(gpa);
    var fixtures: [3]IdleFixture = .{ .{}, .{}, .{} };
    defer for (&fixtures) |*fixture| fixture.cleanup();

    for (&fixtures) |*fixture| try fixture.setup(&loop, true);
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_slots);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.active_count());
    try std.testing.expect(loop.metrics().backend.finish_calls >= 1);
    try std.testing.expect(loop.metrics().backend.register_calls >= 3);
    for (&fixtures) |*fixture| try fixture.close();
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.liveness.live_waits);
}

fn active_waits_are_not_reclaimed() !void {
    var loop: LinuxLoop = undefined;
    try init_loop(&loop, 2, 8);
    defer loop.deinit(gpa);
    var fixtures: [3]IdleFixture = .{ .{}, .{}, .{} };
    defer for (&fixtures) |*fixture| fixture.cleanup();

    try fixtures[0].setup(&loop, false);
    try fixtures[1].setup(&loop, false);
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.active_count());
    try std.testing.expectEqual(@as(u64, 0), loop.metrics().backend.finish_calls);
    try std.testing.expectError(error.QueueFull, fixtures[2].setup(&loop, false));
    try std.testing.expectEqual(@as(u32, 2), loop.stream_ops.liveness.live_waits);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.active_count());
    try std.testing.expectEqual(@as(u64, 0), loop.metrics().backend.finish_calls);
    for (&fixtures) |*fixture| fixture.cleanup();
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
}

test "Platform epoll: wait slot limit reclaims an idle persistent registration" {
    if (comptime platform.is_linux) try wait_slot_limit_reclaims_idle_registration();
}

test "Platform epoll: epoll registration limit reclaims an idle persistent wait" {
    if (comptime platform.is_linux) try epoll_registration_limit_reclaims_idle_registration();
}

test "Platform epoll: active persistent waits are not reclaimed under pressure" {
    if (comptime platform.is_linux) try active_waits_are_not_reclaimed();
}
