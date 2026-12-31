const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const io = std.testing.io;
const platform = tempus.platform;

pub const NativeLoop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;

pub fn init_native_loop(
    loop: *NativeLoop,
    gpa: std.mem.Allocator,
    config: tempus.LoopConfig,
) !void {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    if (comptime platform.is_linux) {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
    } else if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, config);
    }
}

const Listener = if (NativeLoop == void) void else tempus.TcpListenerType(NativeLoop);
const TcpStream = if (NativeLoop == void) void else tempus.TcpStreamType(NativeLoop);

const TcpScenario = struct {
    loop: NativeLoop = undefined,
    listener: Listener = undefined,
    client: TcpStream = undefined,
    server: TcpStream = undefined,
    accept_req: tempus.TcpAcceptRequest = undefined,
    connect_req: tempus.TcpConnectRequest = undefined,
    server_read_req: TcpStream.ReadRequest = undefined,
    server_read2_req: TcpStream.ReadRequest = undefined,
    server_write_req: TcpStream.WriteRequest = undefined,
    client_write_req: TcpStream.WriteRequest = undefined,
    client_read_req: TcpStream.ReadRequest = undefined,
    client_shutdown_req: TcpStream.ShutdownRequest = undefined,
    client_buf: [8]u8 = @splat(0),
    server_buf: [8]u8 = @splat(0),
    server_buf2: [8]u8 = @splat(0),
    connect_error: ?tempus.Error = null,
    accept_error: ?tempus.Error = null,
    accept_done: bool = false,
    server_read_len: usize = 0,
    server_second_result: ?tempus.Result = null,
    server_write_ok: bool = false,
    client_write_ok: bool = false,
    client_read_result: ?tempus.Result = null,
    shutdown_calls: usize = 0,
    shutdown_error: ?tempus.Error = null,
    listener_close_calls: usize = 0,
    client_close_calls: usize = 0,
    server_close_calls: usize = 0,

    fn on_connect(req: *tempus.TcpConnectRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn on_accept(req: *tempus.TcpAcceptRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => {
                self.accept_done = true;
                var sock = req.take_socket() catch |err| {
                    self.accept_error = err;
                    return;
                };
                self.server.init_adopted_in_place(
                    &self.loop,
                    io,
                    sock,
                    .{},
                    TcpScenario.on_close,
                    self,
                ) catch |err| {
                    self.accept_error = err;
                    sock.close();
                    return;
                };
                self.server.start(true) catch |err| {
                    self.accept_error = err;
                    return;
                };
                self.server.read(&self.server_read_req, &self.server_buf) catch |err| {
                    self.accept_error = err;
                };
            },
            .failure => |failure| self.accept_error = failure.kind,
        }
    }

    fn on_server_read(req: *TcpStream.ReadRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        const index = self.server_read_len;
        self.server_read_len += 1;
        if (index == 0) {
            switch (req.result()) {
                .progress => {
                    self.server.write(&self.server_write_req, "pong") catch |err| {
                        self.accept_error = err;
                    };
                },
                .failure => |failure| self.accept_error = failure.kind,
            }
            self.server.read(&self.server_read2_req, &self.server_buf2) catch |err| {
                self.accept_error = err;
            };
            return;
        }
        self.server_second_result = req.result();
    }

    fn on_server_write(req: *TcpStream.WriteRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.server_write_ok = true,
            .failure => |failure| self.accept_error = failure.kind,
        }
    }

    fn on_client_write(req: *TcpStream.WriteRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        switch (req.result()) {
            .progress => self.client_write_ok = true,
            .failure => |failure| self.connect_error = failure.kind,
        }
    }

    fn on_client_read(req: *TcpStream.ReadRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        self.client_read_result = req.result();
    }

    fn on_shutdown(req: *TcpStream.ShutdownRequest) void {
        const self: *TcpScenario = @ptrCast(@alignCast(req.userdata.?));
        self.shutdown_calls += 1;
        switch (req.result()) {
            .progress => {},
            .failure => |failure| self.shutdown_error = failure.kind,
        }
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *TcpScenario = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.listener.handle)) {
            self.listener_close_calls += 1;
        } else if (@intFromPtr(h) == @intFromPtr(&self.client.core.handle)) {
            self.client_close_calls += 1;
        } else if (@intFromPtr(h) == @intFromPtr(&self.server.core.handle)) {
            self.server_close_calls += 1;
        }
    }

    fn session_ready(self: *TcpScenario) bool {
        return self.accept_error != null or self.connect_error != null or
            (self.accept_done and self.client.is_connected());
    }

    fn write_done(self: *TcpScenario) bool {
        return self.client_write_ok or self.connect_error != null or self.accept_error != null;
    }

    fn ping_pong_done(self: *TcpScenario) bool {
        return self.client_read_result != null or self.connect_error != null or
            self.accept_error != null;
    }

    fn shutdown_done(self: *TcpScenario) bool {
        return (self.shutdown_calls >= 1 and self.server_second_result != null) or
            self.accept_error != null or self.connect_error != null or self.shutdown_error != null;
    }

    fn close_done(self: *TcpScenario) bool {
        return self.listener_close_calls >= 1 and self.client_close_calls >= 1 and
            self.server_close_calls >= 1;
    }

    fn wait(self: *TcpScenario, comptime predicate: fn (*TcpScenario) bool) !void {
        return support.wait_for(
            NativeLoop,
            &self.loop,
            io,
            self,
            predicate,
            support.io_wait_timeout_ns,
        );
    }

    fn run_with_counting(self: *TcpScenario, counting: *support.CountingAllocator) !void {
        try init_native_loop(&self.loop, counting.allocator(), .{
            .handle_capacity_max = 16,
            .completion_capacity_max = 32,
            .stream_op_capacity_max = 32,
            .poll_event_batch_max = 64,
            .completion_batch_max = 16,
        });
        const after_init = counting.snapshot();
        errdefer self.loop.deinit(counting.allocator());

        try self.listener.init_in_place(&self.loop, io, .{}, TcpScenario.on_close, self);
        try self.listener.listen(tempus.TcpEndpoint.loopback(0), 8);
        const bound = try self.listener.local_endpoint();
        self.accept_req.init_in_place(TcpScenario.on_accept, self);
        self.server_read_req.init_in_place(TcpScenario.on_server_read, self);
        self.server_read2_req.init_in_place(TcpScenario.on_server_read, self);
        self.server_write_req.init_in_place(TcpScenario.on_server_write, self);
        self.client_write_req.init_in_place(TcpScenario.on_client_write, self);
        self.client_read_req.init_in_place(TcpScenario.on_client_read, self);
        self.client_shutdown_req.init_in_place(TcpScenario.on_shutdown, self);
        try self.listener.accept(&self.accept_req);

        try self.client.init_in_place(&self.loop, io, .{}, TcpScenario.on_close, self);
        try self.client.start(false);
        self.connect_req.init_in_place(TcpScenario.on_connect, self);
        try self.client.connect(&self.connect_req, bound);
        try self.wait(TcpScenario.session_ready);
        try std.testing.expect(self.connect_error == null);
        try std.testing.expect(self.accept_error == null);

        try self.client.write(&self.client_write_req, "ping");
        try self.wait(TcpScenario.write_done);
        try std.testing.expect(self.client_write_ok);
        try self.client.read(&self.client_read_req, &self.client_buf);
        try self.wait(TcpScenario.ping_pong_done);
        try std.testing.expect(self.server_write_ok);
        const read_result = self.client_read_result orelse return error.ExpectedClientRead;
        switch (read_result) {
            .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
            .failure => return error.ExpectedProgress,
        }
        try std.testing.expectEqualStrings("pong", self.client_buf[0..4]);

        try self.client.shutdown(&self.client_shutdown_req);
        try self.wait(TcpScenario.shutdown_done);
        try std.testing.expect(self.shutdown_error == null);
        const second = self.server_second_result orelse return error.ExpectedSecondRead;
        switch (second) {
            .failure => |failure| try std.testing.expect(failure.kind == error.EndOfStream),
            .progress => return error.ExpectedEndOfStream,
        }

        try self.client.close();
        try self.server.close();
        try self.listener.close();
        try self.wait(TcpScenario.close_done);
        try std.testing.expect(!self.loop.alive());
        try std.testing.expect(counting.is_zero_since(after_init));
        self.loop.deinit(counting.allocator());
        try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
    }
};

pub fn run_zero_alloc_tcp(counting: *support.CountingAllocator) !void {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    var scenario: TcpScenario = .{};
    try scenario.run_with_counting(counting);
}

const UdpSocket = if (NativeLoop == void) void else tempus.UdpSocketType(NativeLoop);

const UdpScenario = struct {
    loop: NativeLoop = undefined,
    server: UdpSocket = undefined,
    client: UdpSocket = undefined,
    send_req: tempus.UdpSendRequest = undefined,
    recv_req: tempus.UdpReceiveRequest = undefined,
    cancel_req: tempus.UdpReceiveRequest = undefined,
    recv_buf: [16]u8 = @splat(0),
    cancel_buf: [16]u8 = @splat(0),
    send_calls: usize = 0,
    recv_calls: usize = 0,
    cancel_calls: usize = 0,
    send_result: ?tempus.Result = null,
    recv_result: ?tempus.Result = null,
    cancel_result: ?tempus.Result = null,
    server_close_calls: usize = 0,
    client_close_calls: usize = 0,

    fn on_send(req: *tempus.UdpSendRequest) void {
        const self: *UdpScenario = @ptrCast(@alignCast(req.userdata.?));
        self.send_calls += 1;
        self.send_result = req.result();
    }

    fn on_recv(req: *tempus.UdpReceiveRequest) void {
        const self: *UdpScenario = @ptrCast(@alignCast(req.userdata.?));
        self.recv_calls += 1;
        self.recv_result = req.result();
    }

    fn on_cancel_recv(req: *tempus.UdpReceiveRequest) void {
        const self: *UdpScenario = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.cancel_result = req.result();
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *UdpScenario = @ptrCast(@alignCast(h.userdata.?));
        if (@intFromPtr(h) == @intFromPtr(&self.server.handle)) {
            self.server_close_calls += 1;
        } else if (@intFromPtr(h) == @intFromPtr(&self.client.handle)) {
            self.client_close_calls += 1;
        }
    }

    fn exchange_done(self: *UdpScenario) bool {
        return self.send_calls >= 1 and self.recv_calls >= 1;
    }

    fn cancel_done(self: *UdpScenario) bool {
        return self.cancel_calls >= 1;
    }

    fn close_done(self: *UdpScenario) bool {
        return self.server_close_calls >= 1 and self.client_close_calls >= 1;
    }

    fn wait(self: *UdpScenario, comptime predicate: fn (*UdpScenario) bool) !void {
        return support.wait_for(
            NativeLoop,
            &self.loop,
            io,
            self,
            predicate,
            support.io_wait_timeout_ns,
        );
    }

    fn run_with_counting(self: *UdpScenario, counting: *support.CountingAllocator) !void {
        try init_native_loop(&self.loop, counting.allocator(), .{
            .handle_capacity_max = 16,
            .completion_capacity_max = 32,
            .stream_op_capacity_max = 32,
            .poll_event_batch_max = 64,
            .completion_batch_max = 16,
        });
        const after_init = counting.snapshot();
        errdefer self.loop.deinit(counting.allocator());

        try self.server.init_in_place(&self.loop, io, .{}, UdpScenario.on_close, self);
        try self.client.init_in_place(&self.loop, io, .{}, UdpScenario.on_close, self);
        try self.server.bind(tempus.UdpEndpoint.loopback(0));
        try self.client.bind(tempus.UdpEndpoint.loopback(0));
        const server_ep = try self.server.local_endpoint();
        self.send_req.init_in_place(UdpScenario.on_send, self);
        self.recv_req.init_in_place(UdpScenario.on_recv, self);
        try self.server.receive(&self.recv_req, &self.recv_buf);
        try self.client.send(&self.send_req, "ping", server_ep);
        try self.wait(UdpScenario.exchange_done);
        const send_result = self.send_result orelse return error.ExpectedSend;
        switch (send_result) {
            .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
            .failure => return error.ExpectedProgress,
        }
        const recv_result = self.recv_result orelse return error.ExpectedReceive;
        switch (recv_result) {
            .progress => |progress| try std.testing.expectEqual(@as(u64, 4), progress.amount),
            .failure => return error.ExpectedProgress,
        }

        self.cancel_req.init_in_place(UdpScenario.on_cancel_recv, self);
        try self.server.receive(&self.cancel_req, &self.cancel_buf);
        try std.testing.expectEqual(
            tempus.RequestCancelOutcome.accepted,
            try self.server.cancel(&self.cancel_req.request),
        );
        try self.wait(UdpScenario.cancel_done);
        const cancel_result = self.cancel_result orelse return error.ExpectedCanceled;
        switch (cancel_result) {
            .failure => |failure| try std.testing.expect(failure.kind == error.Canceled),
            .progress => return error.ExpectedCanceled,
        }

        try self.server.close();
        try self.client.close();
        try self.wait(UdpScenario.close_done);
        try std.testing.expect(!self.loop.alive());
        try std.testing.expect(counting.is_zero_since(after_init));
        self.loop.deinit(counting.allocator());
        try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
    }
};

pub fn run_zero_alloc_udp(counting: *support.CountingAllocator) !void {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    var scenario: UdpScenario = .{};
    try scenario.run_with_counting(counting);
}
