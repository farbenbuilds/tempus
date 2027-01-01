const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) platform.windows else struct {};
const win = std.os.windows;
const DWORD = win.DWORD;
const BOOL = win.BOOL;
const HANDLE = win.HANDLE;
const gpa = std.testing.allocator;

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
extern "kernel32" fn CreatePipe(r: *HANDLE, w: *HANDLE, a: ?*anyopaque, s: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

const WSADATA = extern struct { data: [512]u8 align(8) = @splat(0) };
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
        self.server.close() catch {}; // Best-effort: close errors must not mask the test result.
        self.client.close() catch {}; // Best-effort: close errors must not mask the test result.
    }
};

fn open_pipe_pair(nonce: *u32) !PipePair {
    var name_buf: [128]u8 = @splat(0);
    nonce.* += 1;
    const written = try std.fmt.bufPrint(
        name_buf[0 .. name_buf.len - 1],
        "\\\\.\\pipe\\tempus-bind-{d}-{d}",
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
        self.client.close() catch {}; // Best-effort: close errors must not mask the test result.
        self.peer.close() catch {}; // Best-effort: close errors must not mask the test result.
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

const Found = struct {
    tokens: []const u64,
    events: [4]?tempus.ReadyEvent = @splat(null),

    fn complete(self: *const Found) bool {
        for (self.events[0..self.tokens.len]) |entry| {
            if (entry == null) return false;
        }
        return true;
    }

    fn collect(self: *Found, events: []const tempus.ReadyEvent) void {
        for (events) |event| {
            for (self.tokens, 0..) |token, index| {
                if (event.token == token) self.events[index] = event;
            }
        }
    }
};

fn poll_tokens(backend: *windows.IocpBackend, tokens: []const u64) !Found {
    var found: Found = .{ .tokens = tokens };
    var attempts: usize = 0;
    while (attempts < 200 and !found.complete()) : (attempts += 1) {
        found.collect(try backend.poll(1_000_000));
    }
    if (!found.complete()) return error.ExpectedReadyEvents;
    return found;
}

fn pipe_round_trip(backend: *windows.IocpBackend, pipe: *PipePair, base_token: u64) !void {
    var buffer: [4]u8 = @splat(0);
    try backend.submit_read(&pipe.server, &buffer, 0, base_token);
    try backend.submit_write(&pipe.client, "ok", 0, base_token + 1);
    const found = try poll_tokens(backend, &.{ base_token, base_token + 1 });
    try std.testing.expectEqual(@as(i32, 2), found.events[0].?.result_code);
    try std.testing.expectEqual(@as(i32, 2), found.events[1].?.result_code);
    try std.testing.expectEqualStrings("ok", buffer[0..2]);
    try backend.finish_token(base_token);
    try backend.finish_token(base_token + 1);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

fn foreign_pipe_binding_fails() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    try backend_a.bind_handle(&pipe.server);
    try std.testing.expectError(error.Busy, backend_b.bind_handle(&pipe.server));
    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.Busy, backend_b.submit_read(&pipe.server, &buffer, 0, 0x11));
    try std.testing.expectEqual(@as(u32, 0), backend_b.active_count());
    try pipe_round_trip(&backend_a, &pipe, 0x12);
}

fn foreign_socket_binding_fails() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var socket_pair = try open_socket_pair();
    defer socket_pair.close();
    defer _ = WSACleanup();
    try backend_a.bind_socket(&socket_pair.client);
    try std.testing.expectError(error.Busy, backend_b.bind_socket(&socket_pair.client));
    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.Busy, backend_b.submit_socket_send(&socket_pair.client, "x", 0x21));
    try std.testing.expectEqual(@as(u32, 0), backend_b.active_count());
    try backend_a.submit_socket_recv(&socket_pair.peer, &buffer, 0x22);
    try backend_a.submit_socket_send(&socket_pair.client, "ok", 0x23);
    const found = try poll_tokens(&backend_a, &.{ 0x22, 0x23 });
    try std.testing.expectEqual(@as(i32, 2), found.events[0].?.result_code);
    try std.testing.expectEqualStrings("ok", buffer[0..2]);
    try backend_a.finish_token(0x22);
    try backend_a.finish_token(0x23);
}

fn same_port_different_key_fails() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    try backend.bind_handle(&pipe.server);
    const raw_handle = pipe.server.raw();
    const key = pipe.server.handle.completion_key();
    try std.testing.expectError(error.Busy, pipe.server.binding.bind(raw_handle, backend.port, key + 1));
    var other: windows.Binding = .{};
    try std.testing.expectError(error.Busy, other.bind(raw_handle, backend.port, key));
    try backend.bind_handle(&pipe.server);
    try pipe_round_trip(&backend, &pipe, 0x31);
}

const reuse_search_attempts: usize = 64;

comptime {
    std.debug.assert(reuse_search_attempts > 0);
}

const ClosedPipe = struct {
    binding: windows.Binding,
    raw: HANDLE,
};

const FreshPipe = struct {
    pair: PipePair,
    watched_raw: HANDLE,
    attempts: usize,
    real_reuse: bool,
};

fn expect_invalid_unbound(handle: *const windows.BoundHandle) !void {
    try std.testing.expectEqual(false, handle.is_valid());
    try std.testing.expectEqual(windows.Binding{}, handle.binding);
}

fn expect_active_binding(handle: *const windows.BoundHandle, port: HANDLE) !void {
    try std.testing.expectEqual(true, handle.is_valid());
    try std.testing.expectEqual(true, handle.binding.bound);
    try std.testing.expectEqual(port, handle.binding.port);
    const raw_value = @intFromPtr(handle.raw());
    try std.testing.expectEqual(raw_value, handle.binding.raw_handle);
    try std.testing.expectEqual(raw_value, handle.binding.key);
}

fn expect_stale_bind_rejected(backend: *windows.IocpBackend, stale: *windows.BoundHandle) !void {
    backend.bind_handle(stale) catch |err| {
        try std.testing.expectEqual(error.InvalidArgument, err);
        return;
    };
    std.debug.print(
        "stale wrapper bind unexpectedly succeeded: valid={} raw=0x{x}\n",
        .{ stale.is_valid(), @intFromPtr(stale.raw()) },
    );
    return error.TestUnexpectedResult;
}

fn close_and_expect_stale(
    pipe: *PipePair,
    backend_a: *windows.IocpBackend,
    backend_b: *windows.IocpBackend,
) !ClosedPipe {
    const closed: ClosedPipe = .{
        .binding = pipe.server.binding,
        .raw = pipe.server.raw(),
    };
    try std.testing.expectEqual(true, closed.binding.bound);
    try pipe.server.close();
    try pipe.client.close();
    try expect_invalid_unbound(&pipe.server);
    try expect_invalid_unbound(&pipe.client);
    try expect_stale_bind_rejected(backend_a, &pipe.server);
    try expect_stale_bind_rejected(backend_b, &pipe.server);
    return closed;
}

fn open_fresh_pipe(nonce: *u32, watched_raw: HANDLE) !FreshPipe {
    var attempts: usize = 0;
    while (attempts < reuse_search_attempts) {
        attempts += 1;
        var pair = try open_pipe_pair(nonce);
        const real_reuse = pair.server.raw() == watched_raw;
        if (real_reuse or attempts == reuse_search_attempts) {
            return .{
                .pair = pair,
                .watched_raw = watched_raw,
                .attempts = attempts,
                .real_reuse = real_reuse,
            };
        }
        pair.close();
    }
    return error.ReuseSearchExhausted;
}

fn bind_fresh_wrapper(backend: *windows.IocpBackend, fresh: *FreshPipe) !void {
    backend.bind_handle(&fresh.pair.server) catch |err| {
        std.debug.print(
            "fresh wrapper bind failed: error={s} watched_raw=0x{x} fresh_raw=0x{x} real_reuse={} attempts={d}\n",
            .{
                @errorName(err),
                @intFromPtr(fresh.watched_raw),
                @intFromPtr(fresh.pair.server.raw()),
                fresh.real_reuse,
                fresh.attempts,
            },
        );
        return err;
    };
}

fn expect_reused_numeric_binding_seam(
    old_binding: windows.Binding,
    fresh_handle: *windows.BoundHandle,
    old_port: HANDLE,
    fresh_port: HANDLE,
) !void {
    const fresh_raw = fresh_handle.raw();
    const raw_value = @intFromPtr(fresh_raw);
    const fresh_key = fresh_handle.handle.completion_key();
    try std.testing.expectEqual(raw_value, fresh_key);
    try std.testing.expectEqual(raw_value, fresh_handle.binding.raw_handle);
    try std.testing.expectEqual(raw_value, fresh_handle.binding.key);
    try std.testing.expectEqual(true, fresh_handle.binding.bound);
    try std.testing.expectEqual(fresh_port, fresh_handle.binding.port);
    try std.testing.expectEqual(false, old_port == fresh_port);

    // Test seam: retarget the non-owning pre-close binding snapshot to the
    // fresh handle's numeric value to emulate raw handle reuse deterministically.
    // The snapshot aliases no handle and is never closed or submitted.
    var stale = old_binding;
    stale.raw_handle = raw_value;
    stale.key = raw_value;
    try std.testing.expectEqual(true, stale.bound);
    try std.testing.expectEqual(old_port, stale.port);
    try std.testing.expectEqual(raw_value, stale.raw_handle);
    try std.testing.expectEqual(raw_value, stale.key);
    try std.testing.expectError(error.Busy, stale.bind(fresh_raw, fresh_port, fresh_key));
    try std.testing.expectEqual(true, stale.bound);
    try std.testing.expectEqual(old_port, stale.port);
    try std.testing.expectEqual(raw_value, stale.raw_handle);
    try std.testing.expectEqual(raw_value, stale.key);
    try std.testing.expectEqual(fresh_port, fresh_handle.binding.port);
}

fn deterministic_handle_reuse_binds_fresh() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();

    var nonce: u32 = 0;
    var current = try open_pipe_pair(&nonce);
    defer current.close();
    try backend_a.bind_handle(&current.server);
    try pipe_round_trip(&backend_a, &current, 0x41);
    try pipe_round_trip(&backend_a, &current, 0x43);
    const closed = try close_and_expect_stale(&current, &backend_a, &backend_b);

    var fresh = try open_fresh_pipe(&nonce, closed.raw);
    defer fresh.pair.close();
    try bind_fresh_wrapper(&backend_b, &fresh);
    try expect_active_binding(&fresh.pair.server, backend_b.port);
    try expect_reused_numeric_binding_seam(
        closed.binding,
        &fresh.pair.server,
        backend_a.port,
        backend_b.port,
    );
    try pipe_round_trip(&backend_b, &fresh.pair, 0x45);
    try expect_stale_bind_rejected(&backend_a, &current.server);
    try expect_stale_bind_rejected(&backend_b, &current.server);
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend_b.active_count());
}

fn rejected_pipe_submission_does_not_bind() !void {
    var backend_a = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 1 });
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var nonce: u32 = 0;
    var first = try open_pipe_pair(&nonce);
    defer first.close();
    var second = try open_pipe_pair(&nonce);
    defer second.close();
    var third = try open_pipe_pair(&nonce);
    defer third.close();

    var buffer: [4]u8 = @splat(0);
    try backend_a.submit_read(&first.server, &buffer, 0, 0x51);
    try std.testing.expectError(error.AlreadyExists, backend_a.submit_read(&second.server, &buffer, 0, 0x51));
    try std.testing.expectError(error.AlreadyExists, backend_a.submit_write(&second.server, "x", 0, 0x51));
    try std.testing.expectError(error.QueueFull, backend_a.submit_read(&third.server, &buffer, 0, 0x52));
    try std.testing.expectError(error.QueueFull, backend_a.submit_write(&third.server, "x", 0, 0x53));
    try std.testing.expectEqual(@as(u32, 1), backend_a.active_count());

    try backend_b.bind_handle(&second.server);
    try backend_b.bind_handle(&third.server);
    try pipe_round_trip(&backend_b, &second, 0x54);
    try pipe_round_trip(&backend_b, &third, 0x56);

    try backend_a.cancel_token(0x51);
    const found = try poll_tokens(&backend_a, &.{0x51});
    try std.testing.expect(found.events[0].?.get_flags().canceled);
    try backend_a.finish_token(0x51);
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
}

fn rejected_socket_submission_does_not_bind() !void {
    var backend_a = try windows.IocpBackend.init_with_config(gpa, .{ .max_ops = 1 });
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();
    var filler = try open_socket_pair();
    defer filler.close();
    var target = try open_socket_pair();
    defer target.close();
    defer _ = WSACleanup();

    var buffer: [8]u8 = @splat(0);
    try backend_a.submit_socket_recv(&filler.peer, &buffer, 0x61);
    try std.testing.expectError(
        error.AlreadyExists,
        backend_a.submit_socket_recv(&target.client, &buffer, 0x61),
    );
    try std.testing.expectError(
        error.AlreadyExists,
        backend_a.submit_socket_send(&target.client, "x", 0x61),
    );
    try std.testing.expectError(
        error.QueueFull,
        backend_a.submit_socket_recv(&target.client, &buffer, 0x62),
    );
    try std.testing.expectError(
        error.QueueFull,
        backend_a.submit_socket_send(&target.client, "x", 0x63),
    );
    try std.testing.expectEqual(@as(u32, 1), backend_a.active_count());

    try backend_b.bind_socket(&target.client);
    try backend_a.cancel_token(0x61);
    const found = try poll_tokens(&backend_a, &.{0x61});
    try std.testing.expect(found.events[0].?.get_flags().canceled);
    try backend_a.finish_token(0x61);
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());

    var recv_buffer: [4]u8 = @splat(0);
    try backend_b.submit_socket_recv(&target.peer, &recv_buffer, 0x64);
    try backend_b.submit_socket_send(&target.client, "ok", 0x65);
    const round_trip = try poll_tokens(&backend_b, &.{ 0x64, 0x65 });
    try std.testing.expectEqualStrings("ok", recv_buffer[0..2]);
    try std.testing.expectEqual(@as(i32, 2), round_trip.events[0].?.result_code);
    try backend_b.finish_token(0x64);
    try backend_b.finish_token(0x65);
    try std.testing.expectEqual(@as(u32, 0), backend_b.active_count());
}

fn old_wrapper_invalid_after_close() !void {
    var backend_a = try windows.IocpBackend.init(gpa);
    defer backend_a.deinit();
    var backend_b = try windows.IocpBackend.init(gpa);
    defer backend_b.deinit();

    var nonce: u32 = 0;
    var current = try open_pipe_pair(&nonce);
    defer current.close();
    try backend_a.bind_handle(&current.server);
    try pipe_round_trip(&backend_a, &current, 0x71);
    const closed = try close_and_expect_stale(&current, &backend_a, &backend_b);

    var fresh = try open_fresh_pipe(&nonce, closed.raw);
    defer fresh.pair.close();
    try bind_fresh_wrapper(&backend_b, &fresh);
    try expect_active_binding(&fresh.pair.server, backend_b.port);
    try expect_stale_bind_rejected(&backend_a, &current.server);
    try expect_stale_bind_rejected(&backend_b, &current.server);
    try expect_reused_numeric_binding_seam(
        closed.binding,
        &fresh.pair.server,
        backend_a.port,
        backend_b.port,
    );
    try pipe_round_trip(&backend_b, &fresh.pair, 0x73);
    try std.testing.expectEqual(@as(u32, 0), backend_a.active_count());
    try std.testing.expectEqual(@as(u32, 0), backend_b.active_count());
}

fn bound_handle_close_reports_errors() !void {
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    const server_raw = pipe.server.raw();
    try std.testing.expect(pipe.server.is_valid());
    try pipe.server.close();
    try std.testing.expect(!pipe.server.is_valid());
    try pipe.server.close();

    var stale = windows.BoundHandle.init(windows.Handle.from_raw(server_raw));
    try std.testing.expect(stale.is_valid());
    try std.testing.expectError(error.InvalidArgument, stale.close());
    try std.testing.expect(!stale.is_valid());
}

fn pipe_handle_adoption_uses_overlapped_bound_handle() !void {
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var nonce: u32 = 0;
    var pipe = try open_pipe_pair(&nonce);
    defer pipe.close();
    const raw = pipe.server.raw();
    var adopted = try tempus.pipe.Handle.from_raw(@intFromPtr(raw), .named_pipe);
    try std.testing.expectEqual(tempus.PipeKind.named_pipe, adopted.kind);
    try std.testing.expect(adopted.is_valid());
    try std.testing.expectEqual(@intFromPtr(raw), adopted.raw());
    try backend.bind_handle(&adopted.bound);
    adopted.close();
    try std.testing.expect(!adopted.is_valid());
    pipe.server = windows.BoundHandle.init(windows.Handle.invalid);

    var read_anon: HANDLE = win.INVALID_HANDLE_VALUE;
    var write_anon: HANDLE = win.INVALID_HANDLE_VALUE;
    try std.testing.expect(CreatePipe(&read_anon, &write_anon, null, 0).toBool());
    defer _ = CloseHandle(read_anon);
    defer _ = CloseHandle(write_anon);
    try std.testing.expectError(
        error.NotSupported,
        tempus.pipe.Handle.from_raw(@intFromPtr(read_anon), .named_pipe),
    );
}

test "Platform IOCP binding: pipe adoption validates overlapped BoundHandle and rejects synchronous handles" {
    if (comptime is_windows_target) try pipe_handle_adoption_uses_overlapped_bound_handle();
}

test "Platform IOCP binding: wrapper close validates native CloseHandle result" {
    if (comptime is_windows_target) try bound_handle_close_reports_errors();
}

test "Platform IOCP binding: handle bound by another backend is rejected" {
    if (comptime is_windows_target) try foreign_pipe_binding_fails();
}

test "Platform IOCP binding: socket bound by another backend is rejected" {
    if (comptime is_windows_target) try foreign_socket_binding_fails();
}

test "Platform IOCP binding: same port with a different key is rejected" {
    if (comptime is_windows_target) try same_port_different_key_fails();
}

test "Platform IOCP binding: deterministic raw handle reuse binds fresh and does I/O" {
    if (comptime is_windows_target) try deterministic_handle_reuse_binds_fresh();
}

test "Platform IOCP binding: rejected pipe submissions do not bind a wrapper" {
    if (comptime is_windows_target) try rejected_pipe_submission_does_not_bind();
}

test "Platform IOCP binding: rejected socket submissions do not bind a wrapper" {
    if (comptime is_windows_target) try rejected_socket_submission_does_not_bind();
}

test "Platform IOCP binding: wrapper is invalid after close and reuse needs a fresh wrapper" {
    if (comptime is_windows_target) try old_wrapper_invalid_after_close();
}
