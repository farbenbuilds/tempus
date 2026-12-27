//! Caller-owned UDP send and receive request wrappers.
//!
//! Each wrapper starts with the loop request record so completions can recover
//! it with @fieldParentPtr. Callers keep the request, borrowed buffer, endpoint
//! storage, and native datagram metadata stable until the once-only loop-thread
//! callback returns.

const std = @import("std");
const errors = @import("../../core/error.zig");
const request = @import("../../core/request.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");

fn RequestBase(
    comptime Self: type,
    comptime Dispatch: request.Callback,
    comptime Callback: type,
) type {
    return struct {
        /// Initializes a caller-owned UDP request; keep it stable until callback.
        pub fn init(self: *Self, callback: Callback, userdata: ?*anyopaque) void {
            self.* = .{};
            self.request.init_in_place(Dispatch, userdata);
            self.callback = callback;
            self.userdata = userdata;
            std.debug.assert(self.request.callback == Dispatch);
        }

        pub fn validate(self: *const Self) errors.Error!void {
            if (self.callback == null) return error.InvalidArgument;
            if (self.request.callback != Dispatch) return error.InvalidArgument;
            if (self.request.load_control_atomic().state != .idle) return error.Busy;
            if (self.pending_token != 0) return error.Busy;
        }

        pub fn result(self: *const Self) errors.Result {
            return self.request.result;
        }

        pub fn is_canceled(self: *const Self) bool {
            const ctrl = self.request.load_control_atomic();
            if (ctrl.cancel_outcome == .accepted) return true;
            return switch (ctrl.state) {
                .completing, .callback => switch (self.request.result) {
                    .failure => |failure| failure.kind == error.Canceled,
                    .progress => false,
                },
                else => false,
            };
        }
    };
}

/// Caller-owned UDP send request with stable native datagram metadata.
///
/// Keep the request, borrowed buffer, and native metadata stable until the
/// once-only loop-thread callback returns.
pub const SendRequest = struct {
    request: request.Request = .{},
    callback: ?SendCallback = null,
    userdata: ?*anyopaque = null,
    buffer: []const u8 = &.{},
    datagram: socket_mod.DatagramSendState = .{},
    pending_token: u64 = 0,

    pub const SendCallback = *const fn (*SendRequest) void;
    const Common = RequestBase(@This(), dispatch_send, SendCallback);
    pub const init_in_place = Common.init;
    pub const validate_submission = Common.validate;
    pub const result = Common.result;
    pub const is_canceled = Common.is_canceled;

    /// Loop-thread completion trampoline invoking the caller callback once.
    pub fn dispatch_send(req: *request.Request) void {
        const typed: *SendRequest = @fieldParentPtr("request", req);
        const callback = typed.callback orelse {
            std.debug.assert(false);
            return;
        };
        callback(typed);
    }
};

/// Caller-owned UDP receive request with stable native metadata and source storage.
///
/// Keep the request and borrowed buffer stable until the once-only callback;
/// source endpoint, message length, and truncation become visible there.
pub const ReceiveRequest = struct {
    request: request.Request = .{},
    callback: ?ReceiveCallback = null,
    userdata: ?*anyopaque = null,
    buffer: []u8 = &.{},
    datagram: socket_mod.DatagramRecvState = .{},
    pending_token: u64 = 0,
    source: contract.Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,

    pub const ReceiveCallback = *const fn (*ReceiveRequest) void;
    const Common = RequestBase(@This(), dispatch_receive, ReceiveCallback);
    pub const init_in_place = Common.init;
    pub const validate_submission = Common.validate;
    pub const result = Common.result;
    pub const is_canceled = Common.is_canceled;

    pub fn source_endpoint(self: *const ReceiveRequest) contract.Endpoint {
        return self.source;
    }

    pub fn datagram_len(self: *const ReceiveRequest) u64 {
        return self.message_len;
    }

    pub fn was_truncated(self: *const ReceiveRequest) bool {
        return self.truncated;
    }

    /// Loop-thread completion trampoline invoking the caller callback once.
    pub fn dispatch_receive(req: *request.Request) void {
        const typed: *ReceiveRequest = @fieldParentPtr("request", req);
        const callback = typed.callback orelse {
            std.debug.assert(false);
            return;
        };
        callback(typed);
    }
};

comptime {
    std.debug.assert(@offsetOf(SendRequest, "request") == 0);
    std.debug.assert(@offsetOf(ReceiveRequest, "request") == 0);
    std.debug.assert(@alignOf(SendRequest) == @alignOf(request.Request));
    std.debug.assert(@alignOf(ReceiveRequest) == @alignOf(request.Request));
}
