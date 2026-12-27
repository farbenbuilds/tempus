const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;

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
const admission = tempus.fs.admission;

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    canceled: bool = false,

    fn callback(req: *FsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.canceled = req.is_canceled();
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

const RaceContext = struct {
    loop: *Loop,
    io: std.Io,
    outcome: ?tempus.RequestCancelOutcome = null,
    error_value: ?tempus.Error = null,

    fn before_advance(context: ?*anyopaque, req: *tempus.Request) void {
        const self: *RaceContext = @ptrCast(@alignCast(context.?));
        const outcome = self.loop.cancel_request(self.io, req) catch |err| {
            self.error_value = err;
            return;
        };
        self.outcome = outcome;
    }
};

test "Filesystem admission: init rejects executor bound to another loop" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop_a: Loop = undefined;
        var loop_b: Loop = undefined;
        try init_loop(&loop_a);
        defer loop_a.deinit(gpa);
        try init_loop(&loop_b);
        defer loop_b.deinit(gpa);
        var exec: Executor = undefined;
        try exec.init_in_place(gpa, &loop_a, io, .{ .concurrent_limit_max = 1 });
        defer {
            exec.shutdown();
            exec.deinit(gpa);
        }
        var fs: Fs = undefined;
        try fs.init_in_place(&loop_a, &exec);
        try std.testing.expectError(error.InvalidArgument, fs.init_in_place(&loop_b, &exec));
        try std.testing.expect(fs.loop == &loop_a);
        try std.testing.expect(fs.executor == &exec);
    }
}

test "Filesystem admission: cancel between submit and activate owns callback" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        req.init_in_place(Probe.callback, &probe);
        var race: RaceContext = .{ .loop = &loop, .io = io };
        const outcome = try admission.submit_and_activate(
            Loop,
            &loop,
            io,
            &req.work.request,
            RaceContext.before_advance,
            &race,
        );
        try std.testing.expectEqual(admission.Outcome.completion_owned, outcome);
        try std.testing.expect(race.error_value == null);
        try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, race.outcome.?);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
        try std.testing.expect(req.is_canceled());
        try std.testing.expect(!loop.completions.is_empty(io));

        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expect(probe.canceled);
        const result = probe.result orelse return error.MissingResult;
        switch (result) {
            .failure => |failure| try std.testing.expectEqual(error.Canceled, failure.kind),
            .progress => return error.ExpectedFailure,
        }
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
    }
}

test "Filesystem admission: admitted request completes through loop callback" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        req.init_in_place(Probe.callback, &probe);
        const outcome = try admission.submit_and_activate(
            Loop,
            &loop,
            io,
            &req.work.request,
            null,
            null,
        );
        try std.testing.expectEqual(admission.Outcome.admitted, outcome);
        try std.testing.expectEqual(tempus.RequestState.active, req.work.request.load_control_atomic().state);
        try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
        try loop.post_completion(io, &req.work.request, .{ .progress = .{ .amount = 0 } });
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expect(!loop.alive());
    }
}

test "Filesystem admission: rejected submission rolls back without callback" {
    if (comptime platform.is_posix or platform.is_windows) {
        var loop: Loop = undefined;
        try init_loop(&loop);
        defer loop.deinit(gpa);
        var probe: Probe = .{};
        var req: FsRequest = undefined;
        req.init_in_place(Probe.callback, &probe);
        try loop.submit_request(&req.work.request);
        try std.testing.expectEqual(tempus.RequestState.submitted, req.work.request.load_control_atomic().state);
        const owned = try admission.resolve_failure(
            Loop,
            &loop,
            io,
            &req.work.request,
            error.QueueFull,
        );
        try std.testing.expect(!owned);
        try std.testing.expectEqual(tempus.RequestState.idle, req.work.request.load_control_atomic().state);
        try std.testing.expect(req.work.request.owner_loop == null);
        try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try loop.run_now(io);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expect(!loop.alive());
    }
}
