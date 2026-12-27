//! UDP datagram sockets over the loop socket driver.
//!
//! Datagram operations reuse the shared stream-driver slots, tokens, budgets,
//! and one-shot readiness waiter, with distinct sendmsg/recvmsg operation kinds.
//! Linux uses direct sendmsg/recvmsg SQEs where probed independently; otherwise
//! one-shot readiness is selected before acceptance with no replay. Endpoint
//! storage and native msghdr/iovec metadata stay stable in the driver slot until
//! the single terminal callback.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const contract = @import("../platform/contract.zig");
const socket_mod = @import("../platform/socket.zig");
const admission = @import("../stream/admission.zig");
const udp_requests = @import("udp/requests.zig");

pub const Config = struct {
    reuse_address: bool = false,
    broadcast: bool = false,

    pub fn validate(self: Config) errors.Error!void {
        _ = self;
    }
};

pub const Endpoint = contract.Endpoint;

pub const State = enum(u8) {
    initial = 0,
    bound = 1,
    closing = 2,
    closed = 3,
};

pub const SendRequest = udp_requests.SendRequest;
pub const ReceiveRequest = udp_requests.ReceiveRequest;

pub fn SocketType(comptime Loop: type) type {
    return struct {
        const Self = @This();

        handle: handle.Handle = .{},
        loop: *Loop = undefined,
        io: std.Io = undefined,
        socket: socket_mod.Socket = .invalid,
        config: Config = .{},
        state_value: State = .initial,
        close_callback: ?handle.CloseCallback = null,
        receive_active: ?*ReceiveRequest = null,

        pub fn init_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            try config.validate();
            self.* = .{
                .loop = loop,
                .io = io,
                .config = config,
                .close_callback = close_callback,
            };
            self.handle.init_in_place(.stream, dispatchClose, userdata);
            try self.handle.set_prepare_close(prepareClose);
        }

        pub fn state(self: *const Self) State {
            return self.state_value;
        }

        /// Creates, configures, and binds the IPv4 datagram socket, then
        /// registers and activates the handle.
        pub fn bind(self: *Self, endpoint: Endpoint) errors.Error!void {
            if (self.state_value != .initial) return error.Busy;
            if (self.socket.is_valid()) return error.Busy;
            var sock = socket_mod.Socket.create_datagram() catch |err| return err;
            sock.configure_datagram(self.config.reuse_address, self.config.broadcast) catch |err| {
                sock.close();
                return err;
            };
            sock.bind_endpoint(endpoint) catch |err| {
                sock.close();
                return err;
            };
            self.loop.register_handle(&self.handle, false) catch |err| {
                sock.close();
                return err;
            };
            self.loop.handle_activate(&self.handle) catch |err| {
                sock.close();
                return err;
            };
            self.socket = sock;
            self.state_value = .bound;
        }

        pub fn local_endpoint(self: *Self) errors.Error!Endpoint {
            if (self.state_value != .bound or !self.socket.is_valid()) return error.InvalidArgument;
            return self.socket.local_endpoint();
        }

        fn requireBound(self: *Self) errors.Error!void {
            return switch (self.state_value) {
                .bound => if (self.socket.is_valid()) {} else error.InvalidArgument,
                .initial => error.InvalidArgument,
                .closing, .closed => error.Closing,
            };
        }

        /// Sends one datagram to the caller-supplied destination endpoint.
        pub fn send(self: *Self, req: *SendRequest, buffer: []const u8, endpoint: Endpoint) errors.Error!void {
            try self.requireBound();
            try socket_mod.validate_datagram_endpoint(endpoint);
            try req.validate_submission();
            req.buffer = buffer;
            req.request.handle = &self.handle;
            try self.loop.submit_request(&req.request);
            const admitted = admission.advance(Loop, self, &req.request, .activate, true) catch |err| {
                return err;
            };
            if (admitted == .completion_owned) return;
            const token = self.loop.stream_ops.submit(
                Loop,
                self.loop,
                .sendmsg,
                &self.socket,
                &self.handle,
                buffer,
                endpoint,
                req,
                completeSend,
            ) catch |err| {
                const owned = admission.resolve_failure(Loop, self, &req.request, err) catch |resolve_err| {
                    return resolve_err;
                };
                if (owned) return;
                return err;
            };
            req.pending_token = token;
        }

        /// Starts the single active receive for this socket state.
        pub fn receive(self: *Self, req: *ReceiveRequest, buffer: []u8) errors.Error!void {
            try self.requireBound();
            try req.validate_submission();
            if (self.receive_active != null) return error.Busy;
            req.buffer = buffer;
            req.source = .{};
            req.message_len = 0;
            req.truncated = false;
            req.request.handle = &self.handle;
            try self.loop.submit_request(&req.request);
            const admitted = admission.advance(Loop, self, &req.request, .activate, true) catch |err| {
                return err;
            };
            if (admitted == .completion_owned) return;
            self.receive_active = req;
            const token = self.loop.stream_ops.submit(
                Loop,
                self.loop,
                .recvmsg,
                &self.socket,
                &self.handle,
                buffer,
                .{},
                req,
                completeReceive,
            ) catch |err| {
                self.receive_active = null;
                const owned = admission.resolve_failure(Loop, self, &req.request, err) catch |resolve_err| {
                    return resolve_err;
                };
                if (owned) return;
                return err;
            };
            req.pending_token = token;
        }

        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            const ctrl = req.load_control_atomic();
            if (req.handle) |bound| {
                if (bound != &self.handle) return error.InvalidArgument;
            } else if (ctrl.state != .idle) {
                return error.InvalidArgument;
            }
            const callback = req.callback orelse return error.InvalidArgument;
            const is_send = callback == SendRequest.dispatch_send;
            const is_receive = callback == ReceiveRequest.dispatch_receive;
            if (!is_send and !is_receive) return error.InvalidArgument;
            switch (ctrl.state) {
                .idle => return .not_submitted,
                .submitted, .queued => return self.loop.cancel_request(self.io, req),
                .active => {
                    var token: u64 = 0;
                    if (is_receive) {
                        const recv: *ReceiveRequest = @fieldParentPtr("request", req);
                        if (self.receive_active != recv) return error.InvalidArgument;
                        token = recv.pending_token;
                    } else {
                        const send_req: *SendRequest = @fieldParentPtr("request", req);
                        token = send_req.pending_token;
                    }
                    if (token == 0) return error.InvalidArgument;
                    const outcome = try self.loop.stream_ops.cancel(Loop, self.loop, token);
                    return switch (outcome) {
                        .accepted => .accepted,
                        .busy => .busy,
                    };
                },
                .completing, .callback => return .already_completed,
            }
        }

        pub fn close(self: *Self) errors.Error!void {
            if (self.state_value != .bound) return error.Closing;
            return self.loop.close_handle(&self.handle);
        }

        fn completeSend(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = accepted_raw;
            _ = datagram;
            const req: *SendRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const self: *Self = @fieldParentPtr("handle", h);
            req.pending_token = 0;
            return self.loop.post_completion_or_retain(self.io, &req.request, result);
        }

        fn completeReceive(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = accepted_raw;
            const req: *ReceiveRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const self: *Self = @fieldParentPtr("handle", h);
            if (self.receive_active == req) self.receive_active = null;
            req.pending_token = 0;
            req.source = datagram.source;
            req.message_len = datagram.message_len;
            req.truncated = datagram.truncated;
            return self.loop.post_completion_or_retain(self.io, &req.request, result);
        }

        fn prepareClose(h: *handle.Handle) errors.Error!void {
            const self: *Self = @fieldParentPtr("handle", h);
            if (self.state_value != .bound) return error.Closing;
            self.state_value = .closing;
        }

        fn dispatchClose(h: *handle.Handle) void {
            const self: *Self = @fieldParentPtr("handle", h);
            std.debug.assert(self.state_value == .closing);
            self.socket.close();
            self.state_value = .closed;
            const callback = self.close_callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(h);
        }

        comptime {
            std.debug.assert(@offsetOf(Self, "handle") == 0);
        }
    };
}
