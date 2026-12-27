//! Caller-owned TCP accept and connect request wrappers.
//!
//! Each wrapper starts with the loop request record so the completion queue can
//! recover it with @fieldParentPtr. Accepted sockets transfer ownership through
//! take_socket and close through the adopting stream or explicit close.

const std = @import("std");
const errors = @import("../../core/error.zig");
const request = @import("../../core/request.zig");
const socket_mod = @import("../../platform/socket.zig");

fn Base(
    comptime Self: type,
    comptime dispatch: request.Callback,
    comptime Callback: type,
) type {
    return struct {
        /// Initializes a caller-owned request; keep it stable until its callback.
        pub fn init(self: *Self, callback: Callback, userdata: ?*anyopaque) void {
            self.* = .{};
            self.request.init_in_place(dispatch, userdata);
            self.callback = callback;
            self.userdata = userdata;
            std.debug.assert(self.request.callback == dispatch);
        }

        pub fn validate(self: *const Self) errors.Error!void {
            if (self.callback == null) return error.InvalidArgument;
            if (self.request.load_control_atomic().state != .idle) return error.Busy;
            if (self.request.callback != dispatch) return error.InvalidArgument;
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

/// Caller-owned TCP connect request with embedded endpoint storage.
///
/// Keep the request at a stable address and the endpoint copy immutable until
/// its once-only loop-thread callback returns.
pub const ConnectRequest = struct {
    request: request.Request = .{},
    callback: ?ConnectCallback = null,
    userdata: ?*anyopaque = null,
    connect_address: socket_mod.ConnectAddressState = .{},
    pending_token: u64 = 0,

    pub const ConnectCallback = *const fn (*ConnectRequest) void;
    const Common = Base(@This(), dispatch_connect, ConnectCallback);
    pub const init_in_place = Common.init;
    pub const result = Common.result;
    pub const is_canceled = Common.is_canceled;

    pub fn validate_submission(self: *const ConnectRequest) errors.Error!void {
        try Common.validate(self);
        if (self.pending_token != 0) return error.Busy;
    }

    /// Loop-thread completion trampoline invoking the caller callback once.
    pub fn dispatch_connect(req: *request.Request) void {
        const typed: *ConnectRequest = @fieldParentPtr("request", req);
        const callback = typed.callback orelse {
            std.debug.assert(false);
            return;
        };
        callback(typed);
    }
};

/// Caller-owned TCP accept request that owns any accepted socket until taken.
pub const AcceptRequest = struct {
    request: request.Request = .{},
    callback: ?AcceptCallback = null,
    userdata: ?*anyopaque = null,
    accepted: socket_mod.Socket = .invalid,
    pending_token: u64 = 0,
    linked: bool = false,
    queue_prev: ?*AcceptRequest = null,
    queue_next: ?*AcceptRequest = null,

    pub const AcceptCallback = *const fn (*AcceptRequest) void;
    const Common = Base(@This(), dispatch_accept, AcceptCallback);
    pub const init_in_place = Common.init;
    pub const result = Common.result;
    pub const is_canceled = Common.is_canceled;

    pub fn validate_submission(self: *const AcceptRequest) errors.Error!void {
        try Common.validate(self);
        if (self.linked or self.queue_prev != null or self.queue_next != null) return error.Busy;
        if (self.pending_token != 0) return error.Busy;
        if (self.accepted.is_valid()) return error.Busy;
    }

    /// Transfers the accepted socket out of the request exactly once.
    pub fn take_socket(self: *AcceptRequest) errors.Error!socket_mod.Socket {
        if (!self.accepted.is_valid()) return error.InvalidArgument;
        const socket = self.accepted;
        self.accepted = .invalid;
        return socket;
    }

    pub fn close_socket(self: *AcceptRequest) void {
        self.accepted.close();
    }

    /// Loop-thread completion trampoline invoking the caller callback once.
    pub fn dispatch_accept(req: *request.Request) void {
        const typed: *AcceptRequest = @fieldParentPtr("request", req);
        const callback = typed.callback orelse {
            std.debug.assert(false);
            return;
        };
        callback(typed);
    }
};

comptime {
    std.debug.assert(@offsetOf(ConnectRequest, "request") == 0);
    std.debug.assert(@offsetOf(AcceptRequest, "request") == 0);
    std.debug.assert(@alignOf(ConnectRequest) == @alignOf(request.Request));
    std.debug.assert(@alignOf(AcceptRequest) == @alignOf(request.Request));
}
