//! Caller-owned stream request types used by the generic stream core.
//!
//! Each request starts with the loop request record so completions can recover
//! the wrapper with @fieldParentPtr and callers keep one stable address until
//! their terminal callback returns. Completion callbacks run on the loop thread
//! exactly once; borrowed buffers stay unchanged until that callback, including
//! after cancellation and while close drains pending work.

const std = @import("std");
const errors = @import("../core/error.zig");
const request = @import("../core/request.zig");

/// Shared request lifecycle helpers over each wrapper's direct fields.
///
/// Wrappers keep the common fields inline so `request` stays at offset zero and
/// the public field layout remains unchanged; Zig has no field inheritance.
fn RequestBase(
    comptime Self: type,
    comptime Dispatch: request.Callback,
    comptime Callback: type,
) type {
    return struct {
        /// Initializes a caller-owned stream request; keep it stable until callback.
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
        }

        pub fn result(self: *const Self) errors.Result {
            return self.request.result;
        }

        /// Reports an accepted queued cancel or a terminal Canceled failure result.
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

/// Builds a caller-owned read request: one active read, buffer borrowed until callback.
pub fn ReadRequest(comptime dispatch: request.Callback) type {
    return struct {
        request: request.Request = .{},
        callback: ?ReadCallback = null,
        userdata: ?*anyopaque = null,
        buffer: []u8 = &.{},

        pub const ReadCallback = *const fn (*@This()) void;
        const Base = RequestBase(@This(), dispatch, ReadCallback);
        pub const init_in_place = Base.init;
        pub const validate_submission = Base.validate;
        pub const result = Base.result;
        pub const is_canceled = Base.is_canceled;
    };
}

/// Builds a caller-owned write request whose buffer stays borrowed through retries.
pub fn WriteRequest(comptime dispatch: request.Callback) type {
    return struct {
        request: request.Request = .{},
        callback: ?WriteCallback = null,
        userdata: ?*anyopaque = null,
        /// Current unsent suffix handed to start_write; restored to the
        /// original submitted buffer before the user callback.
        buffer: []const u8 = &.{},
        /// Original borrowed buffer retained across suffix resubmissions.
        submitted_buffer: []const u8 = &.{},
        /// Cumulative bytes accepted by the transport across retries.
        written_bytes: u64 = 0,
        linked: bool = false,
        queue_prev: ?*@This() = null,
        queue_next: ?*@This() = null,

        pub const WriteCallback = *const fn (*@This()) void;
        const Base = RequestBase(@This(), dispatch, WriteCallback);
        pub const init_in_place = Base.init;
        pub const result = Base.result;
        pub const is_canceled = Base.is_canceled;

        /// Loop-thread validation; rejects in-flight or linked requests with error.Busy.
        pub fn validate_submission(self: *const @This()) errors.Error!void {
            try Base.validate(self);
            if (self.linked or self.queue_prev != null or self.queue_next != null) return error.Busy;
        }

        /// Cumulative bytes accepted by the transport for the active or last
        /// submission, retained when a retried write ends in failure or cancel.
        pub fn progress(self: *const @This()) errors.Progress {
            return .{ .amount = self.written_bytes };
        }
    };
}

/// Builds a caller-owned shutdown request ordered behind accepted writes.
pub fn ShutdownRequest(comptime dispatch: request.Callback) type {
    return struct {
        request: request.Request = .{},
        callback: ?ShutdownCallback = null,
        userdata: ?*anyopaque = null,
        started: bool = false,

        pub const ShutdownCallback = *const fn (*@This()) void;
        const Base = RequestBase(@This(), dispatch, ShutdownCallback);
        pub const init_in_place = Base.init;
        pub const validate_submission = Base.validate;
        pub const result = Base.result;
        pub const is_canceled = Base.is_canceled;
    };
}
