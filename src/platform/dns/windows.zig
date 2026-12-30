//! Native Windows wide-character Winsock getaddrinfo/getnameinfo wrappers.
//!
//! Every lookup balances WSAStartup/WSACleanup, validates the native ABI
//! layouts at compile time, and frees GetAddrInfoW storage on the worker before
//! returning results in caller-owned UTF-8 storage.

const std = @import("std");
const errors = @import("../../core/error.zig");
const types = @import("types.zig");
const winsock_startup = @import("../windows/winsock_startup.zig");

const af_inet: i32 = 2;
const af_inet6: i32 = 23;
const sock_stream: i32 = 1;
const sock_dgram: i32 = 2;
const ipproto_tcp: i32 = 6;
const ipproto_udp: i32 = 17;

const ai_passive: i32 = 0x0001;
const ai_numeric_host: i32 = 0x0004;
const ai_numeric_service: i32 = 0x0008;

const ni_no_fqdn: i32 = 0x01;
const ni_numeric_host: i32 = 0x02;
const ni_name_required: i32 = 0x04;
const ni_numeric_service: i32 = 0x08;
const ni_dgram: i32 = 0x10;

const ni_max_host_chars: u32 = 1025;
const ni_max_service_chars: u32 = 32;

const wsa_error_default: i32 = 10014;
const wsa_error_host_not_found: i32 = 11001;
const wsa_error_try_again: i32 = 11002;
const wsa_error_no_recovery: i32 = 11003;
const wsa_error_no_data: i32 = 11004;
const wsa_error_timed_out: i32 = 10060;
const wsa_error_invalid_argument: i32 = 10022;
const wsa_error_af_not_supported: i32 = 10047;
const wsa_error_socktype_not_supported: i32 = 10044;
const wsa_error_protocol_not_supported: i32 = 10043;
const error_not_enough_memory: i32 = 8;
const wsa_error_no_buffer_space: i32 = 10055;

pub const SockAddr = extern struct {
    family: u16 = 0,
    data: [14]u8 = @splat(0),
};

pub const SockAddrIn = extern struct {
    family: u16 = 0,
    port: u16 = 0,
    addr: u32 = 0,
    zero: [8]u8 = @splat(0),
};

pub const SockAddrIn6 = extern struct {
    family: u16 = 0,
    port: u16 = 0,
    flowinfo: u32 = 0,
    addr: [16]u8 = @splat(0),
    scope_id: u32 = 0,
};

pub const AddrInfoW = extern struct {
    flags: i32 = 0,
    family: i32 = 0,
    socktype: i32 = 0,
    protocol: i32 = 0,
    addrlen: usize = 0,
    canonname: ?[*:0]u16 = null,
    addr: ?*SockAddr = null,
    next: ?*AddrInfoW = null,
};

pub const Wsadata = extern struct {
    data: [512]u8 align(8) = @splat(0),
};

extern "ws2_32" fn WSAStartup(version: u16, data: *Wsadata) callconv(.winapi) i32;
extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
extern "ws2_32" fn GetAddrInfoW(
    node: ?[*:0]const u16,
    service: ?[*:0]const u16,
    hints: ?*const AddrInfoW,
    result: *?*AddrInfoW,
) callconv(.winapi) i32;
extern "ws2_32" fn FreeAddrInfoW(result: *AddrInfoW) callconv(.winapi) void;
extern "ws2_32" fn GetNameInfoW(
    addr: *const SockAddr,
    addrlen: u32,
    host: [*]u16,
    hostlen: u32,
    service: [*]u16,
    servicelen: u32,
    flags: i32,
) callconv(.winapi) i32;

comptime {
    std.debug.assert(@sizeOf(SockAddr) == 16);
    std.debug.assert(@sizeOf(SockAddrIn) == 16);
    std.debug.assert(@offsetOf(SockAddrIn, "port") == 2);
    std.debug.assert(@offsetOf(SockAddrIn, "addr") == 4);
    std.debug.assert(@sizeOf(SockAddrIn6) == 28);
    std.debug.assert(@offsetOf(SockAddrIn6, "flowinfo") == 4);
    std.debug.assert(@offsetOf(SockAddrIn6, "addr") == 8);
    std.debug.assert(@offsetOf(SockAddrIn6, "scope_id") == 24);
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(AddrInfoW) == 48);
        std.debug.assert(@offsetOf(AddrInfoW, "addrlen") == 16);
        std.debug.assert(@offsetOf(AddrInfoW, "canonname") == 24);
        std.debug.assert(@offsetOf(AddrInfoW, "addr") == 32);
        std.debug.assert(@offsetOf(AddrInfoW, "next") == 40);
    } else {
        std.debug.assert(@sizeOf(AddrInfoW) == 32);
        std.debug.assert(@offsetOf(AddrInfoW, "addrlen") == 16);
        std.debug.assert(@offsetOf(AddrInfoW, "canonname") == 20);
        std.debug.assert(@offsetOf(AddrInfoW, "addr") == 24);
        std.debug.assert(@offsetOf(AddrInfoW, "next") == 28);
    }
    std.debug.assert(@sizeOf(Wsadata) >= 400);
}

/// Maps a Winsock code while preserving its unsigned raw code.
pub fn failure_from_code(raw_code: i32) errors.Failure {
    const magnitude: u32 = winsock_startup.magnitude(raw_code);
    const kind: errors.Error = switch (magnitude) {
        @intCast(wsa_error_host_not_found),
        @intCast(wsa_error_no_recovery),
        @intCast(wsa_error_no_data),
        => error.NotFound,
        @intCast(wsa_error_try_again) => error.WouldBlock,
        @intCast(wsa_error_timed_out) => error.Timeout,
        @intCast(wsa_error_default) => error.BufferTooSmall,
        @intCast(wsa_error_invalid_argument) => error.InvalidArgument,
        @intCast(wsa_error_af_not_supported),
        @intCast(wsa_error_socktype_not_supported),
        @intCast(wsa_error_protocol_not_supported),
        => error.NotSupported,
        @intCast(error_not_enough_memory),
        @intCast(wsa_error_no_buffer_space),
        => error.OutOfMemory,
        else => error.Os,
    };
    return .{ .kind = kind, .os = .{ .domain = .windows, .value = magnitude } };
}

fn failure(kind: errors.Error) errors.Result {
    return types.failure(kind);
}

const WinsockGuard = struct {
    active: bool = false,

    fn start(self: *WinsockGuard) ?errors.Result {
        var data: Wsadata = .{};
        const rc = WSAStartup(0x0202, &data);
        if (rc != 0) return .{ .failure = failure_from_code(rc) };
        self.active = true;
        return null;
    }

    fn stop(self: *WinsockGuard) ?errors.Failure {
        if (!self.active) return null;
        self.active = false;
        const rc = WSACleanup();
        if (rc == 0) return null;
        // WSACleanup returns SOCKET_ERROR; Winsock reports the real code
        // through the thread-local error slot immediately after the call.
        const code = WSAGetLastError();
        return failure_from_code(code);
    }
};

fn finish_guard(result: errors.Result, cleanup_failure: ?errors.Failure) errors.Result {
    switch (result) {
        .failure => return result,
        .progress => |progress| {
            if (cleanup_failure) |failure_value| return .{ .failure = failure_value };
            return .{ .progress = progress };
        },
    }
}

fn family_windows(family: types.Family) i32 {
    return switch (family) {
        .unspecified => 0,
        .ipv4 => af_inet,
        .ipv6 => af_inet6,
    };
}

fn socktype_windows(socket_type: types.SocketType) i32 {
    return switch (socket_type) {
        .unspecified => 0,
        .stream => sock_stream,
        .dgram => sock_dgram,
    };
}

fn protocol_windows(protocol: types.Protocol) i32 {
    return switch (protocol) {
        .unspecified => 0,
        .tcp => ipproto_tcp,
        .udp => ipproto_udp,
    };
}

fn map_socket_type(value: i32) types.SocketType {
    if (value == sock_stream) return .stream;
    if (value == sock_dgram) return .dgram;
    return .unspecified;
}

fn map_protocol(value: i32) types.Protocol {
    if (value == ipproto_tcp) return .tcp;
    if (value == ipproto_udp) return .udp;
    return .unspecified;
}

fn convert_entry(entry: *const AddrInfoW) ?types.Address {
    const native_addr = entry.addr orelse return null;
    if (entry.family == af_inet) {
        if (entry.addrlen < @sizeOf(SockAddrIn)) return null;
        const sa: *const SockAddrIn = @ptrCast(@alignCast(native_addr));
        var address = types.Address.ipv4(.{ 0, 0, 0, 0 }, std.mem.bigToNative(u16, sa.port));
        @memcpy(address.addr[0..4], std.mem.asBytes(&sa.addr)[0..4]);
        address.socket_type = map_socket_type(entry.socktype);
        address.protocol = map_protocol(entry.protocol);
        return address;
    }
    if (entry.family == af_inet6) {
        if (entry.addrlen < @sizeOf(SockAddrIn6)) return null;
        const sa: *const SockAddrIn6 = @ptrCast(@alignCast(native_addr));
        var address = types.Address.ipv6(
            sa.addr,
            std.mem.bigToNative(u16, sa.port),
            std.mem.bigToNative(u32, sa.flowinfo),
            sa.scope_id,
        );
        address.socket_type = map_socket_type(entry.socktype);
        address.protocol = map_protocol(entry.protocol);
        return address;
    }
    return null;
}

/// Copies a native ADDRINFOW list into caller capacity.
pub fn copy_addrinfo_list(
    list: *const AddrInfoW,
    addresses: []types.Address,
    count_out: *usize,
) errors.Error!void {
    count_out.* = 0;
    var count: usize = 0;
    var cursor: ?*const AddrInfoW = list;
    while (cursor) |entry| : (cursor = entry.next) {
        const address = convert_entry(entry) orelse continue;
        if (count >= addresses.len) return error.BufferTooSmall;
        addresses[count] = address;
        count += 1;
    }
    if (count == 0) return error.NotFound;
    count_out.* = count;
}

pub const Native = struct {
    pub fn getaddrinfo(
        host: []const u8,
        service: []const u8,
        options: types.AddrinfoOptions,
        addresses: []types.Address,
        count_out: *usize,
    ) errors.Result {
        count_out.* = 0;
        if (addresses.len == 0) return failure(error.BufferTooSmall);
        if (host.len > types.max_name_len or service.len > types.max_service_len) {
            return failure(error.InvalidArgument);
        }
        var host_wide: [types.max_name_len + 1]u16 = @splat(0);
        var service_wide: [types.max_service_len + 1]u16 = @splat(0);
        var node: ?[*:0]const u16 = null;
        var service_name: ?[*:0]const u16 = null;
        if (host.len > 0) {
            const units = std.unicode.utf8ToUtf16Le(&host_wide, host) catch return failure(error.InvalidArgument);
            host_wide[units] = 0;
            node = @ptrCast(host_wide[0..].ptr);
        }
        if (service.len > 0) {
            const units = std.unicode.utf8ToUtf16Le(&service_wide, service) catch {
                return failure(error.InvalidArgument);
            };
            service_wide[units] = 0;
            service_name = @ptrCast(service_wide[0..].ptr);
        }
        var hints: AddrInfoW = .{};
        hints.family = family_windows(options.family);
        hints.socktype = socktype_windows(options.socket_type);
        hints.protocol = protocol_windows(options.protocol);
        if (options.passive) hints.flags |= ai_passive;
        if (options.numeric_host) hints.flags |= ai_numeric_host;
        if (options.numeric_service) hints.flags |= ai_numeric_service;

        var guard: WinsockGuard = .{};
        if (guard.start()) |startup_result| return startup_result;
        var result: ?*AddrInfoW = null;
        const rc = GetAddrInfoW(node, service_name, &hints, &result);
        if (rc != 0) {
            const cleanup_failure = guard.stop();
            return finish_guard(.{ .failure = failure_from_code(rc) }, cleanup_failure);
        }
        const list = result orelse {
            const cleanup_failure = guard.stop();
            return finish_guard(failure(error.NotFound), cleanup_failure);
        };
        var copy_error: ?errors.Error = null;
        {
            defer FreeAddrInfoW(list);
            copy_addrinfo_list(list, addresses, count_out) catch |err| {
                copy_error = err;
            };
        }
        const cleanup_failure = guard.stop();
        if (copy_error) |err| return finish_guard(failure(err), cleanup_failure);
        return finish_guard(types.progress_zero(), cleanup_failure);
    }

    pub fn getnameinfo(
        address: types.Address,
        host_buffer: []u8,
        service_buffer: []u8,
        options: types.NameinfoOptions,
        host_len_out: *usize,
        service_len_out: *usize,
    ) errors.Result {
        host_len_out.* = 0;
        service_len_out.* = 0;
        if (host_buffer.len == 0 or service_buffer.len == 0) return failure(error.BufferTooSmall);
        if (host_buffer.len > types.max_nameinfo_buffer_len or
            service_buffer.len > types.max_nameinfo_buffer_len)
        {
            return failure(error.InvalidArgument);
        }
        var flags: i32 = 0;
        if (options.no_fqdn) flags |= ni_no_fqdn;
        if (options.numeric_host) flags |= ni_numeric_host;
        if (options.name_required) flags |= ni_name_required;
        if (options.numeric_service) flags |= ni_numeric_service;
        if (options.dgram) flags |= ni_dgram;

        var host_wide: [ni_max_host_chars]u16 = @splat(0);
        var service_wide: [ni_max_service_chars]u16 = @splat(0);
        var guard: WinsockGuard = .{};
        if (guard.start()) |startup_result| return startup_result;
        var rc: i32 = 0;
        var sockaddr_in: SockAddrIn = .{};
        var sockaddr_in6: SockAddrIn6 = .{};
        switch (address.family) {
            .ipv4 => {
                sockaddr_in = .{
                    .family = @intCast(af_inet),
                    .port = std.mem.nativeToBig(u16, address.port),
                    .addr = 0,
                };
                @memcpy(std.mem.asBytes(&sockaddr_in.addr)[0..4], address.addr[0..4]);
                const sa: *const SockAddr = @ptrCast(&sockaddr_in);
                rc = GetNameInfoW(
                    sa,
                    @intCast(@sizeOf(SockAddrIn)),
                    host_wide[0..].ptr,
                    ni_max_host_chars,
                    service_wide[0..].ptr,
                    ni_max_service_chars,
                    flags,
                );
            },
            .ipv6 => {
                sockaddr_in6 = .{
                    .family = @intCast(af_inet6),
                    .port = std.mem.nativeToBig(u16, address.port),
                    .flowinfo = std.mem.nativeToBig(u32, address.flowinfo),
                    .addr = address.addr,
                    .scope_id = address.scope_id,
                };
                const sa: *const SockAddr = @ptrCast(&sockaddr_in6);
                rc = GetNameInfoW(
                    sa,
                    @intCast(@sizeOf(SockAddrIn6)),
                    host_wide[0..].ptr,
                    ni_max_host_chars,
                    service_wide[0..].ptr,
                    ni_max_service_chars,
                    flags,
                );
            },
            .unspecified => {
                const cleanup_failure = guard.stop();
                return finish_guard(failure(error.InvalidArgument), cleanup_failure);
            },
        }
        if (rc != 0) {
            const cleanup_failure = guard.stop();
            return finish_guard(.{ .failure = failure_from_code(rc) }, cleanup_failure);
        }
        const host_chars = std.mem.indexOfScalar(u16, host_wide[0..], 0) orelse ni_max_host_chars;
        const service_chars = std.mem.indexOfScalar(u16, service_wide[0..], 0) orelse ni_max_service_chars;
        const result = convert_nameinfo(
            host_wide[0..host_chars],
            service_wide[0..service_chars],
            host_buffer,
            service_buffer,
            host_len_out,
            service_len_out,
        );
        const cleanup_failure = guard.stop();
        return finish_guard(result, cleanup_failure);
    }
};

fn utf16_utf8_len(units: []const u16) errors.Error!usize {
    var iterator = std.unicode.Utf16LeIterator.init(units);
    var total: usize = 0;
    var next = iterator.nextCodepoint() catch return error.InvalidArgument;
    while (next) |value| {
        const length = std.unicode.utf8CodepointSequenceLength(value) catch return error.InvalidArgument;
        total = std.math.add(usize, total, @intCast(length)) catch return error.InvalidArgument;
        next = iterator.nextCodepoint() catch return error.InvalidArgument;
    }
    return total;
}

fn convert_nameinfo(
    host_units: []const u16,
    service_units: []const u16,
    host_buffer: []u8,
    service_buffer: []u8,
    host_len_out: *usize,
    service_len_out: *usize,
) errors.Result {
    const host_required = utf16_utf8_len(host_units) catch return failure(error.InvalidArgument);
    const service_required = utf16_utf8_len(service_units) catch return failure(error.InvalidArgument);
    var host_scratch: [ni_max_host_chars * 3]u8 = undefined;
    var service_scratch: [ni_max_service_chars * 3]u8 = undefined;
    if (host_required > host_scratch.len or service_required > service_scratch.len) {
        return failure(error.InvalidArgument);
    }
    const host_written = std.unicode.utf16LeToUtf8(
        host_scratch[0..host_required],
        host_units,
    ) catch return failure(error.InvalidArgument);
    const service_written = std.unicode.utf16LeToUtf8(
        service_scratch[0..service_required],
        service_units,
    ) catch return failure(error.InvalidArgument);
    std.debug.assert(host_written == host_required);
    std.debug.assert(service_written == service_required);
    return types.copy_nameinfo_text(
        host_scratch[0..host_written],
        service_scratch[0..service_written],
        host_buffer,
        service_buffer,
        host_len_out,
        service_len_out,
    );
}
