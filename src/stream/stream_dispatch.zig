//! Loop-thread stream dispatch and close helpers extracted from the core.

const std = @import("std");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");

/// Closes the transport at most once across release and close completion.
pub fn close_transport_once(comptime Self: type, stream: *Self) void {
    if (stream.transport_closed) return;
    stream.transport_closed = true;
    stream.transport.close(stream);
}

pub fn dispatch_release(comptime Self: type, h: *handle.Handle) void {
    const stream: *Self = @fieldParentPtr("handle", h);
    close_transport_once(Self, stream);
}

pub fn dispatch_close(comptime Self: type, h: *handle.Handle) void {
    const stream: *Self = @fieldParentPtr("handle", h);
    std.debug.assert(stream.state_value == .closing);
    close_transport_once(Self, stream);
    stream.state_value = .closed;
    const callback = stream.close_callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(h);
}

pub fn dispatch_read_request(comptime Self: type, req: *request.Request) void {
    const rd: *Self.ReadRequest = @fieldParentPtr("request", req);
    const h = req.handle orelse {
        std.debug.assert(false);
        return;
    };
    const stream: *Self = @fieldParentPtr("handle", h);
    std.debug.assert(stream.read_active == rd);
    stream.read_active = null;
    stream.read_cancel_accepted = false;
    const callback = rd.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(rd);
}

pub fn dispatch_write_request(comptime Self: type, comptime Hooks: type, req: *request.Request) void {
    const wr: *Self.WriteRequest = @fieldParentPtr("request", req);
    const h = req.handle orelse {
        std.debug.assert(false);
        return;
    };
    const stream: *Self = @fieldParentPtr("handle", h);
    if (stream.write_active == wr) {
        stream.write_active = null;
        stream.write_cancel_accepted = false;
        std.debug.assert(wr.linked);
        Hooks.unlink_write(stream, wr);
    } else if (wr.linked) {
        Hooks.unlink_write(stream, wr);
    }
    wr.buffer = wr.submitted_buffer;
    const callback = wr.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(wr);
    Hooks.pump_writes(stream);
}

pub fn dispatch_shutdown_request(comptime Self: type, comptime Hooks: type, req: *request.Request) void {
    const sh: *Self.ShutdownRequest = @fieldParentPtr("request", req);
    const h = req.handle orelse {
        std.debug.assert(false);
        return;
    };
    const stream: *Self = @fieldParentPtr("handle", h);
    const was_started = sh.started;
    if (stream.shutdown_req == sh) {
        stream.shutdown_req = null;
        stream.shutdown_cancel_accepted = false;
    }
    if (was_started) stream.write_closed = true;
    const callback = sh.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(sh);
    Hooks.pump_writes(stream);
}
