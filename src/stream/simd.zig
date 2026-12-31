//! Stream byte scanning, framing, validation, checksum, and copy kernels.
//!
//! Every kernel exposes a scalar correctness oracle, an explicit-width vector
//! kernel for differential testing, and a comptime-gated default that selects
//! the active ISA width or falls back to the scalar oracle. Vector loops bound
//! every load and store inside the caller slice with scalar head and tail
//! handling, so a kernel never reads or writes outside `[0..len)`.

const std = @import("std");
const core_simd = @import("../core/simd.zig");

/// Inclusive byte value bounds.
pub const ByteRange = struct {
    min: u8,
    max: u8,
};

/// Header byte policy: range bounds plus optional CR/LF rejection.
pub const HeaderRules = struct {
    min: u8 = 0x20,
    max: u8 = 0x7e,
    reject_crlf: bool = true,
};

fn align_prefix_len(comptime width: usize, ptr: [*]const u8, len: usize) usize {
    const misalignment = @intFromPtr(ptr) % width;
    if (misalignment == 0) return 0;
    return @min(width - misalignment, len);
}

fn assert_non_overlapping(dst: [*]u8, src: [*]const u8, count: usize) void {
    std.debug.assert(count > 0);
    const dst_start = @intFromPtr(dst);
    const src_start = @intFromPtr(src);
    const dst_end = dst_start + count;
    const src_end = src_start + count;
    std.debug.assert(dst_end <= src_start or src_end <= dst_start);
}

pub fn find_byte_scalar(bytes: []const u8, needle: u8) ?usize {
    for (bytes, 0..) |byte, index| {
        if (byte == needle) return index;
    }
    return null;
}

pub fn find_byte_vector(comptime width: usize, bytes: []const u8, needle: u8) ?usize {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    const target: @Vector(width, u8) = @splat(needle);
    const prefix = align_prefix_len(width, bytes.ptr, bytes.len);
    var index: usize = 0;
    while (index < prefix) : (index += 1) {
        if (bytes[index] == needle) return index;
    }
    while (bytes.len - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, bytes.ptr + index);
        const matches = core_simd.mask_bits(width, lanes == target);
        if (matches != 0) return index + core_simd.first_set_bit(width, matches);
    }
    while (index < bytes.len) : (index += 1) {
        if (bytes[index] == needle) return index;
    }
    return null;
}

pub fn find_byte(bytes: []const u8, needle: u8) ?usize {
    if (comptime core_simd.vector_enabled) return find_byte_vector(core_simd.active_width, bytes, needle);
    return find_byte_scalar(bytes, needle);
}

pub fn find_delimiter_scalar(bytes: []const u8, delimiter: u8) ?usize {
    return find_byte_scalar(bytes, delimiter);
}

pub fn find_delimiter_vector(comptime width: usize, bytes: []const u8, delimiter: u8) ?usize {
    return find_byte_vector(width, bytes, delimiter);
}

pub fn find_delimiter(bytes: []const u8, delimiter: u8) ?usize {
    return find_byte(bytes, delimiter);
}

pub fn find_crlf_scalar(bytes: []const u8) ?usize {
    if (bytes.len < 2) return null;
    var index: usize = 0;
    // Bounded by the remaining bytes that can start a two-byte pair.
    while (index + 1 < bytes.len) : (index += 1) {
        if (bytes[index] == '\r' and bytes[index + 1] == '\n') return index;
    }
    return null;
}

pub fn find_crlf_vector(comptime width: usize, bytes: []const u8) ?usize {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    const cr: @Vector(width, u8) = @splat('\r');
    const lf: @Vector(width, u8) = @splat('\n');
    const top_bit = @as(@Int(.unsigned, width), 1) << (width - 1);
    const prefix = align_prefix_len(width, bytes.ptr, bytes.len);
    var index: usize = 0;
    while (index < prefix) : (index += 1) {
        if (bytes[index] == '\r' and index + 1 < bytes.len and bytes[index + 1] == '\n') return index;
    }
    while (bytes.len - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, bytes.ptr + index);
        const cr_bits = core_simd.mask_bits(width, lanes == cr);
        if (cr_bits == 0) continue;
        const lf_bits = core_simd.mask_bits(width, lanes == lf);
        const pairs = cr_bits & (lf_bits >> 1);
        if (pairs != 0) return index + core_simd.first_set_bit(width, pairs);
        if ((cr_bits & top_bit) != 0 and index + width < bytes.len and bytes[index + width] == '\n') {
            return index + width - 1;
        }
    }
    while (index < bytes.len) : (index += 1) {
        if (bytes[index] == '\r' and index + 1 < bytes.len and bytes[index + 1] == '\n') return index;
    }
    return null;
}

pub fn find_crlf(bytes: []const u8) ?usize {
    if (comptime core_simd.vector_enabled) return find_crlf_vector(core_simd.active_width, bytes);
    return find_crlf_scalar(bytes);
}

pub fn validate_byte_range_scalar(bytes: []const u8, range: ByteRange) bool {
    std.debug.assert(range.min <= range.max);
    for (bytes) |byte| {
        if (byte < range.min or byte > range.max) return false;
    }
    return true;
}

pub fn validate_byte_range_vector(comptime width: usize, bytes: []const u8, range: ByteRange) bool {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    std.debug.assert(range.min <= range.max);
    const low: @Vector(width, u8) = @splat(range.min);
    const high: @Vector(width, u8) = @splat(range.max);
    const prefix = align_prefix_len(width, bytes.ptr, bytes.len);
    var index: usize = 0;
    while (index < prefix) : (index += 1) {
        if (bytes[index] < range.min or bytes[index] > range.max) return false;
    }
    while (bytes.len - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, bytes.ptr + index);
        const invalid = (lanes < low) | (lanes > high);
        if (core_simd.mask_bits(width, invalid) != 0) return false;
    }
    while (index < bytes.len) : (index += 1) {
        if (bytes[index] < range.min or bytes[index] > range.max) return false;
    }
    return true;
}

pub fn validate_byte_range(bytes: []const u8, range: ByteRange) bool {
    if (comptime core_simd.vector_enabled) return validate_byte_range_vector(core_simd.active_width, bytes, range);
    return validate_byte_range_scalar(bytes, range);
}

fn header_byte_valid(byte: u8, rules: HeaderRules) bool {
    if (byte < rules.min or byte > rules.max) return false;
    if (rules.reject_crlf and (byte == '\r' or byte == '\n')) return false;
    return true;
}

pub fn validate_header_scalar(bytes: []const u8, rules: HeaderRules) bool {
    std.debug.assert(rules.min <= rules.max);
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        if (!header_byte_valid(byte, rules)) return false;
    }
    return true;
}

pub fn validate_header_vector(comptime width: usize, bytes: []const u8, rules: HeaderRules) bool {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    std.debug.assert(rules.min <= rules.max);
    if (bytes.len == 0) return false;
    const low: @Vector(width, u8) = @splat(rules.min);
    const high: @Vector(width, u8) = @splat(rules.max);
    const cr: @Vector(width, u8) = @splat('\r');
    const lf: @Vector(width, u8) = @splat('\n');
    const prefix = align_prefix_len(width, bytes.ptr, bytes.len);
    var index: usize = 0;
    while (index < prefix) : (index += 1) {
        if (!header_byte_valid(bytes[index], rules)) return false;
    }
    while (bytes.len - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, bytes.ptr + index);
        const out_of_range = (lanes < low) | (lanes > high);
        const invalid = if (rules.reject_crlf)
            out_of_range | (lanes == cr) | (lanes == lf)
        else
            out_of_range;
        if (core_simd.mask_bits(width, invalid) != 0) return false;
    }
    while (index < bytes.len) : (index += 1) {
        if (!header_byte_valid(bytes[index], rules)) return false;
    }
    return true;
}

pub fn validate_header(bytes: []const u8, rules: HeaderRules) bool {
    if (comptime core_simd.vector_enabled) return validate_header_vector(core_simd.active_width, bytes, rules);
    return validate_header_scalar(bytes, rules);
}

pub fn validate_length(actual_len: usize, expected_len: usize) bool {
    return actual_len == expected_len;
}

pub fn checksum32_scalar(bytes: []const u8) u32 {
    var sum: u32 = 0;
    for (bytes) |byte| sum +%= byte;
    return sum;
}

pub fn checksum32_vector(comptime width: usize, bytes: []const u8) u32 {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    const prefix = align_prefix_len(width, bytes.ptr, bytes.len);
    var index: usize = 0;
    var sum: u32 = 0;
    while (index < prefix) : (index += 1) sum +%= bytes[index];
    while (bytes.len - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, bytes.ptr + index);
        const widened: @Vector(width, u16) = @intCast(lanes);
        const chunk_sum: u16 = @reduce(.Add, widened);
        sum +%= @as(u32, chunk_sum);
    }
    while (index < bytes.len) : (index += 1) sum +%= bytes[index];
    return sum;
}

pub fn checksum32(bytes: []const u8) u32 {
    if (comptime core_simd.vector_enabled) return checksum32_vector(core_simd.active_width, bytes);
    return checksum32_scalar(bytes);
}

pub fn validate_checksum_scalar(bytes: []const u8, expected: u32) bool {
    return checksum32_scalar(bytes) == expected;
}

pub fn validate_checksum(bytes: []const u8, expected: u32) bool {
    return checksum32(bytes) == expected;
}

pub fn copy_scalar(dst: []u8, src: []const u8) usize {
    const count = @min(dst.len, src.len);
    if (count == 0) return 0;
    assert_non_overlapping(dst.ptr, src.ptr, count);
    var index: usize = 0;
    while (index < count) : (index += 1) dst[index] = src[index];
    return count;
}

fn copy_bytes_small(dst: [*]u8, src: [*]const u8, count: usize) void {
    var index: usize = 0;
    while (index + 8 <= count) : (index += 8) {
        const word = @as(*align(1) const u64, @ptrCast(src + index)).*;
        @as(*align(1) u64, @ptrCast(dst + index)).* = word;
    }
    while (index < count) : (index += 1) dst[index] = src[index];
}

pub fn copy_vector(comptime width: usize, dst: []u8, src: []const u8) usize {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    const count = @min(dst.len, src.len);
    if (count == 0) return 0;
    assert_non_overlapping(dst.ptr, src.ptr, count);
    if (count < width) {
        copy_bytes_small(dst.ptr, src.ptr, count);
        return count;
    }
    const prefix = align_prefix_len(width, src.ptr, count);
    var index: usize = 0;
    while (index < prefix) : (index += 1) dst[index] = src[index];
    while (count - index >= width) : (index += width) {
        const lanes = core_simd.load_aligned(width, src.ptr + index);
        core_simd.store_unaligned(width, dst.ptr + index, lanes);
    }
    while (index < count) : (index += 1) dst[index] = src[index];
    return count;
}

pub fn copy(dst: []u8, src: []const u8) usize {
    if (comptime core_simd.vector_enabled) return copy_vector(core_simd.active_width, dst, src);
    return copy_scalar(dst, src);
}

pub fn gather_scalar(dst: []u8, parts: []const []const u8) usize {
    var offset: usize = 0;
    for (parts) |part| {
        if (offset >= dst.len) break;
        const take = @min(dst.len - offset, part.len);
        _ = copy_scalar(dst[offset .. offset + take], part[0..take]);
        offset += take;
    }
    return offset;
}

pub fn gather_vector(comptime width: usize, dst: []u8, parts: []const []const u8) usize {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    var offset: usize = 0;
    for (parts) |part| {
        if (offset >= dst.len) break;
        const take = @min(dst.len - offset, part.len);
        _ = copy_vector(width, dst[offset .. offset + take], part[0..take]);
        offset += take;
    }
    return offset;
}

pub fn gather(dst: []u8, parts: []const []const u8) usize {
    if (comptime core_simd.vector_enabled) return gather_vector(core_simd.active_width, dst, parts);
    return gather_scalar(dst, parts);
}

pub fn scatter_scalar(src: []const u8, parts: []const []u8) usize {
    var offset: usize = 0;
    for (parts) |part| {
        if (offset >= src.len) break;
        const take = @min(part.len, src.len - offset);
        _ = copy_scalar(part[0..take], src[offset .. offset + take]);
        offset += take;
    }
    return offset;
}

pub fn scatter_vector(comptime width: usize, src: []const u8, parts: []const []u8) usize {
    comptime {
        std.debug.assert(core_simd.width_supported(width));
    }
    var offset: usize = 0;
    for (parts) |part| {
        if (offset >= src.len) break;
        const take = @min(part.len, src.len - offset);
        _ = copy_vector(width, part[0..take], src[offset .. offset + take]);
        offset += take;
    }
    return offset;
}

pub fn scatter(src: []const u8, parts: []const []u8) usize {
    if (comptime core_simd.vector_enabled) return scatter_vector(core_simd.active_width, src, parts);
    return scatter_scalar(src, parts);
}
