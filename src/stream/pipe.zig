//! Pipes and Unix socket streams over the generic stream core and loop driver.
//!
//! Stream reads, bounded FIFO writes, shutdown ordering, cancellation, and
//! asynchronous close drain reuse `stream.zig`. POSIX descriptors use one-shot
//! readiness with would-block rearm and no replay; Windows adopts only
//! overlapped handles and completes through IOCP. Anonymous pipe ends reject
//! half-close explicitly because shutdown cannot be emulated for one-direction
//! pipe descriptors.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const platform_pipe = @import("../platform/pipe.zig");
const stream_mod = @import("stream.zig");

pub const Config = stream_mod.Config;
pub const State = stream_mod.State;
pub const Handle = platform_pipe.Handle;
pub const Kind = platform_pipe.Kind;
pub const PipeEnds = platform_pipe.PipeEnds;
pub const UnixPair = platform_pipe.UnixPair;
pub const create_pipe = platform_pipe.create_pipe;
pub const create_unix_pair = platform_pipe.create_unix_pair;

/// Pipe and Unix-socket transport hooks; called only by the stream core on the loop thread.
pub fn TransportType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        pub const Stream = stream_mod.StreamType(Loop, Self);

        handle: Handle = .invalid,
        connected: bool = false,
        // Match Handle alignment so the core's handle stays first on 32-bit
        // targets where u64 is over-aligned relative to pointers.
        read_token: u64 align(@alignOf(Handle)) = 0,
        write_token: u64 align(@alignOf(Handle)) = 0,

        pub fn start_read(self: *Self, stream: *Stream, req: *Stream.ReadRequest) errors.Error!void {
            if (!self.connected or !self.handle.is_valid()) return error.InvalidArgument;
            if (!self.handle.kind.supports_async_stream()) return error.NotSupported;
            if (!self.handle.kind.readable()) return error.InvalidArgument;
            const token = try stream.loop.stream_ops.submit_pipe(
                Loop,
                stream.loop,
                .pipe_read,
                &self.handle,
                &stream.handle,
                req.buffer,
                req,
                complete_read,
            );
            self.read_token = token;
        }

        pub fn start_write(self: *Self, stream: *Stream, req: *Stream.WriteRequest) errors.Error!void {
            if (!self.connected or !self.handle.is_valid()) return error.InvalidArgument;
            if (!self.handle.kind.supports_async_stream()) return error.NotSupported;
            if (!self.handle.kind.writable()) return error.InvalidArgument;
            const token = try stream.loop.stream_ops.submit_pipe(
                Loop,
                stream.loop,
                .pipe_write,
                &self.handle,
                &stream.handle,
                req.buffer,
                req,
                complete_write,
            );
            self.write_token = token;
        }

        pub fn start_shutdown(
            self: *Self,
            stream: *Stream,
            req: *Stream.ShutdownRequest,
        ) errors.Error!void {
            if (!self.connected or !self.handle.is_valid()) {
                return stream.complete_shutdown(req, .{ .failure = .{ .kind = error.InvalidArgument } });
            }
            if (!self.handle.kind.supports_shutdown()) return error.NotSupported;
            const failure = self.handle.shutdown_write() catch |err| {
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
            _: *Stream,
            _: *Stream.ShutdownRequest,
        ) errors.Error!stream_mod.CancelDisposition {
            _ = self;
            return .busy;
        }

        pub fn close(self: *Self, _: *Stream) void {
            self.read_token = 0;
            self.write_token = 0;
            self.connected = false;
            self.handle.close();
        }

        fn complete_read(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../loop/stream_driver/types.zig").DatagramInfo,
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
            datagram: @import("../loop/stream_driver/types.zig").DatagramInfo,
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

/// Comptime-specialized caller-owned pipe or Unix-socket stream over one loop.
///
/// The caller keeps the stream at a stable address until its once-only close
/// callback; requests and borrowed buffers stay stable until their deferred
/// callbacks return. Stream methods are loop-thread-only.
pub fn StreamType(comptime Loop: type) type {
    const Transport = TransportType(Loop);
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

        /// Initializes an unconnected caller-owned pipe stream.
        pub fn init_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            self.* = .{};
            try self.core.init_in_place(loop, io, .{}, config, close_callback, userdata);
        }

        /// Initializes a stream that owns an adopted pipe or Unix-socket handle;
        /// close releases it once after pending operations settle.
        pub fn init_adopted_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            pipe: Handle,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            if (!pipe.is_valid()) return error.InvalidArgument;
            try pipe.configure();
            self.* = .{};
            try self.core.init_in_place(
                loop,
                io,
                .{ .handle = pipe, .connected = true },
                config,
                close_callback,
                userdata,
            );
        }

        /// Transfers ownership of a configured handle to an initialized stream.
        pub fn adopt(self: *Self, pipe: Handle) errors.Error!void {
            if (self.core.state() != .open) return error.Closing;
            if (!pipe.is_valid()) return error.InvalidArgument;
            if (self.core.transport.handle.is_valid() or self.core.transport.connected) return error.Busy;
            try pipe.configure();
            self.core.transport.handle = pipe;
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

        /// Loop-thread half-close admission on Unix sockets; pipes report NotSupported.
        pub fn shutdown(self: *Self, req: *ShutdownRequest) errors.Error!void {
            if (self.core.state() != .open) return error.Closing;
            if (!self.core.transport.connected or !self.core.transport.handle.is_valid()) {
                return error.InvalidArgument;
            }
            if (!self.core.transport.handle.kind.supports_shutdown()) return error.NotSupported;
            return self.core.shutdown(req);
        }

        /// Loop-thread cancellation of queued or active stream requests.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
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
