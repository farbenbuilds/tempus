const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const fixture = @import("copy_fixture.zig");
const direct_cases = @import("direct_cases.zig");
const live_cases = @import("live_cases.zig");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = fixture.timeout_ns;

const init_loop = fixture.init_loop;
const temp_path = fixture.temp_path;
const begin = fixture.begin;
const wait_request = fixture.wait_request;
const expect_progress = fixture.expect_progress;
const expect_failure = fixture.expect_failure;
const expect_raw_failure = fixture.expect_raw_failure;
const native_ok = fixture.native_ok;
const open_native = fixture.open_native;
const close_native = fixture.close_native;
const current_offset = fixture.current_offset;
const Probe = fixture.Probe;
const Both = fixture.Both;
const TransferState = fixture.TransferState;
const TransferFake = fixture.TransferFake;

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

const win_pointer = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn SetLastError(code: u32) callconv(.winapi) void;
} else struct {};

fn expect_alias_rejected(
    loop: *Loop,
    fs: *Fs,
    req: *FsRequest,
    probe: *Probe,
    scratch: []u8,
    src_path: []const u8,
    alias_path: []const u8,
) !void {
    begin(probe, req);
    try fs.copyfile(req, src_path, alias_path, scratch, .{ .overwrite = true });
    try wait_request(loop, probe);
    _ = try expect_failure(probe, error.InvalidArgument);
    try std.testing.expectEqual(@as(u64, 0), probe.transferred);
}

test "Filesystem copy: overwrite rejects hardlink symlink relative and absolute aliases" {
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
        try tmp.dir.createDir(io, "alias", .default_dir);
        const payload = "0123456789abcdef";
        try tmp.dir.writeFile(io, .{ .sub_path = "alias/src.bin", .data = payload });
        const src_path = try temp_path(&tmp, "alias/src.bin");
        defer gpa.free(src_path);
        const hard_path = try temp_path(&tmp, "alias/hard.bin");
        defer gpa.free(hard_path);
        const sym_path = try temp_path(&tmp, "alias/sym.bin");
        defer gpa.free(sym_path);
        const dotdot_path = try temp_path(&tmp, "alias/../alias/src.bin");
        defer gpa.free(dotdot_path);
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const absolute_path = try std.fs.path.join(gpa, &.{ cwd, src_path });
        defer gpa.free(absolute_path);

        try native_ok(platform.fs.link(src_path, hard_path));
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        try expect_alias_rejected(&loop, &fs, &req, &probe, &scratch, src_path, hard_path);
        try expect_alias_rejected(&loop, &fs, &req, &probe, &scratch, src_path, dotdot_path);
        try expect_alias_rejected(&loop, &fs, &req, &probe, &scratch, src_path, absolute_path);

        var symlink_supported = true;
        tmp.dir.symLink(io, "src.bin", "alias/sym.bin", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => symlink_supported = false,
            else => return err,
        };
        if (symlink_supported) {
            try expect_alias_rejected(&loop, &fs, &req, &probe, &scratch, src_path, sym_path);
        }

        var copied: [64]u8 = @splat(0);
        const contents = try tmp.dir.readFile(io, "alias/src.bin", &copied);
        try std.testing.expectEqualStrings(payload, contents);
    }
}

test "Filesystem copy: copyfile rejects non-regular sources and bounds by initial size" {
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
        try tmp.dir.createDir(io, "bound", .default_dir);
        const payload = "0123456789abcdef";
        try tmp.dir.writeFile(io, .{ .sub_path = "bound/src.bin", .data = payload });
        const src_path = try temp_path(&tmp, "bound/src.bin");
        defer gpa.free(src_path);
        const dst_path = try temp_path(&tmp, "bound/dst.bin");
        defer gpa.free(dst_path);
        const zero_dst = try temp_path(&tmp, "bound/zero.bin");
        defer gpa.free(zero_dst);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, dst_path, &scratch, .{ .max_bytes = 1024 });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, payload.len);
        try std.testing.expectEqual(@as(u64, payload.len), probe.transferred);
        var copied: [64]u8 = @splat(0);
        const contents = try tmp.dir.readFile(io, "bound/dst.bin", &copied);
        try std.testing.expectEqualStrings(payload, contents);

        const special_source = if (comptime builtin.os.tag == .windows) "NUL" else "/dev/zero";
        begin(&probe, &req);
        try fs.copyfile(&req, special_source, zero_dst, &scratch, .{ .max_bytes = 64 });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.NotSupported);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
    }
}

test "Filesystem copy: sendfile preserves output offset and concurrent offsets" {
    if (comptime platform.is_posix or platform.is_windows) {
        var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(2) });
        defer threaded.deinit();
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, threaded.io(), .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "offset", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "offset/a.bin", .data = "AAAA" });
        try tmp.dir.writeFile(io, .{ .sub_path = "offset/b.bin", .data = "BBBB" });
        const a_path = try temp_path(&tmp, "offset/a.bin");
        defer gpa.free(a_path);
        const b_path = try temp_path(&tmp, "offset/b.bin");
        defer gpa.free(b_path);
        const out_path = try temp_path(&tmp, "offset/out.bin");
        defer gpa.free(out_path);

        var a_file: FsFile = FsFile.invalid;
        var b_file: FsFile = FsFile.invalid;
        var out_file: FsFile = FsFile.invalid;
        try open_native(a_path, .{ .read = true }, &a_file);
        defer close_native(a_file) catch {}; // Best-effort: test teardown.
        try open_native(b_path, .{ .read = true }, &b_file);
        defer close_native(b_file) catch {}; // Best-effort: test teardown.
        try open_native(out_path, .{ .write = true, .create = true, .truncate = true }, &out_file);
        defer close_native(out_file) catch {}; // Best-effort: test teardown.

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        var second_probe: Probe = .{};
        var second_req: FsRequest = undefined;
        var second_scratch: [8]u8 = @splat(0);
        try std.testing.expectEqual(@as(u64, 0), try current_offset(out_file));
        begin(&probe, &req);
        try fs.sendfile(&req, a_file, out_file, 0, 4, 4, &scratch);
        begin(&second_probe, &second_req);
        try fs.sendfile(&second_req, b_file, out_file, 0, 16, 4, &second_scratch);
        const both: Both = .{ .first = &probe, .second = &second_probe };
        try support.wait_for(Loop, &loop, io, &both, Both.done, timeout_ns);
        try expect_progress(&probe, 4);
        try expect_progress(&second_probe, 4);
        try std.testing.expectEqual(@as(u64, 0), try current_offset(out_file));

        begin(&probe, &req);
        var retry: fixture.SendfileRetry(Loop, Fs) = .{
            .fs = &fs,
            .req = &req,
            .probe = &probe,
            .loop = &loop,
            .input = a_file,
            .output = out_file,
            .input_offset = 0,
            .output_offset = 0,
            .count = 4,
            .scratch = &scratch,
        };
        try support.retry_backpressure(io, timeout_ns, &retry, @TypeOf(retry).attempt);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 4);
        try std.testing.expectEqual(@as(u64, 0), try current_offset(out_file));

        var check: [32]u8 = @splat(0);
        const written = try tmp.dir.readFile(io, "offset/out.bin", &check);
        try std.testing.expectEqual(@as(usize, 20), written.len);
        try std.testing.expectEqualStrings("AAAA", written[0..4]);
        try std.testing.expectEqualStrings("AAAA", written[4..8]);
        try std.testing.expectEqualStrings("BBBB", written[16..20]);
    }
}

test "Filesystem copy: raw OS codes surface for open read and write failures" {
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
        try tmp.dir.createDir(io, "raw", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "raw/src.bin", .data = "raw" });
        const src_path = try temp_path(&tmp, "raw/src.bin");
        defer gpa.free(src_path);
        const missing_dst = try temp_path(&tmp, "raw/missing_dir/out.bin");
        defer gpa.free(missing_dst);
        const write_only_path = try temp_path(&tmp, "raw/write_only.bin");
        defer gpa.free(write_only_path);
        const read_only_path = try temp_path(&tmp, "raw/read_only.bin");
        defer gpa.free(read_only_path);
        const out_path = try temp_path(&tmp, "raw/out.bin");
        defer gpa.free(out_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, missing_dst, &scratch, .{});
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, error.NotFound);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);

        try tmp.dir.writeFile(io, .{ .sub_path = "raw/write_only.bin", .data = "data" });
        try tmp.dir.writeFile(io, .{ .sub_path = "raw/read_only.bin", .data = "data" });
        var write_only: FsFile = FsFile.invalid;
        var read_only: FsFile = FsFile.invalid;
        var out_file: FsFile = FsFile.invalid;
        try open_native(write_only_path, .{ .read = false, .write = true }, &write_only);
        defer close_native(write_only) catch {}; // Best-effort: test teardown.
        try open_native(read_only_path, .{ .read = true }, &read_only);
        defer close_native(read_only) catch {}; // Best-effort: test teardown.
        try open_native(out_path, .{ .write = true, .create = true, .truncate = true }, &out_file);
        defer close_native(out_file) catch {}; // Best-effort: test teardown.

        const access_failure_kind = if (comptime builtin.os.tag == .windows)
            error.AccessDenied
        else
            error.Os;
        begin(&probe, &req);
        try fs.sendfile(&req, write_only, out_file, 0, 0, 1, &scratch);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, access_failure_kind);

        begin(&probe, &req);
        try fs.sendfile(&req, read_only, read_only, 0, 0, 1, &scratch);
        try wait_request(&loop, &probe);
        _ = try expect_raw_failure(&probe, access_failure_kind);
    }
}

fn file_info_rejects_closed_handle() !void {
    var file: FsFile = FsFile.invalid;
    try native_ok(platform.fs.open("NUL", .{ .read = true }, &file));
    try native_ok(platform.fs.close(file));
    // A stale last error must not mask or replace GetFileType's fresh failure code.
    win_pointer.SetLastError(1234);
    var info: platform.fs.FileInfo = .{};
    switch (platform.fs.file_info(file, &info)) {
        .failure => |failure| {
            try std.testing.expectEqual(error.InvalidArgument, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 6), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

test "Filesystem copy: file info distinguishes GetFileType failure from unknown" {
    if (comptime platform.is_windows) try file_info_rejects_closed_handle();
}

test "Filesystem copy: direct sendfile chunks short reads partial writes and EOF" {
    if (comptime builtin.os.tag == .linux) try direct_cases.chunks_case();
}
test "Filesystem copy: transfer decoding handles zero partial EOF and errors" {
    const transfer = platform.fs.transfer;
    const windows_eof: tempus.Result = .{ .failure = .{
        .kind = error.EndOfStream,
        .os = .{ .domain = .windows, .value = 38 },
    } };
    const denied: tempus.Result = .{ .failure = .{
        .kind = error.AccessDenied,
        .os = .{ .domain = .windows, .value = 5 },
    } };
    const partial: tempus.Result = .{ .progress = .{ .amount = 2 } };
    const posix_zero: tempus.Result = .{ .progress = .{ .amount = 0 } };

    var scratch: [8]u8 = @splat(0xaa);
    var transferred: u64 = 0;

    var zero_state: TransferState = .{ .reads = &.{windows_eof} };
    const zero_result = transfer.run(
        TransferFake,
        &zero_state,
        &zero_state,
        0,
        0,
        4,
        &scratch,
        scratch.len,
        &transferred,
    );
    try std.testing.expectEqual(@as(u64, 0), transferred);
    try std.testing.expectEqual(@as(usize, 1), zero_state.read_index);
    try std.testing.expectEqual(@as(usize, 0), zero_state.written_len);
    switch (zero_result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }

    transferred = 0;
    var posix_zero_state: TransferState = .{ .reads = &.{posix_zero} };
    const posix_zero_result = transfer.run(
        TransferFake,
        &posix_zero_state,
        &posix_zero_state,
        0,
        0,
        4,
        &scratch,
        scratch.len,
        &transferred,
    );
    try std.testing.expectEqual(@as(u64, 0), transferred);
    try std.testing.expectEqual(@as(usize, 1), posix_zero_state.read_index);
    switch (posix_zero_result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }

    transferred = 0;
    var partial_state: TransferState = .{ .reads = &.{ partial, windows_eof } };
    const partial_result = transfer.run(
        TransferFake,
        &partial_state,
        &partial_state,
        0,
        0,
        8,
        &scratch,
        scratch.len,
        &transferred,
    );
    try std.testing.expectEqual(@as(u64, 2), transferred);
    try std.testing.expectEqual(@as(usize, 2), partial_state.read_index);
    try std.testing.expectEqual(@as(usize, 2), partial_state.written_len);
    switch (partial_result) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 2), progress.amount),
        .failure => return error.ExpectedProgress,
    }

    transferred = 0;
    var error_state: TransferState = .{ .reads = &.{denied} };
    const error_result = transfer.run(
        TransferFake,
        &error_state,
        &error_state,
        0,
        0,
        4,
        &scratch,
        scratch.len,
        &transferred,
    );
    try std.testing.expectEqual(@as(u64, 0), transferred);
    try std.testing.expectEqual(@as(usize, 0), error_state.written_len);
    switch (error_result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.AccessDenied, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 5), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

const GatedLoop = tempus.LoopType(support.GatedWakeBackend, *support.Clock);
const GatedExecutor = tempus.ExecutorType(GatedLoop);
const GatedFs = tempus.FsType(GatedLoop);

test "Filesystem copy: sendfile retries backpressure after a completed callback" {
    if (comptime platform.is_posix or platform.is_windows) {
        var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
        defer threaded.deinit();
        var entered: support.FutexGate = .{};
        var release: support.ManualGate = .{};
        var clock: support.Clock = .{};
        var loop: GatedLoop = undefined;
        try loop.init_in_place_with_backend(gpa, &clock, .{
            .wake_entered = &entered,
            .wake_release = &release,
            .wake_io = threaded.io(),
        }, .{});
        defer loop.deinit(gpa);
        var exec: GatedExecutor = undefined;
        try exec.init_in_place(gpa, &loop, threaded.io(), .{ .concurrent_limit_max = 2 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        defer release.open();
        var fs: GatedFs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "lag", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "lag/src.bin", .data = "LAG!" });
        const src_path = try temp_path(&tmp, "lag/src.bin");
        defer gpa.free(src_path);
        const out_path = try temp_path(&tmp, "lag/out.bin");
        defer gpa.free(out_path);
        var in_file: FsFile = FsFile.invalid;
        var out_file: FsFile = FsFile.invalid;
        try open_native(src_path, .{ .read = true }, &in_file);
        defer close_native(in_file) catch {}; // Best-effort: test teardown.
        try open_native(out_path, .{ .write = true, .create = true, .truncate = true }, &out_file);
        defer close_native(out_file) catch {}; // Best-effort: test teardown.

        var first_probe: Probe = .{};
        var first_req: FsRequest = undefined;
        var first_scratch: [4]u8 = @splat(0);
        begin(&first_probe, &first_req);
        try fs.sendfile(&first_req, in_file, out_file, 0, 0, 4, &first_scratch);
        try std.testing.expect(entered.wait(io, timeout_ns));
        try loop.run_now(threaded.io());
        try std.testing.expectEqual(@as(usize, 1), first_probe.calls);
        try expect_progress(&first_probe, 4);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 1), exec.active_count());

        var second_probe: Probe = .{};
        var second_req: FsRequest = undefined;
        var second_scratch: [4]u8 = @splat(0);
        begin(&second_probe, &second_req);
        const second_generation = second_req.work.request.hot.generation;
        const second_sequence = second_req.work.request.hot.sequence;
        const second_owner = second_req.work.request.owner_loop;
        try std.testing.expectError(
            error.ConcurrencyUnavailable,
            fs.sendfile(&second_req, in_file, out_file, 0, 4, 4, &second_scratch),
        );
        try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
        try std.testing.expectEqual(
            tempus.RequestState.idle,
            second_req.work.request.load_control_atomic().state,
        );
        try std.testing.expectEqual(second_generation, second_req.work.request.hot.generation);
        try std.testing.expectEqual(second_sequence, second_req.work.request.hot.sequence);
        try std.testing.expectEqual(second_owner, second_req.work.request.owner_loop);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

        release.open();
        var retry: fixture.SendfileRetry(GatedLoop, GatedFs) = .{
            .fs = &fs,
            .req = &second_req,
            .probe = &second_probe,
            .loop = &loop,
            .input = in_file,
            .output = out_file,
            .input_offset = 0,
            .output_offset = 4,
            .count = 4,
            .scratch = &second_scratch,
        };
        try support.retry_backpressure(io, timeout_ns, &retry, @TypeOf(retry).attempt);
        try support.wait_for(GatedLoop, &loop, threaded.io(), &second_probe, Probe.done, timeout_ns);
        try expect_progress(&second_probe, 4);
        try std.testing.expectEqual(@as(u64, 0), try current_offset(out_file));
        var check: [8]u8 = @splat(0);
        const written = try tmp.dir.readFile(io, "lag/out.bin", &check);
        try std.testing.expectEqualStrings("LAG!LAG!", written);
    }
}

test "Filesystem copy: worker transfer cancellation stops between chunks" {
    try live_cases.transfer_cancel_case();
}
test "Filesystem copy: worker progress stays coherent under writer preemption" {
    try live_cases.progress_preemption_case();
}
