//! Deterministic payload, sentinel guard, variant dispatch, and mismatch
//! reporting helpers for M13 SIMD differential tests. This helper file
//! contains no test blocks.

const std = @import("std");
const tempus = @import("tempus");

const stream_simd = tempus.stream_simd;
const udp_simd = tempus.udp_simd;
const Endpoint = tempus.UdpEndpoint;
const DnsAddress = tempus.DnsAddress;

pub const seeds = [_]u64{
    0x0123_4567_89ab_cdef,
    0xfeed_face_cafe_beef,
    0x9e37_79b9_7f4a_7c15,
    0xdead_beef_0bad_f00d,
};

pub const lengths = [_]usize{
    0, 1, 2, 3, 7, 8, 15, 16, 17, 31, 32, 33, 47, 48, 63, 64, 65, 95, 96, 127, 128, 129, 257,
};

pub const max_length: usize = 257;
pub const max_offset: usize = 31;
pub const guard_len: usize = 32;
pub const capacity: usize = guard_len + max_offset + max_length + guard_len;
pub const sentinel: u8 = 0xa5;
pub const marker: u8 = 0x5a;

pub const Case = struct {
    length: usize,
    alignment: usize,
    offset: usize,
    seed: u64,
};

pub const GuardedBuffer = struct {
    data: [capacity]u8 align(32) = @splat(sentinel),
    active_start: usize = guard_len,
    active_len: usize = 0,

    pub fn prepare(self: *GuardedBuffer, len: usize, offset: usize, guard_fill: u8, fill_byte: u8) void {
        std.debug.assert(offset <= max_offset);
        std.debug.assert(len <= max_length);
        @memset(&self.data, guard_fill);
        self.active_start = guard_len + offset;
        self.active_len = len;
        std.debug.assert(self.active_start + self.active_len + guard_len <= capacity);
        @memset(self.slice(), fill_byte);
    }

    pub fn reset(self: *GuardedBuffer, payload: []const u8, offset: usize, guard_fill: u8) void {
        self.prepare(payload.len, offset, guard_fill, guard_fill);
        @memcpy(self.slice(), payload);
    }

    pub fn slice(self: *GuardedBuffer) []u8 {
        return self.data[self.active_start .. self.active_start + self.active_len];
    }

    pub fn const_slice(self: *const GuardedBuffer) []const u8 {
        return self.data[self.active_start .. self.active_start + self.active_len];
    }

    pub fn guards_intact(self: *const GuardedBuffer, guard_fill: u8) bool {
        for (self.data[0..self.active_start]) |byte| {
            if (byte != guard_fill) return false;
        }
        const tail_start = self.active_start + self.active_len;
        for (self.data[tail_start..]) |byte| {
            if (byte != guard_fill) return false;
        }
        return true;
    }
};

pub fn alignment_of(bytes: []const u8) usize {
    return @intFromPtr(bytes.ptr) % 32;
}

pub fn make_case(length: usize, offset: usize, seed: u64, bytes: []const u8) Case {
    return .{
        .length = length,
        .alignment = alignment_of(bytes),
        .offset = offset,
        .seed = seed,
    };
}

pub fn fail(
    kernel: []const u8,
    ctx: Case,
    expected: anytype,
    actual: anytype,
) error{SimdMismatch} {
    std.debug.print(
        "SimdMismatch kernel={s} length={d} alignment={d} offset={d} seed=0x{x} expected={any} actual={any}\n",
        .{ kernel, ctx.length, ctx.alignment, ctx.offset, ctx.seed, expected, actual },
    );
    return error.SimdMismatch;
}

pub fn expect_equal(
    kernel: []const u8,
    expected: anytype,
    actual: @TypeOf(expected),
    ctx: Case,
) error{SimdMismatch}!void {
    if (!std.meta.eql(expected, actual)) {
        return fail(kernel, ctx, expected, actual);
    }
}

pub fn expect_guards(
    kernel: []const u8,
    buffer: *const GuardedBuffer,
    guard_fill: u8,
    ctx: Case,
) error{SimdMismatch}!void {
    if (!buffer.guards_intact(guard_fill)) {
        return fail(kernel, ctx, "intact guards", "modified guard");
    }
}

pub fn expect_bytes_equal(
    kernel: []const u8,
    expected: []const u8,
    actual: []const u8,
    ctx: Case,
) error{SimdMismatch}!void {
    if (!std.mem.eql(u8, expected, actual)) {
        return fail(kernel, ctx, expected, actual);
    }
}

pub fn expect_crlf_for_offsets(
    source: *GuardedBuffer,
    payload: []const u8,
    expected: ?usize,
    guard_fill: u8,
) error{SimdMismatch}!void {
    for (0..max_offset + 1) |offset| {
        source.reset(payload, offset, guard_fill);
        const bytes = source.const_slice();
        const ctx = make_case(payload.len, offset, 0, bytes);
        try expect_find_crlf(bytes, expected, ctx);
        try expect_guards("find_crlf/guards", source, guard_fill, ctx);
    }
}

pub fn expect_endpoint_equal(a: Endpoint, b: Endpoint, ctx: Case) error{SimdMismatch}!void {
    const expected = a.port == b.port and a.addr == b.addr;
    try expect_equal("endpoint_equal/scalar", expected, udp_simd.endpoint_equal_scalar(a, b), ctx);
    try expect_equal("endpoint_equal/vector", expected, udp_simd.endpoint_equal_vector(a, b), ctx);
    try expect_equal("endpoint_equal/default", expected, udp_simd.endpoint_equal(a, b), ctx);
}

pub fn expect_endpoint_match(
    endpoints: []const Endpoint,
    target: Endpoint,
    expected: ?usize,
    ctx: Case,
) error{SimdMismatch}!void {
    try expect_equal("endpoint_match/scalar", expected, udp_simd.endpoint_match_scalar(endpoints, target), ctx);
    try expect_equal("endpoint_match/vector", expected, udp_simd.endpoint_match_vector(endpoints, target), ctx);
    try expect_equal("endpoint_match/default", expected, udp_simd.endpoint_match(endpoints, target), ctx);
}

pub fn expect_address16_equal(
    a: *const [16]u8,
    b: *const [16]u8,
    expected: bool,
    ctx: Case,
) error{SimdMismatch}!void {
    try expect_equal("address16_equal/scalar", expected, udp_simd.address16_equal_scalar(a, b), ctx);
    try expect_equal("address16_equal/vector", expected, udp_simd.address16_equal_vector(a, b), ctx);
    try expect_equal("address16_equal/default", expected, udp_simd.address16_equal(a, b), ctx);
}

pub fn expect_dns_equal(a: DnsAddress, b: DnsAddress, expected: bool, ctx: Case) error{SimdMismatch}!void {
    try expect_equal("dns_address_equal/eql", expected, a.eql(b), ctx);
    try expect_equal("dns_address_equal/scalar", expected, udp_simd.dns_address_equal_scalar(a, b), ctx);
    try expect_equal("dns_address_equal/default", expected, udp_simd.dns_address_equal(a, b), ctx);
}

pub fn check_find_byte_variants(bytes: []const u8, needle: u8, ctx: Case) error{SimdMismatch}!void {
    const scalar = stream_simd.find_byte_scalar(bytes, needle);
    try expect_equal("find_byte/default", scalar, stream_simd.find_byte(bytes, needle), ctx);
    try expect_equal("find_byte/v16", scalar, stream_simd.find_byte_vector(16, bytes, needle), ctx);
    try expect_equal("find_byte/v32", scalar, stream_simd.find_byte_vector(32, bytes, needle), ctx);
    try expect_equal("find_delimiter/scalar", scalar, stream_simd.find_delimiter_scalar(bytes, needle), ctx);
    try expect_equal("find_delimiter/default", scalar, stream_simd.find_delimiter(bytes, needle), ctx);
    try expect_equal("find_delimiter/v16", scalar, stream_simd.find_delimiter_vector(16, bytes, needle), ctx);
    try expect_equal("find_delimiter/v32", scalar, stream_simd.find_delimiter_vector(32, bytes, needle), ctx);
}

pub fn check_find_crlf_variants(bytes: []const u8, ctx: Case) error{SimdMismatch}!void {
    const scalar = stream_simd.find_crlf_scalar(bytes);
    try expect_equal("find_crlf/default", scalar, stream_simd.find_crlf(bytes), ctx);
    try expect_equal("find_crlf/v16", scalar, stream_simd.find_crlf_vector(16, bytes), ctx);
    try expect_equal("find_crlf/v32", scalar, stream_simd.find_crlf_vector(32, bytes), ctx);
}

pub fn expect_find_crlf(bytes: []const u8, expected: ?usize, ctx: Case) error{SimdMismatch}!void {
    try expect_equal("find_crlf/scalar", expected, stream_simd.find_crlf_scalar(bytes), ctx);
    try expect_equal("find_crlf/default", expected, stream_simd.find_crlf(bytes), ctx);
    try expect_equal("find_crlf/v16", expected, stream_simd.find_crlf_vector(16, bytes), ctx);
    try expect_equal("find_crlf/v32", expected, stream_simd.find_crlf_vector(32, bytes), ctx);
}

pub fn check_byte_range_variants(
    bytes: []const u8,
    range: stream_simd.ByteRange,
    ctx: Case,
) error{SimdMismatch}!void {
    const scalar = stream_simd.validate_byte_range_scalar(bytes, range);
    try expect_equal("validate_byte_range/default", scalar, stream_simd.validate_byte_range(bytes, range), ctx);
    try expect_equal("validate_byte_range/v16", scalar, stream_simd.validate_byte_range_vector(16, bytes, range), ctx);
    try expect_equal("validate_byte_range/v32", scalar, stream_simd.validate_byte_range_vector(32, bytes, range), ctx);
}

pub fn check_header_variants(
    bytes: []const u8,
    rules: stream_simd.HeaderRules,
    ctx: Case,
) error{SimdMismatch}!void {
    const scalar = stream_simd.validate_header_scalar(bytes, rules);
    try expect_equal("validate_header/default", scalar, stream_simd.validate_header(bytes, rules), ctx);
    try expect_equal("validate_header/v16", scalar, stream_simd.validate_header_vector(16, bytes, rules), ctx);
    try expect_equal("validate_header/v32", scalar, stream_simd.validate_header_vector(32, bytes, rules), ctx);
}

pub fn check_checksum_variants(bytes: []const u8, ctx: Case) error{SimdMismatch}!void {
    const scalar = stream_simd.checksum32_scalar(bytes);
    try expect_equal("checksum32/default", scalar, stream_simd.checksum32(bytes), ctx);
    try expect_equal("checksum32/v16", scalar, stream_simd.checksum32_vector(16, bytes), ctx);
    try expect_equal("checksum32/v32", scalar, stream_simd.checksum32_vector(32, bytes), ctx);
    try expect_equal("validate_checksum/scalar", true, stream_simd.validate_checksum_scalar(bytes, scalar), ctx);
    try expect_equal("validate_checksum/default", true, stream_simd.validate_checksum(bytes, scalar), ctx);
    try expect_equal("validate_checksum/wrong", false, stream_simd.validate_checksum(bytes, scalar +% 1), ctx);
    try expect_equal(
        "validate_checksum_scalar/wrong",
        false,
        stream_simd.validate_checksum_scalar(bytes, scalar +% 1),
        ctx,
    );
}

const CopyMode = enum { copy_scalar, copy_default, copy_vector_16, copy_vector_32 };

fn run_copy(mode: CopyMode, dst: []u8, src: []const u8) usize {
    return switch (mode) {
        .copy_scalar => stream_simd.copy_scalar(dst, src),
        .copy_default => stream_simd.copy(dst, src),
        .copy_vector_16 => stream_simd.copy_vector(16, dst, src),
        .copy_vector_32 => stream_simd.copy_vector(32, dst, src),
    };
}

pub fn check_copy_variants(
    dst: *GuardedBuffer,
    src_bytes: []const u8,
    dst_len: usize,
    dst_offset: usize,
    ctx: Case,
) error{SimdMismatch}!void {
    const expected_count = @min(dst_len, src_bytes.len);
    for ([_]CopyMode{ .copy_scalar, .copy_default, .copy_vector_16, .copy_vector_32 }) |mode| {
        dst.prepare(dst_len, dst_offset, sentinel, marker);
        const count = run_copy(mode, dst.slice(), src_bytes);
        try expect_equal(@tagName(mode), expected_count, count, ctx);
        const actual = dst.const_slice();
        try expect_bytes_equal(@tagName(mode), src_bytes[0..expected_count], actual[0..expected_count], ctx);
        for (actual[expected_count..]) |byte| {
            if (byte != marker) return fail(@tagName(mode), ctx, marker, byte);
        }
        try expect_guards(@tagName(mode), dst, sentinel, ctx);
    }
}

const GatherMode = enum { gather_scalar, gather_default, gather_vector_16, gather_vector_32 };

fn run_gather(mode: GatherMode, dst: []u8, parts: []const []const u8) usize {
    return switch (mode) {
        .gather_scalar => stream_simd.gather_scalar(dst, parts),
        .gather_default => stream_simd.gather(dst, parts),
        .gather_vector_16 => stream_simd.gather_vector(16, dst, parts),
        .gather_vector_32 => stream_simd.gather_vector(32, dst, parts),
    };
}

pub fn check_gather_variants(
    dst: *GuardedBuffer,
    parts: []const []const u8,
    expected: []const u8,
    dst_len: usize,
    dst_offset: usize,
    ctx: Case,
) error{SimdMismatch}!void {
    for ([_]GatherMode{ .gather_scalar, .gather_default, .gather_vector_16, .gather_vector_32 }) |mode| {
        dst.prepare(dst_len, dst_offset, sentinel, marker);
        const count = run_gather(mode, dst.slice(), parts);
        try expect_equal(@tagName(mode), expected.len, count, ctx);
        const actual = dst.const_slice();
        try expect_bytes_equal(@tagName(mode), expected, actual[0..expected.len], ctx);
        for (actual[expected.len..]) |byte| {
            if (byte != marker) return fail(@tagName(mode), ctx, marker, byte);
        }
        try expect_guards(@tagName(mode), dst, sentinel, ctx);
    }
}

const ScatterMode = enum { scatter_scalar, scatter_default, scatter_vector_16, scatter_vector_32 };

fn run_scatter(mode: ScatterMode, src: []const u8, parts: []const []u8) usize {
    return switch (mode) {
        .scatter_scalar => stream_simd.scatter_scalar(src, parts),
        .scatter_default => stream_simd.scatter(src, parts),
        .scatter_vector_16 => stream_simd.scatter_vector(16, src, parts),
        .scatter_vector_32 => stream_simd.scatter_vector(32, src, parts),
    };
}

pub fn check_scatter_variants(
    src: *GuardedBuffer,
    source_payload: []const u8,
    src_offset: usize,
    src_guard_fill: u8,
    part_buffers: []GuardedBuffer,
    part_caps: []const usize,
    ctx: Case,
) error{SimdMismatch}!void {
    std.debug.assert(part_buffers.len == part_caps.len);
    std.debug.assert(part_buffers.len <= 8);
    var total_cap: usize = 0;
    for (part_caps) |cap| total_cap += cap;
    const expected_count = @min(source_payload.len, total_cap);
    for ([_]ScatterMode{ .scatter_scalar, .scatter_default, .scatter_vector_16, .scatter_vector_32 }) |mode| {
        src.reset(source_payload, src_offset, src_guard_fill);
        for (part_buffers, 0..) |*buffer, index| {
            const part_offset = (src_offset + index) % (max_offset + 1);
            buffer.prepare(part_caps[index], part_offset, sentinel, marker);
        }
        var part_slices: [8][]u8 = undefined;
        for (part_buffers, 0..) |*buffer, index| part_slices[index] = buffer.slice();
        const active_parts = part_slices[0..part_buffers.len];
        const count = run_scatter(mode, src.const_slice(), active_parts);
        try expect_equal(@tagName(mode), expected_count, count, ctx);
        var copied: usize = 0;
        for (active_parts, 0..) |part, index| {
            const take = if (copied >= source_payload.len) 0 else @min(part.len, source_payload.len - copied);
            try expect_bytes_equal(
                @tagName(mode),
                source_payload[copied .. copied + take],
                part[0..take],
                ctx,
            );
            for (part[take..]) |byte| {
                if (byte != marker) return fail(@tagName(mode), ctx, marker, byte);
            }
            try expect_guards(@tagName(mode), &part_buffers[index], sentinel, ctx);
            copied += take;
        }
        try expect_guards(@tagName(mode), src, src_guard_fill, ctx);
    }
}

fn expect_batch_result(
    kernel: []const u8,
    out: []const u32,
    expected: []const u32,
    count: usize,
    expected_count: usize,
    guard: u32,
    seed: u64,
) error{SimdMismatch}!void {
    const base_ctx = Case{
        .length = expected.len,
        .alignment = @intFromPtr(out.ptr) % 32,
        .offset = 0,
        .seed = seed,
    };
    try expect_equal(kernel, expected_count, count, base_ctx);
    if (out.len < expected.len) return fail(kernel, base_ctx, expected.len, out.len);
    for (expected, 0..) |expected_value, index| {
        var ctx = base_ctx;
        ctx.offset = index;
        if (out[index] != expected_value) return fail(kernel, ctx, expected_value, out[index]);
    }
    for (out[expected.len..], expected.len..) |value, index| {
        var ctx = base_ctx;
        ctx.offset = index;
        if (value != guard) return fail(kernel, ctx, guard, value);
    }
}

pub fn check_batch_variants(
    endpoints: []const Endpoint,
    targets: []const Endpoint,
    out_scalar: []u32,
    out_vector: []u32,
    out_default: []u32,
    expected: []const u32,
    expected_count: usize,
    guard: u32,
    seed: u64,
) error{SimdMismatch}!void {
    const scalar_count = udp_simd.endpoint_match_batch_scalar(endpoints, targets, out_scalar);
    try expect_batch_result(
        "endpoint_match_batch/scalar",
        out_scalar,
        expected,
        scalar_count,
        expected_count,
        guard,
        seed,
    );
    const vector_count = udp_simd.endpoint_match_batch_vector(endpoints, targets, out_vector);
    try expect_batch_result(
        "endpoint_match_batch/vector",
        out_vector,
        expected,
        vector_count,
        expected_count,
        guard,
        seed,
    );
    const default_count = udp_simd.endpoint_match_batch(endpoints, targets, out_default);
    try expect_batch_result(
        "endpoint_match_batch/default",
        out_default,
        expected,
        default_count,
        expected_count,
        guard,
        seed,
    );
}
