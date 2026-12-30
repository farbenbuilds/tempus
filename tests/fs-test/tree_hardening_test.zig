const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fixture = @import("../support/fs_tree_fixture.zig");
const seams = @import("../support/fs_tree_seams.zig");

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

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.FsOp = null,
    plan: ?tempus.FsPlan = null,
    transferred: u64 = 0,
    entries: usize = 0,
    path_bytes: usize = 0,

    fn callback(req: *FsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.op = req.op();
        self.plan = req.plan();
        self.transferred = req.transferred();
        self.entries = req.entry_count();
        self.path_bytes = req.path_bytes();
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

fn expect_progress_amount(probe: *const Probe) !u64 {
    const result = probe.result orelse return error.MissingResult;
    return switch (result) {
        .progress => |progress| progress.amount,
        .failure => error.ExpectedProgress,
    };
}

fn find_suffix(entries: []const WalkEntry, suffix: []const u8) ?WalkEntry {
    var index: usize = 0;
    while (index < entries.len) : (index += 1) {
        if (std.mem.endsWith(u8, entries[index].path, suffix)) return entries[index];
    }
    return null;
}

fn find_parts(entries: []const WalkEntry, parts: []const []const u8) ?WalkEntry {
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
    return find_suffix(entries, suffix_buf[0..suffix_len]);
}

test "Filesystem tree: realpath capacity prefixes and raw missing path errors" {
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
        var resolved: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, target_path, &resolved);
        try wait_request(&loop, &probe);
        const resolved_len: usize = @intCast(try expect_progress_amount(&probe));
        try std.testing.expectEqual(tempus.FsOp.realpath, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expect(std.fs.path.isAbsolute(resolved[0..resolved_len]));
        const full = resolved[0..resolved_len];
        try std.testing.expect(std.mem.endsWith(u8, full, "target.txt"));

        const capacities = [_]usize{ 1, 2, 3 };
        for (capacities) |capacity| {
            var short_buffer: [8]u8 = @splat(0xaa);
            begin(&probe, &req);
            try fs.realpath(&req, target_path, short_buffer[0..capacity]);
            try wait_request(&loop, &probe);
            _ = try expect_failure(&probe, error.BufferTooSmall);
            try std.testing.expectEqual(@as(u64, capacity), probe.transferred);
            try std.testing.expectEqualSlices(u8, full[0..capacity], short_buffer[0..capacity]);
        }

        begin(&probe, &req);
        try fs.realpath(&req, missing_path, &resolved);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);

        var link_buffer: [64]u8 = @splat(0);
        begin(&probe, &req);
        try fs.readlink(&req, missing_path, &link_buffer);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);

        var entries: [4]WalkEntry = @splat(.{});
        var path_buffer: [256]u8 = @splat(0);
        var walk_scratch: [512]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, missing_path, &path_buffer, &entries, &walk_scratch, .{});
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);
        try std.testing.expectEqual(@as(usize, 0), probe.entries);
    }
}

test "Filesystem tree: symlink realpath capacity prefixes" {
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
        var resolved: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.realpath(&req, link_path, &resolved);
        try wait_request(&loop, &probe);
        const resolved_len: usize = @intCast(try expect_progress_amount(&probe));
        try std.testing.expectEqual(tempus.FsOp.realpath, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, resolved_len), probe.transferred);
        try std.testing.expect(std.fs.path.isAbsolute(resolved[0..resolved_len]));
        const full = resolved[0..resolved_len];
        try std.testing.expect(std.mem.endsWith(u8, full, "target.txt"));

        const capacities = [_]usize{ 1, 2, 3 };
        for (capacities) |capacity| {
            var short_buffer: [8]u8 = @splat(0xaa);
            begin(&probe, &req);
            try fs.realpath(&req, link_path, short_buffer[0..capacity]);
            try wait_request(&loop, &probe);
            _ = try expect_failure(&probe, error.BufferTooSmall);
            try std.testing.expectEqual(@as(u64, capacity), probe.transferred);
            try std.testing.expectEqualSlices(u8, full[0..capacity], short_buffer[0..capacity]);
        }
    }
}

test "Filesystem tree: walk reports directory links without descent and trailing separator root" {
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

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "tree", .default_dir);
        try tmp.dir.createDir(io, "tree/target_dir", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/target_dir/inside.txt", .data = "inside" });
        try tmp.dir.createDir(io, "tree/sub", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/sub/b.txt", .data = "bb" });
        const root = try temp_path(&tmp, "tree");
        defer gpa.free(root);
        const root_slash = try std.fmt.allocPrint(gpa, "{s}{c}", .{ root, std.fs.path.sep });
        defer gpa.free(root_slash);

        var link_supported = true;
        tmp.dir.symLink(io, "target_dir", "tree/link_dir", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => link_supported = false,
            else => return err,
        };

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var entries: [16]WalkEntry = @splat(.{});
        var path_buffer: [2048]u8 = @splat(0);
        var scratch: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, root, &path_buffer, &entries, &scratch, .{
            .max_depth = 8,
            .include_root = false,
        });
        try wait_request(&loop, &probe);
        const tree_entries = entries[0..probe.entries];
        if (link_supported) {
            const link_entry = find_parts(tree_entries, &.{ "tree", "link_dir" }) orelse return error.MissingEntry;
            try std.testing.expectEqual(tempus.FsFileKind.symlink, link_entry.kind);
            try std.testing.expect(find_parts(tree_entries, &.{ "link_dir", "inside.txt" }) == null);
        }

        begin(&probe, &req);
        try fs.walk(&req, root_slash, &path_buffer, &entries, &scratch, .{
            .max_depth = 2,
            .include_root = true,
        });
        try wait_request(&loop, &probe);
        const root_entries = entries[0..probe.entries];
        const root_entry = find_suffix(root_entries, root_slash) orelse return error.MissingEntry;
        try std.testing.expectEqual(@as(u16, 0), root_entry.depth);
        try std.testing.expectEqual(tempus.FsFileKind.directory, root_entry.kind);
        try std.testing.expectEqualStrings("tree", root_entry.name);
    }
}

test "Filesystem tree: windows junction walk skips target and copyfile rejects alias" {
    if (comptime platform.is_windows) {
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

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "tree", .default_dir);
        try tmp.dir.createDir(io, "tree/real_dir", .default_dir);
        try tmp.dir.createDir(io, "tree/junction_dir", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/real_dir/original.txt", .data = "original" });
        try tmp.dir.writeFile(io, .{ .sub_path = "tree/real_dir/inside.txt", .data = "inside" });
        const junction_rel = try temp_path(&tmp, "tree/junction_dir");
        defer gpa.free(junction_rel);
        const target_rel = try temp_path(&tmp, "tree/real_dir");
        defer gpa.free(target_rel);
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const target_abs = try std.fs.path.join(gpa, &.{ cwd, target_rel });
        defer gpa.free(target_abs);
        try fixture.create_junction(junction_rel, target_abs);
        errdefer fixture.remove_junction(junction_rel) catch {}; // Best-effort: preserve the original test error.

        const root = try temp_path(&tmp, "tree");
        defer gpa.free(root);
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var entries: [16]WalkEntry = @splat(.{});
        var path_buffer: [2048]u8 = @splat(0);
        var scratch: [4096]u8 = @splat(0);
        begin(&probe, &req);
        try fs.walk(&req, root, &path_buffer, &entries, &scratch, .{ .max_depth = 8 });
        try wait_request(&loop, &probe);
        try std.testing.expectEqual(@as(usize, 4), probe.entries);
        const tree_entries = entries[0..probe.entries];
        const link_entry = find_parts(tree_entries, &.{ "tree", "junction_dir" }) orelse return error.MissingEntry;
        try std.testing.expectEqual(tempus.FsFileKind.symlink, link_entry.kind);
        try std.testing.expect(find_parts(tree_entries, &.{ "junction_dir", "inside.txt" }) == null);
        try std.testing.expect(find_parts(tree_entries, &.{ "junction_dir", "original.txt" }) == null);
        _ = find_parts(tree_entries, &.{ "real_dir", "original.txt" }) orelse return error.MissingEntry;

        const source_path = try temp_path(&tmp, "tree/real_dir/original.txt");
        defer gpa.free(source_path);
        const alias_path = try temp_path(&tmp, "tree/junction_dir/original.txt");
        defer gpa.free(alias_path);
        var copy_scratch: [64]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, source_path, alias_path, &copy_scratch, .{ .overwrite = true });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.InvalidArgument);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
        begin(&probe, &req);
        try fs.copyfile(&req, alias_path, source_path, &copy_scratch, .{ .overwrite = true });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.InvalidArgument);
        var contents: [32]u8 = undefined;
        const kept = try tmp.dir.readFile(io, "tree/real_dir/original.txt", &contents);
        try std.testing.expectEqualStrings("original", kept);
        try fixture.remove_junction(junction_rel);
    }
}

test "Filesystem path: native finish preserves prefixes and rejects truncation" {
    if (comptime platform.is_posix or platform.is_windows) try seams.native_finish_boundaries();
}

test "Filesystem path: posix native readlink boundary is not silent success" {
    if (comptime platform.is_posix) try seams.posix_readlink_boundary();
}

test "Filesystem path: windows reparse target validates lengths units and prefixes" {
    if (comptime platform.is_windows) try seams.windows_reparse_validation();
}

test "Filesystem path: windows wide conversion truncates long paths and surrogates" {
    if (comptime platform.is_windows) try seams.windows_wide_conversion();
}

test "Filesystem tree: native record names and dirent lengths validate" {
    if (comptime platform.is_windows or platform.is_linux) try seams.native_record_validation();
}

test "Filesystem path: nt namespace prefixes normalize to drive and unc forms" {
    var drive = "C:\\dir\\file".*;
    try std.testing.expectEqualStrings(
        "C:\\dir\\file",
        tempus.platform.fs.normalize_nt_path_in_place(&drive),
    );
    var unc = "\\\\?\\UNC\\server\\share\\file".*;
    try std.testing.expectEqualStrings(
        "\\\\server\\share\\file",
        tempus.platform.fs.normalize_nt_path_in_place(&unc),
    );
    var verbatim = "\\\\?\\C:\\dir\\file".*;
    try std.testing.expectEqualStrings(
        "C:\\dir\\file",
        tempus.platform.fs.normalize_nt_path_in_place(&verbatim),
    );
    var nt = "\\??\\C:\\dir\\file".*;
    try std.testing.expectEqualStrings(
        "C:\\dir\\file",
        tempus.platform.fs.normalize_nt_path_in_place(&nt),
    );
}

test "Filesystem tree: unknown dirent types resolve through stat mode" {
    const classify = tempus.platform.fs.classify_dirent_kind;
    try std.testing.expectEqual(tempus.FsFileKind.directory, classify(4, null));
    try std.testing.expectEqual(tempus.FsFileKind.file, classify(8, null));
    try std.testing.expectEqual(tempus.FsFileKind.symlink, classify(10, null));
    try std.testing.expectEqual(tempus.FsFileKind.unknown, classify(0, null));
    try std.testing.expectEqual(tempus.FsFileKind.directory, classify(0, 0o040755));
    try std.testing.expectEqual(tempus.FsFileKind.file, classify(0, 0o100644));
    try std.testing.expectEqual(tempus.FsFileKind.symlink, classify(0, 0o120777));
    try std.testing.expectEqual(tempus.FsFileKind.character_device, classify(0, 0o020600));
}
