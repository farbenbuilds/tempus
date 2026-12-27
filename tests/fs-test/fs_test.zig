const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const is_kqueue_target = builtin.os.tag == .macos or builtin.os.tag == .freebsd or
    builtin.os.tag == .netbsd or builtin.os.tag == .openbsd;
const Loop = if (builtin.os.tag == .windows)
    tempus.WindowsLoop
else if (is_kqueue_target)
    tempus.KqueueLoop
else
    tempus.LinuxLoop;
const Executor = tempus.ExecutorType(Loop);
const Fs = tempus.FsType(Loop);
const FsRequest = tempus.FsRequest;
const FsFile = tempus.FsFile;
const FsStat = tempus.FsStat;

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.FsOp = null,
    plan: ?tempus.FsPlan = null,
    thread_id: std.Thread.Id = 0,

    fn callback(req: *FsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.op = req.op();
        self.plan = req.plan();
        self.thread_id = std.Thread.getCurrentId();
    }

    fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

fn init_loop(loop: *Loop) !void {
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

fn wait_request(loop: *Loop, probe: *Probe) !void {
    try support.wait_for(Loop, loop, io, probe, Probe.done, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

fn begin(probe: *Probe, req: *FsRequest) void {
    probe.* = .{};
    req.init_in_place(Probe.callback, probe);
}

fn expect_progress(probe: *const Probe, expected: u64) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(expected, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

fn expect_failure(probe: *const Probe, kind: tempus.Error) !tempus.Failure {
    const result = probe.result orelse return error.MissingResult;
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

fn expect_raw_failure(probe: *const Probe, kind: tempus.Error) !tempus.Failure {
    const failure = try expect_failure(probe, kind);
    if (comptime builtin.os.tag == .windows) {
        try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
    } else {
        try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
    }
    try std.testing.expect(failure.os.value != 0);
    return failure;
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

test "Filesystem: baseline open write read stat metadata link rename mkdir unlink" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 4 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try temp_path(&tmp, "basic.bin");
        defer gpa.free(path);
        const link_path = try temp_path(&tmp, "basic.link");
        defer gpa.free(link_path);
        const renamed_path = try temp_path(&tmp, "basic.renamed");
        defer gpa.free(renamed_path);
        const dir_path = try temp_path(&tmp, "subdir");
        defer gpa.free(dir_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var file: FsFile = FsFile.invalid;
        begin(&probe, &req);
        try fs.open(&req, path, .{ .read = true, .write = true, .create = true, .exclusive = true }, &file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(tempus.FsOp.open, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
        try std.testing.expect(file.is_valid());

        begin(&probe, &req);
        try fs.write(&req, file, "0123456789", 0);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 10);
        begin(&probe, &req);
        try fs.write(&req, file, "abc", 4);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 3);

        var buffer: [10]u8 = @splat(0);
        begin(&probe, &req);
        try fs.read(&req, file, &buffer, 0);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 10);
        try std.testing.expectEqualStrings("0123abc789", buffer[0..]);
        begin(&probe, &req);
        try fs.read(&req, file, &buffer, 4);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 6);
        try std.testing.expectEqualStrings("abc789", buffer[0..6]);

        var empty: [0]u8 = .{};
        begin(&probe, &req);
        try std.testing.expectError(error.BufferTooSmall, fs.read(&req, file, &empty, 0));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectError(error.InvalidArgument, fs.write(&req, file, &.{}, 0));
        try std.testing.expectError(error.InvalidArgument, fs.read(&req, file, &buffer, std.math.maxInt(u64)));

        begin(&probe, &req);
        try fs.close(&req, file);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        file = FsFile.invalid;
        try std.testing.expectError(error.InvalidArgument, fs.close(&req, file));

        var stat_out: FsStat = .{};
        begin(&probe, &req);
        try fs.stat(&req, path, &stat_out);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(tempus.FsFileKind.file, stat_out.kind);
        try std.testing.expectEqual(@as(u64, 10), stat_out.size);
        if (comptime !platform.is_windows) {
            try std.testing.expectEqual(@as(u32, 0o644), stat_out.mode & 0o777);
        }

        begin(&probe, &req);
        try fs.access(&req, path, .{ .read = true, .write = true });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);

        begin(&probe, &req);
        try fs.chmod(&req, path, 0o600);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        if (comptime platform.is_posix) {
            begin(&probe, &req);
            try fs.stat(&req, path, &stat_out);
            try wait_request(&loop, &probe);
            try std.testing.expectEqual(@as(u32, 0o600), stat_out.mode & 0o777);
        }
        if (comptime platform.is_windows) {
            begin(&probe, &req);
            try fs.access(&req, path, .{ .read = true, .execute = true });
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);
            begin(&probe, &req);
            try fs.access(&req, path, .{});
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);

            begin(&probe, &req);
            try fs.chmod(&req, path, 0o444);
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);
            begin(&probe, &req);
            try fs.access(&req, path, .{ .write = true });
            try wait_request(&loop, &probe);
            const access_failure = try expect_raw_failure(&probe, error.AccessDenied);
            try std.testing.expectEqual(@as(u32, 5), access_failure.os.value);
            begin(&probe, &req);
            try fs.access(&req, path, .{ .read = true, .execute = true });
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);

            begin(&probe, &req);
            try fs.chmod(&req, path, 0o600);
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);
        }

        if (platform.fs.supports_operation(.chown)) {
            begin(&probe, &req);
            try fs.chown(&req, path, stat_out.uid, stat_out.gid);
            try wait_request(&loop, &probe);
            try expect_progress(&probe, 0);
        } else {
            begin(&probe, &req);
            try std.testing.expectError(error.NotSupported, fs.chown(&req, path, 0, 0));
            try std.testing.expectEqual(@as(usize, 0), probe.calls);
        }

        const stamp: tempus.FsTimespec = .{ .sec = 1_700_000_000, .nsec = 0 };
        begin(&probe, &req);
        try fs.utime(&req, path, .{ .atime = stamp, .mtime = stamp });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        begin(&probe, &req);
        try fs.stat(&req, path, &stat_out);
        try wait_request(&loop, &probe);
        const expected_ns: i64 = 1_700_000_000_000_000_000;
        const diff = if (stat_out.mtime_ns > expected_ns)
            stat_out.mtime_ns - expected_ns
        else
            expected_ns - stat_out.mtime_ns;
        try std.testing.expect(diff < 10_000_000);

        begin(&probe, &req);
        try fs.link(&req, path, link_path);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        var link_stat: FsStat = .{};
        begin(&probe, &req);
        try fs.stat(&req, link_path, &link_stat);
        try wait_request(&loop, &probe);
        try std.testing.expectEqual(tempus.FsFileKind.file, link_stat.kind);
        try std.testing.expectEqual(@as(u64, 10), link_stat.size);

        begin(&probe, &req);
        try fs.rename(&req, link_path, renamed_path);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        begin(&probe, &req);
        try fs.stat(&req, renamed_path, &link_stat);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);

        begin(&probe, &req);
        try fs.mkdir(&req, dir_path, 0o755);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        begin(&probe, &req);
        try fs.stat(&req, dir_path, &link_stat);
        try wait_request(&loop, &probe);
        try std.testing.expectEqual(tempus.FsFileKind.directory, link_stat.kind);

        begin(&probe, &req);
        try fs.stat(&req, link_path, &link_stat);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);

        var missing_file: FsFile = FsFile.invalid;
        const missing_path = try temp_path(&tmp, "missing.bin");
        defer gpa.free(missing_path);
        begin(&probe, &req);
        try fs.open(&req, missing_path, .{ .read = true }, &missing_file);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);
        try std.testing.expect(!missing_file.is_valid());

        begin(&probe, &req);
        try fs.open(&req, path, .{ .read = true, .create = true, .exclusive = true }, &missing_file);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.AlreadyExists);

        begin(&probe, &req);
        try fs.unlink(&req, renamed_path);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        begin(&probe, &req);
        try fs.unlink(&req, path);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
    }
}

test "Filesystem: invalid paths options timestamps and requests reject before submission" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        begin(&probe, &req);
        var file: FsFile = FsFile.invalid;
        try std.testing.expectError(error.InvalidArgument, fs.open(&req, "", .{ .read = true }, &file));
        try std.testing.expectError(error.InvalidArgument, fs.open(&req, "bad\x00path", .{ .read = true }, &file));
        var long_path: [4097]u8 = @splat('a');
        try std.testing.expectError(error.InvalidArgument, fs.open(&req, &long_path, .{ .read = true }, &file));
        try std.testing.expectError(
            error.InvalidArgument,
            fs.open(&req, "x", .{ .read = false, .write = false }, &file),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.open(&req, "x", .{ .read = true, .exclusive = true }, &file),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.open(&req, "x", .{ .truncate = true }, &file),
        );

        var stat_out: FsStat = .{ .size = 99 };
        try std.testing.expectError(error.InvalidArgument, fs.stat(&req, "", &stat_out));
        try std.testing.expectError(error.InvalidArgument, fs.stat(&req, "bad\x00path", &stat_out));
        try std.testing.expectEqual(@as(u64, 99), stat_out.size);
        try std.testing.expectError(error.InvalidArgument, fs.access(&req, "", .{ .read = true }));
        try std.testing.expectError(error.InvalidArgument, fs.chmod(&req, "", 0o600));
        try std.testing.expectError(error.InvalidArgument, fs.chown(&req, "", 0, 0));
        try std.testing.expectError(error.InvalidArgument, fs.utime(&req, "", .{}));
        try std.testing.expectError(
            error.InvalidArgument,
            fs.utime(&req, "x", .{ .mtime = .{ .sec = 1, .nsec = 1_000_000_000 } }),
        );
        try std.testing.expectError(error.InvalidArgument, fs.link(&req, "", "b"));
        try std.testing.expectError(error.InvalidArgument, fs.link(&req, "a", ""));
        try std.testing.expectError(error.InvalidArgument, fs.mkdir(&req, "", 0o700));
        try std.testing.expectError(error.InvalidArgument, fs.mkdir(&req, "x", 0o10000));
        try std.testing.expectError(error.InvalidArgument, fs.mkdir(&req, "x", std.math.maxInt(u32)));
        try std.testing.expectError(error.InvalidArgument, fs.chmod(&req, "x", 0o10000));
        try std.testing.expectError(error.InvalidArgument, fs.chmod(&req, "x", std.math.maxInt(u32)));
        try std.testing.expectError(
            error.InvalidArgument,
            fs.open(&req, "x", .{ .read = true, .mode = 0o10000 }, &file),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.open(&req, "x", .{ .read = true, .mode = std.math.maxInt(u32) }, &file),
        );
        try std.testing.expectError(error.InvalidArgument, fs.rename(&req, "", "b"));
        try std.testing.expectError(error.InvalidArgument, fs.rename(&req, "a", ""));
        try std.testing.expectError(error.InvalidArgument, fs.unlink(&req, ""));
        try std.testing.expectError(error.InvalidArgument, fs.close(&req, FsFile.invalid));
        try std.testing.expectError(error.InvalidArgument, fs.read(&req, FsFile.invalid, &long_path, 0));
        try std.testing.expectError(error.InvalidArgument, fs.read(&req, FsFile.invalid, &.{}, 0));
        try std.testing.expectError(error.InvalidArgument, fs.write(&req, FsFile.invalid, "x", 0));

        var no_callback_req: FsRequest = .{};
        try std.testing.expectError(error.InvalidArgument, fs.stat(&no_callback_req, "x", &stat_out));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());

        switch (platform.fs.chmod("x", 0o10000)) {
            .failure => |failure| try std.testing.expectEqual(error.InvalidArgument, failure.kind),
            .progress => return error.ExpectedFailure,
        }
        switch (platform.fs.mkdir("x", std.math.maxInt(u32))) {
            .failure => |failure| try std.testing.expectEqual(error.InvalidArgument, failure.kind),
            .progress => return error.ExpectedFailure,
        }
        switch (platform.fs.open("x", .{ .read = true, .mode = 0o10000 }, &file)) {
            .failure => |failure| try std.testing.expectEqual(error.InvalidArgument, failure.kind),
            .progress => return error.ExpectedFailure,
        }
    }
}
