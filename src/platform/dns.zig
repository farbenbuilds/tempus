//! Native DNS platform facade and compile-time dispatch.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const types = @import("dns/types.zig");

pub const Family = types.Family;
pub const SocketType = types.SocketType;
pub const Protocol = types.Protocol;
pub const Address = types.Address;
pub const AddrinfoOptions = types.AddrinfoOptions;
pub const NameinfoOptions = types.NameinfoOptions;
pub const max_name_len = types.max_name_len;
pub const max_service_len = types.max_service_len;
pub const validate_name = types.validate_name;
pub const validate_nameinfo_buffer = types.validate_nameinfo_buffer;
pub const copy_nameinfo_text = types.copy_nameinfo_text;

const is_windows = builtin.target.os.tag == .windows;
const is_dns_posix = switch (builtin.target.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const posix_impl = if (is_dns_posix) @import("dns/posix.zig") else struct {};
const windows_impl = if (is_windows) @import("dns/windows.zig") else struct {};

const Unsupported = struct {
    pub fn getaddrinfo(
        host: []const u8,
        service: []const u8,
        options: AddrinfoOptions,
        addresses: []Address,
        count_out: *usize,
    ) errors.Result {
        _ = host;
        _ = service;
        _ = options;
        _ = addresses;
        count_out.* = 0;
        return types.failure(error.NotSupported);
    }

    pub fn getnameinfo(
        address: Address,
        host_buffer: []u8,
        service_buffer: []u8,
        options: NameinfoOptions,
        host_len_out: *usize,
        service_len_out: *usize,
    ) errors.Result {
        _ = address;
        _ = host_buffer;
        _ = service_buffer;
        _ = options;
        host_len_out.* = 0;
        service_len_out.* = 0;
        return types.failure(error.NotSupported);
    }
};

pub const Native = if (is_dns_posix) posix_impl.Native else if (is_windows) windows_impl.Native else Unsupported;
/// Native mapping and conversion helpers used by deterministic conversion tests.
pub const native = if (is_dns_posix) posix_impl else if (is_windows) windows_impl else struct {};

pub fn getaddrinfo(
    host: []const u8,
    service: []const u8,
    options: AddrinfoOptions,
    addresses: []Address,
    count_out: *usize,
) errors.Result {
    return Native.getaddrinfo(host, service, options, addresses, count_out);
}

pub fn getnameinfo(
    address: Address,
    host_buffer: []u8,
    service_buffer: []u8,
    options: NameinfoOptions,
    host_len_out: *usize,
    service_len_out: *usize,
) errors.Result {
    return Native.getnameinfo(address, host_buffer, service_buffer, options, host_len_out, service_len_out);
}
