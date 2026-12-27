//! TCP streams, listeners, endpoints, and caller-owned requests.
//!
//! Streams reuse the generic stream core for one active read, bounded FIFO
//! writes, ordered shutdown, cancellation, and asynchronous close drain; this
//! module adds listen/accept, connect, socket adoption, and TCP transport hooks.

const std = @import("std");
const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const request = @import("../../core/request.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const stream_mod = @import("../../stream/stream.zig");
const tcp_listener = @import("listener.zig");
const tcp_requests = @import("requests.zig");
const tcp_transport = @import("transport.zig");

pub const Config = tcp_listener.Config;
pub const Endpoint = contract.Endpoint;
pub const Socket = socket_mod.Socket;
pub const AcceptRequest = tcp_requests.AcceptRequest;
pub const ConnectRequest = tcp_requests.ConnectRequest;
pub const ListenerType = tcp_listener.ListenerType;
pub const ListenerState = tcp_listener.State;

/// Comptime-specialized caller-owned TCP stream over one loop.
///
/// The caller keeps the stream at a stable address until its once-only close
/// callback; requests and borrowed buffers stay stable until their deferred
/// callbacks return. Stream methods are loop-thread-only.
pub fn StreamType(comptime Loop: type) type {
    const Transport = tcp_transport.TransportType(Loop);
    const Core = stream_mod.StreamType(Loop, Transport);
    return struct {
        const Self = @This();

        core: Core = .{},

        pub const ReadRequest = Core.ReadRequest;
        pub const WriteRequest = Core.WriteRequest;
        pub const ShutdownRequest = Core.ShutdownRequest;
        pub const ReadCallback = Core.ReadCallback;
        pub const WriteCallback = Core.WriteCallback;
        pub const ShutdownCallback = Core.ShutdownCallback;
        pub const State = Core.State;

        /// Initializes a caller-owned TCP stream; the socket is connected later.
        pub fn init_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            try config.validate();
            self.* = .{};
            try self.core.init_in_place(
                loop,
                io,
                .{},
                .{ .write_queue_max = config.write_queue_max },
                close_callback,
                userdata,
            );
        }

        /// Initializes a stream that takes ownership of an adopted socket; close
        /// releases the socket once after pending operations settle.
        pub fn init_adopted_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            socket: Socket,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            if (!socket.is_valid()) return error.InvalidArgument;
            try config.validate();
            try socket.configure();
            self.* = .{};
            try self.core.init_in_place(
                loop,
                io,
                .{ .socket = socket, .connected = true },
                .{ .write_queue_max = config.write_queue_max },
                close_callback,
                userdata,
            );
        }

        /// Transfers ownership of a configured socket to an initialized stream;
        /// busy while connected or connecting.
        pub fn adopt(self: *Self, socket: Socket) errors.Error!void {
            if (self.core.state() != .open) return error.Closing;
            if (!socket.is_valid()) return error.InvalidArgument;
            if (self.core.transport.socket.is_valid() or self.core.transport.connected or
                self.core.transport.connect_in_flight) return error.Busy;
            try socket.configure();
            self.core.transport.socket = socket;
            self.core.transport.connected = true;
        }

        /// Loop-thread registration and activation; adopted release runs before close.
        pub fn start(self: *Self, adopted: bool) errors.Error!void {
            return self.core.start(adopted);
        }

        pub fn state(self: *const Self) State {
            return self.core.state();
        }

        pub fn is_connected(self: *const Self) bool {
            return self.core.transport.connected;
        }

        pub fn pending_write_count(self: *const Self) u32 {
            return self.core.pending_write_count();
        }

        /// Loop-thread single active read admission; buffer stays borrowed until callback.
        pub fn read(self: *Self, req: *ReadRequest, buffer: []u8) errors.Error!void {
            return self.core.read(req, buffer);
        }

        /// Loop-thread bounded FIFO write admission; buffer stays borrowed until callback.
        pub fn write(self: *Self, req: *WriteRequest, buffer: []const u8) errors.Error!void {
            return self.core.write(req, buffer);
        }

        /// Loop-thread shutdown admission ordered after accepted writes.
        pub fn shutdown(self: *Self, req: *ShutdownRequest) errors.Error!void {
            return self.core.shutdown(req);
        }

        /// Loop-thread connect submission; request storage stays stable until callback.
        pub fn connect(self: *Self, req: *ConnectRequest, endpoint: Endpoint) errors.Error!void {
            return tcp_transport.connect(Loop, &self.core, req, endpoint);
        }

        /// Loop-thread cancellation of connect, read, write, or shutdown requests.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            if (req.callback == ConnectRequest.dispatch_connect) {
                const connect_req: *ConnectRequest = @fieldParentPtr("request", req);
                return tcp_transport.cancel_connect(Loop, &self.core, connect_req);
            }
            return self.core.cancel(req);
        }

        /// Loop-thread asynchronous close draining pending work before the callback.
        pub fn close(self: *Self) errors.Error!void {
            return self.core.close();
        }

        comptime {
            std.debug.assert(@offsetOf(Self, "core") == 0);
            std.debug.assert(@offsetOf(Core, "handle") == 0);
        }
    };
}
