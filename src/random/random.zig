//! Asynchronous native OS entropy requests over the caller-supplied executor.
//!
//! Requests are caller-owned with an embedded handle-less Work. The worker
//! fills the borrowed caller buffer, releases any native scratch, and posts a
//! deferred loop-thread completion. Tempus performs no per-request allocation.

const std = @import("std");
const errors = @import("../core/error.zig");
const request_mod = @import("../core/request.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_random = @import("../platform/random.zig");

pub const Op = enum(u8) {
    fill = 0,
};

pub const Callback = *const fn (*Request) void;

/// Caller-owned entropy request; keep it stable until its callback returns.
///
/// The buffer stays borrowed until the loop-thread callback. Queued requests
/// cancel as Canceled with no raw OS code; active workers report Busy and drain
/// normally on shutdown.
pub const Request = struct {
    // Auto layout reorders equal-alignment fields; pin Work first for layout checks.
    work: work_mod.Work align(16) = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    operation: Op = .fill,
    buffer: []u8 = &.{},

    pub fn init_in_place(self: *Request, callback: Callback, userdata: ?*anyopaque) void {
        self.* = .{};
        self.work.init_in_place(execute_native, complete_work, null);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn validate_submission(self: *const Request) errors.Error!void {
        if (self.callback == null) return error.InvalidArgument;
        try self.work.validate_submission();
        if (self.work.request.handle != null) return error.InvalidArgument;
    }

    pub fn result(self: *const Request) errors.Result {
        return self.work.request.result;
    }

    pub fn op(self: *const Request) Op {
        return self.operation;
    }

    pub fn bytes_filled(self: *const Request) u64 {
        return switch (self.work.request.result) {
            .progress => |progress| progress.amount,
            .failure => 0,
        };
    }

    pub fn is_canceled(self: *const Request) bool {
        const ctrl = self.work.request.load_control_atomic();
        if (ctrl.cancel_outcome == .accepted) return true;
        return switch (ctrl.state) {
            .completing, .callback => switch (self.work.request.result) {
                .failure => |failure| failure.kind == error.Canceled,
                .progress => false,
            },
            else => false,
        };
    }
};

fn request_from_work(work: *work_mod.Work) *Request {
    const aligned: *align(16) work_mod.Work = @alignCast(work);
    return @fieldParentPtr("work", aligned);
}

fn execute_native(work: *work_mod.Work) errors.Result {
    const req: *Request = request_from_work(work);
    return platform_random.fill(req.buffer);
}

fn complete_work(work: *work_mod.Work) void {
    const req: *Request = request_from_work(work);
    const callback = req.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(req);
}

const NativeSource = struct {
    pub fn fill(req: *Request) errors.Result {
        return platform_random.fill(req.buffer);
    }
};

/// Comptime-specialized entropy driver over one loop and caller executor.
pub fn RandomType(comptime Loop: type) type {
    return RandomDriver(Loop, NativeSource);
}

/// Comptime deterministic entropy seam: Backend.fill runs on the worker.
pub fn RandomTypeWith(comptime Loop: type, comptime Backend: type) type {
    comptime {
        if (!@hasDecl(Backend, "fill")) @compileError("random Backend must declare fill");
    }
    return RandomDriver(Loop, Backend);
}

fn RandomDriver(comptime Loop: type, comptime Backend: type) type {
    return struct {
        const Self = @This();

        pub const Executor = executor_mod.ExecutorType(Loop);

        loop: *Loop,
        executor: *Executor,

        /// Binds caller-owned loop and executor storage; no allocation occurs.
        pub fn init_in_place(self: *Self, loop: *Loop, executor: *Executor) errors.Error!void {
            if (executor.loop != loop) return error.InvalidArgument;
            self.* = .{ .loop = loop, .executor = executor };
        }

        fn reset_request(request: *Request) void {
            request.operation = .fill;
            request.buffer = &.{};
        }

        fn execute_worker(work: *work_mod.Work) errors.Result {
            const req: *Request = request_from_work(work);
            return switch (req.operation) {
                .fill => Backend.fill(req),
            };
        }

        fn begin(self: *Self, request: *Request, operation: Op) errors.Error!void {
            _ = self;
            try request.validate_submission();
            reset_request(request);
            request.operation = operation;
            request.work.work_fn = execute_worker;
        }

        /// Fills the borrowed buffer with OS entropy; zero-length requests complete as 0.
        pub fn fill(self: *Self, request: *Request, buffer: []u8) errors.Error!void {
            try self.begin(request, .fill);
            request.buffer = buffer;
            return self.executor.submit(&request.work);
        }

        /// Cancels queued work; active blocking work reports Busy and completes normally.
        pub fn cancel(self: *Self, request: *Request) request_mod.CancelOutcome {
            return self.executor.cancel_work(&request.work);
        }
    };
}

comptime {
    std.debug.assert(@offsetOf(Request, "work") == 0);
    std.debug.assert(@offsetOf(work_mod.Work, "request") == 0);
}
