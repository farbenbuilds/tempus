const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const dns_posix_supported = switch (builtin.target.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const native_supported = dns_posix_supported or builtin.target.os.tag == .windows;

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
    }

    fn done(self: *const Probe) bool {
        return self.calls == 1;
    }
};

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

test "Dns: native numeric getaddrinfo and getnameinfo round trip" {
    if (comptime !native_supported) return error.SkipZigTest;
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
    var dns: Dns = undefined;
    try dns.init_in_place(&loop, &exec);

    var addresses: [4]DnsAddress = @splat(.{});
    var probe: Probe = .{};
    var req: DnsRequest = undefined;
    const loop_thread = std.Thread.getCurrentId();
    begin(&probe, &req);
    probe.tracker = &tracker;
    try dns.getaddrinfo(
        &req,
        "127.0.0.1",
        "8080",
        .{
            .family = .ipv4,
            .socket_type = .stream,
            .protocol = .tcp,
            .numeric_host = true,
            .numeric_service = true,
        },
        &addresses,
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(tempus.DnsOp.getaddrinfo, probe.op.?);
    try std.testing.expect(probe.address_count >= 1);
    try std.testing.expectEqual(loop_thread, probe.thread_id);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.DnsFamily.ipv4, addresses[0].family);
    try std.testing.expectEqual(@as(u16, 8080), addresses[0].port);
    try std.testing.expectEqual(tempus.DnsSocketType.stream, addresses[0].socket_type);
    try std.testing.expectEqual(tempus.DnsProtocol.tcp, addresses[0].protocol);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, addresses[0].addr[0..4]);

    begin(&probe, &req);
    try dns.getaddrinfo(
        &req,
        "127.0.0.1",
        "80",
        .{ .family = .ipv4, .socket_type = .stream, .protocol = .tcp },
        &addresses,
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expect(probe.address_count >= 1);
    try std.testing.expectEqual(@as(u16, 80), addresses[0].port);

    var host_buffer: [64]u8 = @splat(0);
    var service_buffer: [16]u8 = @splat(0);
    begin(&probe, &req);
    try dns.getnameinfo(
        &req,
        addresses[0],
        &host_buffer,
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqual(tempus.DnsOp.getnameinfo, probe.op.?);
    try std.testing.expectEqualStrings("127.0.0.1", host_buffer[0..probe.host_len]);
    try std.testing.expectEqualStrings("80", service_buffer[0..probe.service_len]);
    try std.testing.expectEqual(@as(u8, 0), host_buffer[probe.host_len]);
    try std.testing.expectEqual(@as(u8, 0), service_buffer[probe.service_len]);

    var exact_host: [10]u8 = @splat(0xCC);
    var exact_service: [3]u8 = @splat(0xCC);
    begin(&probe, &req);
    try dns.getnameinfo(
        &req,
        addresses[0],
        &exact_host,
        &exact_service,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqualStrings("127.0.0.1", exact_host[0..probe.host_len]);
    try std.testing.expectEqualStrings("80", exact_service[0..probe.service_len]);
    try std.testing.expectEqual(@as(u8, 0), exact_host[9]);
    try std.testing.expectEqual(@as(u8, 0), exact_service[2]);

    var one_short_host: [9]u8 = @splat(0xCC);
    begin(&probe, &req);
    try dns.getnameinfo(
        &req,
        addresses[0],
        &one_short_host,
        &exact_service,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    const short_host_failure = try expect_failure(&probe, error.BufferTooSmall);
    try std.testing.expectEqual(tempus.OsDomain.none, short_host_failure.os.domain);
    try std.testing.expectEqual(@as(u32, 0), short_host_failure.os.value);

    const loopback6 = DnsAddress.ipv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 443, 0, 0);
    var host6: [4]u8 = @splat(0xCC);
    var service6: [4]u8 = @splat(0xCC);
    begin(&probe, &req);
    try dns.getnameinfo(
        &req,
        loopback6,
        &host6,
        &service6,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqualStrings("::1", host6[0..probe.host_len]);
    try std.testing.expectEqualStrings("443", service6[0..probe.service_len]);
    try std.testing.expectEqual(@as(u8, 0), host6[3]);
    try std.testing.expectEqual(@as(u8, 0), service6[3]);

    begin(&probe, &req);
    try dns.getaddrinfo(
        &req,
        "not-an-address",
        "80",
        .{
            .family = .ipv4,
            .socket_type = .stream,
            .protocol = .tcp,
            .numeric_host = true,
            .numeric_service = true,
        },
        &addresses,
    );
    try wait_request(&loop, &exec, &probe);
    const invalid_failure = try expect_failure(&probe, error.NotFound);
    if (comptime platform.is_windows) {
        try std.testing.expectEqual(tempus.OsDomain.windows, invalid_failure.os.domain);
        try std.testing.expectEqual(@as(u32, 11001), invalid_failure.os.value);
    } else {
        const expected_raw: u32 = @bitCast(@as(i32, @intCast(@backingInt(std.c.EAI.NONAME))));
        try std.testing.expectEqual(tempus.OsDomain.posix, invalid_failure.os.domain);
        try std.testing.expectEqual(expected_raw, invalid_failure.os.value);
    }
    try std.testing.expectEqual(@as(usize, 0), probe.address_count);

    var small_host: [4]u8 = @splat(0);
    begin(&probe, &req);
    try dns.getnameinfo(
        &req,
        addresses[0],
        &small_host,
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    _ = try expect_failure(&probe, error.BufferTooSmall);

    probe = .{};
    try dns.getnameinfo(
        &req,
        addresses[0],
        &host_buffer,
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expectEqualStrings("127.0.0.1", host_buffer[0..probe.host_len]);

    begin(&probe, &req);
    try std.testing.expectError(error.BufferTooSmall, dns.getaddrinfo(
        &req,
        "127.0.0.1",
        "80",
        .{ .family = .ipv4, .numeric_host = true, .numeric_service = true },
        &.{},
    ));
    try std.testing.expectError(error.InvalidArgument, dns.getaddrinfo(
        &req,
        "",
        "80",
        .{ .family = .ipv4, .numeric_host = true },
        &addresses,
    ));
    try std.testing.expectError(error.InvalidArgument, dns.getaddrinfo(
        &req,
        "bad\x00host",
        "80",
        .{ .family = .ipv4, .numeric_host = true },
        &addresses,
    ));
    try std.testing.expectError(error.BufferTooSmall, dns.getnameinfo(
        &req,
        addresses[0],
        &.{},
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    ));
    try std.testing.expectError(error.InvalidArgument, dns.getnameinfo(
        &req,
        .{},
        &host_buffer,
        &service_buffer,
        .{ .numeric_host = true, .numeric_service = true },
    ));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);

    probe = .{};
    try dns.getaddrinfo(
        &req,
        "127.0.0.1",
        "8080",
        .{
            .family = .ipv4,
            .socket_type = .stream,
            .protocol = .tcp,
            .numeric_host = true,
            .numeric_service = true,
        },
        &addresses,
    );
    try wait_request(&loop, &exec, &probe);
    try expect_progress(&probe, 0);
    try std.testing.expect(probe.address_count >= 1);
    try std.testing.expectEqual(@as(u16, 8080), addresses[0].port);
}

test "Dns: EAI and WSA mapping preserves raw codes and typed families" {
    if (comptime platform.is_windows) {
        const cases = [_]struct { code: i32, kind: tempus.Error }{
            .{ .code = 11001, .kind = error.NotFound },
            .{ .code = 11002, .kind = error.WouldBlock },
            .{ .code = 11003, .kind = error.NotFound },
            .{ .code = 11004, .kind = error.NotFound },
            .{ .code = 10014, .kind = error.BufferTooSmall },
            .{ .code = 10022, .kind = error.InvalidArgument },
            .{ .code = 10047, .kind = error.NotSupported },
            .{ .code = 10044, .kind = error.NotSupported },
            .{ .code = 10043, .kind = error.NotSupported },
            .{ .code = 10060, .kind = error.Timeout },
            .{ .code = 8, .kind = error.OutOfMemory },
            .{ .code = 10055, .kind = error.OutOfMemory },
        };
        for (cases) |case| {
            const failure = platform.dns.native.failure_from_code(case.code);
            try std.testing.expectEqual(case.kind, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(@as(u32, @intCast(case.code)), failure.os.value);
        }
    } else if (comptime dns_posix_supported) {
        const PosixMap = struct {
            fn eai_from_name(comptime name: []const u8) ?std.c.EAI {
                const info = @typeInfo(std.c.EAI).@"enum";
                inline for (info.field_names, info.field_values) |field_name, field_value| {
                    if (comptime std.mem.eql(u8, field_name, name)) {
                        return @fromBackingInt(field_value);
                    }
                }
                return null;
            }

            fn expect_eai(rc: std.c.EAI, system_errno: c_int, kind: tempus.Error) !void {
                const failure = platform.dns.native.failure_from_eai(rc, system_errno);
                try std.testing.expectEqual(kind, failure.kind);
                try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
                if (rc == .SYSTEM) {
                    try std.testing.expectEqual(
                        @as(u32, @intCast(@backingInt(std.posix.E.ACCES))),
                        failure.os.value,
                    );
                } else {
                    const expected_raw: u32 = @bitCast(@as(i32, @intCast(@backingInt(rc))));
                    try std.testing.expectEqual(expected_raw, failure.os.value);
                }
            }
        };
        try PosixMap.expect_eai(.NONAME, 0, error.NotFound);
        try PosixMap.expect_eai(.NODATA, 0, error.NotFound);
        try PosixMap.expect_eai(.AGAIN, 0, error.WouldBlock);
        try PosixMap.expect_eai(.MEMORY, 0, error.OutOfMemory);
        try PosixMap.expect_eai(.OVERFLOW, 0, error.BufferTooSmall);
        try PosixMap.expect_eai(.FAMILY, 0, error.NotSupported);
        try PosixMap.expect_eai(.SOCKTYPE, 0, error.NotSupported);
        try PosixMap.expect_eai(.SERVICE, 0, error.NotSupported);
        try PosixMap.expect_eai(.BADFLAGS, 0, error.InvalidArgument);
        try PosixMap.expect_eai(.SYSTEM, @intCast(@backingInt(std.posix.E.ACCES)), error.AccessDenied);
        if (PosixMap.eai_from_name("PROTOCOL")) |rc| {
            try PosixMap.expect_eai(rc, 0, error.NotSupported);
        }
        if (PosixMap.eai_from_name("BADHINTS")) |rc| {
            try PosixMap.expect_eai(rc, 0, error.InvalidArgument);
        }
    } else {
        return error.SkipZigTest;
    }
}

test "Dns: native conversion seam reports insufficient capacity and copies entries" {
    var count: usize = 99;
    if (comptime dns_posix_supported) {
        var sa1: std.c.sockaddr.in = .{
            .family = @intCast(std.c.AF.INET),
            .port = std.mem.nativeToBig(u16, 80),
            .addr = 0,
        };
        @memcpy(std.mem.asBytes(&sa1.addr)[0..4], &[_]u8{ 127, 0, 0, 1 });
        var sa2: std.c.sockaddr.in = .{
            .family = @intCast(std.c.AF.INET),
            .port = std.mem.nativeToBig(u16, 443),
            .addr = 0,
        };
        @memcpy(std.mem.asBytes(&sa2.addr)[0..4], &[_]u8{ 10, 0, 0, 1 });
        var entry2: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
        entry2.family = @intCast(std.c.AF.INET);
        entry2.socktype = @intCast(std.c.SOCK.STREAM);
        entry2.protocol = @intCast(std.c.IPPROTO.TCP);
        entry2.addrlen = @intCast(@sizeOf(std.c.sockaddr.in));
        entry2.addr = @ptrCast(&sa2);
        entry2.next = null;
        var entry1: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
        entry1.family = @intCast(std.c.AF.INET);
        entry1.socktype = @intCast(std.c.SOCK.STREAM);
        entry1.protocol = @intCast(std.c.IPPROTO.TCP);
        entry1.addrlen = @intCast(@sizeOf(std.c.sockaddr.in));
        entry1.addr = @ptrCast(&sa1);
        entry1.next = &entry2;

        var one: [1]DnsAddress = @splat(.{});
        try std.testing.expectError(
            error.BufferTooSmall,
            platform.dns.native.copy_addrinfo_list(&entry1, &one, &count),
        );
        try std.testing.expectEqual(@as(usize, 0), count);
        var two: [2]DnsAddress = @splat(.{});
        try platform.dns.native.copy_addrinfo_list(&entry1, &two, &count);
        try std.testing.expectEqual(@as(usize, 2), count);
        try std.testing.expectEqual(@as(u16, 80), two[0].port);
        try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, two[0].addr[0..4]);
        try std.testing.expectEqual(@as(u16, 443), two[1].port);
        try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, two[1].addr[0..4]);
        try std.testing.expectEqual(tempus.DnsSocketType.stream, two[0].socket_type);
        try std.testing.expectEqual(tempus.DnsProtocol.tcp, two[0].protocol);
    } else if (comptime platform.is_windows) {
        var sa1: platform.dns.native.SockAddrIn = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, 80),
            .addr = 0,
        };
        @memcpy(std.mem.asBytes(&sa1.addr)[0..4], &[_]u8{ 127, 0, 0, 1 });
        var sa2: platform.dns.native.SockAddrIn = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, 443),
            .addr = 0,
        };
        @memcpy(std.mem.asBytes(&sa2.addr)[0..4], &[_]u8{ 10, 0, 0, 1 });
        var entry2: platform.dns.native.AddrInfoW = .{};
        entry2.family = 2;
        entry2.socktype = 1;
        entry2.protocol = 6;
        entry2.addrlen = @sizeOf(platform.dns.native.SockAddrIn);
        entry2.addr = @ptrCast(&sa2);
        var entry1: platform.dns.native.AddrInfoW = .{};
        entry1.family = 2;
        entry1.socktype = 1;
        entry1.protocol = 6;
        entry1.addrlen = @sizeOf(platform.dns.native.SockAddrIn);
        entry1.addr = @ptrCast(&sa1);
        entry1.next = &entry2;

        var one: [1]DnsAddress = @splat(.{});
        try std.testing.expectError(
            error.BufferTooSmall,
            platform.dns.native.copy_addrinfo_list(&entry1, &one, &count),
        );
        try std.testing.expectEqual(@as(usize, 0), count);
        var two: [2]DnsAddress = @splat(.{});
        try platform.dns.native.copy_addrinfo_list(&entry1, &two, &count);
        try std.testing.expectEqual(@as(usize, 2), count);
        try std.testing.expectEqual(@as(u16, 80), two[0].port);
        try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, two[0].addr[0..4]);
        try std.testing.expectEqual(@as(u16, 443), two[1].port);
        try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, two[1].addr[0..4]);
        try std.testing.expectEqual(tempus.DnsSocketType.stream, two[0].socket_type);
        try std.testing.expectEqual(tempus.DnsProtocol.tcp, two[0].protocol);
    } else {
        return error.SkipZigTest;
    }
}
