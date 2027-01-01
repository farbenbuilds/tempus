const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

pub const platform = tempus.platform;
pub const gpa = std.testing.allocator;
pub const io = std.testing.io;
pub const timeout_ns = support.io_wait_timeout_ns;

const is_kqueue_target = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;

pub const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else
    tempus.LinuxLoop;

pub fn init_loop(loop: anytype) !void {
    if (comptime builtin.os.tag == .linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .auto },
            .{},
        );
    } else if (comptime builtin.os.tag == .windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{});
    } else {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{});
    }
}

pub fn init_fs(loop: anytype, exec: anytype, fs: anytype, exec_io: std.Io) !void {
    try exec.init_in_place(gpa, loop, exec_io, .{ .concurrent_limit_max = 4 });
    try fs.init_in_place(loop, exec);
}

pub const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.FsOp = null,
    plan: ?tempus.FsPlan = null,
    canceled: bool = false,
    transferred: u64 = 0,
    entries: usize = 0,
    path_bytes: usize = 0,
    thread_id: std.Thread.Id = 0,

    pub fn callback(req: *tempus.FsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.op = req.op();
        self.plan = req.plan();
        self.canceled = req.is_canceled();
        self.transferred = req.transferred();
        self.entries = req.entry_count();
        self.path_bytes = req.path_bytes();
        self.thread_id = std.Thread.getCurrentId();
    }

    pub fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

pub const Both = struct {
    first: *const Probe,
    second: *const Probe,

    pub fn done(self: *const Both) bool {
        return self.first.done() and self.second.done();
    }
};

/// Retry context that proves rejected sendfile submissions stay idle with no
/// callback, unchanged request hot fields, and unchanged loop accounting before
/// retrying backpressure. Pending and callback counts are captured immediately
/// before each submission.
pub fn SendfileRetry(comptime LoopType: type, comptime FsType: type) type {
    return struct {
        const Self = @This();

        fs: *FsType,
        req: *tempus.FsRequest,
        probe: *Probe,
        loop: *LoopType,
        input: tempus.FsFile,
        output: tempus.FsFile,
        input_offset: u64,
        output_offset: u64,
        count: u64,
        scratch: []u8,

        pub fn attempt(self: *Self) anyerror!void {
            const request = &self.req.work.request;
            const generation = request.hot.generation;
            const sequence = request.hot.sequence;
            const owner_loop = request.owner_loop;
            const callback_calls = self.probe.calls;
            const pending_before = self.loop.pending_requests;
            self.fs.sendfile(
                self.req,
                self.input,
                self.output,
                self.input_offset,
                self.output_offset,
                self.count,
                self.scratch,
            ) catch |err| {
                if (err == error.ConcurrencyUnavailable) {
                    try std.testing.expectEqual(callback_calls, self.probe.calls);
                    try std.testing.expectEqual(
                        tempus.RequestState.idle,
                        request.load_control_atomic().state,
                    );
                    try std.testing.expectEqual(pending_before, self.loop.pending_requests);
                    try std.testing.expectEqual(generation, request.hot.generation);
                    try std.testing.expectEqual(sequence, request.hot.sequence);
                    try std.testing.expectEqual(owner_loop, request.owner_loop);
                }
                return err;
            };
        }
    };
}

pub const CancelProbe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,

    pub fn callback(req: *tempus.Request) void {
        const self: *CancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result;
    }
};

pub fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

pub fn begin(probe: anytype, req: *tempus.FsRequest) void {
    probe.* = .{};
    req.init_in_place(@TypeOf(probe.*).callback, probe);
}

pub fn wait_request(loop: anytype, probe: anytype) !void {
    const ProbeType = @TypeOf(probe.*);
    try support.wait_for(@TypeOf(loop.*), loop, io, probe, ProbeType.done, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

pub fn expect_progress(probe: anytype, expected: u64) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

pub fn expect_failure(probe: anytype, kind: tempus.Error) !tempus.Failure {
    const result = probe.result orelse return error.MissingResult;
    return expect_failure_from_result(result, kind);
}

pub fn expect_failure_from_result(
    maybe_result: ?tempus.Result,
    kind: tempus.Error,
) !tempus.Failure {
    const result = maybe_result orelse return error.MissingResult;
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

pub fn expect_progress_from_result(maybe_result: ?tempus.Result, expected: u64) !void {
    const result = maybe_result orelse return error.MissingResult;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

pub fn expect_progress_amount(probe: anytype) !u64 {
    const result = probe.result orelse return error.MissingResult;
    return switch (result) {
        .progress => |progress| progress.amount,
        .failure => error.ExpectedProgress,
    };
}

pub fn expect_raw_failure(probe: anytype, kind: tempus.Error) !tempus.Failure {
    const failure = try expect_failure(probe, kind);
    if (comptime builtin.os.tag == .windows) {
        try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
    } else {
        try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    }
    try std.testing.expect(failure.os.value != 0);
    return failure;
}

pub fn native_ok(result: tempus.Result) !void {
    switch (result) {
        .progress => {},
        .failure => return error.NativeCallFailed,
    }
}

pub fn open_native(path: []const u8, options: tempus.FsOpenOptions, file: *tempus.FsFile) !void {
    try native_ok(platform.fs.open(path, options, file));
}

pub fn close_native(file: tempus.FsFile) !void {
    try native_ok(platform.fs.close(file));
}

const win_pointer = if (builtin.os.tag == .windows) struct {
    const Handle = *anyopaque;
    extern "kernel32" fn SetFilePointerEx(
        file: Handle,
        distance: i64,
        new_position: ?*i64,
        method: u32,
    ) callconv(.winapi) c_int;
} else struct {};

pub fn current_offset(file: tempus.FsFile) !u64 {
    if (comptime builtin.os.tag == .linux) {
        if (comptime @sizeOf(usize) == 8) {
            const raw = std.os.linux.lseek(file.raw(), 0, std.os.linux.SEEK.CUR);
            const errno = std.os.linux.errno(raw);
            if (errno != .SUCCESS) return error.OffsetFailed;
            return raw;
        } else {
            var position: std.os.linux.off_t = 0;
            const raw = std.os.linux.llseek(file.raw(), 0, &position, std.os.linux.SEEK.CUR);
            const errno = std.os.linux.errno(raw);
            if (errno != .SUCCESS) return error.OffsetFailed;
            if (position < 0) return error.OffsetFailed;
            return @intCast(position);
        }
    } else if (comptime builtin.os.tag == .windows) {
        const handle = file.raw() orelse return error.OffsetFailed;
        var position: i64 = 0;
        if (win_pointer.SetFilePointerEx(handle, 0, &position, 1) == 0) return error.OffsetFailed;
        if (position < 0) return error.OffsetFailed;
        return @intCast(position);
    } else {
        const Posix = struct {
            extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
        };
        const value = Posix.lseek(file.raw(), 0, 1);
        if (value < 0) return error.OffsetFailed;
        return @intCast(value);
    }
}

pub fn init_direct(loop: anytype, clock: *support.Clock) !void {
    try loop.init_in_place_with_backend(gpa, clock, try DirectBackend.init(gpa), .{});
}

pub fn expect_missing(path: []const u8) !void {
    var stat_out: tempus.FsStat = .{};
    switch (platform.fs.stat(path, &stat_out)) {
        .failure => |failure| try std.testing.expectEqual(error.NotFound, failure.kind),
        .progress => return error.ExpectedMissing,
    }
}

pub const TransferState = struct {
    reads: []const tempus.Result = &.{},
    read_index: usize = 0,
    written: [16]u8 = @splat(0),
    written_len: usize = 0,
    writes: usize = 0,
    cancel_after_writes: usize = std.math.maxInt(usize),
    cancel_flag: bool = false,

    pub fn check(context: ?*anyopaque) bool {
        const self: *TransferState = @ptrCast(@alignCast(context.?));
        return self.cancel_flag;
    }
};

pub const TransferFake = struct {
    pub const File = *TransferState;

    pub fn ok(amount: u64) tempus.Result {
        return .{ .progress = .{ .amount = amount } };
    }

    pub fn fail_error(kind: tempus.Error) tempus.Result {
        return .{ .failure = .{ .kind = kind } };
    }

    pub fn read(file: File, buffer: []u8, offset: u64) tempus.Result {
        _ = buffer;
        _ = offset;
        std.debug.assert(file.read_index < file.reads.len);
        const result = file.reads[file.read_index];
        file.read_index += 1;
        return result;
    }

    pub fn write(file: File, buffer: []const u8, offset: u64) tempus.Result {
        _ = offset;
        std.debug.assert(file.written_len + buffer.len <= file.written.len);
        @memcpy(file.written[file.written_len..][0..buffer.len], buffer);
        file.written_len += buffer.len;
        file.writes += 1;
        if (file.writes >= file.cancel_after_writes) file.cancel_flag = true;
        return ok(buffer.len);
    }
};

/// Deterministic full-ops backend with direct read/write capability so tests
/// can inject short reads, partial writes, errors, and cancellation order.
pub const DirectBackend = struct {
    pub const Event = tempus.ReadyEvent;
    pub const Fd = platform.posix.Fd;
    pub const Interest = tempus.Interest;
    pub const capacity = 16;

    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    polls: usize = 0,
    last_timeout_ns: ?u64 = null,
    capabilities_value: tempus.RingCapabilities = .{ .read_write = true },
    submit_read_calls: u32 = 0,
    submit_write_calls: u32 = 0,
    cancel_calls: u32 = 0,
    finish_calls: u32 = 0,
    last_read_fd: Fd = .invalid,
    last_read_offset: u64 = 0,
    last_read_len: usize = 0,
    last_read_token: u64 = 0,
    last_write_fd: Fd = .invalid,
    last_write_offset: u64 = 0,
    last_write_buffer: []const u8 = &.{},
    last_write_token: u64 = 0,
    auto_cancel_event: bool = true,
    cancel_returns_busy: bool = false,
    canceled_os_value: u32 = @intCast(@backingInt(std.posix.E.CANCELED)),

    pub fn init(allocator: std.mem.Allocator) tempus.Error!DirectBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *DirectBackend) void {
        _ = self;
    }

    pub fn poll_event_limit(_: *const DirectBackend) u32 {
        return capacity;
    }

    pub fn push(self: *DirectBackend, event: Event) tempus.Error!void {
        if (self.event_len == capacity) return error.QueueFull;
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    pub fn poll(self: *DirectBackend, wait_timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = wait_timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(self: *DirectBackend) void {
        _ = self;
    }

    pub fn watch_fd(
        self: *DirectBackend,
        fd: Fd,
        interest: Interest,
        token: u64,
    ) tempus.Error!void {
        _ = self;
        _ = fd;
        _ = interest;
        _ = token;
        return error.NotSupported;
    }

    pub fn submit_read(
        self: *DirectBackend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        self.submit_read_calls += 1;
        self.last_read_fd = fd;
        self.last_read_offset = offset;
        self.last_read_len = buf.len;
        self.last_read_token = token;
    }

    pub fn submit_write(
        self: *DirectBackend,
        fd: Fd,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        self.submit_write_calls += 1;
        self.last_write_fd = fd;
        self.last_write_offset = offset;
        self.last_write_buffer = buf;
        self.last_write_token = token;
    }

    pub fn as_io_uring(self: *DirectBackend) ?*DirectBackend {
        return self;
    }

    pub fn capabilities(self: *const DirectBackend) tempus.RingCapabilities {
        return self.capabilities_value;
    }

    pub fn cancel_token(self: *DirectBackend, token: u64) tempus.Error!void {
        self.cancel_calls += 1;
        if (self.cancel_returns_busy) return error.Busy;
        if (self.auto_cancel_event) {
            var event: Event = .{
                .token = token,
                .result_code = -@as(i32, @intCast(self.canceled_os_value)),
            };
            event.set_flags(.{ .canceled = true });
            try self.push(event);
        }
    }

    pub fn finish_token(self: *DirectBackend, token: u64) tempus.Error!void {
        _ = token;
        self.finish_calls += 1;
    }

    pub fn event_result(self: *const DirectBackend, event: Event) tempus.Result {
        if (event.get_flags().canceled) {
            const raw: u32 = if (event.result_code < 0)
                @intCast(-@as(i64, event.result_code))
            else
                self.canceled_os_value;
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }
        const raw: u32 = @intCast(-@as(i64, event.result_code));
        if (raw == self.canceled_os_value) {
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        const errno = std.enums.fromInt(std.posix.E, raw) orelse return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = raw },
        } };
        return .{ .failure = platform.posix.failure_from_errno(errno) };
    }

    pub fn push_success(self: *DirectBackend, token: u64, amount: i32) tempus.Error!void {
        try self.push(.{ .token = token, .result_code = amount });
    }

    pub fn push_error(self: *DirectBackend, token: u64, raw_errno: u32) tempus.Error!void {
        try self.push(.{
            .token = token,
            .result_code = -@as(i32, @intCast(raw_errno)),
        });
    }
};
