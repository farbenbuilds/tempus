const std = @import("std");
const tempus = @import("tempus");

/// Shared deterministic transport state for stream-core fixtures.
pub const FakeStreamTransportState = struct {
    start_read_calls: usize = 0,
    start_write_calls: usize = 0,
    start_shutdown_calls: usize = 0,
    cancel_read_calls: usize = 0,
    cancel_write_calls: usize = 0,
    cancel_shutdown_calls: usize = 0,
    close_calls: usize = 0,

    read_fail: ?tempus.Error = null,
    write_fail: ?tempus.Error = null,
    shutdown_fail: ?tempus.Error = null,
    cancel_error: ?tempus.Error = null,
    cancel_read: tempus.stream.CancelDisposition = .busy,
    cancel_write: tempus.stream.CancelDisposition = .busy,
    cancel_shutdown: tempus.stream.CancelDisposition = .busy,
    cancel_defer_completion: bool = false,
    canceled_os_value: u32 = 125,

    read_buffers: [8][]const u8 = @splat(&.{}),
    read_buffer_count: usize = 0,
    write_buffers: [16][]const u8 = @splat(&.{}),
    write_buffer_count: usize = 0,

    pub fn canceled_result(self: *const @This()) tempus.Result {
        return .{ .failure = .{
            .kind = error.Canceled,
            .os = .{ .domain = .posix, .value = self.canceled_os_value },
        } };
    }
};

/// Deterministic transport seam with concrete stream and request types.
/// Tests drive completions explicitly through the stream under test; this fake
/// only records starts, injects failures/cancellations, and closes once.
pub fn Transport(comptime Loop: type) type {
    return struct {
        const Self = @This();
        pub const Stream = tempus.stream.StreamType(Loop, Self);

        state: *FakeStreamTransportState,

        pub fn start_read(self: *Self, _: *Stream, req: *Stream.ReadRequest) tempus.Error!void {
            self.state.start_read_calls += 1;
            if (self.state.read_buffer_count < self.state.read_buffers.len) {
                self.state.read_buffers[self.state.read_buffer_count] = req.buffer;
                self.state.read_buffer_count += 1;
            }
            if (self.state.read_fail) |err| return err;
        }

        pub fn start_write(self: *Self, _: *Stream, req: *Stream.WriteRequest) tempus.Error!void {
            self.state.start_write_calls += 1;
            if (self.state.write_buffer_count < self.state.write_buffers.len) {
                self.state.write_buffers[self.state.write_buffer_count] = req.buffer;
                self.state.write_buffer_count += 1;
            }
            if (self.state.write_fail) |err| return err;
        }

        pub fn start_shutdown(self: *Self, _: *Stream, _: *Stream.ShutdownRequest) tempus.Error!void {
            self.state.start_shutdown_calls += 1;
            if (self.state.shutdown_fail) |err| return err;
        }

        pub fn cancel_read(
            self: *Self,
            stream: *Stream,
            req: *Stream.ReadRequest,
        ) tempus.Error!tempus.stream.CancelDisposition {
            self.state.cancel_read_calls += 1;
            if (self.state.cancel_error) |err| return err;
            const disposition = self.state.cancel_read;
            if (disposition == .accepted and !self.state.cancel_defer_completion) {
                try stream.complete_read(req, self.state.canceled_result());
            }
            return disposition;
        }

        pub fn cancel_write(
            self: *Self,
            stream: *Stream,
            req: *Stream.WriteRequest,
        ) tempus.Error!tempus.stream.CancelDisposition {
            self.state.cancel_write_calls += 1;
            if (self.state.cancel_error) |err| return err;
            const disposition = self.state.cancel_write;
            if (disposition == .accepted and !self.state.cancel_defer_completion) {
                try stream.complete_write(req, self.state.canceled_result());
            }
            return disposition;
        }

        pub fn cancel_shutdown(
            self: *Self,
            stream: *Stream,
            req: *Stream.ShutdownRequest,
        ) tempus.Error!tempus.stream.CancelDisposition {
            self.state.cancel_shutdown_calls += 1;
            if (self.state.cancel_error) |err| return err;
            const disposition = self.state.cancel_shutdown;
            if (disposition == .accepted and !self.state.cancel_defer_completion) {
                try stream.complete_shutdown(req, self.state.canceled_result());
            }
            return disposition;
        }

        pub fn close(self: *Self, _: *Stream) void {
            self.state.close_calls += 1;
        }
    };
}
