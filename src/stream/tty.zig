//! Terminal and console streams with platform capability checks and controls.
//!
//! POSIX terminal descriptors reuse the pipe/Unix-socket readiness transport
//! through the generic stream core for read, write, cancellation, and close
//! drain. Windows console handles expose capability and mode/window controls but
//! reject async stream operations explicitly with NotSupported because console
//! handles do not provide overlapped I/O. Non-terminal descriptors are rejected
//! rather than silently emulated.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const platform_pipe = @import("../platform/pipe.zig");
const platform_tty = @import("../platform/tty.zig");
const pipe_mod = @import("pipe.zig");
const stream_mod = @import("stream.zig");

pub const Config = stream_mod.Config;
pub const State = stream_mod.State;
pub const Handle = platform_pipe.Handle;
pub const Mode = platform_tty.Mode;
pub const WindowSize = platform_tty.WindowSize;
pub const Capabilities = platform_tty.Capabilities;
pub const Pty = platform_tty.Pty;
pub const open_pty = platform_tty.open_pty;

/// Builds a TTY stream over a platform terminal module; production uses
/// `platform_tty`, while tests can substitute console operations.
pub fn stream_type_with(comptime Loop: type, comptime PlatformTty: type) type {
    const Transport = pipe_mod.TransportType(Loop);
    const Core = stream_mod.StreamType(Loop, Transport);
    return struct {
        const Self = @This();

        core: Core = .{},
        capabilities_value: Capabilities = .{},

        pub const ReadRequest = Core.ReadRequest;
        pub const WriteRequest = Core.WriteRequest;
        pub const ShutdownRequest = Core.ShutdownRequest;
        pub const ReadCallback = Core.ReadCallback;
        pub const WriteCallback = Core.WriteCallback;
        pub const ShutdownCallback = Core.ShutdownCallback;

        /// Initializes a caller-owned TTY stream; the terminal is adopted later.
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

        /// Initializes a stream that owns an adopted terminal handle; non-terminal
        /// descriptors report NotSupported and close releases the handle once.
        pub fn init_adopted_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            tty: Handle,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            if (!tty.is_valid()) return error.InvalidArgument;
            const caps = try PlatformTty.capabilities(tty);
            if (!caps.terminal) return error.NotSupported;
            try PlatformTty.configure(tty);
            self.* = .{ .capabilities_value = caps };
            try self.core.init_in_place(
                loop,
                io,
                .{ .handle = tty, .connected = true },
                config,
                close_callback,
                userdata,
            );
        }

        /// Transfers ownership of a configured terminal handle to an initialized stream.
        pub fn adopt(self: *Self, tty: Handle) errors.Error!void {
            if (self.core.state() != .open) return error.Closing;
            if (!tty.is_valid()) return error.InvalidArgument;
            if (self.core.transport.handle.is_valid() or self.core.transport.connected) return error.Busy;
            const caps = try PlatformTty.capabilities(tty);
            if (!caps.terminal) return error.NotSupported;
            try PlatformTty.configure(tty);
            self.core.transport.handle = tty;
            self.core.transport.connected = true;
            self.capabilities_value = caps;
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

        /// Terminal capability snapshot captured at adoption.
        pub fn capabilities(self: *const Self) Capabilities {
            return self.capabilities_value;
        }

        /// Loop-thread read admission; unsupported async consoles report NotSupported.
        pub fn read(self: *Self, req: *ReadRequest, buffer: []u8) errors.Error!void {
            if (!self.capabilities_value.async_stream) return error.NotSupported;
            return self.core.read(req, buffer);
        }

        /// Loop-thread write admission; unsupported async consoles report NotSupported.
        pub fn write(self: *Self, req: *WriteRequest, buffer: []const u8) errors.Error!void {
            if (!self.capabilities_value.async_stream) return error.NotSupported;
            return self.core.write(req, buffer);
        }

        /// TTY half-close is unsupported; request storage is never consumed.
        pub fn shutdown(self: *Self, req: *ShutdownRequest) errors.Error!void {
            _ = req;
            if (self.core.state() != .open) return error.Closing;
            return error.NotSupported;
        }

        /// Loop-thread cancellation of queued or active stream requests.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            return self.core.cancel(req);
        }

        /// Loop-thread asynchronous close draining pending work before the callback.
        pub fn close(self: *Self) errors.Error!void {
            return self.core.close();
        }

        /// Loop-thread terminal mode query; non-terminals report NotSupported.
        pub fn mode(self: *Self) errors.Error!Mode {
            const tty = try self.require_handle();
            return PlatformTty.query_mode(tty);
        }

        /// Loop-thread terminal mode update; non-terminals report NotSupported.
        pub fn set_mode(self: *Self, value: Mode) errors.Error!void {
            const tty = try self.require_handle();
            return PlatformTty.set_mode(tty, value);
        }

        /// Loop-thread terminal window-size query where capability-gated.
        pub fn window_size(self: *Self) errors.Error!WindowSize {
            const tty = try self.require_handle();
            return PlatformTty.query_window_size(tty);
        }

        /// Loop-thread terminal window-size update where capability-gated.
        pub fn set_window_size(self: *Self, size: WindowSize) errors.Error!void {
            const tty = try self.require_handle();
            return PlatformTty.set_window_size(tty, size);
        }

        fn require_handle(self: *Self) errors.Error!Handle {
            if (!self.core.transport.handle.is_valid()) return error.InvalidArgument;
            return self.core.transport.handle;
        }

        comptime {
            std.debug.assert(@offsetOf(Self, "core") == 0);
            std.debug.assert(@offsetOf(Core, "handle") == 0);
        }
    };
}

pub fn StreamType(comptime Loop: type) type {
    return stream_type_with(Loop, platform_tty);
}
