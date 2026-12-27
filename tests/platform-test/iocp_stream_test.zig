const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) platform.windows else struct {};
const win = std.os.windows;

const WindowsLoop = if (is_windows_target)
    tempus.LoopType(platform.windows.Backend, platform.windows.MonotonicClock)
else
    void;
const Stream = if (is_windows_target) tempus.tcp.StreamType(WindowsLoop) else void;
const Listener = if (is_windows_target) tempus.tcp.ListenerType(WindowsLoop) else void;
const Socket = tempus.TcpSocket;
const Endpoint = tempus.TcpEndpoint;
const AcceptRequest = tempus.TcpAcceptRequest;
const ConnectRequest = tempus.TcpConnectRequest;
const io = std.testing.io;
const gpa = std.testing.allocator;

extern "kernel32" fn SetLastError(code: win.DWORD) callconv(.winapi) void;
extern "ws2_32" fn WSASetLastError(code: i32) callconv(.winapi) void;

const AcceptExFake = struct {
    fn fail(
        _: usize,
        _: usize,
        _: *anyopaque,
        _: u32,
        _: u32,
        _: u32,
        _: ?*u32,
        _: ?*windows.Overlapped,
    ) callconv(.winapi) i32 {
        SetLastError(997);
        WSASetLastError(10061);
        return 0;
    }

    fn pending(
        _: usize,
        _: usize,
        _: *anyopaque,
        _: u32,
        _: u32,
        _: u32,
        _: ?*u32,
        _: ?*windows.Overlapped,
    ) callconv(.winapi) i32 {
        SetLastError(10061);
        WSASetLastError(997);
        return 0;
    }
};

fn pump(loop: *WindowsLoop, steps: usize) !void {
    var index: usize = 0;
    while (index < steps) : (index += 1) {
        loop.update_time();
        try loop.run_now(io);
    }
}

fn expect_unbound_and_rebindable(
    socket: *Socket,
    backend_b: *windows.IocpBackend,
) !void {
    try std.testing.expect(!socket.bound.binding.bound);
    try std.testing.expectEqual(win.INVALID_HANDLE_VALUE, socket.bound.binding.port);
    try backend_b.bind_socket(&socket.bound);
    try std.testing.expect(socket.bound.binding.bound);
    try std.testing.expectEqual(backend_b.port, socket.bound.binding.port);
}

fn invalid_connect_length_keeps_binding_unbound() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var socket = try Socket.create();
    defer socket.close();
    var address: [16]u8 align(8) = @splat(0);
    try std.testing.expectError(
        error.InvalidArgument,
        backend_a.stream_submit_connect(&socket, @ptrCast(&address), 15, 0x101),
    );
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try std.testing.expect(!socket.bound_once);
    try expect_unbound_and_rebindable(&socket, &backend_b);
}

fn invalid_accept_state_keeps_binding_unbound() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var listener = try Socket.create();
    defer listener.close();
    try listener.bind_any_ephemeral();
    try listener.listen(4);
    var state: windows.AcceptState = .{};
    try std.testing.expectError(
        error.InvalidArgument,
        backend_a.stream_submit_accept(&listener, &state, 0x111),
    );
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try expect_unbound_and_rebindable(&listener, &backend_b);
}

fn extension_lookup_failure_keeps_binding_unbound() !void {
    var backend_a = try windows.IocpBackend.init_with_config(gpa, .{
        .test_fail_extension_bits = windows.test_extension_connect_bit,
    });
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();

    var socket = try Socket.create();
    defer socket.close();
    var address: [16]u8 align(8) = @splat(0);
    try std.testing.expectError(
        error.NotSupported,
        backend_a.stream_submit_connect(&socket, @ptrCast(&address), @intCast(address.len), 0x121),
    );
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try std.testing.expect(!socket.bound_once);
    try expect_unbound_and_rebindable(&socket, &backend_b);

    var listener = try Socket.create();
    defer listener.close();
    try listener.bind_any_ephemeral();
    try listener.listen(4);
    var state: windows.AcceptState = .{};
    state.accepted = try Socket.create();
    defer state.accepted.close();
    backend_a.config.test_fail_extension_bits = windows.test_extension_accept_bit;
    try std.testing.expectError(
        error.NotSupported,
        backend_a.stream_submit_accept(&listener, &state, 0x122),
    );
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try expect_unbound_and_rebindable(&listener, &backend_b);
}

const AcceptCancelProbe = struct {
    listener: *Listener = undefined,
    calls: usize = 0,
    close_calls: usize = 0,
    result: ?tempus.Result = null,
    accepted_valid_in_callback: bool = true,
    listener_socket_valid_at_close: bool = true,
    order: [4]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *AcceptCancelProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_accept(req: *AcceptRequest) void {
        const self: *AcceptCancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.accepted_valid_in_callback = req.accepted.is_valid();
        self.record('A');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *AcceptCancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.listener_socket_valid_at_close = self.listener.socket.is_valid();
        self.record('C');
    }
};

fn canceled_accept_retains_slot_and_closes_socket() !void {
    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);

    var listener: Listener = undefined;
    var probe: AcceptCancelProbe = .{ .listener = &listener };
    try listener.init_in_place(&loop, io, .{}, AcceptCancelProbe.on_close, &probe);
    try listener.listen(Endpoint.loopback(0), 8);
    var req: AcceptRequest = undefined;
    req.init_in_place(AcceptCancelProbe.on_accept, &probe);
    try listener.accept(&req);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());

    var slot_index: ?usize = null;
    for (loop.stream_ops.slots, 0..) |slot, index| {
        if (slot.state == .active) {
            slot_index = index;
            break;
        }
    }
    const index = slot_index orelse return error.ExpectedActiveAcceptSlot;
    const slot = &loop.stream_ops.slots[index];
    try std.testing.expect(slot.accept_state.accepted.is_valid());
    const accepted_raw = slot.accept_state.accepted.raw();
    try std.testing.expect(accepted_raw != 0 and accepted_raw != windows.Socket.invalid_raw);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try probe.listener.cancel(&req.request),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try std.testing.expect(slot.state == .cancel_pending);
    try std.testing.expect(slot.accept_state.accepted.is_valid());
    try std.testing.expectEqual(accepted_raw, slot.accept_state.accepted.raw());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try probe.listener.close();
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try pump(&loop, 256);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("AC", probe.order[0..probe.order_len]);
    try std.testing.expect(!probe.accepted_valid_in_callback);
    try std.testing.expect(!probe.listener_socket_valid_at_close);
    const result = probe.result orelse return error.ExpectedAcceptResult;
    const failure = switch (result) {
        .failure => |value| value,
        .progress => return error.ExpectedCanceledAccept,
    };
    try std.testing.expectEqual(tempus.Error.Canceled, failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
    try std.testing.expectEqual(@as(u32, 995), failure.os.value);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    var stale = windows.BoundSocket.init(windows.Socket.from_raw(accepted_raw));
    try std.testing.expectError(error.Os, stale.close());
    try std.testing.expect(!loop.alive());
}

const ConnectCloseProbe = struct {
    client: *Stream = undefined,
    calls: usize = 0,
    close_calls: usize = 0,
    result: ?tempus.Result = null,
    socket_valid_at_close: bool = true,
    order: [4]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *ConnectCloseProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_connect(req: *ConnectRequest) void {
        const self: *ConnectCloseProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.record('E');
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *ConnectCloseProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.socket_valid_at_close = self.client.core.transport.socket.is_valid();
        self.record('C');
    }

    fn on_listener_close(_: *tempus.Handle) void {}
};

fn connect_close_waits_for_packet_and_invalidates_socket() !void {
    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);

    var listener: Listener = undefined;
    try listener.init_in_place(&loop, io, .{}, ConnectCloseProbe.on_listener_close, null);
    try listener.listen(Endpoint.loopback(0), 8);
    const endpoint = try listener.local_endpoint();

    var client: Stream = undefined;
    var probe: ConnectCloseProbe = .{ .client = &client };
    try client.init_in_place(&loop, io, .{}, ConnectCloseProbe.on_close, &probe);
    try client.start(false);
    var req: ConnectRequest = undefined;
    req.init_in_place(ConnectCloseProbe.on_connect, &probe);
    try client.connect(&req, endpoint);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.stream_ops.active_count());

    try client.close();
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try pump(&loop, 256);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("EC", probe.order[0..probe.order_len]);
    try std.testing.expect(!probe.socket_valid_at_close);
    const result = probe.result orelse return error.ExpectedConnectResult;
    switch (result) {
        .progress => try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count()),
        .failure => |failure| {
            try std.testing.expect(
                failure.kind == error.Canceled or failure.kind == error.Os or
                    failure.kind == error.ConnectionRefused,
            );
        },
    }
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u32, 0), loop.stream_ops.active_count());

    try listener.close();
    try pump(&loop, 64);
    try std.testing.expect(!loop.alive());
}

fn synchronous_accept_ex_error_uses_wsa_last_error() !void {
    const listener = windows.Socket.from_raw(1);
    const accepted = windows.Socket.from_raw(2);
    var buffer: [128]u8 align(8) = @splat(0);
    var overlapped: windows.Overlapped = .{};
    try std.testing.expectError(
        error.ConnectionRefused,
        platform.windows.net.socket_accept(
            &AcceptExFake.fail,
            listener,
            accepted,
            @ptrCast(&buffer),
            &overlapped,
        ),
    );
    try platform.windows.net.socket_accept(
        &AcceptExFake.pending,
        listener,
        accepted,
        @ptrCast(&buffer),
        &overlapped,
    );
}

fn finish_canceled_slot(backend: *windows.IocpBackend, token: u64) !void {
    var attempts: usize = 0;
    while (attempts < 256) : (attempts += 1) {
        const events = try backend.poll(1_000_000);
        for (events) |event| {
            if (event.token != token) continue;
            try std.testing.expect(event.get_flags().canceled);
            try backend.finish_token(token);
            return;
        }
    }
    return error.ExpectedCanceledCompletion;
}

fn slot_rejection_keeps_stream_wrappers_unbound() !void {
    var backend_a = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 1 });
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();

    var filler_listener = try Socket.create();
    defer filler_listener.close();
    try filler_listener.bind_any_ephemeral();
    try filler_listener.listen(4);
    var filler_state: windows.AcceptState = .{};
    filler_state.accepted = try Socket.create();
    defer filler_state.accepted.close();
    try backend_a.stream_submit_accept(&filler_listener, &filler_state, 0x201);
    try std.testing.expectEqual(@as(u32, 1), backend_a.active_count());

    var target_listener = try Socket.create();
    defer target_listener.close();
    try target_listener.bind_any_ephemeral();
    try target_listener.listen(4);
    var target_state: windows.AcceptState = .{};
    target_state.accepted = try Socket.create();
    defer target_state.accepted.close();

    try std.testing.expectError(
        error.AlreadyExists,
        backend_a.stream_submit_accept(&target_listener, &target_state, 0x201),
    );
    try std.testing.expect(!target_listener.bound.binding.bound);
    try std.testing.expectError(
        error.QueueFull,
        backend_a.stream_submit_accept(&target_listener, &target_state, 0x202),
    );
    try expect_unbound_and_rebindable(&target_listener, &backend_b);

    var target_socket = try Socket.create();
    defer target_socket.close();
    var address: [16]u8 align(8) = @splat(0);
    try std.testing.expectError(
        error.AlreadyExists,
        backend_a.stream_submit_connect(
            &target_socket,
            @ptrCast(&address),
            @intCast(address.len),
            0x201,
        ),
    );
    try std.testing.expectError(
        error.QueueFull,
        backend_a.stream_submit_connect(
            &target_socket,
            @ptrCast(&address),
            @intCast(address.len),
            0x202,
        ),
    );
    try std.testing.expect(!target_socket.bound_once);
    try expect_unbound_and_rebindable(&target_socket, &backend_b);

    try backend_a.cancel_token(0x201);
    try finish_canceled_slot(&backend_a, 0x201);
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
}

fn large_backlog_rejects_with_invalid_argument() !void {
    const too_large: u32 = @as(u32, @intCast(std.math.maxInt(i32))) + 1;
    var listener = try Socket.create();
    defer listener.close();
    try listener.bind_any_ephemeral();
    try std.testing.expectError(error.InvalidArgument, listener.listen(too_large));
    try listener.listen(4);
}

test "Platform IOCP stream: invalid connect length leaves wrapper unbound and rebindable" {
    if (comptime is_windows_target) try invalid_connect_length_keeps_binding_unbound();
}

test "Platform IOCP stream: invalid accept state leaves wrapper unbound and rebindable" {
    if (comptime is_windows_target) try invalid_accept_state_keeps_binding_unbound();
}

test "Platform IOCP stream: injected extension failure leaves wrapper unbound" {
    if (comptime is_windows_target) try extension_lookup_failure_keeps_binding_unbound();
}

test "Platform IOCP stream: canceled accept retains slot, closes socket, orders close" {
    if (comptime is_windows_target) try canceled_accept_retains_slot_and_closes_socket();
}

test "Platform IOCP stream: close during connect waits for packet and invalidates socket" {
    if (comptime is_windows_target) try connect_close_waits_for_packet_and_invalidates_socket();
}

test "Platform IOCP stream: synchronous AcceptEx failure reads WSAGetLastError" {
    if (comptime is_windows_target) try synchronous_accept_ex_error_uses_wsa_last_error();
}

test "Platform IOCP stream: pre-bind capacity and token rejection keep wrappers unbound" {
    if (comptime is_windows_target) try slot_rejection_keeps_stream_wrappers_unbound();
}

test "Platform IOCP stream: large backlog rejects with InvalidArgument" {
    if (comptime is_windows_target) try large_backlog_rejects_with_invalid_argument();
}
