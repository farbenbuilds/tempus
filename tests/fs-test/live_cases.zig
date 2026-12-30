const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fixture = @import("copy_fixture.zig");

const platform = fixture.platform;
const gpa = fixture.gpa;
const io = fixture.io;
const Loop = fixture.Loop;
const Executor = tempus.ExecutorType(Loop);
const Fs = tempus.FsType(Loop);
const FsRequest = tempus.FsRequest;
const FsFile = tempus.FsFile;
const Probe = fixture.Probe;

fn init_auto(loop: *Loop, exec: *Executor, fs: *Fs, exec_io: std.Io, limit: u32) !void {
    try fixture.init_loop(loop);
    try exec.init_in_place(gpa, loop, exec_io, .{ .concurrent_limit_max = limit });
    try fs.init_in_place(loop, exec);
}

pub fn forced_paths_case(preference: tempus.LinuxBackendPreference) !void {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var loop: Loop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{},
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit(gpa);
    const expected_kind: tempus.BackendKind = if (preference == .force_io_uring)
        .io_uring
    else
        .epoll;
    try std.testing.expectEqual(expected_kind, loop.backend.active_kind());
    const sendfile_plan: tempus.FsPlan = if (preference == .force_io_uring)
        .direct
    else
        .worker;

    var exec: Executor = undefined;
    var fs: Fs = undefined;
    try fixture.init_fs(&loop, &exec, &fs, io);
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "forced", .default_dir);
    const payload = "0123456789";
    try tmp.dir.writeFile(io, .{ .sub_path = "forced/src.bin", .data = payload });
    const src_path = try fixture.temp_path(&tmp, "forced/src.bin");
    defer gpa.free(src_path);
    const copy_dst = try fixture.temp_path(&tmp, "forced/copy.bin");
    defer gpa.free(copy_dst);
    const send_dst = try fixture.temp_path(&tmp, "forced/send.bin");
    defer gpa.free(send_dst);
    const missing_path = try fixture.temp_path(&tmp, "forced/missing");
    defer gpa.free(missing_path);
    const root_path = try fixture.temp_path(&tmp, "forced");
    defer gpa.free(root_path);

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [2]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.copyfile(&req, src_path, copy_dst, &scratch, .{});
    try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
    try fixture.wait_request(&loop, &probe);
    try fixture.expect_progress(&probe, payload.len);
    try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);

    var in_file: FsFile = FsFile.invalid;
    var out_file: FsFile = FsFile.invalid;
    try fixture.open_native(src_path, .{ .read = true }, &in_file);
    defer fixture.close_native(in_file) catch {}; // Best-effort: test teardown.
    try fixture.open_native(
        send_dst,
        .{ .write = true, .create = true, .truncate = true },
        &out_file,
    );
    defer fixture.close_native(out_file) catch {}; // Best-effort: test teardown.
    fixture.begin(&probe, &req);
    try fs.sendfile(&req, in_file, out_file, 1, 2, 4, &scratch);
    try std.testing.expectEqual(sendfile_plan, req.plan());
    try fixture.wait_request(&loop, &probe);
    try fixture.expect_progress(&probe, 4);
    try std.testing.expectEqual(sendfile_plan, probe.plan.?);
    var check: [16]u8 = @splat(0);
    const written = try tmp.dir.readFile(io, "forced/send.bin", &check);
    try std.testing.expectEqual(@as(usize, 6), written.len);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, '1', '2', '3', '4' }, written);

    var resolved: [4096]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.realpath(&req, src_path, &resolved);
    try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
    try fixture.wait_request(&loop, &probe);
    const resolved_len: usize = @intCast(try fixture.expect_progress_amount(&probe));
    try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved[0..resolved_len], "src.bin"));

    var entries: [8]tempus.FsWalkEntry = @splat(.{});
    var path_buffer: [1024]u8 = @splat(0);
    var walk_scratch: [2048]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.walk(
        &req,
        root_path,
        &path_buffer,
        &entries,
        &walk_scratch,
        .{ .max_depth = 4, .include_root = true },
    );
    try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
    try fixture.wait_request(&loop, &probe);
    try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
    try std.testing.expect(probe.entries > 0);

    var link_buffer: [64]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.readlink(&req, missing_path, &link_buffer);
    try std.testing.expectEqual(tempus.FsPlan.worker, req.plan());
    try fixture.wait_request(&loop, &probe);
    const missing_failure = try fixture.expect_raw_failure(&probe, error.NotFound);
    try std.testing.expectEqual(tempus.FsPlan.worker, probe.plan.?);
    try std.testing.expect(missing_failure.os.value != 0);
}

pub fn overlap_case() !void {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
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
    var exec: Executor = undefined;
    var fs: Fs = undefined;
    try fixture.init_fs(&loop, &exec, &fs, io);
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "overlap", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "overlap/same.bin", .data = "0123456789" });
    const same_path = try fixture.temp_path(&tmp, "overlap/same.bin");
    defer gpa.free(same_path);
    var file: FsFile = FsFile.invalid;
    try fixture.open_native(
        same_path,
        .{ .read = true, .write = true, .create = true, .truncate = false },
        &file,
    );
    defer fixture.close_native(file) catch {}; // Best-effort: test teardown.

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [2]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.sendfile(&req, file, file, 0, 2, 4, &scratch);
    try std.testing.expectEqual(tempus.FsPlan.direct, req.plan());
    try fixture.wait_request(&loop, &probe);
    try fixture.expect_progress(&probe, 4);
    var check: [16]u8 = @splat(0);
    const written = try tmp.dir.readFile(io, "overlap/same.bin", &check);
    try std.testing.expectEqualStrings("0101016789", written);

    fixture.begin(&probe, &req);
    try std.testing.expectError(
        error.InvalidArgument,
        fs.copyfile(&req, same_path, same_path, &scratch, .{}),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

pub fn truncation_case() !void {
    if (comptime !(platform.is_posix or platform.is_windows)) return error.SkipZigTest;
    var loop: Loop = undefined;
    var exec: Executor = undefined;
    var fs: Fs = undefined;
    try init_auto(&loop, &exec, &fs, io, 2);
    defer loop.deinit(gpa);
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "truncate", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "truncate/src.bin", .data = "abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "truncate/dst.bin", .data = "0123456789" });
    const src_path = try fixture.temp_path(&tmp, "truncate/src.bin");
    defer gpa.free(src_path);
    const dst_path = try fixture.temp_path(&tmp, "truncate/dst.bin");
    defer gpa.free(dst_path);

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [2]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.copyfile(&req, src_path, dst_path, &scratch, .{ .overwrite = true });
    try fixture.wait_request(&loop, &probe);
    try fixture.expect_progress(&probe, 3);
    var check: [32]u8 = @splat(0);
    const truncated = try tmp.dir.readFile(io, "truncate/dst.bin", &check);
    try std.testing.expectEqualStrings("abc", truncated);

    try tmp.dir.writeFile(io, .{ .sub_path = "truncate/dst.bin", .data = "longercontent" });
    fixture.begin(&probe, &req);
    try fs.copyfile(&req, src_path, dst_path, &scratch, .{ .overwrite = false });
    try fixture.wait_request(&loop, &probe);
    _ = try fixture.expect_failure(&probe, error.AlreadyExists);
    try std.testing.expectEqual(@as(u64, 0), probe.transferred);
    const kept = try tmp.dir.readFile(io, "truncate/dst.bin", &check);
    try std.testing.expectEqualStrings("longercontent", kept);
}

pub fn transfer_cancel_case() !void {
    const transfer = platform.fs.transfer;
    var scratch: [4]u8 = @splat(0);
    var transferred: u64 = 0;
    const first_chunk: tempus.Result = .{ .progress = .{ .amount = 4 } };
    var state: fixture.TransferState = .{
        .reads = &.{first_chunk},
        .cancel_after_writes = 1,
    };
    const cancel: platform.fs.CancelCheck = .{
        .context = &state,
        .is_canceled = fixture.TransferState.check,
    };
    const result = transfer.run_with_cancel(
        fixture.TransferFake,
        &state,
        &state,
        0,
        0,
        8,
        &scratch,
        4,
        &transferred,
        cancel,
    );
    const failure = try fixture.expect_failure_from_result(result, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expectEqual(@as(u64, 4), transferred);
    try std.testing.expectEqual(@as(usize, 1), state.read_index);
    try std.testing.expectEqual(@as(usize, 4), state.written_len);
}

const SyncContext = struct {
    target_call: usize = 6,
    calls: usize = 0,
    entered: *support.FutexGate,
    release: *support.FutexGate,
    gate_io: std.Io,
    lifecycle: ?*const std.atomic.Value(u8) = null,

    pub fn hook(context: ?*anyopaque) void {
        const self: *SyncContext = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls != self.target_call) return;
        self.entered.open(self.gate_io);
        if (self.lifecycle) |lifecycle| {
            var checks: usize = 0;
            // Bounded futex wait for the executor shutdown transition.
            while (checks < 5000) : (checks += 1) {
                if (lifecycle.load(.acquire) != @backingInt(tempus.ExecutorLifecycle.running)) {
                    return;
                }
                _ = self.release.wait(self.gate_io, 1 * std.time.ns_per_ms);
            }
            std.debug.assert(false);
            return;
        }
        std.debug.assert(self.release.wait(self.gate_io, fixture.timeout_ns));
    }
};

fn run_worker_cancel(explicit_cancel: bool) !void {
    if (comptime !(platform.is_posix or platform.is_windows)) return error.SkipZigTest;
    const source_len: usize = 64;
    var source: [source_len]u8 = @splat('a');

    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var loop: Loop = undefined;
    try fixture.init_loop(&loop);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, threaded.io(), .{ .concurrent_limit_max = 1 });
    var cleaned = false;
    defer {
        if (!cleaned) {
            exec.shutdown();
            exec.deinit(gpa);
        }
    }
    var fs: Fs = undefined;
    try fs.init_in_place(&loop, &exec);
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var sync: SyncContext = .{
        .entered = &entered,
        .release = &release,
        .gate_io = threaded.io(),
    };
    if (!explicit_cancel) sync.lifecycle = &exec.lifecycle_state;
    fs.transfer_seam = .{ .context = &sync, .on_boundary = SyncContext.hook };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "worker", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "worker/src.bin", .data = &source });
    const src_path = try fixture.temp_path(&tmp, "worker/src.bin");
    defer gpa.free(src_path);
    const dst_path = try fixture.temp_path(&tmp, "worker/dst.bin");
    defer gpa.free(dst_path);

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [4]u8 = @splat(0);
    fixture.begin(&probe, &req);
    try fs.copyfile(&req, src_path, dst_path, &scratch, .{});
    try std.testing.expect(entered.wait(io, fixture.timeout_ns));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u64, scratch.len), req.transferred());

    if (explicit_cancel) {
        try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, fs.cancel(&req));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        release.open(io);
        try fixture.wait_request(&loop, &probe);
        _ = try fixture.expect_failure(&probe, error.Canceled);
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
    } else {
        exec.shutdown();
        try std.testing.expectEqual(tempus.ExecutorLifecycle.stopped, exec.lifecycle());
        try std.testing.expectEqual(@as(u32, 0), exec.active_count());
        try std.testing.expect(req.is_canceled());
        try loop.run_now(io);
        try fixture.wait_request(&loop, &probe);
        _ = try fixture.expect_failure(&probe, error.Canceled);
        try std.testing.expect(probe.canceled);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
        exec.deinit(gpa);
        cleaned = true;
    }
    try std.testing.expectEqual(@as(u64, scratch.len), probe.transferred);
    var dest_buffer: [source_len]u8 = @splat(0);
    const copied = try tmp.dir.readFile(io, "worker/dst.bin", &dest_buffer);
    try std.testing.expectEqual(@as(usize, scratch.len), copied.len);
    for (copied) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
}

pub fn worker_cancel_case() !void {
    try run_worker_cancel(true);
}

pub fn worker_shutdown_case() !void {
    try run_worker_cancel(false);
}

pub fn progress_preemption_case() !void {
    var progress: tempus.fs.Progress = .{};
    try std.testing.expectEqual(@as(u64, 0), progress.load());
    progress.store(0x0000_0001_ffff_ffff);
    try std.testing.expectEqual(@as(u64, 0x0000_0001_ffff_ffff), progress.load());
    progress.store(0x0000_0002_0000_0000);
    try std.testing.expectEqual(@as(u64, 0x0000_0002_0000_0000), progress.load());

    const current = progress.version.load(.acquire);
    var next = current +% 1;
    if (next == 0) next = 2;
    if ((next & 1) == 0) {
        progress.tag0.store(0, .release);
        progress.slot0_low.store(0xffff_ffff, .release);
        progress.slot0_high.store(0xffff_ffff, .release);
    } else {
        progress.tag1.store(0, .release);
        progress.slot1_low.store(0xffff_ffff, .release);
        progress.slot1_high.store(0xffff_ffff, .release);
    }
    try std.testing.expectEqual(@as(u64, 0x0000_0002_0000_0000), progress.load());
}
