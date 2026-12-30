const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const fixture = @import("copy_fixture.zig");

const gpa = fixture.gpa;
const io = fixture.io;
const FsRequest = tempus.FsRequest;
const FsFile = tempus.FsFile;
const Probe = fixture.Probe;

pub const DirectLoop = tempus.LoopType(fixture.DirectBackend, *support.Clock);
pub const DirectExecutor = tempus.ExecutorType(DirectLoop);
pub const DirectFs = tempus.FsType(DirectLoop);

fn init_runtime(
    loop: *DirectLoop,
    clock: *support.Clock,
    exec: *DirectExecutor,
    fs: *DirectFs,
) !void {
    try fixture.init_direct(loop, clock);
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 1 });
    try fs.init_in_place(loop, exec);
}

fn shutdown_runtime(exec: *DirectExecutor) void {
    exec.shutdown();
    exec.deinit(gpa);
}

pub fn chunks_case() !void {
    var clock: support.Clock = .{};
    var loop: DirectLoop = undefined;
    var exec: DirectExecutor = undefined;
    var fs: DirectFs = undefined;
    try init_runtime(&loop, &clock, &exec, &fs);
    defer loop.deinit(gpa);
    defer shutdown_runtime(&exec);
    const backend = &loop.backend;

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [5]u8 = @splat(0);
    fixture.begin(&probe, &req);
    const input = FsFile.from_posix(.{ .value = 7 });
    const output = FsFile.from_posix(.{ .value = 8 });
    try fs.sendfile(&req, input, output, 3, 5, 9, &scratch);
    try std.testing.expectEqual(tempus.FsPlan.direct, req.plan());
    try std.testing.expectEqual(@as(u32, 1), backend.submit_read_calls);
    try std.testing.expectEqual(@as(u64, 3), backend.last_read_offset);
    try std.testing.expectEqual(@as(usize, 5), backend.last_read_len);
    try std.testing.expectEqual(@as(u32, 2), loop.pending_requests);

    @memcpy(scratch[0..3], "abc");
    try backend.push_success(backend.last_read_token, 3);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 1), backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 5), backend.last_write_offset);
    try std.testing.expectEqualStrings("abc", backend.last_write_buffer);

    try backend.push_success(backend.last_write_token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 6), backend.last_write_offset);
    try std.testing.expectEqualStrings("bc", backend.last_write_buffer);
    try std.testing.expectEqual(@as(u64, 1), req.transferred());

    try backend.push_success(backend.last_write_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), backend.submit_read_calls);
    try std.testing.expectEqual(@as(u64, 6), backend.last_read_offset);
    try std.testing.expectEqual(@as(usize, 5), backend.last_read_len);
    try std.testing.expectEqual(@as(u64, 3), req.transferred());

    @memcpy(scratch[0..2], "de");
    try backend.push_success(backend.last_read_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 3), backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 8), backend.last_write_offset);
    try std.testing.expectEqualStrings("de", backend.last_write_buffer);
    try backend.push_success(backend.last_write_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 3), backend.submit_read_calls);
    try std.testing.expectEqual(@as(u64, 8), backend.last_read_offset);
    try std.testing.expectEqual(@as(usize, 4), backend.last_read_len);

    @memcpy(scratch[0..1], "f");
    try backend.push_success(backend.last_read_token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 4), backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 10), backend.last_write_offset);
    try std.testing.expectEqualStrings("f", backend.last_write_buffer);
    try backend.push_success(backend.last_write_token, 1);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 4), backend.submit_read_calls);
    try std.testing.expectEqual(@as(u64, 9), backend.last_read_offset);
    try std.testing.expectEqual(@as(usize, 3), backend.last_read_len);
    try std.testing.expectEqual(@as(u64, 6), req.transferred());

    try backend.push_success(backend.last_read_token, 0);
    try loop.run_now(io);
    try fixture.wait_request(&loop, &probe);
    try fixture.expect_progress(&probe, 6);
    try std.testing.expectEqual(tempus.FsPlan.direct, probe.plan.?);
    try std.testing.expectEqual(tempus.FsOp.sendfile, probe.op.?);
    try std.testing.expectEqual(@as(u64, 6), probe.transferred);
    try std.testing.expect(!probe.canceled);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

pub fn cancel_late_partial_case() !void {
    var clock: support.Clock = .{};
    var loop: DirectLoop = undefined;
    var exec: DirectExecutor = undefined;
    var fs: DirectFs = undefined;
    try init_runtime(&loop, &clock, &exec, &fs);
    defer loop.deinit(gpa);
    defer shutdown_runtime(&exec);

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [4]u8 = @splat(0);
    fixture.begin(&probe, &req);
    const input = FsFile.from_posix(.{ .value = 7 });
    const output = FsFile.from_posix(.{ .value = 8 });
    try fs.sendfile(&req, input, output, 0, 0, 8, &scratch);
    @memcpy(scratch[0..4], "abcd");
    try loop.backend.push_success(loop.backend.last_read_token, 4);
    try loop.run_now(io);
    try loop.backend.push_success(loop.backend.last_write_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 2), req.transferred());

    loop.backend.auto_cancel_event = false;
    var cancel_probe: fixture.CancelProbe = .{};
    var cancel_req: tempus.Request = undefined;
    cancel_req.init_in_place(fixture.CancelProbe.callback, &cancel_probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fs.cancel_operation(&req, &cancel_req),
    );
    try loop.backend.push_success(loop.backend.last_write_token, 1);
    try loop.run_now(io);
    try fixture.wait_request(&loop, &probe);
    const failure = try fixture.expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), failure.os.value);
    try std.testing.expect(probe.canceled);
    try std.testing.expectEqual(@as(u64, 3), probe.transferred);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(usize, 1), cancel_probe.calls);
    const cancel_failure = try fixture.expect_failure_from_result(cancel_probe.result, error.Busy);
    try std.testing.expectEqual(@as(u32, 0), cancel_failure.os.value);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    loop.backend.submit_read_calls = 0;
    loop.backend.submit_write_calls = 0;
    loop.backend.cancel_calls = 0;
    loop.backend.auto_cancel_event = true;
    var second: Probe = .{};
    var second_req: FsRequest = undefined;
    var second_scratch: [2]u8 = @splat(0);
    fixture.begin(&second, &second_req);
    try fs.sendfile(&second_req, input, output, 0, 0, 6, &second_scratch);
    @memcpy(second_scratch[0..2], "xy");
    try loop.backend.push_success(loop.backend.last_read_token, 2);
    try loop.run_now(io);
    try loop.backend.push_success(loop.backend.last_write_token, 2);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(u64, 2), second_req.transferred());

    var second_cancel_probe: fixture.CancelProbe = .{};
    var second_cancel_req: tempus.Request = undefined;
    second_cancel_req.init_in_place(fixture.CancelProbe.callback, &second_cancel_probe);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try fs.cancel_operation(&second_req, &second_cancel_req),
    );
    try std.testing.expectEqual(@as(u32, 1), loop.backend.cancel_calls);
    try loop.run_now(io);
    try fixture.wait_request(&loop, &second);
    const second_failure = try fixture.expect_failure(&second, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.posix, second_failure.os.domain);
    try std.testing.expect(second_failure.os.value != 0);
    try std.testing.expect(second.canceled);
    try std.testing.expectEqual(@as(u64, 2), second.transferred);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(usize, 1), second_cancel_probe.calls);
    try fixture.expect_progress_from_result(second_cancel_probe.result, 0);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

pub fn late_error_case() !void {
    var clock: support.Clock = .{};
    var loop: DirectLoop = undefined;
    var exec: DirectExecutor = undefined;
    var fs: DirectFs = undefined;
    try init_runtime(&loop, &clock, &exec, &fs);
    defer loop.deinit(gpa);
    defer shutdown_runtime(&exec);

    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [3]u8 = @splat(0);
    fixture.begin(&probe, &req);
    const input = FsFile.from_posix(.{ .value = 7 });
    const output = FsFile.from_posix(.{ .value = 8 });
    try fs.sendfile(&req, input, output, 0, 0, 6, &scratch);
    @memcpy(scratch[0..3], "abc");
    try loop.backend.push_success(loop.backend.last_read_token, 3);
    try loop.run_now(io);
    try loop.backend.push_success(loop.backend.last_write_token, 3);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_read_calls);
    const raw_access: u32 = @intCast(@backingInt(std.posix.E.ACCES));
    try loop.backend.push_error(loop.backend.last_read_token, raw_access);
    try loop.run_now(io);
    try fixture.wait_request(&loop, &probe);
    const failure = try fixture.expect_failure(&probe, error.AccessDenied);
    try std.testing.expectEqual(raw_access, failure.os.value);
    try std.testing.expectEqual(@as(u64, 3), probe.transferred);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.submit_write_calls);
    try std.testing.expectEqual(@as(usize, 0), exec.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());
}

pub fn reservation_failure_case() !void {
    var clock: support.Clock = .{};
    var loop: DirectLoop = undefined;
    try loop.init_in_place_with_backend(
        gpa,
        &clock,
        try fixture.DirectBackend.init(gpa),
        .{ .completion_capacity_max = 1 },
    );
    defer loop.deinit(gpa);
    var exec: DirectExecutor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer shutdown_runtime(&exec);
    var fs: DirectFs = undefined;
    try fs.init_in_place(&loop, &exec);
    var probe: Probe = .{};
    var req: FsRequest = undefined;
    var scratch: [2]u8 = @splat(0);
    fixture.begin(&probe, &req);
    const input = FsFile.from_posix(.{ .value = 7 });
    const output = FsFile.from_posix(.{ .value = 8 });
    try std.testing.expectError(
        error.QueueFull,
        fs.sendfile(&req, input, output, 0, 0, 2, &scratch),
    );
    try std.testing.expectEqual(tempus.FsPlan.direct, req.plan());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.submit_read_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try std.testing.expectEqual(
        tempus.RequestState.idle,
        req.work.request.load_control_atomic().state,
    );
    try std.testing.expect(!loop.alive());

    var op_loop: DirectLoop = undefined;
    try op_loop.init_in_place_with_backend(
        gpa,
        &clock,
        try fixture.DirectBackend.init(gpa),
        .{ .op_capacity_max = 1 },
    );
    defer op_loop.deinit(gpa);
    var op_exec: DirectExecutor = undefined;
    try op_exec.init_in_place(gpa, &op_loop, io, .{ .concurrent_limit_max = 1 });
    defer shutdown_runtime(&op_exec);
    var op_fs: DirectFs = undefined;
    try op_fs.init_in_place(&op_loop, &op_exec);
    var dummy_probe: Probe = .{};
    var dummy: FsRequest = undefined;
    fixture.begin(&dummy_probe, &dummy);
    try op_loop.submit_request(&dummy.work.request);
    try op_loop.activate_request(&dummy.work.request);
    try op_loop.submit_write(&dummy.work.request, .{ .value = 9 }, "x", 0);
    try std.testing.expectEqual(@as(u32, 1), op_loop.ops.active_count());

    var second_probe: Probe = .{};
    var second_req: FsRequest = undefined;
    var second_scratch: [2]u8 = @splat(0);
    fixture.begin(&second_probe, &second_req);
    try std.testing.expectError(
        error.QueueFull,
        op_fs.sendfile(&second_req, input, output, 0, 0, 2, &second_scratch),
    );
    try std.testing.expectEqual(tempus.FsPlan.direct, second_req.plan());
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), op_loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 1), op_loop.ops.active_count());
    try std.testing.expectEqual(
        tempus.RequestState.idle,
        second_req.work.request.load_control_atomic().state,
    );
    try op_loop.backend.push_success(op_loop.backend.last_write_token, 1);
    try op_loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), dummy_probe.calls);
    try fixture.expect_progress(&dummy_probe, 1);
    try std.testing.expectEqual(@as(u32, 0), op_loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), op_loop.ops.active_count());
    try std.testing.expect(!op_loop.alive());
}
