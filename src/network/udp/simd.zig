//! UDP endpoint, address, and DNS address comparison kernels.
//!
//! Scalar oracles define correctness; vector variants pack endpoint fields into
//! explicit lane vectors rather than raw-casting auto-layout structs, and the
//! default entry points dispatch at comptime on the active ISA.

const std = @import("std");
const core_simd = @import("../../core/simd.zig");
const contract = @import("../../platform/contract.zig");
const dns_types = @import("../../platform/dns/types.zig");

/// Sentinel written by batch matching for a target with no endpoint match.
pub const no_match: u32 = std.math.maxInt(u32);

pub fn endpoint_equal_scalar(a: contract.Endpoint, b: contract.Endpoint) bool {
    return a.port == b.port and a.addr == b.addr;
}

pub fn endpoint_equal_vector(a: contract.Endpoint, b: contract.Endpoint) bool {
    const left: @Vector(2, u32) = .{ @as(u32, a.port), a.addr };
    const right: @Vector(2, u32) = .{ @as(u32, b.port), b.addr };
    return @reduce(.And, left == right);
}

pub fn endpoint_equal(a: contract.Endpoint, b: contract.Endpoint) bool {
    if (comptime core_simd.vector_enabled) return endpoint_equal_vector(a, b);
    return endpoint_equal_scalar(a, b);
}

pub fn endpoint_match_scalar(endpoints: []const contract.Endpoint, target: contract.Endpoint) ?usize {
    for (endpoints, 0..) |endpoint, index| {
        if (endpoint_equal_scalar(endpoint, target)) return index;
    }
    return null;
}

fn pack_endpoint(endpoint: contract.Endpoint) u64 {
    return (@as(u64, endpoint.addr) << 16) | @as(u64, endpoint.port);
}

pub fn endpoint_match_vector(endpoints: []const contract.Endpoint, target: contract.Endpoint) ?usize {
    const target_packed = pack_endpoint(target);
    const target_lanes: @Vector(4, u64) = @splat(target_packed);
    var index: usize = 0;
    while (endpoints.len - index >= 4) : (index += 4) {
        const lanes: @Vector(4, u64) = .{
            pack_endpoint(endpoints[index]),
            pack_endpoint(endpoints[index + 1]),
            pack_endpoint(endpoints[index + 2]),
            pack_endpoint(endpoints[index + 3]),
        };
        const matches: u4 = @bitCast(lanes == target_lanes);
        if (matches != 0) return index + @as(usize, @ctz(matches));
    }
    while (index < endpoints.len) : (index += 1) {
        if (pack_endpoint(endpoints[index]) == target_packed) return index;
    }
    return null;
}

pub fn endpoint_match(endpoints: []const contract.Endpoint, target: contract.Endpoint) ?usize {
    if (comptime core_simd.vector_enabled) return endpoint_match_vector(endpoints, target);
    return endpoint_match_scalar(endpoints, target);
}

pub fn endpoint_match_batch_scalar(
    endpoints: []const contract.Endpoint,
    targets: []const contract.Endpoint,
    out: []u32,
) usize {
    std.debug.assert(out.len >= targets.len);
    std.debug.assert(endpoints.len <= std.math.maxInt(u32));
    var matched: usize = 0;
    for (targets, 0..) |target, target_index| {
        if (endpoint_match_scalar(endpoints, target)) |endpoint_index| {
            out[target_index] = @intCast(endpoint_index);
            matched += 1;
        } else {
            out[target_index] = no_match;
        }
    }
    return matched;
}

pub fn endpoint_match_batch_vector(
    endpoints: []const contract.Endpoint,
    targets: []const contract.Endpoint,
    out: []u32,
) usize {
    std.debug.assert(out.len >= targets.len);
    std.debug.assert(endpoints.len <= std.math.maxInt(u32));
    var matched: usize = 0;
    for (targets, 0..) |target, target_index| {
        if (endpoint_match_vector(endpoints, target)) |endpoint_index| {
            out[target_index] = @intCast(endpoint_index);
            matched += 1;
        } else {
            out[target_index] = no_match;
        }
    }
    return matched;
}

pub fn endpoint_match_batch(
    endpoints: []const contract.Endpoint,
    targets: []const contract.Endpoint,
    out: []u32,
) usize {
    if (comptime core_simd.vector_enabled) return endpoint_match_batch_vector(endpoints, targets, out);
    return endpoint_match_batch_scalar(endpoints, targets, out);
}

pub fn address16_equal_scalar(a: *const [16]u8, b: *const [16]u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn address16_equal_vector(a: *const [16]u8, b: *const [16]u8) bool {
    const left = core_simd.load_unaligned(16, a);
    const right = core_simd.load_unaligned(16, b);
    return @reduce(.And, left == right);
}

pub fn address16_equal(a: *const [16]u8, b: *const [16]u8) bool {
    if (comptime core_simd.vector_enabled) return address16_equal_vector(a, b);
    return address16_equal_scalar(a, b);
}

pub fn dns_address_equal_scalar(a: dns_types.Address, b: dns_types.Address) bool {
    if (a.family != b.family) return false;
    if (a.socket_type != b.socket_type) return false;
    if (a.protocol != b.protocol) return false;
    if (a.port != b.port) return false;
    if (a.flowinfo != b.flowinfo) return false;
    if (a.scope_id != b.scope_id) return false;
    return address16_equal_scalar(&a.addr, &b.addr);
}

pub fn dns_address_equal(a: dns_types.Address, b: dns_types.Address) bool {
    if (a.family != b.family) return false;
    if (a.socket_type != b.socket_type) return false;
    if (a.protocol != b.protocol) return false;
    if (a.port != b.port) return false;
    if (a.flowinfo != b.flowinfo) return false;
    if (a.scope_id != b.scope_id) return false;
    return address16_equal(&a.addr, &b.addr);
}
