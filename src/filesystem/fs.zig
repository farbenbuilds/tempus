//! Asynchronous filesystem requests over the loop and caller-supplied executor.
//!
//! Direct ring reads and writes use the merged loop read/write ops when the
//! selected Linux backend supports them. Direct sendfile composes sequential
//! positioned read/write chunks on the ring; copyfile and path tree operations
//! stay on the caller-owned bounded executor as one preselected plan with no
//! post-submit fallback or replay.

const std = @import("std");
const errors = @import("../core/error.zig");
const request_mod = @import("../core/request.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_fs = @import("../platform/fs.zig");
const observers = @import("../loop/observers.zig");
const admission_mod = @import("admission.zig");
const worker_mod = @import("worker.zig");
const sendfile_mod = @import("sendfile.zig");
pub const fs_event = @import("fs_event.zig");

pub const admission = admission_mod;
pub const FsPoll = observers.FsPoll;
pub const FsPollCallback = observers.FsPollCallback;
pub const FsPollEvent = observers.FsPollEvent;
pub const FsEvent = fs_event.FsEvent;
pub const FsEventCallback = fs_event.FsEvent.Callback;
pub const FsEventFlags = fs_event.EventFlags;
pub const FsEventEvent = fs_event.Event;
pub const FsEventOptions = fs_event.Options;
pub const FsEventCapabilities = fs_event.Capabilities;
pub const File = platform_fs.File;
pub const Stat = platform_fs.Stat;
pub const FileKind = platform_fs.FileKind;
pub const OpenOptions = platform_fs.OpenOptions;
pub const AccessOptions = platform_fs.AccessOptions;
pub const Timespec = platform_fs.Timespec;
pub const Timestamps = platform_fs.Timestamps;
pub const WalkEntry = platform_fs.WalkEntry;
pub const WalkOptions = platform_fs.WalkOptions;
pub const CopyOptions = platform_fs.CopyOptions;
pub const max_walk_depth = platform_fs.max_walk_depth;
pub const Op = platform_fs.Op;
pub const Plan = enum { direct, worker };
pub const Callback = *const fn (*Request) void;

pub const Progress = worker_mod.Progress;

const max_transfer_len: usize = std.math.maxInt(i32);
const max_offset: u64 = std.math.maxInt(i64);

/// Caller-owned filesystem request; keep it stable until its callback returns.
///
/// Paths, buffers, and output storage stay borrowed until the loop-thread
/// callback. The embedded Work owns no allocation; all execution state is
/// carried in caller storage.
pub const Request = struct {
    // Auto layout reorders equal-alignment fields; pin Work first for @offsetOf invariants.
    work: work_mod.Work align(16) = .{},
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
    output_file: File = File.invalid,
    buffer: []u8 = &.{},
    output_offset: u64 = 0,
    count: u64 = 0,
    scratch: []u8 = &.{},
    walk_path_buffer: []u8 = &.{},
    walk_entries: []WalkEntry = &.{},
    walk_scratch: []u8 = &.{},
    walk_options: WalkOptions = .{},
    copy_options: CopyOptions = .{},
    transferred_bytes: worker_mod.Progress = .{},
    transfer_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(worker_mod.TransferState.idle)),
    executor_lifecycle: ?*const std.atomic.Value(u8) = null,
    transfer_seam: ?platform_fs.TransferSeam = null,
    sendfile: sendfile_mod.State = .{},
    walk_entry_count: usize = 0,
    walk_path_bytes: usize = 0,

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

    pub fn transferred(self: *const Request) u64 {
        return self.transferred_bytes.load();
    }

    pub fn entry_count(self: *const Request) usize {
        return self.walk_entry_count;
    }

    pub fn path_bytes(self: *const Request) usize {
        return self.walk_path_bytes;
    }

    pub fn is_canceled(self: *const Request) bool {
        if (self.transfer_state.load(.acquire) == @backingInt(worker_mod.TransferState.canceled)) return true;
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

fn execute_worker(work: *work_mod.Work) errors.Result {
    const req: *Request = request_from_work(work);
    return worker_mod.execute(Request, req);
}

fn complete_work(work: *work_mod.Work) void {
    const req: *Request = request_from_work(work);
    const callback = req.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(req);
}

/// Comptime-specialized filesystem driver over one loop and caller executor.
pub fn FsType(comptime Loop: type) type {
    return struct {
        const Self = @This();

        pub const Executor = executor_mod.ExecutorType(Loop);
        const Sendfile = sendfile_mod.Driver(Loop, Self, Request);

        loop: *Loop,
        executor: *Executor,
        /// Test-only deterministic worker transfer boundary seam; null in production.
        transfer_seam: ?platform_fs.TransferSeam = null,

        /// Binds caller-owned loop and executor storage; no allocation occurs.
        pub fn init_in_place(self: *Self, loop: *Loop, executor: *Executor) errors.Error!void {
            if (executor.loop != loop) return error.InvalidArgument;
            self.* = .{ .loop = loop, .executor = executor, .transfer_seam = null };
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
            request.output_file = File.invalid;
            request.buffer = &.{};
            request.output_offset = 0;
            request.count = 0;
            request.scratch = &.{};
            request.walk_path_buffer = &.{};
            request.walk_entries = &.{};
            request.walk_scratch = &.{};
            request.walk_options = .{};
            request.copy_options = .{};
            request.transferred_bytes.store(0);
            request.transfer_state.store(@backingInt(worker_mod.TransferState.idle), .release);
            request.executor_lifecycle = null;
            request.transfer_seam = null;
            request.sendfile = .{};
            request.walk_entry_count = 0;
            request.walk_path_bytes = 0;
        }

        fn select_plan(self: *Self, request: *const Request) Plan {
            if (request.operation != .read and request.operation != .write and
                request.operation != .sendfile)
            {
                return .worker;
            }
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
            if (request.selected_plan == .direct) {
                if (comptime @hasDecl(@TypeOf(self.loop.backend), "as_io_uring")) {
                    if (request.operation == .sendfile) return Sendfile.start(self, request);
                    return self.submit_direct(request);
                }
                return error.NotSupported;
            }
            if (request.operation == .copyfile or request.operation == .sendfile) {
                request.transfer_state.store(@backingInt(worker_mod.TransferState.active), .release);
                request.executor_lifecycle = &self.executor.lifecycle_state;
                request.transfer_seam = self.transfer_seam;
                self.executor.submit(&request.work) catch |err| {
                    request.transfer_state.store(@backingInt(worker_mod.TransferState.idle), .release);
                    request.executor_lifecycle = null;
                    request.transfer_seam = null;
                    return err;
                };
                return;
            }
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

        pub fn readlink(self: *Self, request: *Request, path: []const u8, buffer: []u8) errors.Error!void {
            try self.begin(request, .readlink);
            try platform_fs.validate_path(path);
            if (buffer.len == 0) return error.BufferTooSmall;
            request.path = path;
            request.buffer = buffer;
            return self.submit_selected(request);
        }
        pub fn realpath(self: *Self, request: *Request, path: []const u8, buffer: []u8) errors.Error!void {
            try self.begin(request, .realpath);
            try platform_fs.validate_path(path);
            if (buffer.len == 0) return error.BufferTooSmall;
            request.path = path;
            request.buffer = buffer;
            return self.submit_selected(request);
        }
        pub fn walk(
            self: *Self,
            request: *Request,
            root: []const u8,
            path_buffer: []u8,
            entries: []WalkEntry,
            scratch: []u8,
            options: WalkOptions,
        ) errors.Error!void {
            try self.begin(request, .walk);
            try platform_fs.validate_path(root);
            try options.validate();
            if (path_buffer.len == 0 or entries.len == 0) return error.BufferTooSmall;
            if (scratch.len <= root.len) return error.BufferTooSmall;
            request.path = root;
            request.walk_path_buffer = path_buffer;
            request.walk_entries = entries;
            request.walk_scratch = scratch;
            request.walk_options = options;
            return self.submit_selected(request);
        }
        /// Copies a regular source; overwrite rejects aliases before truncating.
        pub fn copyfile(
            self: *Self,
            request: *Request,
            source_path: []const u8,
            dest_path: []const u8,
            scratch: []u8,
            options: CopyOptions,
        ) errors.Error!void {
            try self.begin(request, .copyfile);
            try platform_fs.validate_path(source_path);
            try platform_fs.validate_path(dest_path);
            try options.validate();
            if (std.mem.eql(u8, source_path, dest_path)) return error.InvalidArgument;
            if (scratch.len == 0) return error.BufferTooSmall;
            request.path = source_path;
            request.new_path = dest_path;
            request.scratch = scratch;
            request.copy_options = options;
            return self.submit_selected(request);
        }
        /// Positional transfer between explicit offsets; preserves both cursors.
        pub fn sendfile(
            self: *Self,
            request: *Request,
            input: File,
            output: File,
            input_offset: u64,
            output_offset: u64,
            count: u64,
            scratch: []u8,
        ) errors.Error!void {
            try self.begin(request, .sendfile);
            if (!input.is_valid() or !output.is_valid()) return error.InvalidArgument;
            if (input_offset > max_offset or output_offset > max_offset or count > max_offset) {
                return error.InvalidArgument;
            }
            if (scratch.len == 0) return error.BufferTooSmall;
            request.file = input;
            request.output_file = output;
            request.offset = input_offset;
            request.output_offset = output_offset;
            request.count = count;
            request.scratch = scratch;
            return self.submit_selected(request);
        }
        /// Cancels queued worker work; copyfile and sendfile accept cooperative
        /// active cancellation and report the written prefix when the worker stops.
        pub fn cancel(self: *Self, request: *Request) request_mod.CancelOutcome {
            if (request.selected_plan == .direct) {
                const ctrl = request.work.request.load_control_atomic();
                return switch (ctrl.state) {
                    .idle => .not_submitted,
                    .submitted, .queued, .active => .busy,
                    .completing, .callback => .already_completed,
                };
            }
            if (request.operation == .copyfile or request.operation == .sendfile) {
                return worker_mod.cancel_worker(Request, self.executor, request);
            }
            return self.executor.cancel_work(&request.work);
        }
        /// Explicit active cancellation for direct ring reads, writes, and sendfile chunks.
        pub fn cancel_operation(
            self: *Self,
            request: *Request,
            cancel_request: *request_mod.Request,
        ) errors.Error!request_mod.CancelOutcome {
            if (request.selected_plan != .direct) return error.NotSupported;
            if (request.operation == .sendfile) {
                if (comptime @hasDecl(@TypeOf(self.loop.backend), "as_io_uring")) {
                    return Sendfile.cancel_operation(self, request, cancel_request);
                }
            }
            return self.loop.cancel_operation(self.executor.io, &request.work.request, cancel_request);
        }
    };
}
comptime {
    std.debug.assert(@offsetOf(Request, "work") == 0);
    std.debug.assert(@offsetOf(work_mod.Work, "request") == 0);
}
