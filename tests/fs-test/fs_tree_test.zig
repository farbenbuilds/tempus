const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fixture = @import("../support/fs_tree_fixture.zig");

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
const WalkEntry = tempus.FsWalkEntry;
const WalkOptions = tempus.FsWalkOptions;

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.FsOp = null,
    plan: ?tempus.FsPlan = null,
    canceled: bool = false,
    transferred: u64 = 0,
    entries: usize = 0,
    path_bytes: usize = 0,
    thread_id: std.Thread.Id = 0,

    fn callback(req: *FsRequest) void {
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

fn init_fs(loop: *Loop, exec: *Executor, fs: *Fs) !void {
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 4 });
    try fs.init_in_place(loop, exec);
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const joined = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
    if (comptime builtin.os.tag == .windows) {
        for (joined) |*byte| {
            if (byte.* == '/') byte.* = '\\';
        }
    }
    return joined;
}

fn begin(probe: *Probe, req: *FsRequest) void {
    probe.* = .{};
    req.init_in_place(Probe.callback, probe);
}

fn wait_request(loop: *Loop, probe: *Probe) !void {
    try support.wait_for(Loop, loop, io, probe, Probe.done, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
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

fn find_entry(entries: []const WalkEntry, parts: []const []const u8) ?WalkEntry {
    var suffix_buf: [256]u8 = undefined;
    var suffix_len: usize = 0;
    for (parts, 0..) |part, part_index| {
        if (part_index > 0) {
            suffix_buf[suffix_len] = std.fs.path.sep;
            suffix_len += 1;
        }
        @memcpy(suffix_buf[suffix_len .. suffix_len + part.len], part);
        suffix_len += part.len;
    }
    const suffix = suffix_buf[0..suffix_len];
    var index: usize = 0;
    while (index < entries.len) : (index += 1) {
        const entry = entries[index];
        if (!std.mem.endsWith(u8, entry.path, suffix)) continue;
        return entry;
    }
    return null;
}

fn create_tree(tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDir(io, "tree", .default_dir);
    try tmp.dir.createDir(io, "tree/sub", .default_dir);
    try tmp.dir.createDir(io, "tree/sub/deep", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/sub/b.txt", .data = "bb" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/sub/deep/c.txt", .data = "ccc" });
}

test "Filesystem tree: regular file realpath capacities and missing path failures" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "tree", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/target.txt", .data = "target" });
        const target_path = try temp_path(&tmp, "tree/target.txt");
        defer gpa.free(target_path);
        const missing_path = try temp_path(&tmp, "tree/missing");
        defer gpa.free(missing_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var link_buffer: [64]u8 = @splat(0);
        var resolved: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, target_path, &resolved);
        try wait_request(&loop, &probe);
        const resolved_len: usize = @intCast(try expect_progress_amount(&probe));
        try std.testing.expectEqual(tempus.FsOp.realpath, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, resolved_len), probe.transferred);
        try std.testing.expect(std.fs.path.isAbsolute(resolved[0..resolved_len]));
        try std.testing.expect(std.mem.endsWith(u8, resolved[0..resolved_len], "target.txt"));
        try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
        const resolved_slice = resolved[0..resolved_len];

        var short_real: [3]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, target_path, &short_real);
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.BufferTooSmall);
        try std.testing.expectEqual(@as(u64, short_real.len), probe.transferred);
        try std.testing.expectEqualSlices(u8, resolved_slice[0..short_real.len], short_real[0..]);

        begin(&probe, &req);
        try fs.realpath(&req, missing_path, &resolved);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);

        begin(&probe, &req);
        try fs.readlink(&req, missing_path, &link_buffer);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);

        begin(&probe, &req);
        try std.testing.expectError(error.InvalidArgument, fs.readlink(&req, "", &link_buffer));
        try std.testing.expectError(error.BufferTooSmall, fs.readlink(&req, target_path, &.{}));
        try std.testing.expectError(error.InvalidArgument, fs.realpath(&req, "", &resolved));
        try std.testing.expectError(error.BufferTooSmall, fs.realpath(&req, target_path, &.{}));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    }
}

test "Filesystem tree: symlink readlink and realpath capacities and failures" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "tree", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/target.txt", .data = "target" });
        tmp.dir.symLink(io, "target.txt", "tree/link.txt", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
            else => return err,
        };
        const link_path = try temp_path(&tmp, "tree/link.txt");
        defer gpa.free(link_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var link_buffer: [64]u8 = @splat(0);
        begin(&probe, &req);
        try fs.readlink(&req, link_path, &link_buffer);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, "target.txt".len);
        try std.testing.expectEqual(tempus.FsOp.readlink, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, "target.txt".len), probe.transferred);
        try std.testing.expectEqualStrings("target.txt", link_buffer[0.."target.txt".len]);
        try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);

        var short_link: [4]u8 = @splat(0);
        begin(&probe, &req);
        try fs.readlink(&req, link_path, &short_link);
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.BufferTooSmall);
        try std.testing.expectEqual(@as(u64, short_link.len), probe.transferred);
        try std.testing.expectEqualStrings("targ", short_link[0..]);

        var resolved: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, link_path, &resolved);
        try wait_request(&loop, &probe);
        const resolved_len: usize = @intCast(try expect_progress_amount(&probe));
        try std.testing.expectEqual(tempus.FsOp.realpath, probe.op.?);
        try std.testing.expectEqual(@as(u64, resolved_len), probe.transferred);
        try std.testing.expect(std.fs.path.isAbsolute(resolved[0..resolved_len]));
        try std.testing.expect(std.mem.endsWith(u8, resolved[0..resolved_len], "target.txt"));
        const resolved_slice = resolved[0..resolved_len];

        var short_real: [3]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, link_path, &short_real);
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.BufferTooSmall);
        try std.testing.expectEqual(@as(u64, short_real.len), probe.transferred);
        try std.testing.expectEqualSlices(u8, resolved_slice[0..short_real.len], short_real[0..]);
    }
}

test "Filesystem tree: windows junction readlink realpath exact target and prefix capacity" {
    if (comptime platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "tree", .default_dir);
        try tmp.dir.createDir(io, "tree/target_dir", .default_dir);
        try tmp.dir.createDir(io, "tree/junction_dir", .default_dir);
        const junction_rel = try temp_path(&tmp, "tree/junction_dir");
        defer gpa.free(junction_rel);
        const target_rel = try temp_path(&tmp, "tree/target_dir");
        defer gpa.free(target_rel);
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const target_abs = try std.fs.path.join(gpa, &.{ cwd, target_rel });
        defer gpa.free(target_abs);
        try fixture.create_junction(junction_rel, target_abs);
        errdefer fixture.remove_junction(junction_rel) catch {}; // Best-effort: preserve the original test error.

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var link_buffer: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.readlink(&req, junction_rel, &link_buffer);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, target_abs.len);
        try std.testing.expectEqual(tempus.FsOp.readlink, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, target_abs.len), probe.transferred);
        try std.testing.expectEqualStrings(target_abs, link_buffer[0..target_abs.len]);

        var resolved: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, junction_rel, &resolved);
        try wait_request(&loop, &probe);
        const resolved_len: usize = @intCast(try expect_progress_amount(&probe));
        try std.testing.expectEqual(tempus.FsOp.realpath, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, resolved_len), probe.transferred);
        try std.testing.expectEqualStrings(target_abs, resolved[0..resolved_len]);

        const capacities = [_]usize{ 1, 2, 3 };
        for (capacities) |capacity| {
            var short_link: [4]u8 = @splat(0xaa);
            begin(&probe, &req);
            try fs.readlink(&req, junction_rel, short_link[0..capacity]);
            try wait_request(&loop, &probe);
            _ = try expect_failure(&probe, error.BufferTooSmall);
            try std.testing.expectEqual(@as(u64, capacity), probe.transferred);
            try std.testing.expectEqualSlices(u8, target_abs[0..capacity], short_link[0..capacity]);

            var short_real: [4]u8 = @splat(0xaa);
            begin(&probe, &req);
            try fs.realpath(&req, junction_rel, short_real[0..capacity]);
            try wait_request(&loop, &probe);
            _ = try expect_failure(&probe, error.BufferTooSmall);
            try std.testing.expectEqual(@as(u64, capacity), probe.transferred);
            try std.testing.expectEqualSlices(u8, resolved[0..capacity], short_real[0..capacity]);
        }
        try fixture.remove_junction(junction_rel);
    }
}

fn expect_progress_amount(probe: *const Probe) !u64 {
    const result = probe.result orelse return error.MissingResult;
    return switch (result) {
        .progress => |progress| progress.amount,
        .failure => error.ExpectedProgress,
    };
}

test "Filesystem tree: recursive walk entries paths scratch and partial capacity" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try create_tree(&tmp);
        const root = try temp_path(&tmp, "tree");
        defer gpa.free(root);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var entries: [16]WalkEntry = @splat(.{});
        var path_buffer: [2048]u8 = @splat(0);
        var scratch: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, root, &path_buffer, &entries, &scratch, .{
            .max_depth = 8,
            .include_root = true,
        });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 6);
        try std.testing.expectEqual(tempus.FsOp.walk, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(usize, 6), probe.entries);
        const used = entries[0..probe.entries];
        try std.testing.expectEqual(@as(usize, 6), used.len);
        var total_path_bytes: usize = 0;
        for (used) |entry| total_path_bytes += entry.path.len;
        try std.testing.expectEqual(total_path_bytes, probe.path_bytes);

        const root_entry = find_entry(used, &.{"tree"}) orelse return error.MissingEntry;
        try std.testing.expectEqual(tempus.FsFileKind.directory, root_entry.kind);
        try std.testing.expectEqual(@as(u16, 0), root_entry.depth);
        const file_entry = find_entry(used, &.{ "tree", "a.txt" }) orelse return error.MissingEntry;
        try std.testing.expectEqual(tempus.FsFileKind.file, file_entry.kind);
        try std.testing.expectEqual(@as(u16, 1), file_entry.depth);
        try std.testing.expectEqualStrings("a.txt", file_entry.name);
        const sub_entry = find_entry(used, &.{ "tree", "sub" }) orelse return error.MissingEntry;
        try std.testing.expectEqual(tempus.FsFileKind.directory, sub_entry.kind);
        const deep_file = find_entry(used, &.{ "tree", "sub", "deep", "c.txt" }) orelse return error.MissingEntry;
        try std.testing.expectEqual(tempus.FsFileKind.file, deep_file.kind);
        try std.testing.expectEqual(@as(u16, 3), deep_file.depth);
        try std.testing.expectEqualStrings("c.txt", deep_file.name);

        var partial_entries: [3]WalkEntry = @splat(.{});
        var partial_paths: [2048]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, root, &partial_paths, &partial_entries, &scratch, .{
            .max_depth = 8,
            .include_root = true,
        });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.BufferTooSmall);
        try std.testing.expectEqual(@as(usize, 3), probe.entries);
        try std.testing.expect(probe.path_bytes > 0);
        var partial_bytes: usize = 0;
        for (partial_entries[0..probe.entries]) |entry| partial_bytes += entry.path.len;
        try std.testing.expectEqual(partial_bytes, probe.path_bytes);
        try std.testing.expect(find_entry(partial_entries[0..probe.entries], &.{ "tree", "a.txt" }) != null or
            find_entry(partial_entries[0..probe.entries], &.{ "tree", "sub" }) != null);

        var tiny_storage: [2048]u8 = @splat(0);
        const tiny_paths = tiny_storage[0 .. root.len + 2];
        begin(&probe, &req);
        try fs.walk(&req, root, tiny_paths, &entries, &scratch, .{ .include_root = true });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.BufferTooSmall);
        try std.testing.expect(probe.entries >= 1);
        try std.testing.expect(probe.path_bytes <= tiny_paths.len);

        var bounded_entries: [16]WalkEntry = @splat(.{});
        begin(&probe, &req);
        try fs.walk(&req, root, &path_buffer, &bounded_entries, &scratch, .{
            .max_depth = 1,
            .include_root = false,
        });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 2);
        const shallow = bounded_entries[0..probe.entries];
        try std.testing.expectEqual(@as(usize, 2), shallow.len);
        try std.testing.expectEqual(@as(u16, 1), shallow[0].depth);
        try std.testing.expectEqual(@as(u16, 1), shallow[1].depth);
        _ = find_entry(shallow, &.{ "tree", "a.txt" }) orelse return error.MissingEntry;
        _ = find_entry(shallow, &.{ "tree", "sub" }) orelse return error.MissingEntry;

        begin(&probe, &req);
        try std.testing.expectError(error.InvalidArgument, fs.walk(&req, "", &path_buffer, &entries, &scratch, .{}));
        try std.testing.expectError(
            error.InvalidArgument,
            fs.walk(&req, root, &path_buffer, &entries, &scratch, .{ .max_depth = 0 }),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.walk(&req, root, &path_buffer, &entries, &scratch, .{
                .max_depth = tempus.FsMaxWalkDepth + 1,
            }),
        );
        try std.testing.expectError(
            error.BufferTooSmall,
            fs.walk(&req, root, &path_buffer, &entries, &.{}, .{}),
        );
        try std.testing.expectError(
            error.BufferTooSmall,
            fs.walk(&req, root, &.{}, &entries, &scratch, .{}),
        );
        try std.testing.expectError(
            error.BufferTooSmall,
            fs.walk(&req, root, &path_buffer, &.{}, &scratch, .{}),
        );
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    }
}

test "Filesystem tree: walk queued cancellation keeps zero partial entries" {
    if (comptime platform.is_posix or platform.is_windows) {
        var deferred = support.DeferredIo.init(gpa, io, .{});
        defer deferred.deinit();
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, deferred.io(), .{ .concurrent_limit_max = 1 });
        var exec_cleaned = false;
        defer {
            if (!exec_cleaned) {
                exec.shutdown();
                exec.deinit(gpa);
            }
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try create_tree(&tmp);
        const root = try temp_path(&tmp, "tree");
        defer gpa.free(root);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var entries: [16]WalkEntry = @splat(.{});
        var path_buffer: [2048]u8 = @splat(0);
        var scratch: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, root, &path_buffer, &entries, &scratch, .{ .include_root = true });
        try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fs.cancel(&req));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        _ = try expect_failure(&probe, error.Canceled);
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(usize, 0), probe.entries);
        try std.testing.expectEqual(@as(usize, 0), probe.path_bytes);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

        exec.shutdown();
        exec.deinit(gpa);
        exec_cleaned = true;
    }
}
