//! Asynchronous filesystem requests over the loop and caller-supplied executor.
//!
//! Direct ring reads and writes use the merged loop read/write ops when the
//! selected Linux backend supports them. Every other operation, and direct
//! read/write on epoll, kqueue, or Windows, runs on the caller-owned bounded
//! executor as one selected plan with no post-submit fallback or replay.

const std = @import("std");
const errors = @import("../core/error.zig");
const request_mod = @import("../core/request.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_fs = @import("../platform/fs.zig");
const observers = @import("../loop/observers.zig");
const admission_mod = @import("admission.zig");

pub const admission = admission_mod;
pub const FsPoll = observers.FsPoll;
pub const FsPollCallback = observers.FsPollCallback;
pub const FsPollEvent = observers.FsPollEvent;
pub const File = platform_fs.File;
pub const Stat = platform_fs.Stat;
pub const FileKind = platform_fs.FileKind;
pub const OpenOptions = platform_fs.OpenOptions;
pub const AccessOptions = platform_fs.AccessOptions;
pub const Timespec = platform_fs.Timespec;
pub const Timestamps = platform_fs.Timestamps;
pub const Op = platform_fs.Op;
pub const Plan = enum { direct, worker };
pub const Callback = *const fn (*Request) void;

const max_transfer_len: usize = std.math.maxInt(i32);
const max_offset: u64 = std.math.maxInt(i64);

/// Caller-owned filesystem request; keep it stable until its callback returns.
///
/// Paths, buffers, and output storage stay borrowed until the loop-thread
/// callback. The embedded Work owns no allocation; all execution state is
/// carried in caller storage.
pub const Request = struct {
    work: work_mod.Work = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    operation: Op = .open,
    selected_plan: Plan = .worker,
    file: File = File.invalid,
    path: []const u8 = &.{},
    new_path: []const u8 = &.{},
    read_buffer: []u8 = &.{},
    write_buffer: []const u8 = &.{},
    offset: u64 = 0,
    open_options: OpenOptions = .{},
    access_options: AccessOptions = .{},
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    timestamps: Timestamps = .{},
    file_out: ?*File = null,
    stat_out: ?*Stat = null,

    /// Initializes a caller-owned request; keep it stable until callback.
    pub fn init_in_place(self: *Request, callback: Callback, userdata: ?*anyopaque) void {
        self.* = .{};
        self.work.init_in_place(execute_worker, complete_work, null);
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

    pub fn plan(self: *const Request) Plan {
        return self.selected_plan;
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

fn execute_worker(work: *work_mod.Work) errors.Result {
    const req: *Request = @fieldParentPtr("work", work);
    return execute_blocking(req);
}

fn complete_work(work: *work_mod.Work) void {
    const req: *Request = @fieldParentPtr("work", work);
    const callback = req.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(req);
}

fn fail_kind(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

fn execute_blocking(req: *Request) errors.Result {
    return switch (req.operation) {
        .open => if (req.file_out) |out|
            platform_fs.open(req.path, req.open_options, out)
        else
            fail_kind(error.InvalidArgument),
        .close => platform_fs.close(req.file),
        .read => platform_fs.read(req.file, req.read_buffer, req.offset),
        .write => platform_fs.write(req.file, req.write_buffer, req.offset),
        .stat => if (req.stat_out) |out|
            platform_fs.stat(req.path, out)
        else
            fail_kind(error.InvalidArgument),
        .access => platform_fs.access(req.path, req.access_options),
        .chmod => platform_fs.chmod(req.path, req.mode),
        .chown => platform_fs.chown(req.path, req.uid, req.gid),
        .utime => platform_fs.utime(req.path, req.timestamps),
        .link => platform_fs.link(req.path, req.new_path),
        .mkdir => platform_fs.mkdir(req.path, req.mode),
        .rename => platform_fs.rename(req.path, req.new_path),
        .unlink => platform_fs.unlink(req.path),
    };
}

/// Comptime-specialized filesystem driver over one loop and caller executor.
pub fn FsType(comptime Loop: type) type {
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
            request.operation = .open;
            request.selected_plan = .worker;
            request.file = File.invalid;
            request.path = &.{};
            request.new_path = &.{};
            request.read_buffer = &.{};
            request.write_buffer = &.{};
            request.offset = 0;
            request.open_options = .{};
            request.access_options = .{};
            request.mode = 0;
            request.uid = 0;
            request.gid = 0;
            request.timestamps = .{};
            request.file_out = null;
            request.stat_out = null;
        }

        fn select_plan(self: *Self, request: *const Request) Plan {
            if (request.operation != .read and request.operation != .write) return .worker;
            if (comptime @hasDecl(@TypeOf(self.loop.backend), "as_io_uring")) {
                const ring = self.loop.backend.as_io_uring() orelse return .worker;
                if (ring.capabilities().read_write) return .direct;
            }
            return .worker;
        }

        fn submit_direct(self: *Self, request: *Request) errors.Error!void {
            if (comptime @hasDecl(@TypeOf(self.loop.backend), "as_io_uring")) {
                const loop_req = &request.work.request;
                const fd = request.file.posix_fd() orelse return error.InvalidArgument;
                const outcome = try admission_mod.submit_and_activate(
                    Loop,
                    self.loop,
                    self.executor.io,
                    loop_req,
                    null,
                    null,
                );
                if (outcome == .completion_owned) return;
                const result = if (request.operation == .read)
                    self.loop.submit_read(loop_req, fd, request.read_buffer, request.offset)
                else
                    self.loop.submit_write(loop_req, fd, request.write_buffer, request.offset);
                result catch |err| {
                    if (try admission_mod.resolve_failure(
                        Loop,
                        self.loop,
                        self.executor.io,
                        loop_req,
                        err,
                    )) return;
                    return err;
                };
            } else {
                return error.NotSupported;
            }
        }

        fn submit_selected(self: *Self, request: *Request) errors.Error!void {
            if (!platform_fs.supports_operation(request.operation)) return error.NotSupported;
            request.selected_plan = self.select_plan(request);
            if (request.selected_plan == .direct) return self.submit_direct(request);
            return self.executor.submit(&request.work);
        }

        fn begin(self: *Self, request: *Request, operation: Op) errors.Error!void {
            _ = self;
            try request.validate_submission();
            reset_request(request);
            request.operation = operation;
        }

        pub fn open(
            self: *Self,
            request: *Request,
            path: []const u8,
            options: OpenOptions,
            file_out: *File,
        ) errors.Error!void {
            try self.begin(request, .open);
            try options.validate();
            try platform_fs.validate_path(path);
            request.path = path;
            request.open_options = options;
            request.file_out = file_out;
            return self.submit_selected(request);
        }

        pub fn close(self: *Self, request: *Request, file: File) errors.Error!void {
            try self.begin(request, .close);
            if (!file.is_valid()) return error.InvalidArgument;
            request.file = file;
            return self.submit_selected(request);
        }

        pub fn read(
            self: *Self,
            request: *Request,
            file: File,
            buffer: []u8,
            offset: u64,
        ) errors.Error!void {
            try self.begin(request, .read);
            if (!file.is_valid() or offset > max_offset) return error.InvalidArgument;
            if (buffer.len == 0) return error.BufferTooSmall;
            if (buffer.len > max_transfer_len) return error.InvalidArgument;
            request.file = file;
            request.read_buffer = buffer;
            request.offset = offset;
            return self.submit_selected(request);
        }

        pub fn write(
            self: *Self,
            request: *Request,
            file: File,
            buffer: []const u8,
            offset: u64,
        ) errors.Error!void {
            try self.begin(request, .write);
            if (!file.is_valid() or offset > max_offset) return error.InvalidArgument;
            if (buffer.len == 0 or buffer.len > max_transfer_len) return error.InvalidArgument;
            request.file = file;
            request.write_buffer = buffer;
            request.offset = offset;
            return self.submit_selected(request);
        }

        pub fn stat(
            self: *Self,
            request: *Request,
            path: []const u8,
            stat_out: *Stat,
        ) errors.Error!void {
            try self.begin(request, .stat);
            try platform_fs.validate_path(path);
            request.path = path;
            request.stat_out = stat_out;
            return self.submit_selected(request);
        }

        pub fn access(
            self: *Self,
            request: *Request,
            path: []const u8,
            options: AccessOptions,
        ) errors.Error!void {
            try self.begin(request, .access);
            try platform_fs.validate_path(path);
            request.path = path;
            request.access_options = options;
            return self.submit_selected(request);
        }

        pub fn chmod(
            self: *Self,
            request: *Request,
            path: []const u8,
            mode: u32,
        ) errors.Error!void {
            try self.begin(request, .chmod);
            try platform_fs.validate_mode(mode);
            try platform_fs.validate_path(path);
            request.path = path;
            request.mode = mode;
            return self.submit_selected(request);
        }

        pub fn chown(
            self: *Self,
            request: *Request,
            path: []const u8,
            uid: u32,
            gid: u32,
        ) errors.Error!void {
            try self.begin(request, .chown);
            try platform_fs.validate_path(path);
            request.path = path;
            request.uid = uid;
            request.gid = gid;
            return self.submit_selected(request);
        }

        pub fn utime(
            self: *Self,
            request: *Request,
            path: []const u8,
            timestamps: Timestamps,
        ) errors.Error!void {
            try self.begin(request, .utime);
            try platform_fs.validate_path(path);
            try platform_fs.validate_timestamps(timestamps);
            request.path = path;
            request.timestamps = timestamps;
            return self.submit_selected(request);
        }

        pub fn link(
            self: *Self,
            request: *Request,
            existing_path: []const u8,
            new_path: []const u8,
        ) errors.Error!void {
            try self.begin(request, .link);
            try platform_fs.validate_path(existing_path);
            try platform_fs.validate_path(new_path);
            request.path = existing_path;
            request.new_path = new_path;
            return self.submit_selected(request);
        }

        pub fn mkdir(
            self: *Self,
            request: *Request,
            path: []const u8,
            mode: u32,
        ) errors.Error!void {
            try self.begin(request, .mkdir);
            try platform_fs.validate_mode(mode);
            try platform_fs.validate_path(path);
            request.path = path;
            request.mode = mode;
            return self.submit_selected(request);
        }

        pub fn rename(
            self: *Self,
            request: *Request,
            old_path: []const u8,
            new_path: []const u8,
        ) errors.Error!void {
            try self.begin(request, .rename);
            try platform_fs.validate_path(old_path);
            try platform_fs.validate_path(new_path);
            request.path = old_path;
            request.new_path = new_path;
            return self.submit_selected(request);
        }

        pub fn unlink(self: *Self, request: *Request, path: []const u8) errors.Error!void {
            try self.begin(request, .unlink);
            try platform_fs.validate_path(path);
            request.path = path;
            return self.submit_selected(request);
        }

        /// Best-effort loop-thread cancellation; queued worker ops cancel, active direct ops report Busy.
        pub fn cancel(self: *Self, request: *Request) request_mod.CancelOutcome {
            if (request.selected_plan == .direct) {
                const ctrl = request.work.request.load_control_atomic();
                return switch (ctrl.state) {
                    .idle => .not_submitted,
                    .submitted, .queued, .active => .busy,
                    .completing, .callback => .already_completed,
                };
            }
            return self.executor.cancel_work(&request.work);
        }

        /// Explicit active cancellation for direct ring reads and writes.
        pub fn cancel_operation(
            self: *Self,
            request: *Request,
            cancel_request: *request_mod.Request,
        ) errors.Error!request_mod.CancelOutcome {
            if (request.selected_plan != .direct) return error.NotSupported;
            return self.loop.cancel_operation(self.executor.io, &request.work.request, cancel_request);
        }
    };
}

comptime {
    std.debug.assert(@offsetOf(Request, "work") == 0);
    std.debug.assert(@offsetOf(work_mod.Work, "request") == 0);
}
