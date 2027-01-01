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
    failure: ?tempus.Failure = null,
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
        if (state.failure) |failure| return .{ .failure = failure };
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

const RetiredRequest = struct {
    probe: *const Probe,
    exec: *const Executor,

    fn done(context: RetiredRequest) bool {
        return context.probe.done() and context.exec.active_count() == 0;
    }
};

fn wait_request(loop: *Loop, exec: *const Executor, probe: *Probe) !void {
    // Executor slot release can trail callback delivery; hold the loop alive
    // so wait_for polls until the callback and slot retirement both finish.
    loop.ref();
    defer loop.unref();
    try support.wait_for(
        Loop,
        loop,
        io,
        RetiredRequest{ .probe = probe, .exec = exec },
        RetiredRequest.done,
        timeout_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), exec.active_count());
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
test "Dns: deterministic seam resolves hostnames and reports capacity" {
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: Executor = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }
    var dns: FakeDnsDriver = undefined;
    try dns.init_in_place(&loop, &exec);

    var state: FakeState = .{};
    var addresses: [2]DnsAddress = @splat(.{});
    var probe: Probe = .{};
    var req: DnsRequest = undefined;
    begin_fake(&probe, &req, &state);
    try dns.getaddrinfo(
        &req,
        "example.invalid",
        "8080",
        .{ .family = .unspecified, .numeric_host = false },
        &addresses,
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(@as(usize, 2), probe.address_count);
    try std.testing.expectEqualStrings("example.invalid", state.last_host[0..state.last_host_len]);
    try std.testing.expectEqualStrings("8080", state.last_service[0..state.last_service_len]);
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expect(!state.live_storage);
    try std.testing.expect(state.freed_before_return);
    try std.testing.expect(!probe.fake_live_at_callback);

    state.mode = .capacity;
    var one_address: [1]DnsAddress = @splat(.{});
    begin_fake(&probe, &req, &state);
    try dns.getaddrinfo(&req, "example.invalid", "8080", .{}, &one_address);
    try wait_request(&loop, &exec, &probe);
    const capacity_failure = try expect_failure(&probe, error.BufferTooSmall);
    try std.testing.expectEqual(tempus.OsDomain.none, capacity_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), capacity_failure.os.value);
    try std.testing.expect(!probe.fake_live_at_callback);

    state.mode = .resolve;
    probe = .{ .fake_state = &state };
    try dns.getaddrinfo(&req, "example.invalid", "8080", .{}, &addresses);
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(@as(usize, 2), probe.address_count);

    state.failure = .{
        .kind = error.NotFound,
        .os = .{ .domain = .posix, .value = 0xffff_fffe },
    };
    probe = .{ .fake_state = &state };
    try dns.getaddrinfo(&req, "example.invalid", "8080", .{}, &addresses);
    try wait_request(&loop, &exec, &probe);
    const seam_failure = try expect_failure(&probe, error.NotFound);
    try std.testing.expectEqual(tempus.OsDomain.posix, seam_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0xffff_fffe), seam_failure.os.value);
    state.failure = null;

    var host_buffer: [32]u8 = @splat(0);
    var service_buffer: [8]u8 = @splat(0);
    state.mode = .nameinfo;
    probe = .{ .fake_state = &state };
    try dns.getnameinfo(
        &req,
        addresses[0],
        &host_buffer,
        &service_buffer,
        .{ .numeric_host = false, .numeric_service = false },
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqualStrings("localhost", host_buffer[0..probe.host_len]);
    try std.testing.expectEqualStrings("http", service_buffer[0..probe.service_len]);

    var tiny_host: [4]u8 = @splat(0);
    probe = .{ .fake_state = &state };
    try dns.getnameinfo(
        &req,
        addresses[0],
        &tiny_host,
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    _ = try expect_failure(&probe, error.BufferTooSmall);
}

test "Dns: nameinfo copy seam enforces NUL capacity at exact boundaries" {
    var host_buffer: [16]u8 = @splat(0xCC);
    var service_buffer: [8]u8 = @splat(0xCC);
    var host_len: usize = 99;
    var service_len: usize = 99;
    switch (platform.dns.copy_nameinfo_text(
        "127.0.0.1",
        "80",
        &host_buffer,
        &service_buffer,
        &host_len,
        &service_len,
    )) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(usize, 9), host_len);
    try std.testing.expectEqual(@as(usize, 2), service_len);
    try std.testing.expectEqualStrings("127.0.0.1", host_buffer[0..host_len]);
    try std.testing.expectEqualStrings("80", service_buffer[0..service_len]);
    try std.testing.expectEqual(@as(u8, 0), host_buffer[host_len]);
    try std.testing.expectEqual(@as(u8, 0), service_buffer[service_len]);

    var exact_host: [10]u8 = @splat(0xCC);
    var exact_service: [3]u8 = @splat(0xCC);
    host_len = 99;
    service_len = 99;
    switch (platform.dns.copy_nameinfo_text(
        "127.0.0.1",
        "80",
        &exact_host,
        &exact_service,
        &host_len,
        &service_len,
    )) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqualStrings("127.0.0.1", exact_host[0..9]);
    try std.testing.expectEqualStrings("80", exact_service[0..2]);
    try std.testing.expectEqual(@as(u8, 0), exact_host[9]);
    try std.testing.expectEqual(@as(u8, 0), exact_service[2]);

    var one_short_host: [9]u8 = @splat(0xCC);
    var sentinel_service: [3]u8 = @splat(0xCC);
    host_len = 99;
    service_len = 99;
    const host_failure = platform.dns.copy_nameinfo_text(
        "127.0.0.1",
        "80",
        &one_short_host,
        &sentinel_service,
        &host_len,
        &service_len,
    );
    switch (host_failure) {
        .failure => |failure| {
            try std.testing.expectEqual(error.BufferTooSmall, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(@as(usize, 0), host_len);
    try std.testing.expectEqual(@as(usize, 0), service_len);
    for (one_short_host) |byte| try std.testing.expectEqual(@as(u8, 0xCC), byte);
    for (sentinel_service) |byte| try std.testing.expectEqual(@as(u8, 0xCC), byte);

    var short_service: [2]u8 = @splat(0xCC);
    var large_host: [8]u8 = @splat(0xCC);
    host_len = 99;
    service_len = 99;
    const service_failure = platform.dns.copy_nameinfo_text(
        "::1",
        "443",
        &large_host,
        &short_service,
        &host_len,
        &service_len,
    );
    switch (service_failure) {
        .failure => |failure| try std.testing.expectEqual(error.BufferTooSmall, failure.kind),
        .progress => return error.ExpectedFailure,
    }
    for (large_host) |byte| try std.testing.expectEqual(@as(u8, 0xCC), byte);

    var short_host: [4]u8 = @splat(0xCC);
    var short_service_exact: [4]u8 = @splat(0xCC);
    host_len = 99;
    service_len = 99;
    switch (platform.dns.copy_nameinfo_text(
        "::1",
        "443",
        &short_host,
        &short_service_exact,
        &host_len,
        &service_len,
    )) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 0), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqualStrings("::1", short_host[0..host_len]);
    try std.testing.expectEqualStrings("443", short_service_exact[0..service_len]);
    try std.testing.expectEqual(@as(u8, 0), short_host[3]);
    try std.testing.expectEqual(@as(u8, 0), short_service_exact[3]);
}

test "Dns: gated worker defers results and callback to loop thread" {
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var tracker: PhaseTracker = .{};
    var loop: Loop = undefined;
    try init_loop(&loop, &tracker);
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
    var dns: FakeDnsDriver = undefined;
    try dns.init_in_place(&loop, &exec);

    var state: FakeState = .{};
    var addresses: [2]DnsAddress = @splat(.{ .port = 9999 });
    var probe: Probe = .{};
    var req: DnsRequest = undefined;
    begin_fake(&probe, &req, &state);
    probe.tracker = &tracker;
    const loop_thread = std.Thread.getCurrentId();
    try dns.getaddrinfo(&req, "example.invalid", "80", .{}, &addresses);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try std.testing.expectEqual(@as(u16, 9999), addresses[0].port);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u16, 9999), addresses[0].port);

    release.open(io);
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(@as(usize, 2), probe.address_count);
    try std.testing.expectEqual(@as(u16, 80), addresses[0].port);
    try std.testing.expectEqual(loop_thread, probe.thread_id);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(!probe.fake_live_at_callback);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expect(!loop.alive());

    exec.shutdown();
    exec.deinit(gpa);
    exec_cleaned = true;
}
