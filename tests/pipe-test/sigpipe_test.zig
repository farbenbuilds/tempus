const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const io = std.testing.io;
const gpa = std.testing.allocator;

const LinuxPipeTest = if (platform.is_linux) struct {
    const linux = std.os.linux;
    const Loop = tempus.LinuxLoop;
    const Stream = tempus.pipe.StreamType(Loop);
    const Result = tempus.Result;

    fn sigtimedwait_number() linux.SYS {
        const uses_kernel_timespec = builtin.cpu.arch == .hexagon or
            builtin.cpu.arch == .riscv32 or switch (builtin.abi) {
            .gnux32, .muslx32, .x32 => true,
            else => false,
        };
        if (comptime @hasField(linux.SYS, "rt_sigtimedwait")) {
            if (comptime uses_kernel_timespec and @hasField(linux.SYS, "rt_sigtimedwait_time64")) {
                return .rt_sigtimedwait_time64;
            }
            return .rt_sigtimedwait;
        }
        return .rt_sigtimedwait_time64;
    }

    fn pipe_mask() linux.sigset_t {
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .PIPE);
        return mask;
    }

    fn query_mask() linux.sigset_t {
        var mask: linux.sigset_t = undefined;
        const rc = linux.sigprocmask(linux.SIG.SETMASK, null, &mask);
        std.debug.assert(linux.errno(rc) == .SUCCESS);
        return mask;
    }

    fn set_mask(how: u32, set: ?*const linux.sigset_t) linux.sigset_t {
        var previous: linux.sigset_t = undefined;
        const rc = linux.sigprocmask(how, set, &previous);
        std.debug.assert(linux.errno(rc) == .SUCCESS);
        return previous;
    }

    fn pipe_pending() bool {
        var pending: linux.sigset_t = undefined;
        const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
        std.debug.assert(linux.errno(rc) == .SUCCESS);
        return linux.sigismember(&pending, .PIPE);
    }

    fn consume_pending_pipe() void {
        if (!pipe_pending()) return;
        const mask = pipe_mask();
        var info: linux.siginfo_t = undefined;
        var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
        const number = sigtimedwait_number();
        var attempts: usize = 0;
        while (attempts < 16) : (attempts += 1) {
            const rc = linux.syscall4(
                number,
                @intFromPtr(&mask),
                @intFromPtr(&info),
                @intFromPtr(&timeout),
                linux.NSIG / 8,
            );
            const errno = linux.errno(rc);
            if (errno == .SUCCESS or errno == .AGAIN) return;
            if (errno == .INTR) continue;
            return;
        }
    }

    fn masks_equal(a: linux.sigset_t, b: linux.sigset_t) bool {
        for (a, b) |left, right| {
            if (left != right) return false;
        }
        return true;
    }

    const WriteCtx = struct {
        write_result: ?Result = null,
        write_called: bool = false,
        close_calls: usize = 0,

        fn on_write(req: *Stream.WriteRequest) void {
            const self: *WriteCtx = @ptrCast(@alignCast(req.userdata.?));
            self.write_result = req.result();
            self.write_called = true;
        }

        fn on_close(h: *tempus.Handle) void {
            const self: *WriteCtx = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
        }
    };

    fn broken_pipe_write() !void {
        var loop: Loop = undefined;
        try loop.init_in_place(gpa, posix.MonotonicClock{}, .{
            .handle_capacity_max = 32,
            .completion_capacity_max = 64,
            .stream_op_capacity_max = 32,
            .poll_event_batch_max = 64,
            .completion_batch_max = 32,
        });
        defer loop.deinit(gpa);
        var ends = try tempus.pipe.create_pipe();
        defer ends.close();
        ends.read.close();
        var writer: Stream = undefined;
        var ctx: WriteCtx = .{};
        try writer.init_adopted_in_place(&loop, io, ends.write, .{}, WriteCtx.on_close, &ctx);
        ends.write = .invalid;
        try writer.start(true);
        var req: Stream.WriteRequest = undefined;
        req.init_in_place(WriteCtx.on_write, &ctx);
        try writer.write(&req, "x");
        try support.wait_for(Loop, &loop, io, &ctx, struct {
            fn ready(context: *WriteCtx) bool {
                return context.write_called;
            }
        }.ready, support.io_wait_timeout_ns);
        const result = ctx.write_result orelse return error.ExpectedWriteResult;
        switch (result) {
            .failure => |failure| {
                try std.testing.expectEqual(@as(tempus.Error, error.BrokenPipe), failure.kind);
                try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
                try std.testing.expectEqual(
                    @as(u32, @intCast(@backingInt(std.posix.E.PIPE))),
                    failure.os.value,
                );
            },
            .progress => return error.ExpectedBrokenPipe,
        }
        try writer.close();
        try support.wait_for(Loop, &loop, io, &ctx, struct {
            fn ready(context: *WriteCtx) bool {
                return context.close_calls >= 1;
            }
        }.ready, support.io_wait_timeout_ns);
    }

    fn run() !void {
        const original = query_mask();
        _ = set_mask(linux.SIG.BLOCK, &pipe_mask());
        const expected_mask = query_mask();
        var cleaned = false;
        defer if (!cleaned) {
            consume_pending_pipe();
            _ = set_mask(linux.SIG.SETMASK, &original);
        };

        const raise_rc = linux.tgkill(linux.getpid(), linux.gettid(), .PIPE);
        try std.testing.expectEqual(std.posix.E.SUCCESS, linux.errno(raise_rc));
        try std.testing.expect(pipe_pending());

        try broken_pipe_write();
        try std.testing.expect(pipe_pending());
        const after_mask = query_mask();
        try std.testing.expect(masks_equal(expected_mask, after_mask));
        try std.testing.expect(linux.sigismember(&after_mask, .PIPE));

        consume_pending_pipe();
        try std.testing.expect(!pipe_pending());
        _ = set_mask(linux.SIG.SETMASK, &original);
        cleaned = true;

        try broken_pipe_write();
        const restored_after = query_mask();
        try std.testing.expect(masks_equal(original, restored_after));
    }
} else struct {};

test "Pipe Linux: preblocked pending SIGPIPE is preserved and thread mask is restored" {
    if (comptime platform.is_linux) try LinuxPipeTest.run();
}
