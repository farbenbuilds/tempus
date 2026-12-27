const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const LinuxLoop = if (platform.is_linux) tempus.LinuxLoop else struct {};
const Handle = tempus.Handle;
const Request = tempus.Request;
const Phase = tempus.loop.Phase;
const io = std.testing.io;
const gpa = std.testing.allocator;

const PhaseTracker = struct {
    current: u8 = 255,
    phases: usize = 0,
    updates: usize = 0,
    loop: ?*LinuxLoop = null,
    stop_after_updates: usize = 0,
    stop_on_first_close: bool = false,
    stopped_on_close: bool = false,
    gate: ?*support.FutexGate = null,
    gate_opened: bool = false,
    watchdog: ?*support.Watchdog = null,

    fn hook(context: ?*anyopaque, phase: Phase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.phases += 1;
        self.current = @backingInt(phase);
        if (self.watchdog) |watchdog| {
            if (watchdog.is_fired()) {
                if (self.loop) |loop| loop.stop();
            }
        }
        switch (phase) {
            .update_time => {
                self.updates += 1;
                if (self.stop_after_updates > 0 and self.updates >= self.stop_after_updates) {
                    if (self.loop) |loop| loop.stop();
                }
            },
            .poll => {
                if (self.gate) |gate| {
                    if (!self.gate_opened) {
                        self.gate_opened = true;
                        gate.open(io);
                    }
                }
            },
            .close => {
                if (self.stop_on_first_close and !self.stopped_on_close) {
                    self.stopped_on_close = true;
                    if (self.loop) |loop| loop.stop();
                }
            },
            else => {},
        }
    }
};

fn is_fd_closed(fd: i32) bool {
    if (comptime !platform.is_linux) return true;
    const rc = std.os.linux.fcntl(fd, std.posix.F.GETFD, 0);
    return std.os.linux.errno(rc) == .BADF;
}

const LiveProbe = struct {
    loop: *LinuxLoop,
    tracker: *PhaseTracker,
    handle: *Handle,
    request: *Request,
    buffer: []u8,
    read_fd: posix.Fd,
    expected_progress: ?u64 = null,
    expected_prefix: []const u8 = "",
    close_on_request: bool = false,
    release_calls: usize = 0,
    close_calls: usize = 0,
    request_calls: usize = 0,
    canceled: bool = false,
    progress_amount: u64 = 0,
    progress_matches: bool = true,
    request_phase: u8 = 255,
    release_phase: u8 = 255,
    close_phase: u8 = 255,
    fd_open_at_release: bool = false,
    fd_closed_after_release: bool = false,
    fd_closed_at_close: bool = false,
    active_zero_at_release: bool = false,
    user_work_zero_at_release: bool = false,
    cancels_zero_at_release: bool = false,
    active_zero_at_close: bool = false,
    cancels_zero_at_close: bool = false,
    close_error: ?tempus.Error = null,
    order: [16]u8 = @splat(0),
    order_len: usize = 0,

    fn record(self: *LiveProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn order_slice(self: *const LiveProbe) []const u8 {
        return self.order[0..self.order_len];
    }

    fn release(h: *Handle) void {
        const self: *LiveProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        std.debug.assert(self.release_calls == 1);
        self.record('R');
        self.release_phase = self.tracker.current;
        self.fd_open_at_release = self.read_fd.is_valid() and !is_fd_closed(self.read_fd.raw());
        // Best-effort: the fd_closed_after_release check below fails if close did not take effect.
        posix.Runtime.close_fd(self.read_fd) catch {};
        self.fd_closed_after_release = is_fd_closed(self.read_fd.raw());
        self.active_zero_at_release = self.loop.backend.active_count() == 0;
        self.cancels_zero_at_release = self.loop.backend.pending_cancel_count() == 0;
        self.user_work_zero_at_release = if (self.loop.backend.as_io_uring()) |ring|
            !ring.has_user_work()
        else
            true;
    }

    fn on_request(req: *Request) void {
        const self: *LiveProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.request_phase = self.tracker.current;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| {
                self.canceled = failure.kind == error.Canceled;
                self.progress_amount = 0;
            },
            .progress => |progress| {
                self.canceled = false;
                self.progress_amount = progress.amount;
            },
        }
        if (self.expected_progress) |expected| {
            const amount = std.math.cast(usize, self.progress_amount) orelse std.math.maxInt(usize);
            self.progress_matches = !self.canceled and self.progress_amount == expected and
                amount <= self.buffer.len and
                std.mem.eql(u8, self.buffer[0..amount], self.expected_prefix);
        }
        if (self.close_on_request) {
            self.loop.close_handle(self.handle) catch |err| {
                self.close_error = err;
            };
        }
    }

    fn close(h: *Handle) void {
        const self: *LiveProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        std.debug.assert(self.close_calls == 1);
        self.close_phase = self.tracker.current;
        self.record('C');
        self.fd_closed_at_close = is_fd_closed(self.read_fd.raw());
        self.active_zero_at_close = self.loop.backend.active_count() == 0;
        self.cancels_zero_at_close = self.loop.backend.pending_cancel_count() == 0;
        @memset(self.buffer, 0xDD);
        gpa.free(self.buffer);
        @memset(std.mem.asBytes(self.request), 0xEE);
        gpa.destroy(self.request);
        @memset(std.mem.asBytes(self.handle), 0xCC);
        gpa.destroy(self.handle);
    }
};

const TimerProbe = struct {
    fired: usize = 0,
    close_calls: usize = 0,

    fn on_timer(timer: *tempus.Timer) void {
        const self: *TimerProbe = @ptrCast(@alignCast(timer.userdata.?));
        self.fired += 1;
    }

    fn on_close(h: *Handle) void {
        const self: *TimerProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

const watchdog_timeout_ns: u64 = 5 * std.time.ns_per_s;

fn wake_worker(
    loop: *LinuxLoop,
    gate: *support.FutexGate,
    gate_observed: *std.atomic.Value(bool),
) void {
    const opened = gate.wait(io, watchdog_timeout_ns);
    gate_observed.store(opened, .release);
    loop.wake();
}

fn watchdog_wake(context: ?*anyopaque) void {
    const loop: *LinuxLoop = @ptrCast(@alignCast(context.?));
    loop.wake();
}

fn init_epoll_loop(loop: *LinuxLoop, tracker: *PhaseTracker) !void {
    try loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_epoll },
        .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = tracker },
    );
    try std.testing.expectEqual(platform.contract.BackendKind.epoll, loop.backend.active_kind());
}

fn init_io_uring_loop(loop: *LinuxLoop, tracker: *PhaseTracker, config: tempus.LoopConfig) !void {
    var merged = config;
    merged.phase_hook = PhaseTracker.hook;
    merged.phase_hook_context = tracker;
    loop.init_in_place_with_backend_config(
        gpa,
        posix.MonotonicClock{},
        .{ .preference = .force_io_uring },
        merged,
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(platform.contract.BackendKind.io_uring, loop.backend.active_kind());
}

fn epoll_close_drain() !void {
    var tracker: PhaseTracker = .{};
    tracker.stop_after_updates = 1024;
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, &tracker);
    tracker.loop = &loop;
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, watchdog_wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);

    const h = try gpa.create(Handle);
    const req = try gpa.create(Request);
    const buf = try gpa.alloc(u8, 8);
    @memset(buf, 0);
    var probe: LiveProbe = .{
        .loop = &loop,
        .tracker = &tracker,
        .handle = h,
        .request = req,
        .buffer = buf,
        .read_fd = pair[0],
    };
    h.init_in_place_with_release(.stream, LiveProbe.close, LiveProbe.release, &probe);
    req.init_in_place_on_handle(h, LiveProbe.on_request, &probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.watch_fd(req, pair[0], .{ .readable = true });
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());

    try loop.close_handle(h);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());

    try loop.run(io);
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(tracker.updates < 1024);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.request_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.release_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(probe.fd_open_at_release);
    try std.testing.expect(probe.fd_closed_after_release);
    try std.testing.expect(probe.fd_closed_at_close);
    try std.testing.expect(probe.active_zero_at_release);
    try std.testing.expect(probe.cancels_zero_at_release);
    try std.testing.expect(probe.user_work_zero_at_release);
    try std.testing.expect(probe.active_zero_at_close);
    try std.testing.expect(probe.cancels_zero_at_close);
    try std.testing.expect(!loop.alive());
}

fn epoll_end_to_end_tick() !void {
    var tracker: PhaseTracker = .{};
    tracker.stop_after_updates = 1024;
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, &tracker);
    tracker.loop = &loop;
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, watchdog_wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    _ = try posix.Runtime.write_nonblocking(pair[1], "x");

    const h = try gpa.create(Handle);
    const req = try gpa.create(Request);
    const buf = try gpa.alloc(u8, 8);
    @memset(buf, 0);
    var probe: LiveProbe = .{
        .loop = &loop,
        .tracker = &tracker,
        .handle = h,
        .request = req,
        .buffer = buf,
        .read_fd = pair[0],
        .expected_progress = 0,
        .expected_prefix = "",
        .close_on_request = true,
    };
    h.init_in_place_with_release(.stream, LiveProbe.close, LiveProbe.release, &probe);
    req.init_in_place_on_handle(h, LiveProbe.on_request, &probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.watch_fd(req, pair[0], .{ .readable = true });

    var timer_probe: TimerProbe = .{};
    var timer: tempus.Timer = undefined;
    timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, &timer_probe);
    try loop.register_handle(&timer.handle, false);
    try loop.timer_arm(&timer, 0, 0);

    var gate: support.FutexGate = .{};
    tracker.gate = &gate;
    var observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &loop, &gate, &observed });
    var joined = false;
    defer if (!joined) thread.join();

    try loop.run(io);
    thread.join();
    joined = true;
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(tracker.updates < 1024);
    try std.testing.expect(observed.load(.acquire));
    try std.testing.expect(tracker.gate_opened);
    try std.testing.expectEqual(@as(usize, 1), timer_probe.fired);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.progress_matches);
    try std.testing.expect(!probe.canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.close_error == null);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(probe.fd_open_at_release and probe.fd_closed_after_release);
    try std.testing.expect(probe.fd_closed_at_close);
    try std.testing.expect(probe.active_zero_at_release and probe.cancels_zero_at_release);
    try std.testing.expect(probe.active_zero_at_close and probe.cancels_zero_at_close);

    try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), timer_probe.close_calls);
    try std.testing.expect(!loop.alive());
}

fn epoll_wake_unblocks_null_poll() !void {
    var tracker: PhaseTracker = .{};
    tracker.stop_on_first_close = true;
    var loop: LinuxLoop = undefined;
    try init_epoll_loop(&loop, &tracker);
    tracker.loop = &loop;
    defer loop.deinit(gpa);
    loop.ref();
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, watchdog_wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    var gate: support.FutexGate = .{};
    tracker.gate = &gate;
    var observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &loop, &gate, &observed });
    var joined = false;
    defer if (!joined) thread.join();

    try loop.run(io);
    thread.join();
    joined = true;
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(observed.load(.acquire));
    try std.testing.expect(tracker.gate_opened);
    try std.testing.expect(tracker.stopped_on_close);
    try std.testing.expectEqual(@as(usize, 8), tracker.phases);
    loop.unref();
    try std.testing.expect(!loop.alive());
}

fn io_uring_close_drain() !void {
    var tracker: PhaseTracker = .{};
    tracker.stop_after_updates = 1024;
    var loop: LinuxLoop = undefined;
    try init_io_uring_loop(&loop, &tracker, .{});
    tracker.loop = &loop;
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, watchdog_wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);

    const h = try gpa.create(Handle);
    const req = try gpa.create(Request);
    const buf = try gpa.alloc(u8, 8);
    @memset(buf, 0);
    var probe: LiveProbe = .{
        .loop = &loop,
        .tracker = &tracker,
        .handle = h,
        .request = req,
        .buffer = buf,
        .read_fd = pair[0],
    };
    h.init_in_place_with_release(.stream, LiveProbe.close, LiveProbe.release, &probe);
    req.init_in_place_on_handle(h, LiveProbe.on_request, &probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.submit_read(req, pair[0], buf, 0);
    try std.testing.expect(loop.backend.active_count() > 0);
    try std.testing.expect(loop.backend.as_io_uring().?.has_user_work());

    try loop.close_handle(h);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);

    try loop.run(io);
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(tracker.updates < 1024);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.canceled or probe.progress_amount > 0);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.completions)), probe.request_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.release_phase);
    try std.testing.expectEqual(@as(u8, @backingInt(Phase.close)), probe.close_phase);
    try std.testing.expect(probe.fd_open_at_release and probe.fd_closed_after_release);
    try std.testing.expect(probe.fd_closed_at_close);
    try std.testing.expect(probe.active_zero_at_release);
    try std.testing.expect(probe.user_work_zero_at_release);
    try std.testing.expect(probe.active_zero_at_close);
    try std.testing.expect(!loop.alive());
}

fn io_uring_end_to_end_tick() !void {
    var tracker: PhaseTracker = .{};
    tracker.stop_after_updates = 1024;
    var loop: LinuxLoop = undefined;
    try init_io_uring_loop(&loop, &tracker, .{});
    tracker.loop = &loop;
    defer loop.deinit(gpa);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, watchdog_timeout_ns, &loop, watchdog_wake);
    defer watchdog.stop(io);
    tracker.watchdog = &watchdog;

    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    const written = try posix.Runtime.write_nonblocking(pair[1], "ping");
    try std.testing.expectEqual(@as(usize, 4), written.progress);

    const h = try gpa.create(Handle);
    const req = try gpa.create(Request);
    const buf = try gpa.alloc(u8, 8);
    @memset(buf, 0);
    var probe: LiveProbe = .{
        .loop = &loop,
        .tracker = &tracker,
        .handle = h,
        .request = req,
        .buffer = buf,
        .read_fd = pair[0],
        .expected_progress = 4,
        .expected_prefix = "ping",
        .close_on_request = true,
    };
    h.init_in_place_with_release(.stream, LiveProbe.close, LiveProbe.release, &probe);
    req.init_in_place_on_handle(h, LiveProbe.on_request, &probe);
    try loop.register_handle(h, true);
    try loop.handle_activate(h);
    try loop.submit_request(req);
    try loop.activate_request(req);
    try loop.submit_read(req, pair[0], buf, 0);

    var timer_probe: TimerProbe = .{};
    var timer: tempus.Timer = undefined;
    timer.init_in_place(TimerProbe.on_timer, TimerProbe.on_close, &timer_probe);
    try loop.register_handle(&timer.handle, false);
    try loop.timer_arm(&timer, 0, 0);

    var gate: support.FutexGate = .{};
    tracker.gate = &gate;
    var observed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &loop, &gate, &observed });
    var joined = false;
    defer if (!joined) thread.join();

    try loop.run(io);
    thread.join();
    joined = true;
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(tracker.updates < 1024);
    try std.testing.expect(observed.load(.acquire));
    try std.testing.expect(tracker.gate_opened);
    try std.testing.expectEqual(@as(usize, 1), timer_probe.fired);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.progress_matches);
    try std.testing.expect(!probe.canceled);
    try std.testing.expectEqual(@as(u64, 4), probe.progress_amount);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.close_error == null);
    try std.testing.expectEqualStrings("QRC", probe.order_slice());
    try std.testing.expect(probe.fd_open_at_release and probe.fd_closed_after_release);
    try std.testing.expect(probe.fd_closed_at_close);
    try std.testing.expect(probe.active_zero_at_release);
    try std.testing.expect(probe.user_work_zero_at_release);
    try std.testing.expect(probe.active_zero_at_close);

    try loop.close_handle(&timer.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), timer_probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Live epoll: close drain cancels watcher and frees caller memory" {
    if (comptime platform.is_linux) try epoll_close_drain();
}

test "Live epoll: timer, wake, readiness tick and wake unblocks null poll" {
    if (comptime platform.is_linux) {
        try epoll_end_to_end_tick();
        try epoll_wake_unblocks_null_poll();
    }
}

test "Live io_uring: in-flight read close drain cancels and unpins" {
    if (comptime platform.is_linux) try io_uring_close_drain();
}

test "Live io_uring: timer, wake, and read completion tick" {
    if (comptime platform.is_linux) try io_uring_end_to_end_tick();
}
