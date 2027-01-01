const std = @import("std");
const tempus = @import("tempus");

const io = std.testing.io;
const gpa = std.testing.allocator;
const Endpoint = tempus.TcpEndpoint;

/// Connected loopback TCP session fixture shared by native parity and stress tests.
pub fn Session(comptime Loop: type) type {
    const Stream = tempus.tcp.StreamType(Loop);
    const Listener = tempus.tcp.ListenerType(Loop);

    return struct {
        const Self = @This();

        pub const StreamType = Stream;
        pub const ListenerType = Listener;
        pub const order_capacity = 32;

        loop: *Loop,
        listener: Listener = .{},
        client: Stream = .{},
        server: Stream = .{},
        accept_req: tempus.TcpAcceptRequest = .{},
        connect_req: tempus.TcpConnectRequest = .{},
        /// Deterministic connect-error override; defaults to the bound listener endpoint.
        connect_endpoint: ?Endpoint = null,
        listener_initialized: bool = false,
        listener_registered: bool = false,
        client_initialized: bool = false,
        client_registered: bool = false,
        server_initialized: bool = false,
        server_registered: bool = false,
        connect_done: bool = false,
        accept_done: bool = false,
        server_ready: bool = false,
        connect_error: ?tempus.Error = null,
        accept_error: ?tempus.Error = null,
        client_close_calls: usize = 0,
        server_close_calls: usize = 0,
        listener_close_calls: usize = 0,
        client_socket_valid_at_close: bool = true,
        server_socket_valid_at_close: bool = true,
        listener_socket_valid_at_close: bool = true,
        client_close_requested: bool = false,
        server_close_requested: bool = false,
        listener_close_requested: bool = false,
        order: [order_capacity]u8 = @splat(0),
        order_len: usize = 0,

        pub fn record(self: *Self, code: u8) void {
            std.debug.assert(self.order_len < self.order.len);
            self.order[self.order_len] = code;
            self.order_len += 1;
        }

        pub fn order_index(self: *const Self, code: u8) ?usize {
            for (self.order[0..self.order_len], 0..) |item, index| {
                if (item == code) return index;
            }
            return null;
        }

        /// True when every recorded request callback precedes every close callback.
        pub fn requests_before_closes(self: *const Self) bool {
            var seen_close = false;
            for (self.order[0..self.order_len]) |code| {
                const is_close = code == 'C' or code == 'S' or code == 'L';
                if (is_close) {
                    seen_close = true;
                    continue;
                }
                if (seen_close) return false;
            }
            return true;
        }

        pub fn connected_or_failed(self: *Self) bool {
            return self.connect_error != null or self.accept_error != null or
                (self.connect_done and self.accept_done and self.server_ready);
        }

        pub fn all_closes_done(self: *const Self) bool {
            return self.client_close_calls == 1 and self.server_close_calls == 1 and
                self.listener_close_calls == 1;
        }

        pub fn setup(self: *Self, client_config: tempus.TcpConfig) !void {
            errdefer self.cleanup();
            try self.listener.init_in_place(self.loop, io, .{}, Self.on_close, self);
            self.listener_initialized = true;
            try self.listener.listen(Endpoint.loopback(0), 8);
            self.listener_registered = true;
            const bound = try self.listener.local_endpoint();
            try self.client.init_in_place(self.loop, io, client_config, Self.on_close, self);
            self.client_initialized = true;
            try self.client.start(false);
            self.client_registered = true;
            self.accept_req.init_in_place(Self.on_accept, self);
            self.connect_req.init_in_place(Self.on_connect, self);
            try self.listener.accept(&self.accept_req);
            try self.client.connect(&self.connect_req, self.connect_endpoint orelse bound);
        }

        pub fn take_errors(self: *const Self) ?tempus.Error {
            if (self.connect_error) |err| return err;
            return self.accept_error;
        }

        pub fn close_client(self: *Self) !void {
            if (self.client_close_requested) return error.AlreadyClosing;
            self.client_close_requested = true;
            try self.client.close();
        }

        pub fn close_server(self: *Self) !void {
            if (self.server_close_requested) return error.AlreadyClosing;
            self.server_close_requested = true;
            try self.server.close();
        }

        pub fn close_listener(self: *Self) !void {
            if (self.listener_close_requested) return error.AlreadyClosing;
            self.listener_close_requested = true;
            try self.listener.close();
        }

        fn close_stream_if_open(
            stream: *Stream,
            initialized: bool,
            registered: bool,
            requested: *bool,
        ) void {
            if (!initialized or requested.*) return;
            if (stream.core.handle.slot.is_valid()) {
                requested.* = true;
                // Best-effort teardown; the original assertion or loop.deinit reports failures.
                stream.close() catch {};
                return;
            }
            if (!registered and stream.core.transport.socket.is_valid()) {
                requested.* = true;
                stream.core.transport.close(&stream.core);
            }
        }

        fn close_listener_handle(self: *Self) void {
            if (!self.listener_initialized or self.listener_close_requested) return;
            if (self.listener.handle.slot.is_valid()) {
                self.listener_close_requested = true;
                if (self.listener_registered) {
                    // Best-effort teardown; the original assertion or loop.deinit reports failures.
                    self.listener.close() catch {};
                } else {
                    // Best-effort teardown; the original assertion or loop.deinit reports failures.
                    self.loop.close_handle(&self.listener.handle) catch {};
                }
                return;
            }
            if (self.listener.socket.is_valid()) {
                self.listener_close_requested = true;
                self.listener.socket.close();
            }
        }

        /// Requests close for every still-open handle; idempotent for teardown.
        pub fn close_remaining(self: *Self) void {
            close_stream_if_open(
                &self.client,
                self.client_initialized,
                self.client_registered,
                &self.client_close_requested,
            );
            close_stream_if_open(
                &self.server,
                self.server_initialized,
                self.server_registered,
                &self.server_close_requested,
            );
            self.close_listener_handle();
        }

        /// Bounded teardown used from defer paths on failures.
        pub fn cleanup(self: *Self) void {
            self.close_remaining();
            var attempts: usize = 0;
            while (self.loop.alive() and attempts < 64) : (attempts += 1) {
                // Best-effort teardown; the original failure and loop.deinit remain authoritative.
                self.loop.run_now(io) catch break;
                self.close_remaining();
            }
        }

        fn on_accept(req: *tempus.TcpAcceptRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.accept_done = true;
            switch (req.result()) {
                .progress => {
                    var socket = req.take_socket() catch |err| {
                        self.accept_error = err;
                        return;
                    };
                    self.server.init_adopted_in_place(
                        self.loop,
                        io,
                        socket,
                        .{},
                        Self.on_close,
                        self,
                    ) catch |err| {
                        self.accept_error = err;
                        socket.close();
                        return;
                    };
                    self.server_initialized = true;
                    self.server.start(true) catch |err| {
                        self.accept_error = err;
                        if (!self.server.core.handle.slot.is_valid()) {
                            self.server.core.transport.close(&self.server.core);
                            self.server_initialized = false;
                        }
                        return;
                    };
                    self.server_registered = true;
                    self.server_ready = true;
                },
                .failure => |failure| self.accept_error = failure.kind,
            }
        }

        fn on_connect(req: *tempus.TcpConnectRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.connect_done = true;
            switch (req.result()) {
                .progress => {},
                .failure => |failure| self.connect_error = failure.kind,
            }
        }

        fn on_close(handle: *tempus.Handle) void {
            const self: *Self = @ptrCast(@alignCast(handle.userdata.?));
            if (@intFromPtr(handle) == @intFromPtr(&self.client.core.handle)) {
                self.client_close_calls += 1;
                self.client_socket_valid_at_close = self.client.core.transport.socket.is_valid();
                self.record('C');
                return;
            }
            if (@intFromPtr(handle) == @intFromPtr(&self.server.core.handle)) {
                self.server_close_calls += 1;
                self.server_socket_valid_at_close = self.server.core.transport.socket.is_valid();
                self.record('S');
                return;
            }
            std.debug.assert(@intFromPtr(handle) == @intFromPtr(&self.listener.handle));
            self.listener_close_calls += 1;
            self.listener_socket_valid_at_close = self.listener.socket.is_valid();
            self.record('L');
        }
    };
}
