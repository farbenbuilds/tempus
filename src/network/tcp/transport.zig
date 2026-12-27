//! TCP transport hooks over the generic stream core and loop socket driver.

const std = @import("std");
const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const stream_mod = @import("../../stream/stream.zig");
const admit = @import("../../stream/admission.zig");
const tcp_requests = @import("requests.zig");
const ConnectRequest = tcp_requests.ConnectRequest;

/// TCP stream transport hooks; called only by the stream core on the loop thread.
pub fn TransportType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        pub const Stream = stream_mod.StreamType(Loop, Self);

        socket: socket_mod.Socket = .invalid,
        connected: bool = false,
        connect_in_flight: bool = false,
        read_token: u64 = 0,
        write_token: u64 = 0,

        pub fn start_read(self: *Self, stream: *Stream, req: *Stream.ReadRequest) errors.Error!void {
            if (!self.connected or !self.socket.is_valid()) return error.InvalidArgument;
            const token = try stream.loop.stream_ops.submit(
                Loop,
                stream.loop,
                .recv,
                &self.socket,
                &stream.handle,
                req.buffer,
                .{},
                null,
                req,
                complete_read,
            );
            self.read_token = token;
        }

        pub fn start_write(self: *Self, stream: *Stream, req: *Stream.WriteRequest) errors.Error!void {
            if (!self.connected or !self.socket.is_valid()) return error.InvalidArgument;
            const token = try stream.loop.stream_ops.submit(
                Loop,
                stream.loop,
                .send,
                &self.socket,
                &stream.handle,
                req.buffer,
                .{},
                null,
                req,
                complete_write,
            );
            self.write_token = token;
        }

        pub fn start_shutdown(self: *Self, stream: *Stream, req: *Stream.ShutdownRequest) errors.Error!void {
            if (!self.connected or !self.socket.is_valid()) {
                return stream.complete_shutdown(req, .{ .failure = .{ .kind = error.InvalidArgument } });
            }
            const failure = self.socket.shutdown_write() catch |err| {
                return stream.complete_shutdown(req, .{ .failure = .{ .kind = err } });
            };
            if (failure) |value| {
                return stream.complete_shutdown(req, .{ .failure = value });
            }
            return stream.complete_shutdown(req, .{ .progress = .{ .amount = 0 } });
        }

        pub fn cancel_read(
            self: *Self,
            stream: *Stream,
            _: *Stream.ReadRequest,
        ) errors.Error!stream_mod.CancelDisposition {
            if (self.read_token == 0) return .busy;
            const outcome = try stream.loop.stream_ops.cancel(Loop, stream.loop, self.read_token);
            return switch (outcome) {
                .accepted => .accepted,
                .busy => .busy,
            };
        }

        pub fn cancel_write(
            self: *Self,
            stream: *Stream,
            _: *Stream.WriteRequest,
        ) errors.Error!stream_mod.CancelDisposition {
            if (self.write_token == 0) return .busy;
            const outcome = try stream.loop.stream_ops.cancel(Loop, stream.loop, self.write_token);
            return switch (outcome) {
                .accepted => .accepted,
                .busy => .busy,
            };
        }

        pub fn cancel_shutdown(
            self: *Self,
            stream: *Stream,
            _: *Stream.ShutdownRequest,
        ) errors.Error!stream_mod.CancelDisposition {
            _ = self;
            _ = stream;
            return .busy;
        }

        pub fn close(self: *Self, _: *Stream) void {
            self.read_token = 0;
            self.write_token = 0;
            self.connected = false;
            self.connect_in_flight = false;
            self.socket.close();
        }

        fn complete_read(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = accepted_raw;
            _ = datagram;
            const req: *Stream.ReadRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const stream: *Stream = @fieldParentPtr("handle", h);
            stream.transport.read_token = 0;
            return stream.complete_read(req, result);
        }

        fn complete_write(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = accepted_raw;
            _ = datagram;
            const req: *Stream.WriteRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const stream: *Stream = @fieldParentPtr("handle", h);
            stream.transport.write_token = 0;
            return stream.complete_write(req, result);
        }
    };
}

fn complete_connect(
    comptime Loop: type,
    context: *anyopaque,
    result: errors.Result,
    accepted_raw: usize,
    datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
) errors.Error!void {
    _ = accepted_raw;
    _ = datagram;
    const Stream = TransportType(Loop).Stream;
    const req: *ConnectRequest = @ptrCast(@alignCast(context));
    const h = req.request.handle orelse return error.InvalidArgument;
    const stream: *Stream = @fieldParentPtr("handle", h);
    req.pending_token = 0;
    stream.transport.connect_in_flight = false;
    switch (result) {
        .progress => stream.transport.connected = true,
        .failure => {
            stream.transport.socket.close();
            stream.transport.socket = .invalid;
            stream.transport.connected = false;
        },
    }
    return stream.loop.post_completion_or_retain(stream.io, &req.request, result);
}

pub fn ConnectCompletion(comptime Loop: type) type {
    return struct {
        fn callback(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            return complete_connect(Loop, context, result, accepted_raw, datagram);
        }
    };
}

/// Loop-thread connect submission; the request owns its endpoint copy until callback.
pub fn connect(
    comptime Loop: type,
    stream: *TransportType(Loop).Stream,
    req: *ConnectRequest,
    endpoint: contract.Endpoint,
) errors.Error!void {
    const Stream = TransportType(Loop).Stream;
    const Admission = admit.Admission(Loop, Stream);
    if (stream.state() != .open) return error.Closing;
    if (stream.transport.connect_in_flight or stream.transport.connected or
        stream.transport.socket.is_valid()) return error.Busy;
    try req.validate_submission();
    socket_mod.prepare_connect_endpoint(&req.connect_address, endpoint);

    req.request.handle = &stream.handle;
    try stream.loop.submit_request(&req.request);
    const admission = Admission.advance(stream, &req.request, .activate, true) catch |err| {
        return err;
    };
    if (admission == .completion_owned) return;

    stream.transport.connect_in_flight = true;
    const sock = socket_mod.Socket.create() catch |err| {
        stream.transport.connect_in_flight = false;
        const owned = Admission.resolve_failure(stream, &req.request, err) catch |resolve_err| {
            return resolve_err;
        };
        if (owned) return;
        return err;
    };
    stream.transport.socket = sock;
    stream.transport.connected = false;
    const token = stream.loop.stream_ops.submit(
        Loop,
        stream.loop,
        .connect,
        &stream.transport.socket,
        &stream.handle,
        &.{},
        endpoint,
        &req.connect_address,
        req,
        ConnectCompletion(Loop).callback,
    ) catch |err| {
        stream.transport.socket.close();
        stream.transport.socket = .invalid;
        stream.transport.connect_in_flight = false;
        const owned = Admission.resolve_failure(stream, &req.request, err) catch |resolve_err| {
            return resolve_err;
        };
        if (owned) return;
        return err;
    };
    req.pending_token = token;
}

/// Loop-thread cancellation of a connect request; accepted cancels defer callback.
pub fn cancel_connect(
    comptime Loop: type,
    stream: *TransportType(Loop).Stream,
    req: *ConnectRequest,
) errors.Error!@import("../../core/request.zig").CancelOutcome {
    const stream_handle = &stream.handle;
    if (req.request.handle) |bound| {
        if (bound != stream_handle) return error.InvalidArgument;
    } else if (req.request.load_control_atomic().state != .idle) {
        return error.InvalidArgument;
    }
    if (req.callback == null or req.request.callback != ConnectRequest.dispatch_connect) {
        return error.InvalidArgument;
    }
    const state = req.request.load_control_atomic().state;
    switch (state) {
        .idle => return .not_submitted,
        .submitted, .queued => return stream.loop.cancel_request(stream.io, &req.request),
        .active => {
            if (req.pending_token == 0) return error.InvalidArgument;
            const outcome = try stream.loop.stream_ops.cancel(Loop, stream.loop, req.pending_token);
            return switch (outcome) {
                .accepted => .accepted,
                .busy => .busy,
            };
        },
        .completing, .callback => return .already_completed,
    }
}
