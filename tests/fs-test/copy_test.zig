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
const init_fs = fixture.init_fs;
const temp_path = fixture.temp_path;
const begin = fixture.begin;
const wait_request = fixture.wait_request;
const expect_progress = fixture.expect_progress;
const expect_failure = fixture.expect_failure;
const native_ok = fixture.native_ok;
const open_native = fixture.open_native;
const close_native = fixture.close_native;
const expect_missing = fixture.expect_missing;
const expect_failure_from_result = fixture.expect_failure_from_result;
const expect_progress_from_result = fixture.expect_progress_from_result;
const Probe = fixture.Probe;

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
test "Filesystem copy: copyfile success partial capacity errors and overwrite" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs, io);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "copy", .default_dir);
        const payload = "0123456789abcdef";
        try tmp.dir.writeFile(io, .{ .sub_path = "copy/src.bin", .data = payload });
        const src_path = try temp_path(&tmp, "copy/src.bin");
        defer gpa.free(src_path);
        const dst_path = try temp_path(&tmp, "copy/dst.bin");
        defer gpa.free(dst_path);
        const partial_path = try temp_path(&tmp, "copy/partial.bin");
        defer gpa.free(partial_path);
        const empty_dst_path = try temp_path(&tmp, "copy/empty.bin");
        defer gpa.free(empty_dst_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [7]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, dst_path, &scratch, .{});
        try wait_request(&loop, &probe);
        try expect_progress(&probe, payload.len);
        try std.testing.expectEqual(tempus.FsOp.copyfile, probe.op.?);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(@as(u64, payload.len), probe.transferred);
        try std.testing.expectEqual(std.Thread.getCurrentId(), probe.thread_id);
        var copied: [64]u8 = @splat(0);
        const dst_contents = try tmp.dir.readFile(io, "copy/dst.bin", &copied);
        try std.testing.expectEqualStrings(payload, dst_contents);

        begin(&probe, &req);
        try fs.copyfile(&req, src_path, partial_path, &scratch, .{ .max_bytes = 5 });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 5);
        try std.testing.expectEqual(@as(u64, 5), probe.transferred);
        const partial_contents = try tmp.dir.readFile(io, "copy/partial.bin", &copied);
        try std.testing.expectEqualStrings(payload[0..5], partial_contents);

        begin(&probe, &req);
        try fs.copyfile(&req, src_path, empty_dst_path, &scratch, .{ .max_bytes = 0 });
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
        const empty_contents = try tmp.dir.readFile(io, "copy/empty.bin", &copied);
        try std.testing.expectEqual(@as(usize, 0), empty_contents.len);

        begin(&probe, &req);
        try fs.copyfile(&req, src_path, partial_path, &scratch, .{ .overwrite = false });
        try wait_request(&loop, &probe);
        _ = try expect_failure(&probe, error.AlreadyExists);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
        const kept_contents = try tmp.dir.readFile(io, "copy/partial.bin", &copied);
        try std.testing.expectEqualStrings(payload[0..5], kept_contents);

        begin(&probe, &req);
        try std.testing.expectError(
            error.InvalidArgument,
            fs.copyfile(&req, src_path, src_path, &scratch, .{}),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.copyfile(&req, "", dst_path, &scratch, .{}),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.copyfile(&req, src_path, dst_path, &scratch, .{ .mode = 0o10000 }),
        );
        try std.testing.expectError(
            error.BufferTooSmall,
            fs.copyfile(&req, src_path, dst_path, &.{}, .{}),
        );
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

        const missing_src = try temp_path(&tmp, "copy/missing.bin");
        defer gpa.free(missing_src);
        begin(&probe, &req);
        try fs.copyfile(&req, missing_src, dst_path, &scratch, .{});
        try wait_request(&loop, &probe);
        const failure = try expect_failure(&probe, error.NotFound);
        try std.testing.expect(failure.os.value != 0);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
    }
}

test "Filesystem copy: sendfile offset EOF partial count and validation" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs, io);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "copy", .default_dir);
        const payload = "0123456789abcdef";
        try tmp.dir.writeFile(io, .{ .sub_path = "copy/send_src.bin", .data = payload });
        const src_path = try temp_path(&tmp, "copy/send_src.bin");
        defer gpa.free(src_path);
        const dst_path = try temp_path(&tmp, "copy/send_dst.bin");
        defer gpa.free(dst_path);

        var in_file: FsFile = FsFile.invalid;
        var out_file: FsFile = FsFile.invalid;
        try open_native(src_path, .{ .read = true }, &in_file);
        defer close_native(in_file) catch {}; // Best-effort: test teardown.
        try open_native(dst_path, .{ .write = true, .create = true, .truncate = true }, &out_file);
        defer close_native(out_file) catch {}; // Best-effort: test teardown.

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.sendfile(&req, in_file, out_file, 2, 4, 5, &scratch);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 5);
        try std.testing.expectEqual(tempus.FsOp.sendfile, probe.op.?);
        var expected_plan: tempus.FsPlan = .worker;
        if (comptime builtin.os.tag == .linux) {
            if (loop.backend.active_kind() == .io_uring) expected_plan = .direct;
        }
        try std.testing.expectEqual(expected_plan, probe.plan.?);
        try std.testing.expectEqual(@as(u64, 5), probe.transferred);
        var check: [32]u8 = @splat(0xff);
        const written = try tmp.dir.readFile(io, "copy/send_dst.bin", &check);
        try std.testing.expectEqual(@as(usize, 9), written.len);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, written[0..4]);
        try std.testing.expectEqualStrings("23456", written[4..9]);

        begin(&probe, &req);
        try fs.sendfile(&req, in_file, out_file, 20, 0, 4, &scratch);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 0);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);

        const eof_dst_path = try temp_path(&tmp, "copy/send_eof.bin");
        defer gpa.free(eof_dst_path);
        var eof_file: FsFile = FsFile.invalid;
        try open_native(eof_dst_path, .{ .write = true, .create = true, .truncate = true }, &eof_file);
        defer close_native(eof_file) catch {}; // Best-effort: test teardown.
        begin(&probe, &req);
        try fs.sendfile(&req, in_file, eof_file, 14, 0, 10, &scratch);
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 2);
        try std.testing.expectEqual(@as(u64, 2), probe.transferred);
        const eof_contents = try tmp.dir.readFile(io, "copy/send_eof.bin", &check);
        try std.testing.expectEqualStrings(payload[14..], eof_contents);

        begin(&probe, &req);
        try std.testing.expectError(
            error.InvalidArgument,
            fs.sendfile(&req, FsFile.invalid, out_file, 0, 0, 1, &scratch),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.sendfile(&req, in_file, FsFile.invalid, 0, 0, 1, &scratch),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.sendfile(&req, in_file, out_file, std.math.maxInt(u64), 0, 1, &scratch),
        );
        try std.testing.expectError(
            error.InvalidArgument,
            fs.sendfile(&req, in_file, out_file, 0, 0, std.math.maxInt(u64), &scratch),
        );
        try std.testing.expectError(
            error.BufferTooSmall,
            fs.sendfile(&req, in_file, out_file, 0, 0, 1, &.{}),
        );
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    }
}

test "Filesystem copy: extended transfers plan worker on forced ring without replay" {
    if (comptime builtin.os.tag == .linux) {
        var loop: Loop = undefined;
        loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .force_io_uring },
            .{},
        ) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
        defer loop.deinit(gpa);
        try std.testing.expectEqual(tempus.BackendKind.io_uring, loop.backend.active_kind());
        var exec: Executor = undefined;
        var fs: Fs = undefined;
        try init_fs(&loop, &exec, &fs, io);
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "copy", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "copy/ring_src.bin", .data = "ring" });
        const src_path = try temp_path(&tmp, "copy/ring_src.bin");
        defer gpa.free(src_path);
        const dst_path = try temp_path(&tmp, "copy/ring_dst.bin");
        defer gpa.free(dst_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, dst_path, &scratch, .{});
        try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
        try wait_request(&loop, &probe);
        try expect_progress(&probe, 4);
        try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
        try std.testing.expectEqual(tempus.FsOp.copyfile, probe.op.?);
    }
}

test "Filesystem copy: cancellation backpressure and shutdown drain" {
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
        try tmp.dir.createDir(io, "copy", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "copy/src.bin", .data = "cancel" });
        const src_path = try temp_path(&tmp, "copy/src.bin");
        defer gpa.free(src_path);
        const cancelled_dst = try temp_path(&tmp, "copy/cancelled.bin");
        defer gpa.free(cancelled_dst);
        const first_dst = try temp_path(&tmp, "copy/first.bin");
        defer gpa.free(first_dst);
        const second_dst = try temp_path(&tmp, "copy/second.bin");
        defer gpa.free(second_dst);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, cancelled_dst, &scratch, .{});
        try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fs.cancel(&req));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        _ = try expect_failure(&probe, error.Canceled);
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
        try expect_missing(cancelled_dst);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

        begin(&probe, &req);
        try fs.copyfile(&req, src_path, first_dst, &scratch, .{});
        try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
        var second_probe: Probe = .{};
        var second_req: FsRequest = undefined;
        begin(&second_probe, &second_req);
        try std.testing.expectError(
            error.ConcurrencyUnavailable,
            fs.copyfile(&second_req, src_path, second_dst, &scratch, .{}),
        );
        try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try std.testing.expectEqual(tempus.RequestState.idle, second_req.work.request.load_control_atomic().state);

        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try expect_progress(&probe, "cancel".len);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

        begin(&second_probe, &second_req);
        try fs.copyfile(&second_req, src_path, second_dst, &scratch, .{});
        try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
        try expect_progress(&second_probe, "cancel".len);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());

        exec.shutdown();
        exec.deinit(gpa);
        exec_cleaned = true;
    }
}

test "Filesystem copy: gated worker shutdown drains active copy as canceled" {
    if (comptime platform.is_posix or platform.is_windows) {
        var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
        defer threaded.deinit();
        var entered: support.FutexGate = .{};
        var release: support.FutexGate = .{};
        var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop, gated.io(), .{ .concurrent_limit_max = 1 });
        var exec_cleaned = false;
        defer {
            release.open(io);
            if (!exec_cleaned) {
                exec.shutdown();
                exec.deinit(gpa);
            }
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop, &exec);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "copy", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "copy/src.bin", .data = "drain" });
        const src_path = try temp_path(&tmp, "copy/src.bin");
        defer gpa.free(src_path);
        const dst_path = try temp_path(&tmp, "copy/drained.bin");
        defer gpa.free(dst_path);

        var probe: Probe = .{};
        var req: FsRequest = undefined;
        var scratch: [8]u8 = @splat(0);
        begin(&probe, &req);
        try fs.copyfile(&req, src_path, dst_path, &scratch, .{});
        try std.testing.expect(entered.wait(io, timeout_ns));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try expect_missing(dst_path);

        exec.shutdown();
        try std.testing.expectEqual(tempus.ExecutorLifecycle.stopped, exec.lifecycle());
        try std.testing.expectEqual(@as(u32, 0), exec.active_count());
        try std.testing.expect(req.is_canceled());
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        _ = try expect_failure(&probe, error.Canceled);
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(u64, 0), probe.transferred);
        try expect_missing(dst_path);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());

        release.open(io);
        exec.deinit(gpa);
        exec_cleaned = true;
    }
}

test "Filesystem copy: direct sendfile cancel late partial and drain across chunks" {
    if (comptime builtin.os.tag == .linux) try direct_cases.cancel_late_partial_case();
}

test "Filesystem copy: direct sendfile late error keeps prefix without replay" {
    if (comptime builtin.os.tag == .linux) try direct_cases.late_error_case();
}

test "Filesystem copy: direct sendfile reservation failure rejects without replay" {
    if (comptime builtin.os.tag == .linux) try direct_cases.reservation_failure_case();
}
test "Filesystem copy: forced ring plans sendfile direct and paths on worker" {
    if (comptime builtin.os.tag == .linux) {
        try live_cases.forced_paths_case(.force_io_uring);
    }
}

test "Filesystem copy: forced epoll plans sendfile and paths on worker" {
    if (comptime builtin.os.tag == .linux) {
        try live_cases.forced_paths_case(.force_epoll);
    }
}

test "Filesystem copy: direct sendfile same file overlap stays asynchronous" {
    if (comptime builtin.os.tag == .linux) try live_cases.overlap_case();
}

test "Filesystem copy: overwrite truncates longer destination and keeps no-overwrite" {
    try live_cases.truncation_case();
}

test "Filesystem copy: active worker copyfile cancellation keeps written prefix" {
    try live_cases.worker_cancel_case();
}

test "Filesystem copy: shutdown cooperatively stops active copyfile with prefix" {
    try live_cases.worker_shutdown_case();
}
