//! UDP datagram sockets over the loop socket driver.
//!
//! Datagram operations reuse the shared stream-driver slots, tokens, budgets,
//! and one-shot readiness waiter, with distinct sendmsg/recvmsg operation kinds.
//! Linux uses direct sendmsg/recvmsg SQEs where probed independently; otherwise
//! one-shot readiness is selected before acceptance with no replay. Native
//! msghdr/iovec or WSABUF/source and endpoint storage lives in the caller-owned
//! request until the single terminal callback.

const std = @import("std");
const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const request = @import("../../core/request.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const admission = @import("../../stream/admission.zig");
const udp_requests = @import("requests.zig");

pub const Config = struct {
    reuse_address: bool = false,
    broadcast: bool = false,

    pub fn validate(self: Config) errors.Error!void {
        _ = self;
    }
};

pub const Endpoint = contract.Endpoint;

/// SIMD endpoint, address, and DNS address comparison kernels.
pub const simd = @import("simd.zig");

pub const State = enum(u8) {
    initial = 0,
    bound = 1,
    closing = 2,
    closed = 3,
};

pub const SendRequest = udp_requests.SendRequest;
pub const ReceiveRequest = udp_requests.ReceiveRequest;

/// Comptime-specialized caller-owned UDP socket over one loop.
///
/// The caller keeps the socket at a stable address until its once-only close
/// callback returns. Socket methods are loop-thread-only; requests and borrowed
/// buffers stay stable until their deferred callbacks return. Close drains the
/// active receive and pending sends before closing the socket once.
pub fn SocketType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        const Admission = admission.Admission(Loop, Self);

        handle: handle.Handle = .{},
        loop: *Loop = undefined,
        io: std.Io = undefined,
        socket: socket_mod.Socket = .invalid,
        config: Config = .{},
        state_value: State = .initial,
        close_callback: ?handle.CloseCallback = null,
        receive_active: ?*ReceiveRequest = null,
        failure_value: ?errors.Failure = null,

        /// Initializes a caller-owned UDP socket; binding occurs in bind.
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
            self.handle.init_in_place(.stream, dispatch_close, userdata);
            try self.handle.set_prepare_close(prepare_close);
        }

        pub fn state(self: *const Self) State {
            return self.state_value;
        }

        /// Captured raw OS failure from the latest synchronous UDP setup, bind,
        /// or local-endpoint call. Validation rejections and successful calls
        /// leave it null; bind captures the failure before closing its socket.
        pub fn last_failure(self: *const Self) ?errors.Failure {
            return self.failure_value;
        }

        /// Creates, configures, and binds the IPv4 datagram socket, then
        /// registers and activates the caller-owned handle; the socket owns the
        /// descriptor until asynchronous close.
        pub fn bind(self: *Self, endpoint: Endpoint) errors.Error!void {
            self.failure_value = null;
            if (self.state_value != .initial) return error.Busy;
            if (self.socket.is_valid()) return error.Busy;
            var sync_failure: ?errors.Failure = null;
            var sock = socket_mod.Socket.create_datagram_failure(&sync_failure) catch |err| {
                self.failure_value = sync_failure;
                return err;
            };
            sock.configure_datagram_failure(
                self.config.reuse_address,
                self.config.broadcast,
                &sync_failure,
            ) catch |err| {
                self.failure_value = sync_failure;
                sock.close();
                return err;
            };
            sock.bind_endpoint_failure(endpoint, &sync_failure) catch |err| {
                self.failure_value = sync_failure;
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
            self.failure_value = null;
            if (self.state_value != .bound or !self.socket.is_valid()) return error.InvalidArgument;
            var sync_failure: ?errors.Failure = null;
            return self.socket.local_endpoint_failure(&sync_failure) catch |err| {
                self.failure_value = sync_failure;
                return err;
            };
        }

        fn require_bound(self: *Self) errors.Error!void {
            return switch (self.state_value) {
                .bound => if (self.socket.is_valid()) {} else error.InvalidArgument,
                .initial => error.InvalidArgument,
                .closing, .closed => error.Closing,
            };
        }

        /// Sends one datagram to the caller-supplied destination endpoint; the
        /// request and borrowed buffer stay stable until the deferred callback.
        pub fn send(self: *Self, req: *SendRequest, buffer: []const u8, endpoint: Endpoint) errors.Error!void {
            self.failure_value = null;
            try self.require_bound();
            try socket_mod.validate_datagram_endpoint(endpoint);
            try req.validate_submission();
            try socket_mod.validate_datagram_buffer_len(buffer.len);
            req.buffer = buffer;
            req.request.handle = &self.handle;
            try self.loop.submit_request(&req.request);
            const admitted = Admission.advance(self, &req.request, .activate, true) catch |err| {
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
                &req.datagram,
                req,
                complete_send,
            ) catch |err| {
                const owned = Admission.resolve_failure(self, &req.request, err) catch |resolve_err| {
                    return resolve_err;
                };
                if (owned) return;
                return err;
            };
            req.pending_token = token;
        }

        /// Starts the single active receive for this socket state; the caller's
        /// buffer stays borrowed until the deferred callback fills its metadata.
        pub fn receive(self: *Self, req: *ReceiveRequest, buffer: []u8) errors.Error!void {
            self.failure_value = null;
            try self.require_bound();
            try req.validate_submission();
            if (self.receive_active != null) return error.Busy;
            try socket_mod.validate_datagram_buffer_len(buffer.len);
            req.buffer = buffer;
            req.source = .{};
            req.message_len = 0;
            req.truncated = false;
            req.request.handle = &self.handle;
            try self.loop.submit_request(&req.request);
            const admitted = Admission.advance(self, &req.request, .activate, true) catch |err| {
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
                &req.datagram,
                req,
                complete_receive,
            ) catch |err| {
                self.receive_active = null;
                const owned = Admission.resolve_failure(self, &req.request, err) catch |resolve_err| {
                    return resolve_err;
                };
                if (owned) return;
                return err;
            };
            req.pending_token = token;
        }

        /// Loop-thread cancellation of a send or receive request; accepted
        /// cancels defer their once-only callback to the completion phase.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            self.failure_value = null;
            const ctrl = req.load_control_atomic();
            if (req.handle) |bound| {
                if (bound != &self.handle) return error.InvalidArgument;
            } else if (ctrl.state != .idle) {
                return error.InvalidArgument;
            }
            const callback = req.callback orelse return error.InvalidArgument;
            if (callback != SendRequest.dispatch_send and callback != ReceiveRequest.dispatch_receive) {
                return error.InvalidArgument;
            }
            switch (ctrl.state) {
                .idle => return .not_submitted,
                .submitted, .queued => return self.loop.cancel_request(self.io, req),
                .active => {
                    // Optimized builds may merge identical dispatch wrappers, so
                    // the active receive pointer identifies a receive request.
                    const recv_req: *ReceiveRequest = @fieldParentPtr("request", req);
                    const token = if (self.receive_active == recv_req)
                        recv_req.pending_token
                    else blk: {
                        const send_req: *SendRequest = @fieldParentPtr("request", req);
                        break :blk send_req.pending_token;
                    };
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

        /// Requests asynchronous close; active receive and sends drain before
        /// the socket closes once and the close callback runs.
        pub fn close(self: *Self) errors.Error!void {
            self.failure_value = null;
            if (self.state_value != .bound) return error.Closing;
            return self.loop.close_handle(&self.handle);
        }

        fn complete_send(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = accepted_raw;
            _ = datagram;
            const req: *SendRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const self: *Self = @fieldParentPtr("handle", h);
            req.pending_token = 0;
            return self.loop.post_completion_or_retain(self.io, &req.request, result);
        }

        fn complete_receive(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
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

        fn prepare_close(h: *handle.Handle) errors.Error!void {
            const self: *Self = @fieldParentPtr("handle", h);
            if (self.state_value != .bound) return error.Closing;
            self.state_value = .closing;
        }

        fn dispatch_close(h: *handle.Handle) void {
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
