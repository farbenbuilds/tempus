const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const io = std.testing.io;
const gpa = std.testing.allocator;
const timeout_ns = support.io_wait_timeout_ns;

const NativeLoop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;

const Summary = struct {
    backend_kind: tempus.BackendKind = .epoll,
    target_calls: usize = 0,
    shutdown_calls: usize = 0,
    client_close_calls: usize = 0,
    server_close_calls: usize = 0,
    listener_close_calls: usize = 0,
    target_kind: ?tempus.Error = null,
    target_progress: ?u64 = null,
    target_canceled: bool = false,
    target_os_domain: tempus.OsDomain = .none,
    target_os_value: u32 = 0,
    shutdown_progress: ?u64 = null,
    cancel_outcome: tempus.RequestCancelOutcome = .none,
    target_before_close: bool = false,
    requests_before_closes: bool = false,
    buffer_intact: bool = true,
    socket_closed_at_close: bool = true,
    inline_callback: bool = false,
    exactly_once: bool = true,
    closed_once: bool = true,
};

const HandleSummary = struct {
    request_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    order_ok: bool = false,
    phases_ok: bool = false,
    inline_callback: bool = false,
    release_phase_ok: bool = false,
    loop_idle: bool = false,
};

fn all_equal(slice: []const u8, value: u8) bool {
    for (slice) |byte| {
        if (byte != value) return false;
    }
    return true;
}

fn init_native_loop(
    comptime Loop: type,
    loop: *Loop,
    preference: tempus.LinuxBackendPreference,
    config: tempus.LoopConfig,
) !void {
    if (comptime platform.is_linux) {
        try loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = preference },
            config,
        );
    } else {
        if (comptime platform.is_kqueue) {
            try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, config);
        } else if (comptime platform.is_windows) {
            const clock = try platform.windows.MonotonicClock.init();
            try loop.init_in_place(gpa, clock, config);
        }
    }
}

fn Case(comptime Loop: type) type {
    const Session = support.tcp_session.Session(Loop);
    const Stream = Session.StreamType;

    return struct {
        const Self = @This();

        loop: *Loop,
        session: Session,
        read_req: Stream.ReadRequest = undefined,
        shutdown_req: Stream.ShutdownRequest = undefined,
        read_calls: usize = 0,
        shutdown_calls: usize = 0,
        read_result: ?tempus.Result = null,
        shutdown_result: ?tempus.Result = null,
        read_canceled: bool = false,
        watch_buffer: ?[]u8 = null,
        watch_fill: u8 = 0,
        buffer_intact: bool = true,
        inline_callback: bool = false,

        fn on_read(req: *Stream.ReadRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.read_calls += 1;
            self.read_result = req.result();
            self.read_canceled = req.is_canceled();
            self.session.record('r');
            if (self.watch_buffer) |buffer| {
                if (!all_equal(buffer, self.watch_fill)) self.buffer_intact = false;
            }
        }

        fn on_shutdown(req: *Stream.ShutdownRequest) void {
            const self: *Self = @ptrCast(@alignCast(req.userdata.?));
            self.shutdown_calls += 1;
            self.shutdown_result = req.result();
            self.session.record('s');
        }

        fn read_and_client_closed(self: *Self) bool {
            return self.read_calls == 1 and self.session.client_close_calls == 1;
        }

        fn eof_and_shutdown_done(self: *Self) bool {
            return self.read_calls == 1 and self.shutdown_calls == 1;
        }

        fn server_closed(self: *Self) bool {
            return self.session.server_close_calls == 1;
        }

        fn listener_closed(self: *Self) bool {
            return self.session.listener_close_calls == 1;
        }

        fn snapshot(self: *Self, outcome: tempus.RequestCancelOutcome) Summary {
            var summary = Summary{
                .backend_kind = self.loop.backend.active_kind(),
                .target_calls = self.read_calls,
                .shutdown_calls = self.shutdown_calls,
                .client_close_calls = self.session.client_close_calls,
                .server_close_calls = self.session.server_close_calls,
                .listener_close_calls = self.session.listener_close_calls,
                .cancel_outcome = outcome,
                .target_canceled = self.read_canceled,
                .target_before_close = blk: {
                    const read_index = self.session.order_index('r') orelse break :blk false;
                    const close_index = self.session.order_index('C') orelse break :blk false;
                    break :blk read_index < close_index;
                },
                .requests_before_closes = self.session.requests_before_closes(),
                .buffer_intact = self.buffer_intact,
                .socket_closed_at_close = !self.session.client_socket_valid_at_close and
                    !self.session.server_socket_valid_at_close and
                    !self.session.listener_socket_valid_at_close,
                .inline_callback = self.inline_callback,
                .exactly_once = self.read_calls <= 1 and self.shutdown_calls <= 1,
                .closed_once = self.session.client_close_calls <= 1 and
                    self.session.server_close_calls <= 1 and
                    self.session.listener_close_calls <= 1,
            };
            if (self.read_result) |result| switch (result) {
                .failure => |failure| {
                    summary.target_kind = failure.kind;
                    summary.target_os_domain = failure.os.domain;
                    summary.target_os_value = failure.os.value;
                },
                .progress => |progress| summary.target_progress = progress.amount,
            };
            if (self.shutdown_result) |result| switch (result) {
                .progress => |progress| summary.shutdown_progress = progress.amount,
                .failure => {},
            };
            return summary;
        }
    };
}

fn wait_connected(comptime Loop: type, loop: *Loop, session: *support.tcp_session.Session(Loop)) !void {
    try support.wait_for(
        Loop,
        loop,
        io,
        session,
        support.tcp_session.Session(Loop).connected_or_failed,
        timeout_ns,
    );
    if (session.take_errors()) |err| return err;
}

fn finish_closes(comptime Loop: type, loop: *Loop, case: anytype) !void {
    try case.session.close_server();
    try support.wait_for(Loop, loop, io, case, @TypeOf(case.*).server_closed, timeout_ns);
    try case.session.close_listener();
    try support.wait_for(Loop, loop, io, case, @TypeOf(case.*).listener_closed, timeout_ns);
    std.debug.assert(case.session.all_closes_done());
    std.debug.assert(case.session.requests_before_closes());
}

fn scenario_cancel_read(comptime Loop: type, preference: tempus.LinuxBackendPreference) !Summary {
    const CaseType = Case(Loop);
    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, preference, .{});
    defer loop.deinit(gpa);
    var case: CaseType = .{ .loop = &loop, .session = .{ .loop = &loop } };
    defer case.session.cleanup();
    try case.session.setup(.{});
    try wait_connected(Loop, &loop, &case.session);

    var buffer: [16]u8 = @splat(0x5A);
    case.watch_buffer = &buffer;
    case.watch_fill = 0x5A;
    case.read_req.init_in_place(CaseType.on_read, &case);
    try case.session.client.read(&case.read_req, &buffer);
    if (case.read_calls != 0) case.inline_callback = true;
    const outcome = try case.session.client.cancel(&case.read_req.request);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, outcome);
    if (case.read_calls != 0) case.inline_callback = true;
    try case.session.close_client();
    if (case.read_calls != 0 or case.session.client_close_calls != 0) case.inline_callback = true;
    try support.wait_for(Loop, &loop, io, &case, CaseType.read_and_client_closed, timeout_ns);
    try finish_closes(Loop, &loop, &case);
    case.buffer_intact = case.buffer_intact and all_equal(&buffer, 0x5A);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(case.session.requests_before_closes());
    return case.snapshot(outcome);
}

fn scenario_close_read(comptime Loop: type, preference: tempus.LinuxBackendPreference) !Summary {
    const CaseType = Case(Loop);
    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, preference, .{});
    defer loop.deinit(gpa);
    var case: CaseType = .{ .loop = &loop, .session = .{ .loop = &loop } };
    defer case.session.cleanup();
    try case.session.setup(.{});
    try wait_connected(Loop, &loop, &case.session);

    var buffer: [16]u8 = @splat(0x5A);
    case.watch_buffer = &buffer;
    case.watch_fill = 0x5A;
    case.read_req.init_in_place(CaseType.on_read, &case);
    try case.session.client.read(&case.read_req, &buffer);
    if (case.read_calls != 0) case.inline_callback = true;
    try case.session.close_client();
    if (case.read_calls != 0 or case.session.client_close_calls != 0) case.inline_callback = true;
    try support.wait_for(Loop, &loop, io, &case, CaseType.read_and_client_closed, timeout_ns);
    try finish_closes(Loop, &loop, &case);
    case.buffer_intact = case.buffer_intact and all_equal(&buffer, 0x5A);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(case.session.requests_before_closes());
    return case.snapshot(.none);
}

fn scenario_eof(comptime Loop: type, preference: tempus.LinuxBackendPreference) !Summary {
    const CaseType = Case(Loop);
    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, preference, .{});
    defer loop.deinit(gpa);
    var case: CaseType = .{ .loop = &loop, .session = .{ .loop = &loop } };
    defer case.session.cleanup();
    try case.session.setup(.{});
    try wait_connected(Loop, &loop, &case.session);

    var buffer: [16]u8 = @splat(0x5A);
    case.watch_buffer = &buffer;
    case.watch_fill = 0x5A;
    case.read_req.init_in_place(CaseType.on_read, &case);
    case.shutdown_req.init_in_place(CaseType.on_shutdown, &case);
    try case.session.server.read(&case.read_req, &buffer);
    try case.session.client.shutdown(&case.shutdown_req);
    if (case.read_calls != 0 or case.shutdown_calls != 0) case.inline_callback = true;
    try support.wait_for(Loop, &loop, io, &case, CaseType.eof_and_shutdown_done, timeout_ns);
    try case.session.close_client();
    try support.wait_for(Loop, &loop, io, &case, CaseType.read_and_client_closed, timeout_ns);
    try finish_closes(Loop, &loop, &case);
    case.buffer_intact = case.buffer_intact and all_equal(&buffer, 0x5A);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(case.session.requests_before_closes());
    return case.snapshot(.none);
}

const HandleProbe = struct {
    phase: *u8,
    order: [8]u8 = @splat(0),
    order_len: usize = 0,
    request_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    request_phase: u8 = 255,
    release_phase: u8 = 255,
    close_phase: u8 = 255,

    fn record(self: *HandleProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn on_request(req: *tempus.Request) void {
        const self: *HandleProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        self.request_phase = self.phase.*;
        self.record('Q');
    }

    fn release(handle: *tempus.Handle) void {
        const self: *HandleProbe = @ptrCast(@alignCast(handle.userdata.?));
        self.release_calls += 1;
        self.release_phase = self.phase.*;
        self.record('R');
    }

    fn close(handle: *tempus.Handle) void {
        const self: *HandleProbe = @ptrCast(@alignCast(handle.userdata.?));
        self.close_calls += 1;
        self.close_phase = self.phase.*;
        self.record('C');
    }
};

fn record_phase(context: ?*anyopaque, phase: tempus.LoopPhase) void {
    const target: *u8 = @ptrCast(@alignCast(context.?));
    target.* = @backingInt(phase);
}

fn scenario_handle_close(
    comptime Loop: type,
    preference: tempus.LinuxBackendPreference,
) !HandleSummary {
    var phase: u8 = 255;
    var loop: Loop = undefined;
    try init_native_loop(Loop, &loop, preference, .{
        .phase_hook = record_phase,
        .phase_hook_context = &phase,
    });
    defer loop.deinit(gpa);
    var probe: HandleProbe = .{ .phase = &phase };
    var handle: tempus.Handle = undefined;
    handle.init_in_place_with_release(.stream, HandleProbe.close, HandleProbe.release, &probe);
    var request: tempus.Request = undefined;
    request.init_in_place_on_handle(&handle, HandleProbe.on_request, &probe);
    try loop.register_handle(&handle, true);
    try loop.handle_activate(&handle);
    try loop.submit_request(&request);
    try loop.activate_request(&request);

    try loop.close_handle(&handle);
    if (probe.request_calls != 0 or probe.release_calls != 0 or probe.close_calls != 0) {
        return error.InlineCloseCallback;
    }
    try loop.post_completion(io, &request, .{ .progress = .{ .amount = 3 } });
    if (probe.request_calls != 0 or probe.release_calls != 0 or probe.close_calls != 0) {
        return error.InlineCompletionCallback;
    }
    try loop.run_now(io);
    const inline_callback = false;
    const expected_order = "QRC";
    const order_ok = probe.order_len == expected_order.len and
        std.mem.eql(u8, probe.order[0..probe.order_len], expected_order);
    const phases_ok = probe.request_phase == @backingInt(tempus.LoopPhase.completions) and
        probe.release_phase == @backingInt(tempus.LoopPhase.close) and
        probe.close_phase == @backingInt(tempus.LoopPhase.close);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(order_ok);
    try std.testing.expect(phases_ok);
    try std.testing.expect(!loop.alive());
    return .{
        .request_calls = probe.request_calls,
        .release_calls = probe.release_calls,
        .close_calls = probe.close_calls,
        .order_ok = order_ok,
        .phases_ok = phases_ok,
        .inline_callback = inline_callback,
        .release_phase_ok = probe.release_calls == 1 and
            probe.release_phase == @backingInt(tempus.LoopPhase.close),
        .loop_idle = !loop.alive(),
    };
}

const AllSummary = struct {
    cancel_read: Summary,
    close_read: Summary,
    eof: Summary,
    handle_close: HandleSummary,
};

fn run_all_cases(comptime Loop: type, preference: tempus.LinuxBackendPreference) !AllSummary {
    return .{
        .cancel_read = try scenario_cancel_read(Loop, preference),
        .close_read = try scenario_close_read(Loop, preference),
        .eof = try scenario_eof(Loop, preference),
        .handle_close = try scenario_handle_close(Loop, preference),
    };
}

fn expect_cancel_code(summary: Summary, kind: tempus.BackendKind) !void {
    switch (kind) {
        .epoll, .kqueue => {
            try std.testing.expectEqual(tempus.OsDomain.none, summary.target_os_domain);
            try std.testing.expectEqual(@as(u32, 0), summary.target_os_value);
        },
        .io_uring => {
            try std.testing.expectEqual(tempus.OsDomain.posix, summary.target_os_domain);
            const canceled_code: u32 = if (comptime platform.is_linux)
                @intCast(@backingInt(std.posix.E.CANCELED))
            else
                0;
            try std.testing.expectEqual(canceled_code, summary.target_os_value);
        },
        .iocp => {
            try std.testing.expectEqual(tempus.OsDomain.windows, summary.target_os_domain);
            const aborted_code: u32 = if (comptime platform.is_windows)
                tempus.platform.windows.sys.error_operation_aborted
            else
                0;
            try std.testing.expectEqual(aborted_code, summary.target_os_value);
        },
        else => {},
    }
}

fn expect_summary_invariants(summary: Summary) !void {
    try std.testing.expectEqual(@as(usize, 1), summary.target_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.client_close_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.server_close_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.listener_close_calls);
    try std.testing.expect(!summary.inline_callback);
    try std.testing.expect(summary.exactly_once);
    try std.testing.expect(summary.closed_once);
    try std.testing.expect(summary.buffer_intact);
    try std.testing.expect(summary.socket_closed_at_close);
    try std.testing.expect(summary.target_before_close);
    try std.testing.expect(summary.requests_before_closes);
}

fn expect_handle_invariants(summary: HandleSummary) !void {
    try std.testing.expectEqual(@as(usize, 1), summary.request_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.release_calls);
    try std.testing.expectEqual(@as(usize, 1), summary.close_calls);
    try std.testing.expect(summary.order_ok);
    try std.testing.expect(summary.phases_ok);
    try std.testing.expect(!summary.inline_callback);
    try std.testing.expect(summary.release_phase_ok);
    try std.testing.expect(summary.loop_idle);
}

fn expect_summary_parity(expected: Summary, actual: Summary) !void {
    try std.testing.expectEqual(expected.target_calls, actual.target_calls);
    try std.testing.expectEqual(expected.shutdown_calls, actual.shutdown_calls);
    try std.testing.expectEqual(expected.client_close_calls, actual.client_close_calls);
    try std.testing.expectEqual(expected.server_close_calls, actual.server_close_calls);
    try std.testing.expectEqual(expected.listener_close_calls, actual.listener_close_calls);
    try std.testing.expectEqual(expected.target_kind, actual.target_kind);
    try std.testing.expectEqual(expected.target_progress, actual.target_progress);
    try std.testing.expectEqual(expected.target_canceled, actual.target_canceled);
    try std.testing.expectEqual(expected.shutdown_progress, actual.shutdown_progress);
    try std.testing.expectEqual(expected.cancel_outcome, actual.cancel_outcome);
    try std.testing.expectEqual(expected.target_before_close, actual.target_before_close);
    try std.testing.expectEqual(expected.requests_before_closes, actual.requests_before_closes);
    try std.testing.expectEqual(expected.buffer_intact, actual.buffer_intact);
    try std.testing.expectEqual(expected.socket_closed_at_close, actual.socket_closed_at_close);
    try std.testing.expectEqual(expected.inline_callback, actual.inline_callback);
    try std.testing.expectEqual(expected.exactly_once, actual.exactly_once);
    try std.testing.expectEqual(expected.closed_once, actual.closed_once);
}

fn expect_handle_parity(expected: HandleSummary, actual: HandleSummary) !void {
    try std.testing.expectEqual(expected.request_calls, actual.request_calls);
    try std.testing.expectEqual(expected.release_calls, actual.release_calls);
    try std.testing.expectEqual(expected.close_calls, actual.close_calls);
    try std.testing.expectEqual(expected.order_ok, actual.order_ok);
    try std.testing.expectEqual(expected.phases_ok, actual.phases_ok);
    try std.testing.expectEqual(expected.inline_callback, actual.inline_callback);
    try std.testing.expectEqual(expected.release_phase_ok, actual.release_phase_ok);
    try std.testing.expectEqual(expected.loop_idle, actual.loop_idle);
}

fn expect_all_invariants(results: AllSummary) !void {
    try expect_summary_invariants(results.cancel_read);
    try expect_summary_invariants(results.close_read);
    try expect_summary_invariants(results.eof);
    try expect_handle_invariants(results.handle_close);
    try std.testing.expectEqual(@as(usize, 1), results.eof.shutdown_calls);
    try std.testing.expectEqual(@as(?u64, 0), results.eof.shutdown_progress);
    try std.testing.expectEqual(@as(?tempus.Error, error.EndOfStream), results.eof.target_kind);
    try std.testing.expectEqual(tempus.OsDomain.none, results.eof.target_os_domain);
    try std.testing.expectEqual(@as(u32, 0), results.eof.target_os_value);
    try std.testing.expectEqual(@as(?tempus.Error, error.Canceled), results.cancel_read.target_kind);
    try std.testing.expectEqual(@as(?tempus.Error, error.Canceled), results.close_read.target_kind);
    try std.testing.expect(results.cancel_read.target_canceled);
    try std.testing.expect(results.close_read.target_canceled);
    try expect_cancel_code(results.cancel_read, results.cancel_read.backend_kind);
    try expect_cancel_code(results.close_read, results.close_read.backend_kind);
}

fn expect_all_parity(expected: AllSummary, actual: AllSummary) !void {
    try expect_summary_parity(expected.cancel_read, actual.cancel_read);
    try expect_summary_parity(expected.close_read, actual.close_read);
    try expect_summary_parity(expected.eof, actual.eof);
    try expect_handle_parity(expected.handle_close, actual.handle_close);
}

test "Platform parity: native runtime close cancel buffer and error invariants" {
    if (comptime NativeLoop == void) return error.SkipZigTest;
    const results = try run_all_cases(NativeLoop, .auto);
    try expect_all_invariants(results);
}

test "Platform parity: linux forced epoll and io_uring match across backends" {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    const epoll = try run_all_cases(NativeLoop, .force_epoll);
    try expect_all_invariants(epoll);
    const uring = run_all_cases(NativeLoop, .force_io_uring) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    try expect_all_invariants(uring);
    try expect_all_parity(epoll, uring);
}
