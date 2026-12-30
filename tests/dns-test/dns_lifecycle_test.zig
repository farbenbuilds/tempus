//! DNS lifecycle and admission cases share the deterministic seam fixture.
const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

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
const Dns = tempus.DnsType(Loop);
const DnsRequest = tempus.DnsRequest;
const DnsAddress = tempus.DnsAddress;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const FakeMode = enum { resolve, capacity, nameinfo, nameinfo_capacity };

const FakeState = struct {
    mode: FakeMode = .resolve,
    calls: usize = 0,
    worker_thread: std.Thread.Id = 0,
    live_storage: bool = false,
    freed_before_return: bool = false,
    last_host: [64]u8 = @splat(0),
    last_host_len: usize = 0,
    last_service: [16]u8 = @splat(0),
    last_service_len: usize = 0,
    blocking: bool = false,
    entered: ?*support.FutexGate = null,
    release: ?*support.FutexGate = null,
    gate_io: std.Io = io,
};

const Probe = struct {
    calls: usize = 0,
    result: ?tempus.Result = null,
    op: ?tempus.DnsOp = null,
    address_count: usize = 0,
    host_len: usize = 0,
    service_len: usize = 0,
    canceled: bool = false,
    phase: u8 = 255,
    thread_id: std.Thread.Id = 0,
    tracker: ?*const PhaseTracker = null,
    fake_state: ?*FakeState = null,
    fake_live_at_callback: bool = false,

    fn callback(req: *DnsRequest) void {
        const self: *Probe = @ptrCast(@alignCast(req.userdata.?));
        self.calls += 1;
        self.result = req.result();
        self.op = req.op();
        self.address_count = req.address_count();
        self.host_len = req.host_len();
        self.service_len = req.service_len();
        self.canceled = req.is_canceled();
        self.thread_id = std.Thread.getCurrentId();
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.fake_state) |state| self.fake_live_at_callback = state.live_storage;
    }

    fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

const FakeDns = struct {
    pub fn getaddrinfo(req: *DnsRequest) tempus.Result {
        const probe: *Probe = @ptrCast(@alignCast(req.userdata.?));
        const state = probe.fake_state orelse return .{ .failure = .{ .kind = error.InvalidArgument } };
        state.calls += 1;
        state.worker_thread = std.Thread.getCurrentId();
        state.live_storage = true;
        defer {
            state.live_storage = false;
            state.freed_before_return = true;
        }
        if (state.blocking) {
            if (state.entered) |entered| entered.open(state.gate_io);
            if (state.release) |release| {
                if (!release.wait(state.gate_io, timeout_ns)) return .{ .failure = .{ .kind = error.Timeout } };
            }
        }
        const host_copy_len = @min(req.host.len, state.last_host.len);
        @memcpy(state.last_host[0..host_copy_len], req.host[0..host_copy_len]);
        state.last_host_len = host_copy_len;
        const service_copy_len = @min(req.service.len, state.last_service.len);
        @memcpy(state.last_service[0..service_copy_len], req.service[0..service_copy_len]);
        state.last_service_len = service_copy_len;
        if (state.mode == .capacity or req.addresses.len < 2) {
            return .{ .failure = .{ .kind = error.BufferTooSmall } };
        }
        req.addresses[0] = DnsAddress.ipv4(.{ 127, 0, 0, 1 }, 80);
        req.addresses[0].socket_type = .stream;
        req.addresses[0].protocol = .tcp;
        req.addresses[1] = DnsAddress.ipv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 443, 0, 0);
        req.addresses[1].socket_type = .stream;
        req.addresses[1].protocol = .tcp;
        req.address_count_value = 2;
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn getnameinfo(req: *DnsRequest) tempus.Result {
        const probe: *Probe = @ptrCast(@alignCast(req.userdata.?));
        const state = probe.fake_state orelse return .{ .failure = .{ .kind = error.InvalidArgument } };
        state.calls += 1;
        state.worker_thread = std.Thread.getCurrentId();
        state.live_storage = true;
        defer {
            state.live_storage = false;
            state.freed_before_return = true;
        }
        if (state.mode == .nameinfo_capacity or req.host_buffer.len < 10 or req.service_buffer.len < 4) {
            return .{ .failure = .{ .kind = error.BufferTooSmall } };
        }
        @memcpy(req.host_buffer[0..9], "localhost");
        @memcpy(req.service_buffer[0..4], "http");
        req.host_len_value = 9;
        req.service_len_value = 4;
        return .{ .progress = .{ .amount = 0 } };
    }
};

const FakeDnsDriver = tempus.DnsTypeWith(Loop, FakeDns);

fn init_loop(loop: *Loop, tracker: *PhaseTracker) !void {
    if (comptime builtin.os.tag == .linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .auto },
            .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = tracker },
        );
    } else if (comptime builtin.os.tag == .windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = tracker,
        });
    } else {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = tracker,
        });
    }
}

fn begin(probe: *Probe, req: *DnsRequest) void {
    probe.* = .{};
    req.init_in_place(Probe.callback, probe);
}

fn begin_fake(probe: *Probe, req: *DnsRequest, state: *FakeState) void {
    probe.* = .{ .fake_state = state };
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

test "Dns: queued cancel accepted active cancel busy and backpressure retry" {
    var deferred = support.DeferredIo.init(gpa, io, .{});
    defer deferred.deinit();
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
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
    var dns: FakeDnsDriver = undefined;
    try dns.init_in_place(&loop, &exec);

    var state: FakeState = .{};
    var addresses: [2]DnsAddress = @splat(.{});
    var probe: Probe = .{};
    var req: DnsRequest = undefined;
    begin_fake(&probe, &req, &state);
    try dns.getaddrinfo(&req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, dns.cancel(&req));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    const canceled_failure = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled_failure.os.domain);
    try std.testing.expectEqual(@as(usize, 0), state.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    probe = .{ .fake_state = &state };
    try dns.getaddrinfo(&req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expectEqual(@as(usize, 1), deferred.pending_count());
    var second_probe: Probe = .{};
    var second_req: DnsRequest = undefined;
    begin_fake(&second_probe, &second_req, &state);
    try std.testing.expectError(
        error.ConcurrencyUnavailable,
        dns.getaddrinfo(&second_req, "example.invalid", "80", .{}, &addresses),
    );
    try std.testing.expectEqual(@as(usize, 0), second_probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, second_req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try expect_progress(&probe, 0);

    second_probe = .{ .fake_state = &state };
    try dns.getaddrinfo(&second_req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expectEqual(@as(usize, 1), deferred.run_all());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), second_probe.calls);
    try expect_progress(&second_probe, 0);
    exec.shutdown();
    exec.deinit(gpa);
    exec_cleaned = true;

    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var active_loop: Loop = undefined;
    try init_loop(&active_loop, &tracker);
    defer active_loop.deinit(gpa);
    var active_exec: Executor = undefined;
    try active_exec.init_in_place(gpa, &active_loop, threaded.io(), .{ .concurrent_limit_max = 1 });
    var active_cleaned = false;
    defer {
        release.open(threaded.io());
        if (!active_cleaned) {
            active_exec.shutdown();
            active_exec.deinit(gpa);
        }
    }
    var active_dns: FakeDnsDriver = undefined;
    try active_dns.init_in_place(&active_loop, &active_exec);
    state = .{
        .blocking = true,
        .entered = &entered,
        .release = &release,
        .gate_io = threaded.io(),
    };
    begin_fake(&probe, &req, &state);
    try active_dns.getaddrinfo(&req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(tempus.RequestState.active, req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.busy, active_dns.cancel(&req));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    release.open(threaded.io());
    try wait_request(&active_loop, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expect(!probe.canceled);
    active_exec.shutdown();
    active_exec.deinit(gpa);
    active_cleaned = true;
}

test "Dns: admission rollback and shutdown drain" {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var probe: Probe = .{};
    var req: DnsRequest = undefined;
    begin(&probe, &req);
    var race: RaceContext = .{ .loop = &loop, .io = io };
    const outcome = try tempus.fs.admission.submit_and_activate(
        Loop,
        &loop,
        io,
        &req.work.request,
        RaceContext.before_advance,
        &race,
    );
    try std.testing.expectEqual(tempus.fs.admission.Outcome.completion_owned, outcome);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, race.outcome.?);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expect(req.is_canceled());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    _ = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    begin(&probe, &req);
    try loop.submit_request(&req.work.request);
    const owned = try tempus.fs.admission.resolve_failure(
        Loop,
        &loop,
        io,
        &req.work.request,
        error.QueueFull,
    );
    try std.testing.expect(!owned);
    try std.testing.expectEqual(tempus.RequestState.idle, req.work.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var drain_loop: Loop = undefined;
    try init_loop(&drain_loop, &tracker);
    defer drain_loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &drain_loop, gated.io(), .{ .concurrent_limit_max = 1 });
    var exec_cleaned = false;
    defer {
        release.open(io);
        if (!exec_cleaned) {
            exec.shutdown();
            exec.deinit(gpa);
        }
    }
    var dns: FakeDnsDriver = undefined;
    try dns.init_in_place(&drain_loop, &exec);
    var state: FakeState = .{};
    var addresses: [2]DnsAddress = @splat(.{});
    begin_fake(&probe, &req, &state);
    try dns.getaddrinfo(&req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), drain_loop.pending_requests);
    exec.shutdown();
    try std.testing.expectEqual(tempus.ExecutorLifecycle.stopped, exec.lifecycle());
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
    try std.testing.expect(req.is_canceled());
    try drain_loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.canceled);
    _ = try expect_failure(&probe, error.Canceled);
    try std.testing.expectEqual(@as(u32, 0), drain_loop.pending_requests);
    try std.testing.expect(!drain_loop.alive());
    exec.deinit(gpa);
    exec_cleaned = true;
}

const RaceContext = struct {
    loop: *Loop,
    io: std.Io,
    outcome: ?tempus.RequestCancelOutcome = null,

    fn before_advance(context: ?*anyopaque, req: *tempus.Request) void {
        const self: *RaceContext = @ptrCast(@alignCast(context.?));
        self.outcome = self.loop.cancel_request(self.io, req) catch null;
    }
};
