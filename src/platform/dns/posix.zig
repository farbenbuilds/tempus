//! Native POSIX getaddrinfo/getnameinfo wrappers over libc.
//!
//! OS-allocated addrinfo lists are copied into caller storage and freed on the
//! worker before the result is returned; no OS storage reaches the callback.

const std = @import("std");
const errors = @import("../../core/error.zig");
const types = @import("types.zig");
const posix_platform = @import("../posix.zig");

fn is_eai(rc: std.c.EAI, comptime name: []const u8) bool {
    const info = @typeInfo(std.c.EAI).@"enum";
    inline for (info.field_names, info.field_values) |field_name, field_value| {
        if (comptime std.mem.eql(u8, field_name, name)) {
            return @backingInt(rc) == field_value;
        }
    }
    return false;
}

/// Maps a POSIX EAI code, preserving the signed EAI bit pattern as raw bits.
/// EAI_SYSTEM uses the errno captured immediately after the failing call.
pub fn failure_from_eai(rc: std.c.EAI, system_errno: c_int) errors.Failure {
    if (is_eai(rc, "SYSTEM")) {
        const raw_errno: u32 = if (system_errno > 0) @intCast(system_errno) else 0;
        if (raw_errno != 0) {
            if (std.enums.fromInt(std.posix.E, raw_errno)) |posix_errno| {
                return posix_platform.failure_from_errno(posix_errno);
            }
        }
        return .{ .kind = error.Os, .os = .{ .domain = .posix, .value = raw_errno } };
    }
    const raw_int: i32 = @intCast(@backingInt(rc));
    const raw: u32 = @bitCast(raw_int);
    if (is_eai(rc, "BADFLAGS") or is_eai(rc, "BADHINTS")) {
        return .{ .kind = error.InvalidArgument, .os = .{ .domain = .posix, .value = raw } };
    }
    if (is_eai(rc, "FAMILY") or is_eai(rc, "ADDRFAMILY") or is_eai(rc, "SOCKTYPE") or
        is_eai(rc, "PROTOCOL") or is_eai(rc, "SERVICE"))
    {
        return .{ .kind = error.NotSupported, .os = .{ .domain = .posix, .value = raw } };
    }
    const kind: errors.Error = switch (rc) {
        .NONAME, .NODATA => error.NotFound,
        .AGAIN => error.WouldBlock,
        .MEMORY => error.OutOfMemory,
        .OVERFLOW => error.BufferTooSmall,
        else => error.Os,
    };
    return .{ .kind = kind, .os = .{ .domain = .posix, .value = raw } };
}

fn family_native(family: types.Family) i32 {
    return switch (family) {
        .unspecified => @intCast(std.c.AF.UNSPEC),
        .ipv4 => @intCast(std.c.AF.INET),
        .ipv6 => @intCast(std.c.AF.INET6),
    };
}

fn socktype_native(socket_type: types.SocketType) i32 {
    return switch (socket_type) {
        .unspecified => 0,
        .stream => @intCast(std.c.SOCK.STREAM),
        .dgram => @intCast(std.c.SOCK.DGRAM),
    };
}

fn protocol_native(protocol: types.Protocol) i32 {
    return switch (protocol) {
        .unspecified => 0,
        .tcp => @intCast(std.c.IPPROTO.TCP),
        .udp => @intCast(std.c.IPPROTO.UDP),
    };
}

fn map_socket_type(value: i32) types.SocketType {
    if (value == @as(i32, @intCast(std.c.SOCK.STREAM))) return .stream;
    if (value == @as(i32, @intCast(std.c.SOCK.DGRAM))) return .dgram;
    return .unspecified;
}

fn map_protocol(value: i32) types.Protocol {
    if (value == @as(i32, @intCast(std.c.IPPROTO.TCP))) return .tcp;
    if (value == @as(i32, @intCast(std.c.IPPROTO.UDP))) return .udp;
    return .unspecified;
}

fn convert_entry(entry: *const std.c.addrinfo) ?types.Address {
    const native_addr = entry.addr orelse return null;
    if (entry.family == @as(i32, @intCast(std.c.AF.INET))) {
        if (entry.addrlen < @sizeOf(std.c.sockaddr.in)) return null;
        const sa: *const std.c.sockaddr.in = @ptrCast(@alignCast(native_addr));
        var address = types.Address.ipv4(.{ 0, 0, 0, 0 }, std.mem.bigToNative(u16, sa.port));
        @memcpy(address.addr[0..4], std.mem.asBytes(&sa.addr)[0..4]);
        address.socket_type = map_socket_type(entry.socktype);
        address.protocol = map_protocol(entry.protocol);
        return address;
    }
    if (entry.family == @as(i32, @intCast(std.c.AF.INET6))) {
        if (entry.addrlen < @sizeOf(std.c.sockaddr.in6)) return null;
        const sa: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(native_addr));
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

/// Copies a native addrinfo list into caller capacity; used by resolve and
/// deterministic conversion tests so capacity failures stay on the native path.
pub fn copy_addrinfo_list(
    list: *const std.c.addrinfo,
    addresses: []types.Address,
    count_out: *usize,
) errors.Error!void {
    count_out.* = 0;
    var count: usize = 0;
    var cursor: ?*const std.c.addrinfo = list;
    while (cursor) |entry| : (cursor = entry.next) {
        const address = convert_entry(entry) orelse continue;
        if (count >= addresses.len) return error.BufferTooSmall;
        addresses[count] = address;
        count += 1;
    }
    if (count == 0) return error.NotFound;
    count_out.* = count;
}

fn resolve(
    host: []const u8,
    service: []const u8,
    options: types.AddrinfoOptions,
    addresses: []types.Address,
    count_out: *usize,
) errors.Result {
    var host_buffer: [types.max_name_len + 1]u8 = @splat(0);
    var service_buffer: [types.max_service_len + 1]u8 = @splat(0);
    if (host.len > types.max_name_len or service.len > types.max_service_len) {
        return types.failure(error.InvalidArgument);
    }
    if (host.len > 0) @memcpy(host_buffer[0..host.len], host);
    if (service.len > 0) @memcpy(service_buffer[0..service.len], service);

    var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
    hints.family = family_native(options.family);
    hints.socktype = socktype_native(options.socket_type);
    hints.protocol = protocol_native(options.protocol);
    var flags: std.c.AI = .{};
    flags.NUMERICHOST = options.numeric_host;
    flags.NUMERICSERV = options.numeric_service;
    flags.PASSIVE = options.passive;
    hints.flags = flags;

    const node: ?[*:0]const u8 = if (host.len == 0) null else @ptrCast(&host_buffer);
    const service_ptr: ?[*:0]const u8 = if (service.len == 0) null else @ptrCast(&service_buffer);
    var result: ?*std.c.addrinfo = null;
    const rc = std.c.getaddrinfo(node, service_ptr, &hints, &result);
    if (@backingInt(rc) != 0) {
        const system_errno: c_int = if (is_eai(rc, "SYSTEM")) std.c._errno().* else 0;
        return .{ .failure = failure_from_eai(rc, system_errno) };
    }
    const list = result orelse return types.failure(error.NotFound);
    defer std.c.freeaddrinfo(list);

    copy_addrinfo_list(list, addresses, count_out) catch |err| return types.failure(err);
    return types.progress_zero();
}

const ni_max_host_len: usize = 1025;
const ni_max_service_len: usize = 32;

fn nameinfo_call(
    addr: *const std.c.sockaddr,
    addrlen: std.c.socklen_t,
    host_buffer: []u8,
    service_buffer: []u8,
    options: types.NameinfoOptions,
    host_len_out: *usize,
    service_len_out: *usize,
) errors.Result {
    var flags: std.c.NI = .{};
    flags.NUMERICHOST = options.numeric_host;
    flags.NUMERICSERV = options.numeric_service;
    flags.NOFQDN = options.no_fqdn;
    flags.NAMEREQD = options.name_required;
    flags.DGRAM = options.dgram;
    var host_scratch: [ni_max_host_len]u8 = @splat(0);
    var service_scratch: [ni_max_service_len]u8 = @splat(0);
    const rc = std.c.getnameinfo(
        addr,
        addrlen,
        host_scratch[0..].ptr,
        @intCast(host_scratch.len),
        service_scratch[0..].ptr,
        @intCast(service_scratch.len),
        flags,
    );
    if (@backingInt(rc) != 0) {
        const system_errno: c_int = if (is_eai(rc, "SYSTEM")) std.c._errno().* else 0;
        return .{ .failure = failure_from_eai(rc, system_errno) };
    }
    const host_end = std.mem.indexOfScalar(u8, host_scratch[0..], 0) orelse return types.failure(error.Os);
    const service_end = std.mem.indexOfScalar(u8, service_scratch[0..], 0) orelse return types.failure(error.Os);
    return types.copy_nameinfo_text(
        host_scratch[0..host_end],
        service_scratch[0..service_end],
        host_buffer,
        service_buffer,
        host_len_out,
        service_len_out,
    );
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
        if (addresses.len == 0) return types.failure(error.BufferTooSmall);
        return resolve(host, service, options, addresses, count_out);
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
        if (host_buffer.len == 0 or service_buffer.len == 0) return types.failure(error.BufferTooSmall);
        if (host_buffer.len > types.max_nameinfo_buffer_len or
            service_buffer.len > types.max_nameinfo_buffer_len)
        {
            return types.failure(error.InvalidArgument);
        }
        switch (address.family) {
            .ipv4 => {
                var sa: std.c.sockaddr.in = .{
                    .family = @intCast(std.c.AF.INET),
                    .port = std.mem.nativeToBig(u16, address.port),
                    .addr = 0,
                };
                @memcpy(std.mem.asBytes(&sa.addr)[0..4], address.addr[0..4]);
                return nameinfo_call(
                    @ptrCast(&sa),
                    @intCast(@sizeOf(std.c.sockaddr.in)),
                    host_buffer,
                    service_buffer,
                    options,
                    host_len_out,
                    service_len_out,
                );
            },
            .ipv6 => {
                var sa: std.c.sockaddr.in6 = .{
                    .family = @intCast(std.c.AF.INET6),
                    .port = std.mem.nativeToBig(u16, address.port),
                    .flowinfo = std.mem.nativeToBig(u32, address.flowinfo),
                    .addr = address.addr,
                    .scope_id = address.scope_id,
                };
                return nameinfo_call(
                    @ptrCast(&sa),
                    @intCast(@sizeOf(std.c.sockaddr.in6)),
                    host_buffer,
                    service_buffer,
                    options,
                    host_len_out,
                    service_len_out,
                );
            },
            .unspecified => return types.failure(error.InvalidArgument),
        }
    }
};
