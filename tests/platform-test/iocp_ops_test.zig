const std = @import("std");
const builtin = @import("builtin");
const support = @import("support");
const tempus = @import("tempus");

const platform = tempus.platform;
const contract = platform.contract;
const Handle = tempus.Handle;
const Request = tempus.Request;
const io = std.testing.io;
const gpa = std.testing.allocator;

const is_windows_target = builtin.target.os.tag == .windows;

fn noop_request(_: *tempus.Request) void {}

const windows = if (is_windows_target) platform.windows else struct {};

const WindowsLoop = if (is_windows_target)
    tempus.LoopType(platform.windows.Backend, platform.windows.MonotonicClock)
else
    void;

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
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(
    h: HANDLE,
    buffer: [*]const u8,
    bytes_to_write: DWORD,
    bytes_written: *DWORD,
    overlapped: ?*windows.Overlapped,
) callconv(.winapi) BOOL;
extern "kernel32" fn GetOverlappedResult(
    h: HANDLE,
    overlapped: *windows.Overlapped,
    bytes_transferred: *DWORD,
    wait: BOOL,
) callconv(.winapi) BOOL;

const WSADATA = extern struct {
    data: [512]u8 align(8) = @splat(0),
};

const SockAddrIn = extern struct {
    family: u16 = 2,
    port: u16 = 0,
    addr: u32 = 0,
    zero: [8]u8 = @splat(0),
};

extern "ws2_32" fn WSAStartup(version: u16, data: *WSADATA) callconv(.winapi) i32;
extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
extern "ws2_32" fn socket(af: i32, socket_type: i32, protocol: i32) callconv(.winapi) usize;
extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
extern "ws2_32" fn bind(s: usize, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(s: usize, name: *SockAddrIn, namelen: *i32) callconv(.winapi) i32;
extern "ws2_32" fn connect(s: usize, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn accept(s: usize, name: ?*SockAddrIn, namelen: ?*i32) callconv(.winapi) usize;

const PipePair = struct {
    server: windows.BoundHandle,
    client: windows.BoundHandle,

    fn close(self: *PipePair) void {
        if (self.server.is_valid()) _ = CloseHandle(self.server.raw());
        if (self.client.is_valid()) _ = CloseHandle(self.client.raw());
        self.* = undefined;
    }
};

fn open_pipe_pair(nonce: *u32) !PipePair {
    var name_buf: [128]u8 = @splat(0);
    nonce.* += 1;
    const written = try std.fmt.bufPrint(
        name_buf[0 .. name_buf.len - 1],
        "\\\\.\\pipe\\tempus-ops-{d}-{d}",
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
    errdefer _ = CloseHandle(server_raw);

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
    errdefer _ = CloseHandle(client_raw);
    if (!ConnectNamedPipe(server_raw, null).toBool()) {
        if (GetLastError() != error_pipe_connected) return error.ConnectNamedPipeFailed;
    }
    return .{ .server = server, .client = client };
}

const SocketPair = struct {
    client: windows.BoundSocket,
    peer: windows.BoundSocket,

    fn close(self: *SocketPair) void {
        if (self.client.is_valid()) _ = closesocket(self.client.raw());
        if (self.peer.is_valid()) _ = closesocket(self.peer.raw());
        self.* = undefined;
    }
};

fn open_socket_pair() !SocketPair {
    var wsa: WSADATA = .{};
    if (WSAStartup(0x0202, &wsa) != 0) return error.WsaStartupFailed;
    errdefer _ = WSACleanup();
    const listener = socket(2, 1, 0);
    if (listener == windows.Socket.invalid_raw) return error.SocketFailed;
    errdefer _ = closesocket(listener);
    var address: SockAddrIn = .{ .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    if (bind(listener, &address, @sizeOf(SockAddrIn)) != 0) return error.BindFailed;
    if (listen(listener, 4) != 0) return error.ListenFailed;
    var bound_len: i32 = @sizeOf(SockAddrIn);
    if (getsockname(listener, &address, &bound_len) != 0) return error.GetSockNameFailed;
    const client_raw = socket(2, 1, 0);
    if (client_raw == windows.Socket.invalid_raw) return error.SocketFailed;
    errdefer _ = closesocket(client_raw);
    if (connect(client_raw, &address, @sizeOf(SockAddrIn)) != 0) return error.ConnectFailed;
    const peer_raw = accept(listener, null, null);
    if (peer_raw == windows.Socket.invalid_raw) return error.AcceptFailed;
    errdefer _ = closesocket(peer_raw);
    _ = closesocket(listener);
    return .{
        .client = windows.BoundSocket.init(windows.Socket.from_raw(client_raw)),
        .peer = windows.BoundSocket.init(windows.Socket.from_raw(peer_raw)),
    };
}

fn write_pipe_sync(handle: windows.BoundHandle, bytes: []const u8) !void {
    var overlapped: windows.Overlapped = .{};
    var written: DWORD = 0;
    const ok = WriteFile(handle.raw(), bytes.ptr, @intCast(bytes.len), &written, &overlapped);
    if (!ok.toBool()) {
        if (GetLastError() != 997) return error.WriteFailed;
        if (!GetOverlappedResult(handle.raw(), &overlapped, &written, win.BOOL.TRUE).toBool()) {
            return error.WriteFailed;
        }
    }
    if (written != bytes.len) return error.ShortWrite;
}

const PollFound = struct {
    tokens: []const u64,
    events: [4]?contract.ReadyEvent = @splat(null),

    fn complete(self: *const PollFound) bool {
        for (self.events[0..self.tokens.len]) |entry| {
            if (entry == null) return false;
        }
        return true;
    }

    fn collect(self: *PollFound, events: []const contract.ReadyEvent) void {
        for (events) |event| {
            for (self.tokens, 0..) |token, index| {
                if (event.token == token) self.events[index] = event;
            }
        }
    }
};

fn poll_tokens(
    backend: *windows.IocpBackend,
    tokens: []const u64,
    timeout_ns: u64,
) !PollFound {
    var found: PollFound = .{ .tokens = tokens };
    var attempts: usize = 0;
    while (attempts < 200 and !found.complete()) : (attempts += 1) {
        found.collect(try backend.poll(timeout_ns));
    }
    if (!found.complete()) return error.ExpectedReadyEvents;
    return found;
}

fn live_socket_overlapped_round_trip() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var socket_pair = try open_socket_pair();
    defer socket_pair.close();
    defer _ = WSACleanup();

    var recv_buffer: [8]u8 = @splat(0);
    try backend.submit_socket_recv(&socket_pair.peer, &recv_buffer, 0x201);
    try backend.submit_socket_send(&socket_pair.client, "ping", 0x202);
    const found = try poll_tokens(&backend, &.{ 0x201, 0x202 }, 3_000_000_000);
    try std.testing.expectEqual(@as(i32, 4), found.events[1].?.result_code);
    try std.testing.expectEqual(@as(i32, 4), found.events[0].?.result_code);
    try std.testing.expectEqualStrings("ping", recv_buffer[0..4]);
    try backend.finish_token(0x201);
    try backend.finish_token(0x202);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());

    var second_buffer: [8]u8 = @splat(0);
    try backend.submit_socket_recv(&socket_pair.peer, &second_buffer, 0x203);
    try backend.submit_socket_send(&socket_pair.client, "pong", 0x204);
    const second = try poll_tokens(&backend, &.{ 0x203, 0x204 }, 3_000_000_000);
    try std.testing.expectEqual(@as(i32, 4), second.events[0].?.result_code);
    try std.testing.expectEqualStrings("pong", second_buffer[0..4]);
    try backend.finish_token(0x203);
    try backend.finish_token(0x204);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn socket_cancel_keeps_buffer_until_packet() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var socket_pair = try open_socket_pair();
    defer socket_pair.close();
    defer _ = WSACleanup();

    var buffer: [8]u8 = @splat(0x5A);
    try backend.submit_socket_recv(&socket_pair.peer, &buffer, 0x301);
    try backend.cancel_token(0x301);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    try std.testing.expectEqual(@as(u32, 1), backend.pending_cancel_count());
    try std.testing.expectEqual(@as(u8, 0x5A), buffer[0]);
    const found = try poll_tokens(&backend, &.{0x301}, 3_000_000_000);
    const event = found.events[0].?;
    try std.testing.expect(event.get_flags().canceled);
    try std.testing.expectEqual(@as(i32, -995), event.result_code);
    try std.testing.expectEqual(@as(u8, 0x5A), buffer[0]);
    const result = backend.event_result(event);
    try std.testing.expectEqual(tempus.Error.Canceled, result.failure.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 995), result.failure.os.value);
    try backend.finish_token(0x301);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn capacity_and_batch_limits() !void {
    var backend = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 1, .event_batch_max = 1 });
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    var buffer: [8]u8 = @splat(0);
    try backend.submit_read(&pipe.server, &buffer, 0, 0x401);
    try std.testing.expectError(error.QueueFull, backend.submit_read(&pipe.server, &buffer, 0, 0x402));
    try backend.cancel_token(0x401);
    const event = try poll_tokens(&backend, &.{0x401}, 3_000_000_000);
    try std.testing.expect(event.events[0].?.get_flags().canceled);
    try backend.finish_token(0x401);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());

    var batch_backend = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 2, .event_batch_max = 1 });
    defer batch_backend.deinit();
    var nonce2: u32 = 100;
    var p1 = try open_pipe_pair(&nonce2);
    defer p1.close();
    var p2 = try open_pipe_pair(&nonce2);
    defer p2.close();
    var b1: [4]u8 = @splat(0);
    var b2: [4]u8 = @splat(0);
    try batch_backend.submit_read(&p1.server, &b1, 0, 0x411);
    try batch_backend.submit_read(&p2.server, &b2, 0, 0x412);
    try write_pipe_sync(p1.client, "aa");
    try write_pipe_sync(p2.client, "bb");
    var found = PollFound{ .tokens = &.{ 0x411, 0x412 } };
    var attempts: usize = 0;
    while (attempts < 200 and !found.complete()) : (attempts += 1) {
        const polled = try batch_backend.poll(1_000_000);
        try std.testing.expect(polled.len <= 1);
        found.collect(polled);
    }
    try std.testing.expect(found.complete());
    try std.testing.expectEqual(@as(i32, 2), found.events[0].?.result_code);
    try std.testing.expectEqual(@as(i32, 2), found.events[1].?.result_code);
    try batch_backend.finish_token(0x411);
    try batch_backend.finish_token(0x412);
    try std.testing.expectEqual(@as(u32, 0), batch_backend.active_count());
}

const LoopCancelProbe = struct {
    order: [16]u8 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    cancel_calls: usize = 0,
    release_calls: usize = 0,
    close_calls: usize = 0,
    target_canceled: bool = false,
    target_amount: u64 = 0,
    target_domain: tempus.OsDomain = .none,
    target_os: u32 = 0,
    cancel_kind: ?tempus.Error = null,
    cancel_progress: ?u64 = null,

    fn record(self: *LoopCancelProbe, code: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = code;
        self.order_len += 1;
    }

    fn target_callback(req: *Request) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.target_calls += 1;
        self.record('Q');
        switch (req.result) {
            .failure => |failure| {
                self.target_canceled = failure.kind == error.Canceled;
                self.target_domain = failure.os.domain;
                self.target_os = failure.os.value;
            },
            .progress => |progress| {
                self.target_canceled = false;
                self.target_amount = progress.amount;
            },
        }
    }

    fn cancel_callback(req: *Request) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(req.userdata.?));
        self.cancel_calls += 1;
        self.record('K');
        switch (req.result) {
            .failure => |failure| self.cancel_kind = failure.kind,
            .progress => |progress| self.cancel_progress = progress.amount,
        }
    }

    fn release(h: *Handle) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.release_calls += 1;
        self.record('R');
    }

    fn close(h: *Handle) void {
        const self: *LoopCancelProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.record('C');
    }
};

fn loop_cancel_both_callbacks() !void {
    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{ .completion_capacity_max = 8 });
    defer loop.deinit(gpa);
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();

    var probe: LoopCancelProbe = .{};
    var h: Handle = undefined;
    h.init_in_place_with_release(.stream, LoopCancelProbe.close, LoopCancelProbe.release, &probe);
    var target: Request = undefined;
    target.init_in_place_on_handle(&h, LoopCancelProbe.target_callback, &probe);
    var cancel_req: Request = undefined;
    cancel_req.init_in_place_on_handle(&h, LoopCancelProbe.cancel_callback, &probe);
    try loop.register_handle(&h, true);
    try loop.handle_activate(&h);
    try loop.submit_request(&target);
    try loop.activate_request(&target);
    var buffer: [8]u8 = @splat(0);
    try loop.submit_read(&target, &pipe.server, &buffer, 0);

    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_operation(io, &target, &cancel_req),
    );
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.target_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.release_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(probe.target_canceled);
    try std.testing.expectEqual(tempus.OsDomain.windows, probe.target_domain);
    try std.testing.expectEqual(@as(u32, 995), probe.target_os);
    try std.testing.expectEqual(@as(?u64, 0), probe.cancel_progress);
    try std.testing.expectEqualStrings("QKRC", probe.order[0..probe.order_len]);
    try std.testing.expect(!loop.alive());
}

const RetentionEntry = struct {
    owner: *RetentionProbe,
    id: u64,
};

const RetentionProbe = struct {
    entries: [2]RetentionEntry = undefined,
    order: [2]u64 = @splat(0),
    order_len: usize = 0,
    target_calls: usize = 0,
    close_calls: usize = 0,

    fn callback(req: *Request) void {
        const entry: *RetentionEntry = @ptrCast(@alignCast(req.userdata.?));
        entry.owner.order[entry.owner.order_len] = entry.id;
        entry.owner.order_len += 1;
        entry.owner.target_calls += 1;
    }

    fn close(h: *Handle) void {
        const self: *RetentionProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn loop_retains_unprocessed_iocp_packet() !void {
    var loop: WindowsLoop = undefined;
    const clock = try windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{
        .completion_capacity_max = 2,
        .completion_batch_max = 4,
    });
    defer loop.deinit(gpa);
    var nonce: u32 = 0;
    var p1 = try open_pipe_pair(&nonce);
    defer p1.close();
    var p2 = try open_pipe_pair(&nonce);
    defer p2.close();

    var probe: RetentionProbe = .{};
    var h: Handle = undefined;
    h.init_in_place(.stream, RetentionProbe.close, &probe);
    try loop.register_handle(&h, false);
    try loop.handle_activate(&h);
    var r1: Request = undefined;
    var r2: Request = undefined;
    probe.entries[0] = .{ .owner = &probe, .id = 1 };
    probe.entries[1] = .{ .owner = &probe, .id = 2 };
    r1.init_in_place_on_handle(&h, RetentionProbe.callback, &probe.entries[0]);
    r2.init_in_place_on_handle(&h, RetentionProbe.callback, &probe.entries[1]);
    try loop.submit_request(&r1);
    try loop.activate_request(&r1);
    try loop.submit_request(&r2);
    try loop.activate_request(&r2);

    var b1: [4]u8 = @splat(0);
    var b2: [4]u8 = @splat(0);
    try loop.submit_read(&r1, &p1.server, &b1, 0);
    try loop.submit_read(&r2, &p2.server, &b2, 0);
    try write_pipe_sync(p1.client, "a");
    try write_pipe_sync(p2.client, "b");

    var dummy: Request = undefined;
    support.init_completing_request(&dummy, noop_request, &probe);
    loop.pending_requests += 1;
    try loop.completions.push(io, &dummy);

    try std.testing.expectError(error.QueueFull, loop.run_now(io));
    try std.testing.expectEqual(@as(usize, 0), probe.target_calls);
    try std.testing.expectEqual(@as(u32, 1), loop.ops.active_count());
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.target_calls);
    try std.testing.expectEqual(@as(u64, 1), probe.order[0]);
    try std.testing.expectEqual(@as(u64, 2), probe.order[1]);
    try std.testing.expectEqual(@as(u32, 0), loop.ops.active_count());
    try loop.close_handle(&h);
    try loop.run(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
}

test "Platform IOCP ops: live valid socket overlapped send and receive round trip" {
    if (comptime is_windows_target) try live_socket_overlapped_round_trip();
}

test "Platform IOCP ops: socket cancel keeps buffer until matching packet" {
    if (comptime is_windows_target) try socket_cancel_keeps_buffer_until_packet();
}

test "Platform IOCP ops: capacity QueueFull and event batch limits are enforced" {
    if (comptime is_windows_target) try capacity_and_batch_limits();
}

test "Platform IOCP ops: loop explicit cancel delivers both callbacks before release" {
    if (comptime is_windows_target) try loop_cancel_both_callbacks();
}

test "Platform IOCP ops: loop retains unprocessed packet across QueueFull retry" {
    if (comptime is_windows_target) try loop_retains_unprocessed_iocp_packet();
}

test {
    _ = @import("iocp_stream_test.zig");
}
