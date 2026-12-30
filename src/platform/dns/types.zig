//! Portable DNS address and option types shared by native wrappers and tests.

const std = @import("std");
const errors = @import("../../core/error.zig");

pub const max_name_len: usize = 255;
pub const max_service_len: usize = 64;
pub const max_nameinfo_buffer_len: usize = std.math.maxInt(u32);

pub const Family = enum(u8) {
    unspecified = 0,
    ipv4 = 1,
    ipv6 = 2,
};

pub const SocketType = enum(u8) {
    unspecified = 0,
    stream = 1,
    dgram = 2,
};

pub const Protocol = enum(u8) {
    unspecified = 0,
    tcp = 1,
    udp = 2,
};

/// Portable socket address with host-order port, flowinfo, and scope id.
pub const Address = struct {
    family: Family = .unspecified,
    socket_type: SocketType = .unspecified,
    protocol: Protocol = .unspecified,
    port: u16 = 0,
    flowinfo: u32 = 0,
    scope_id: u32 = 0,
    addr: [16]u8 = @splat(0),

    pub fn ipv4(bytes: [4]u8, port: u16) Address {
        var address: Address = .{ .family = .ipv4, .port = port };
        @memcpy(address.addr[0..4], bytes[0..]);
        return address;
    }

    pub fn ipv6(bytes: [16]u8, port: u16, flowinfo: u32, scope_id: u32) Address {
        return .{
            .family = .ipv6,
            .port = port,
            .flowinfo = flowinfo,
            .scope_id = scope_id,
            .addr = bytes,
        };
    }

    pub fn ipv4_bytes(self: *const Address) ?[4]u8 {
        if (self.family != .ipv4) return null;
        return self.addr[0..4].*;
    }

    pub fn ipv6_bytes(self: *const Address) ?[16]u8 {
        if (self.family != .ipv6) return null;
        return self.addr;
    }

    pub fn validate(self: *const Address) errors.Error!void {
        switch (self.family) {
            .ipv4, .ipv6 => {},
            .unspecified => return error.InvalidArgument,
        }
    }

    pub fn eql(a: Address, b: Address) bool {
        if (a.family != b.family) return false;
        if (a.socket_type != b.socket_type) return false;
        if (a.protocol != b.protocol) return false;
        if (a.port != b.port) return false;
        if (a.flowinfo != b.flowinfo) return false;
        if (a.scope_id != b.scope_id) return false;
        return std.mem.eql(u8, &a.addr, &b.addr);
    }
};

pub const AddrinfoOptions = struct {
    family: Family = .unspecified,
    socket_type: SocketType = .unspecified,
    protocol: Protocol = .unspecified,
    numeric_host: bool = false,
    numeric_service: bool = false,
    passive: bool = false,
};

pub const NameinfoOptions = struct {
    numeric_host: bool = false,
    numeric_service: bool = false,
    no_fqdn: bool = false,
    name_required: bool = false,
    dgram: bool = false,
};

/// Rejects overlong, NUL-containing, or invalid UTF-8 host/service names.
pub fn validate_name(value: []const u8, max_len: usize) errors.Error!void {
    if (value.len > max_len) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidArgument;
}

pub fn validate_nameinfo_buffer(buffer: []const u8) errors.Error!void {
    if (buffer.len == 0) return error.BufferTooSmall;
    if (buffer.len > max_nameinfo_buffer_len) return error.InvalidArgument;
}

pub fn progress_zero() errors.Result {
    return .{ .progress = .{ .amount = 0 } };
}

pub fn failure(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

/// Copies NUL-terminated nameinfo text into caller buffers after the OS lookup.
/// Caller capacity includes the trailing NUL for each output buffer.
pub fn copy_nameinfo_text(
    host: []const u8,
    service: []const u8,
    host_buffer: []u8,
    service_buffer: []u8,
    host_len_out: *usize,
    service_len_out: *usize,
) errors.Result {
    host_len_out.* = 0;
    service_len_out.* = 0;
    const host_required = std.math.add(usize, host.len, 1) catch return failure(error.InvalidArgument);
    const service_required = std.math.add(usize, service.len, 1) catch return failure(error.InvalidArgument);
    if (host_required > host_buffer.len or service_required > service_buffer.len) {
        return failure(error.BufferTooSmall);
    }
    @memcpy(host_buffer[0..host.len], host);
    host_buffer[host.len] = 0;
    @memcpy(service_buffer[0..service.len], service);
    service_buffer[service.len] = 0;
    host_len_out.* = host.len;
    service_len_out.* = service.len;
    return progress_zero();
}

comptime {
    std.debug.assert(@sizeOf(Family) == 1);
    std.debug.assert(@sizeOf(Address) >= 32);
    std.debug.assert(@offsetOf(Address, "addr") < @sizeOf(Address));
}
