const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const is_windows_target = builtin.target.os.tag == .windows;

const windows = if (is_windows_target) platform.windows else struct {};

const WindowsLoop = if (is_windows_target)
    tempus.LoopType(platform.windows.Backend, platform.windows.MonotonicClock)
else
    void;

const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;

const win = std.os.windows;
const DWORD = win.DWORD;
const BOOL = win.BOOL;
const HANDLE = win.HANDLE;

const pipe_access_duplex: DWORD = 0x0000_0003;
const file_flag_overlapped: DWORD = 0x4000_0000;
const file_flag_first_pipe_instance: DWORD = 0x0008_0000;
const generic_read: DWORD = 0x8000_0000;
const generic_write: DWORD = 0x4000_0000;
const open_existing: DWORD = 3;
const error_pipe_connected: DWORD = 535;

extern "kernel32" fn CreateNamedPipeA(
    lp_name: [*:0]const u8,
    dw_open_mode: DWORD,
    dw_pipe_mode: DWORD,
    n_max_instances: DWORD,
    n_out_buffer_size: DWORD,
    n_in_buffer_size: DWORD,
    n_default_time_out: DWORD,
    lp_security_attributes: ?*anyopaque,
) callconv(.winapi) HANDLE;

extern "kernel32" fn CreateFileA(
    lp_file_name: [*:0]const u8,
    dw_desired_access: DWORD,
    dw_share_mode: DWORD,
    lp_security_attributes: ?*anyopaque,
    dw_creation_disposition: DWORD,
    dw_flags_and_attributes: DWORD,
    h_template_file: ?HANDLE,
) callconv(.winapi) HANDLE;

extern "kernel32" fn ConnectNamedPipe(h_named_pipe: HANDLE, lp_overlapped: ?*anyopaque) callconv(.winapi) BOOL;

extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

const PipePair = struct {
    server: windows.BoundHandle,
    client: windows.BoundHandle,

    fn close(self: *PipePair) void {
        if (self.server.is_valid()) win.CloseHandle(self.server.raw());
        if (self.client.is_valid()) win.CloseHandle(self.client.raw());
        self.* = undefined;
    }
};

fn open_pipe_pair(nonce: *u32) !PipePair {
    var name_buf: [128]u8 = @splat(0);
    nonce.* += 1;
    const written = try std.fmt.bufPrint(
        name_buf[0 .. name_buf.len - 1],
        "\\\\.\\pipe\\tempus-test-{d}-{d}",
        .{ win.GetCurrentProcessId(), nonce.* },
    );
    name_buf[written.len] = 0;
    const name: [*:0]const u8 = @ptrCast(&name_buf);

    const server_raw = CreateNamedPipeA(
        name,
        pipe_access_duplex | file_flag_overlapped | file_flag_first_pipe_instance,
        0,
        1,
        4096,
        4096,
        0,
        null,
    );
    if (server_raw == win.INVALID_HANDLE_VALUE) return error.CreateNamedPipeFailed;
    const server = windows.BoundHandle.init(windows.Handle.from_raw(server_raw));
    errdefer win.CloseHandle(server_raw);

    const client_raw = CreateFileA(
        name,
        generic_read | generic_write,
        0,
        null,
        open_existing,
        file_flag_overlapped,
        null,
    );
    if (client_raw == win.INVALID_HANDLE_VALUE) return error.CreateFileFailed;
    const client = windows.BoundHandle.init(windows.Handle.from_raw(client_raw));
    errdefer win.CloseHandle(client_raw);

    if (!ConnectNamedPipe(server_raw, null).toBool()) {
        if (GetLastError() != error_pipe_connected) return error.ConnectNamedPipeFailed;
    }
    return .{ .server = server, .client = client };
}

fn backend_wake(context: ?*anyopaque) void {
    const backend: *windows.IocpBackend = @ptrCast(@alignCast(context.?));
    backend.wake();
}

fn wake_worker(
    backend: *windows.IocpBackend,
    gate: *support.ManualGate,
    gate_observed: *std.atomic.Value(bool),
) void {
    var budget = support.WaitBudget.init(16);
    const opened = budget.poll(gate);
    gate_observed.store(opened, .release);
    backend.wake();
}

fn config_validation() !void {
    try (windows.Config{}).validate();
    try std.testing.expectError(error.InvalidArgument, (windows.Config{ .max_ops = 0 }).validate());
    try std.testing.expectError(error.InvalidArgument, (windows.Config{ .event_batch_max = 0 }).validate());
    try std.testing.expectError(
        error.InvalidArgument,
        windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 0 }),
    );
}

fn wake_coalesces_and_timeouts() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    backend.wake();
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(2_000_000)).len);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(1)).len);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
}

fn cross_thread_wake() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var gate: support.ManualGate = .{};
    gate.open();
    var gate_observed = std.atomic.Value(bool).init(false);
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, 2 * std.time.ns_per_s, &backend, backend_wake);
    defer watchdog.stop(io);
    const thread = try std.Thread.spawn(.{}, wake_worker, .{ &backend, &gate, &gate_observed });
    const events = backend.poll(null) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expect(gate_observed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

fn handle_socket_separation() !void {
    try std.testing.expect(windows.Handle != windows.Socket);
    try std.testing.expect(!windows.Handle.invalid.is_valid());
    try std.testing.expect(!windows.Socket.invalid.is_valid());

    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var invalid_handle = windows.BoundHandle.init(.invalid);
    var invalid_socket = windows.BoundSocket.init(.invalid);
    var buffer: [8]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, backend.submit_read(&invalid_handle, &buffer, 0, 1));
    try std.testing.expectError(error.InvalidArgument, backend.submit_write(&invalid_handle, "x", 0, 2));
    try std.testing.expectError(error.InvalidArgument, backend.submit_socket_recv(&invalid_socket, &buffer, 3));
    try std.testing.expectError(error.InvalidArgument, backend.submit_socket_send(&invalid_socket, "x", 4));
    try std.testing.expectError(error.InvalidArgument, backend.bind_handle(&invalid_handle));
    try std.testing.expectError(error.InvalidArgument, backend.bind_socket(&invalid_socket));

    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    try std.testing.expectError(
        error.NotSupported,
        backend.watch_fd(&pipe.server, .{ .readable = true }, 5),
    );
}

fn cancel_blocked_read_record() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0x5A);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x301);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);

    try backend.cancel_token(0x301);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    try std.testing.expectError(error.Busy, backend.cancel_token(0x301));

    const events = try backend.poll(3_000_000_000);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u64, 0x301), events[0].token);
    try std.testing.expect(events[0].get_flags().canceled);
    try std.testing.expectEqual(@as(i32, -995), events[0].result_code);
    try std.testing.expectEqual(@as(u8, 0x5A), buffer[0]);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());

    const result = backend.event_result(events[0]);
    try std.testing.expectEqual(tempus.Error.Canceled, result.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 995), result.failure.os.value);

    try backend.finish_token(0x301);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectError(error.InvalidArgument, backend.finish_token(0x301));
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
}

fn mark_found_token(
    found: *[4]?contract.ReadyEvent,
    tokens: []const u64,
    event: contract.ReadyEvent,
) void {
    std.debug.assert(tokens.len <= found.len);
    for (tokens, 0..) |token, index| {
        if (event.token == token) found[index] = event;
    }
}

fn poll_until_tokens(
    backend: *windows.IocpBackend,
    found: *[4]?contract.ReadyEvent,
    tokens: []const u64,
) !void {
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            mark_found_token(found, tokens, event);
        }
        var complete = true;
        for (found[0..tokens.len]) |entry| {
            if (entry == null) complete = false;
        }
        if (complete) return;
    }
    return error.ExpectedReadyEvents;
}

fn completion_before_cancel_keeps_slot() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x401);
    try backend.submit_write(&pipe.client, "ok", 0, 0x402);
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());

    var found: [4]?contract.ReadyEvent = @splat(null);
    try poll_until_tokens(&backend, &found, &.{ 0x401, 0x402 });
    const read_event = found[0].?;
    const write_event = found[1].?;
    try std.testing.expectEqual(@as(i32, 2), read_event.result_code);
    try std.testing.expect(!read_event.get_flags().canceled);
    try std.testing.expectEqual(@as(i32, 2), write_event.result_code);
    try std.testing.expectEqualStrings("ok", buffer[0..2]);
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());
    try std.testing.expectError(error.Busy, backend.cancel_token(0x401));
    try std.testing.expectEqual(@as(u32, 2), backend.active_count());
    try backend.finish_token(0x401);
    try backend.finish_token(0x402);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn cancel_after_data_race_linearizes() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x501);
    try backend.submit_write(&pipe.client, "ok", 0, 0x502);
    try backend.cancel_token(0x501);

    var read_event: ?contract.ReadyEvent = null;
    var write_event: ?contract.ReadyEvent = null;
    var attempts: usize = 0;
    while (attempts < 200 and (read_event == null or write_event == null)) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token == 0x501) read_event = event;
            if (event.token == 0x502) write_event = event;
        }
    }
    const terminal = read_event orelse return error.ExpectedReadTerminal;
    _ = write_event orelse return error.ExpectedWriteEvent;
    if (terminal.get_flags().canceled) {
        try std.testing.expectEqual(@as(i32, -995), terminal.result_code);
    } else {
        try std.testing.expectEqual(@as(i32, 2), terminal.result_code);
        try std.testing.expectEqualStrings("ok", buffer[0..2]);
    }
    try std.testing.expectEqual(@as(u32, 0), backend.pending_cancel_count());
    try backend.finish_token(0x501);
    try backend.finish_token(0x502);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
}

fn event_result_mapping() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var canceled: contract.ReadyEvent = .{ .token = 1, .result_code = -995 };
    canceled.set_flags(.{ .canceled = true });
    const canceled_result = backend.event_result(canceled);
    try std.testing.expectEqual(tempus.Error.Canceled, canceled_result.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, canceled_result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 995), canceled_result.failure.os.value);

    const progress = backend.event_result(.{ .token = 2, .result_code = 7 });
    try std.testing.expectEqual(@as(u64, 7), progress.progress.amount);
    const broken = backend.event_result(.{ .token = 3, .result_code = -109 });
    try std.testing.expectEqual(tempus.Error.EndOfStream, broken.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, broken.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 109), broken.failure.os.value);
    const interrupted = backend.event_result(.{ .token = 4, .result_code = -10004 });
    try std.testing.expectEqual(tempus.Error.Interrupted, interrupted.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, interrupted.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 10004), interrupted.failure.os.value);
    var canceled_positive: contract.ReadyEvent = .{ .token = 5, .result_code = 9 };
    canceled_positive.set_flags(.{ .canceled = true });
    const canceled_default = backend.event_result(canceled_positive);
    try std.testing.expectEqual(tempus.Error.Canceled, canceled_default.failure.kind);
    try std.testing.expectEqual(@as(u32, 995), canceled_default.failure.os.value);
}

fn contract_validation() !void {
    contract.validate_full_backend(windows.IocpBackend);
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    try std.testing.expectEqual(contract.BackendKind.iocp, backend.active_kind());
}

fn loop_close_drain() !void {
    const Probe = struct {
        order: [8]u8 = @splat(0),
        order_len: usize = 0,
        release_calls: usize = 0,
        close_calls: usize = 0,
        request_calls: usize = 0,
        active_zero_at_close: bool = false,
        cancels_zero_at_close: bool = false,
        saw_canceled: bool = false,
        loop: ?*WindowsLoop = null,

        fn record(self: *@This(), code: u8) void {
            std.debug.assert(self.order_len < self.order.len);
            self.order[self.order_len] = code;
            self.order_len += 1;
        }

        fn release(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.release_calls += 1;
            self.record('R');
        }

        fn on_request(req: *Request) void {
            const self: *@This() = @ptrCast(@alignCast(req.userdata.?));
            self.request_calls += 1;
            self.saw_canceled = switch (req.result) {
                .failure => |failure| failure.kind == error.Canceled,
                .progress => false,
            };
            self.record('Q');
        }

        fn close(h: *Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
            self.record('C');
            if (self.loop) |loop| {
                self.active_zero_at_close = loop.backend.active_count() == 0;
                self.cancels_zero_at_close = loop.backend.pending_cancel_count() == 0;
            }
        }
    };

    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{});
    defer loop.deinit(gpa);
    var probe: Probe = .{ .loop = &loop };
    var watchdog: support.Watchdog = .{};
    try watchdog.start(io, 2 * std.time.ns_per_s, &loop, struct {
        fn wake(context: ?*anyopaque) void {
            const target: *WindowsLoop = @ptrCast(@alignCast(context.?));
            target.wake();
        }
    }.wake);
    defer watchdog.stop(io);

    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0);
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, Probe.close, Probe.release, &probe);
    var req: Request = undefined;
    req.init_in_place_on_handle(&h, Probe.on_request, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.submit_read(&req, &pipe.server, &buffer, 0);
    try loop.close_handle(&h);
    try std.testing.expectEqual(@as(usize, 0), probe.request_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());

    try loop.run(io);
    watchdog.stop(io);
    try std.testing.expect(!watchdog.is_fired());
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expect(probe.saw_canceled);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqualStrings("QRC", probe.order[0..probe.order_len]);
    try std.testing.expect(probe.active_zero_at_close);
    try std.testing.expect(probe.cancels_zero_at_close);
    try std.testing.expect(!loop.alive());
}

fn duplicate_tokens_rejected() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x601);
    try std.testing.expectError(error.AlreadyExists, backend.submit_read(&pipe.server, &buffer, 0, 0x601));
    try backend.cancel_token(0x601);
    var found: [4]?contract.ReadyEvent = @splat(null);
    try poll_until_tokens(&backend, &found, &.{0x601});
    try backend.finish_token(0x601);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x601);
    try backend.cancel_token(0x601);
    found = @splat(null);
    try poll_until_tokens(&backend, &found, &.{0x601});
    try backend.finish_token(0x601);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn poll_entries_boundaries() !void {
    var empty: [0]windows.sys.OverlappedEntry = .{};
    try std.testing.expectError(
        error.InvalidArgument,
        windows.sys.poll_entries(win.INVALID_HANDLE_VALUE, empty[0..], null),
    );
    try std.testing.expectEqual(@as(win.DWORD, 1), try windows.sys.checked_poll_entry_count(1));
    const max_count: usize = std.math.maxInt(win.DWORD);
    try std.testing.expectEqual(
        @as(win.DWORD, std.math.maxInt(win.DWORD)),
        try windows.sys.checked_poll_entry_count(max_count),
    );
    if (comptime @sizeOf(usize) > @sizeOf(win.DWORD)) {
        try std.testing.expectError(
            error.InvalidArgument,
            windows.sys.checked_poll_entry_count(max_count + 1),
        );
    }
    try std.testing.expectError(error.InvalidArgument, windows.sys.checked_poll_entry_count(0));
}

test "Platform IOCP: poll entries reject empty and oversized counts" {
    if (comptime is_windows_target) try poll_entries_boundaries();
}

test "Platform IOCP: duplicate tokens are rejected until the slot is finished" {
    if (comptime is_windows_target) try duplicate_tokens_rejected();
}

test "Platform IOCP: config bounds accept valid limits and reject zero" {
    if (comptime is_windows_target) try config_validation();
}

test "Platform IOCP: wake drains without ready events and timeouts return cleanly" {
    if (comptime is_windows_target) try wake_coalesces_and_timeouts();
}

test "Platform IOCP: cross-thread PostQueuedCompletionStatus wake unblocks poll(null)" {
    if (comptime is_windows_target) try cross_thread_wake();
}

test "Platform IOCP: HANDLE and SOCKET wrappers remain distinct and unsupported readiness is typed" {
    if (comptime is_windows_target) try handle_socket_separation();
}

test "Platform IOCP: CancelIoEx keeps storage until the matching completion record" {
    if (comptime is_windows_target) try cancel_blocked_read_record();
}

test "Platform IOCP: completion before cancel keeps the slot until finish_token" {
    if (comptime is_windows_target) try completion_before_cancel_keeps_slot();
}

test "Platform IOCP: target and cancel race linearizes to one terminal event" {
    if (comptime is_windows_target) try cancel_after_data_race_linearizes();
}

test "Platform IOCP: raw Windows codes map to typed results" {
    if (comptime is_windows_target) try event_result_mapping();
}

test "Platform IOCP: full backend contract and loop close drain ordering" {
    if (comptime is_windows_target) {
        try contract_validation();
        try loop_close_drain();
    }
}
