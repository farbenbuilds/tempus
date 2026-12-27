const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Handle = tempus.Handle;
const Poll = tempus.Poll;
const Platform = tempus.platform;
const Phase = tempus.LoopPhase;
const io = std.testing.io;
const gpa = std.testing.allocator;
const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

fn Tracker(comptime Loop: type) type {
    return struct {
        const Self = @This();
        current: u8 = 255,
        loop: ?*Loop = null,
        watchdog: ?*support.Watchdog = null,

        pub fn hook(context: ?*anyopaque, phase: Phase) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.current = @backingInt(phase);
            if (self.watchdog) |watchdog| {
                if (watchdog.is_fired()) {
                    if (self.loop) |target| target.stop();
                }
            }
        }
    };
}

fn Probe(comptime Loop: type, comptime TrackerType: type) type {
    return struct {
        loop: *Loop,
        tracker: *TrackerType,
        calls: usize = 0,
        close_calls: usize = 0,
        phase: u8 = 255,
        close_phase: u8 = 255,

        fn callback(p: *Poll) void {
            const self: *@This() = @ptrCast(@alignCast(p.userdata.?));
            self.calls += 1;
            self.phase = self.tracker.current;
            if (self.calls < 2) return;
            self.loop.poll_stop(p) catch {}; // Best-effort: test asserts stop state.
            self.loop.close_handle(&p.handle) catch {}; // Best-effort: test asserts close state.
        }

        fn close(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
            self.close_phase = self.tracker.current;
        }
    };
}

fn run_kqueue_poll() !void {
    const Loop = if (Platform.is_kqueue) tempus.KqueueLoop else void;
    var tracker: Tracker(Loop) = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, Platform.posix.MonotonicClock{}, .{
        .phase_hook = @TypeOf(tracker).hook,
        .phase_hook_context = &tracker,
    });
    defer loop.deinit(gpa);
    tracker.loop = &loop;

    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, struct {
        fn wake(ctx: ?*anyopaque) void {
            const target: *Loop = @ptrCast(@alignCast(ctx.?));
            target.wake();
        }
    }.wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try Platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const written = try Platform.posix.Runtime.write_nonblocking(pair[1], "k");
    try std.testing.expectEqual(@as(usize, 1), written.progress);

    var probe: Probe(Loop, Tracker(Loop)) = .{ .loop = &loop, .tracker = &tracker };
    var poll: Poll = undefined;
    poll.init_in_place(@TypeOf(probe).callback, @TypeOf(probe).close, &probe);
    try loop.register_handle(&poll.handle, false);
    try loop.poll_start(&poll, pair[0], .{ .readable = true });
    try loop.run(io);
    watchdog.stop(io);
    tracker.watchdog = null;
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.poll)), probe.phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

fn noop_poll(_: *Poll) void {}

fn noop_close(_: *Handle) void {}

fn run_windows_unsupported_poll() !void {
    var loop: tempus.WindowsLoop = undefined;
    const clock = try Platform.windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);

    var bound = Platform.windows.BoundHandle.init(
        Platform.windows.Handle.from_raw(@ptrFromInt(1)),
    );
    var poll: Poll = undefined;
    poll.init_in_place(noop_poll, noop_close, null);
    try loop.register_handle(&poll.handle, false);
    try std.testing.expectError(
        error.NotSupported,
        loop.poll_start(&poll, &bound, .{ .readable = true }),
    );
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&poll.handle);
    try loop.run_now(io);
}

test "Observers live: kqueue pipe readiness and close drain" {
    if (comptime Platform.is_kqueue) try run_kqueue_poll();
}

test "Observers live: windows IOCP poll readiness returns NotSupported" {
    if (comptime Platform.is_windows) try run_windows_unsupported_poll();
}
