const std = @import("std");
const tempus = @import("tempus");
const cases = @import("simd_cases.zig");

const stream_simd = tempus.stream_simd;
const udp_simd = tempus.udp_simd;
const Endpoint = tempus.UdpEndpoint;
const DnsAddress = tempus.DnsAddress;

test "Stream SIMD: find_byte and find_delimiter match scalar across lengths and offsets" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            for ([_]u8{ 0x00, 0x2f, 'm' }) |needle| {
                for (0..cases.max_offset + 1) |offset| {
                    for ([_]u8{ cases.sentinel, needle }) |guard_fill| {
                        source.reset(payload[0..length], offset, guard_fill);
                        const bytes = source.const_slice();
                        const ctx = cases.make_case(length, offset, seed, bytes);
                        try cases.check_find_byte_variants(bytes, needle, ctx);
                        try cases.expect_guards("find_byte/guards", &source, guard_fill, ctx);
                    }
                }
            }
        }
    }
}

test "Stream SIMD: find_crlf matches scalar across lengths and offsets" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            if (length >= 2) {
                payload[length / 2 - 1] = '\r';
                payload[length / 2] = '\n';
            }
            for (0..cases.max_offset + 1) |offset| {
                for ([_]u8{ cases.sentinel, '\n', '\r' }) |guard_fill| {
                    source.reset(payload[0..length], offset, guard_fill);
                    const bytes = source.const_slice();
                    const ctx = cases.make_case(length, offset, seed, bytes);
                    try cases.check_find_crlf_variants(bytes, ctx);
                    try cases.expect_guards("find_crlf/guards", &source, guard_fill, ctx);
                }
            }
        }
    }
}

test "Stream SIMD: find_crlf handles chunk boundaries and trailing carriage return" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;

    @memset(payload[0..32], 'a');
    payload[15] = '\r';
    payload[16] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..32], 15, cases.sentinel);

    @memset(payload[0..33], 'a');
    payload[31] = '\r';
    payload[32] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..33], 31, cases.sentinel);

    @memset(payload[0..32], 'a');
    payload[14] = '\r';
    payload[15] = '\r';
    payload[16] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..32], 15, cases.sentinel);

    @memset(payload[0..32], 'a');
    payload[15] = '\r';
    payload[16] = '\r';
    payload[17] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..32], 16, cases.sentinel);

    @memset(payload[0..34], 'a');
    payload[30] = '\r';
    payload[31] = '\r';
    payload[32] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..34], 31, cases.sentinel);

    @memset(payload[0..34], 'a');
    payload[31] = '\r';
    payload[32] = '\r';
    payload[33] = '\n';
    try cases.expect_crlf_for_offsets(&source, payload[0..34], 32, cases.sentinel);

    @memset(payload[0..1], 'a');
    payload[0] = '\r';
    try cases.expect_crlf_for_offsets(&source, payload[0..1], null, '\n');

    @memset(payload[0..16], 'a');
    payload[15] = '\r';
    try cases.expect_crlf_for_offsets(&source, payload[0..16], null, '\n');

    @memset(payload[0..32], 'a');
    payload[31] = '\r';
    try cases.expect_crlf_for_offsets(&source, payload[0..32], null, '\n');

    @memset(payload[0..16], '\n');
    try cases.expect_crlf_for_offsets(&source, payload[0..16], null, '\r');
    try cases.expect_crlf_for_offsets(&source, payload[0..0], null, '\n');
}

test "Stream SIMD: validate_byte_range matches scalar across lengths and offsets" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    const ranges = [_]stream_simd.ByteRange{
        .{ .min = 0x20, .max = 0x7e },
        .{ .min = 0x00, .max = 0xff },
        .{ .min = 0x40, .max = 0x50 },
        .{ .min = 0x7a, .max = 0x7a },
    };
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            for (0..2) |mode| {
                if (mode == 0) {
                    random.bytes(payload[0..length]);
                } else {
                    for (payload[0..length], 0..) |*byte, index| {
                        byte.* = 'a' + @as(u8, @intCast(index % 26));
                    }
                }
                for (ranges) |range| {
                    for (0..cases.max_offset + 1) |offset| {
                        for ([_]u8{ cases.sentinel, 0x00 }) |guard_fill| {
                            source.reset(payload[0..length], offset, guard_fill);
                            const bytes = source.const_slice();
                            const ctx = cases.make_case(length, offset, seed, bytes);
                            try cases.check_byte_range_variants(bytes, range, ctx);
                            try cases.expect_guards("validate_byte_range/guards", &source, guard_fill, ctx);
                        }
                    }
                }
            }
        }
    }
}

test "Stream SIMD: validate_header matches scalar across lengths and offsets" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    const rule_sets = [_]stream_simd.HeaderRules{
        .{},
        .{ .min = 0x00, .max = 0xff, .reject_crlf = false },
        .{ .min = 0x00, .max = 0xff, .reject_crlf = true },
        .{ .min = 0x41, .max = 0x5a, .reject_crlf = false },
    };
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            for (0..3) |mode| {
                switch (mode) {
                    0 => random.bytes(payload[0..length]),
                    1 => {
                        for (payload[0..length], 0..) |*byte, index| {
                            byte.* = 'A' + @as(u8, @intCast(index % 26));
                        }
                    },
                    else => {
                        for (payload[0..length], 0..) |*byte, index| {
                            byte.* = if (index % 17 == 8) '\r' else if (index % 19 == 9) '\n' else 'x';
                        }
                    },
                }
                for (rule_sets) |rules| {
                    for (0..cases.max_offset + 1) |offset| {
                        for ([_]u8{ cases.sentinel, 0x00 }) |guard_fill| {
                            source.reset(payload[0..length], offset, guard_fill);
                            const bytes = source.const_slice();
                            const ctx = cases.make_case(length, offset, seed, bytes);
                            try cases.check_header_variants(bytes, rules, ctx);
                            try cases.expect_guards("validate_header/guards", &source, guard_fill, ctx);
                        }
                    }
                }
            }
        }
    }
}

test "Stream SIMD: checksum32 and validate_checksum match scalar" {
    var source = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            for (0..cases.max_offset + 1) |offset| {
                for ([_]u8{ cases.sentinel, 0xff }) |guard_fill| {
                    source.reset(payload[0..length], offset, guard_fill);
                    const bytes = source.const_slice();
                    const ctx = cases.make_case(length, offset, seed, bytes);
                    try cases.check_checksum_variants(bytes, ctx);
                    try cases.expect_guards("checksum32/guards", &source, guard_fill, ctx);
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 294), stream_simd.checksum32("abc"));
    try std.testing.expectEqual(@as(u32, 294), stream_simd.checksum32_vector(16, "abc"));
    try std.testing.expectEqual(@as(u32, 294), stream_simd.checksum32_vector(32, "abc"));
    try std.testing.expect(stream_simd.validate_length(7, 7));
    try std.testing.expect(!stream_simd.validate_length(7, 8));
    try std.testing.expect(stream_simd.validate_checksum_scalar("abc", 294));
    try std.testing.expect(stream_simd.validate_checksum("abc", 294));
    try std.testing.expect(!stream_simd.validate_checksum("abc", 293));
}

test "Stream SIMD: long all-0xff checksum matches scalar without overflow" {
    const payload_len = 65_537;
    const offsets = [_]usize{ 0, 1, 7, 15, 16, 31 };
    const expected: u32 = 0xff * @as(u32, payload_len);
    var buffer: [cases.guard_len + payload_len + cases.guard_len + cases.max_offset]u8 align(32) = undefined;
    for (offsets) |offset| {
        @memset(&buffer, cases.sentinel);
        const start = cases.guard_len + offset;
        const bytes = buffer[start .. start + payload_len];
        @memset(bytes, 0xff);
        const ctx = cases.Case{
            .length = payload_len,
            .alignment = @intFromPtr(bytes.ptr) % 32,
            .offset = offset,
            .seed = 0,
        };
        try cases.expect_equal("checksum32_long/scalar", expected, stream_simd.checksum32_scalar(bytes), ctx);
        try cases.expect_equal("checksum32_long/default", expected, stream_simd.checksum32(bytes), ctx);
        try cases.expect_equal("checksum32_long/v16", expected, stream_simd.checksum32_vector(16, bytes), ctx);
        try cases.expect_equal("checksum32_long/v32", expected, stream_simd.checksum32_vector(32, bytes), ctx);
        for (buffer[0..start]) |byte| {
            if (byte != cases.sentinel) return cases.fail("checksum32_long/guard", ctx, cases.sentinel, byte);
        }
        for (buffer[start + payload_len ..]) |byte| {
            if (byte != cases.sentinel) return cases.fail("checksum32_long/guard", ctx, cases.sentinel, byte);
        }
    }
}

test "Stream SIMD: copy matches scalar without touching guards" {
    var src = cases.GuardedBuffer{};
    var dst = cases.GuardedBuffer{};
    var payload: [cases.max_length]u8 = undefined;
    const alignment_deltas = [_]usize{ 0, 1, 5, 15, 16, 31 };
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            const shorter = if (length > 0) length - 1 else 0;
            for (0..cases.max_offset + 1) |offset| {
                for (alignment_deltas) |delta| {
                    const dst_offset = (offset + delta) % (cases.max_offset + 1);
                    for ([_]usize{ length, shorter }) |dst_len| {
                        for ([_]usize{ length, shorter }) |src_len| {
                            src.reset(payload[0..src_len], offset, 0x3c);
                            const ctx = cases.Case{
                                .length = length,
                                .alignment = offset % 32,
                                .offset = offset,
                                .seed = seed,
                            };
                            try cases.check_copy_variants(&dst, src.const_slice(), dst_len, dst_offset, ctx);
                            try cases.expect_guards("copy/source", &src, 0x3c, ctx);
                        }
                    }
                }
            }
        }
    }
}

test "Stream SIMD: gather matches scalar without touching guards" {
    var dst = cases.GuardedBuffer{};
    var part_buffers: [3]cases.GuardedBuffer = .{ .{}, .{}, .{} };
    var payload: [cases.max_length]u8 = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            const first_len = length / 3;
            const second_len = length / 3;
            const part_sources = [_][]const u8{
                payload[0..first_len],
                payload[first_len .. first_len + second_len],
                payload[first_len + second_len .. length],
            };
            const dst_lengths = [_]usize{ 0, length / 2, length, @min(length + 17, cases.max_length) };
            for (0..cases.max_offset + 1) |offset| {
                for ([_]u8{ cases.sentinel, 0x00 }) |guard_fill| {
                    for (part_buffers[0..], 0..) |*buffer, part_index| {
                        const part_offset = (offset + part_index * 5) % (cases.max_offset + 1);
                        buffer.reset(part_sources[part_index], part_offset, guard_fill);
                    }
                    const parts = [_][]const u8{
                        part_buffers[0].const_slice(),
                        part_buffers[1].const_slice(),
                        part_buffers[2].const_slice(),
                    };
                    const dst_offset = (offset + 7) % (cases.max_offset + 1);
                    for (dst_lengths) |dst_len| {
                        const expected_count = @min(dst_len, length);
                        const ctx = cases.Case{
                            .length = dst_len,
                            .alignment = dst_offset % 32,
                            .offset = offset,
                            .seed = seed,
                        };
                        try cases.check_gather_variants(
                            &dst,
                            &parts,
                            payload[0..expected_count],
                            dst_len,
                            dst_offset,
                            ctx,
                        );
                    }
                    for (part_buffers[0..], 0..) |*buffer, part_index| {
                        const ctx = cases.Case{
                            .length = part_sources[part_index].len,
                            .alignment = (offset + part_index * 5) % 32,
                            .offset = offset,
                            .seed = seed,
                        };
                        try cases.expect_guards("gather/source", buffer, guard_fill, ctx);
                    }
                }
            }
        }
    }
}

test "Stream SIMD: scatter matches scalar without touching guards" {
    var src = cases.GuardedBuffer{};
    var part_buffers: [3]cases.GuardedBuffer = .{ .{}, .{}, .{} };
    var payload: [cases.max_length]u8 = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (cases.lengths) |length| {
            random.bytes(payload[0..length]);
            const quarter = length / 4;
            const layouts = [_][3]usize{
                .{ length / 3, length / 3, length - 2 * (length / 3) },
                .{ quarter, quarter, quarter },
                .{
                    @min(length / 3 + 5, cases.max_length),
                    @min(length / 3 + 5, cases.max_length),
                    @min(length - 2 * (length / 3) + 5, cases.max_length),
                },
            };
            for (0..cases.max_offset + 1) |offset| {
                for ([_]u8{ cases.sentinel, 0x00 }) |src_guard_fill| {
                    for (layouts) |caps| {
                        const ctx = cases.Case{
                            .length = length,
                            .alignment = offset % 32,
                            .offset = offset,
                            .seed = seed,
                        };
                        try cases.check_scatter_variants(
                            &src,
                            payload[0..length],
                            offset,
                            src_guard_fill,
                            &part_buffers,
                            &caps,
                            ctx,
                        );
                    }
                }
            }
        }
    }
}

test "UDP SIMD: endpoint_equal matches scalar across field and random cases" {
    const samples = [_][2]Endpoint{
        .{ Endpoint.loopback(80), Endpoint.loopback(80) },
        .{ Endpoint.loopback(80), Endpoint.loopback(81) },
        .{ Endpoint.loopback(80), Endpoint{ .port = 80, .addr = 0x0a00_0001 } },
        .{ Endpoint.any(0), Endpoint.any(0) },
        .{ Endpoint.any(0), Endpoint.any(1) },
    };
    for (samples, 0..) |pair, index| {
        const ctx = cases.Case{ .length = index, .alignment = 0, .offset = index, .seed = 0 };
        try cases.expect_endpoint_equal(pair[0], pair[1], ctx);
    }
    var prng = std.Random.DefaultPrng.init(cases.seeds[0]);
    const random = prng.random();
    for (0..512) |index| {
        const a: Endpoint = .{ .port = random.int(u16), .addr = random.int(u32) };
        const b: Endpoint = if (random.uintLessThan(u8, 3) == 0)
            a
        else if (random.uintLessThan(u8, 2) == 0)
            .{ .port = random.int(u16), .addr = a.addr }
        else
            .{ .port = a.port, .addr = random.int(u32) };
        const ctx = cases.Case{ .length = index, .alignment = 0, .offset = 0, .seed = cases.seeds[0] };
        try cases.expect_endpoint_equal(a, b, ctx);
    }
}

test "UDP SIMD: endpoint_match returns first match across lengths and positions" {
    const target: Endpoint = .{ .port = 0xbeef, .addr = 0x1234_5678 };
    var base: [17]Endpoint = undefined;
    var endpoints: [17]Endpoint = undefined;
    for (cases.seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..base.len + 1) |length| {
            for (base[0..length]) |*endpoint| {
                endpoint.* = .{ .port = random.int(u16), .addr = random.int(u32) };
                if (endpoint.port == target.port and endpoint.addr == target.addr) endpoint.port ^= 1;
            }
            const alignment = @intFromPtr(&base) % 32;
            const empty_ctx = cases.Case{ .length = length, .alignment = alignment, .offset = 0, .seed = seed };
            try cases.expect_endpoint_match(base[0..length], target, null, empty_ctx);
            for (0..length) |position| {
                const ctx = cases.Case{ .length = length, .alignment = alignment, .offset = position, .seed = seed };
                endpoints = base;
                endpoints[position] = target;
                try cases.expect_endpoint_match(endpoints[0..length], target, position, ctx);
                if (length >= 2) {
                    const other = (position + 1) % length;
                    endpoints[other] = target;
                    const first_match = @min(position, other);
                    try cases.expect_endpoint_match(endpoints[0..length], target, first_match, ctx);
                }
            }
        }
    }
}

test "UDP SIMD: endpoint_match_batch reports first matches and no_match" {
    const endpoints = [_]Endpoint{
        .{ .port = 1, .addr = 10 },
        .{ .port = 2, .addr = 20 },
        .{ .port = 1, .addr = 10 },
        .{ .port = 3, .addr = 30 },
        .{ .port = 2, .addr = 21 },
        .{ .port = 4, .addr = 40 },
    };
    const targets = [_]Endpoint{
        .{ .port = 4, .addr = 40 },
        .{ .port = 1, .addr = 10 },
        .{ .port = 2, .addr = 21 },
        .{ .port = 9, .addr = 90 },
        .{ .port = 3, .addr = 30 },
        .{ .port = 2, .addr = 20 },
        .{ .port = 4, .addr = 41 },
        .{ .port = 1, .addr = 11 },
    };
    const expected = [_]u32{ 5, 0, 4, udp_simd.no_match, 3, 1, udp_simd.no_match, udp_simd.no_match };
    const sentinel: u32 = 0xdead_beef;
    var out_scalar: [targets.len + 3]u32 = @splat(sentinel);
    var out_vector: [targets.len + 3]u32 = @splat(sentinel);
    var out_default: [targets.len + 3]u32 = @splat(sentinel);
    try cases.check_batch_variants(
        &endpoints,
        &targets,
        out_scalar[0..],
        out_vector[0..],
        out_default[0..],
        expected[0..],
        5,
        sentinel,
        0,
    );

    var empty_scalar: [2]u32 = @splat(sentinel);
    var empty_vector: [2]u32 = @splat(sentinel);
    var empty_default: [2]u32 = @splat(sentinel);
    try cases.check_batch_variants(
        &endpoints,
        &.{},
        empty_scalar[0..],
        empty_vector[0..],
        empty_default[0..],
        &.{},
        0,
        sentinel,
        cases.seeds[0],
    );
    const missing = [_]Endpoint{.{ .port = 7, .addr = 70 }};
    const expected_missing = [_]u32{udp_simd.no_match};
    var missing_scalar: [2]u32 = @splat(sentinel);
    var missing_vector: [2]u32 = @splat(sentinel);
    var missing_default: [2]u32 = @splat(sentinel);
    try cases.check_batch_variants(
        &.{},
        &missing,
        missing_scalar[0..],
        missing_vector[0..],
        missing_default[0..],
        expected_missing[0..],
        0,
        sentinel,
        cases.seeds[1],
    );
}

test "UDP SIMD: address16_equal detects every single-bit difference" {
    const base = [16]u8{
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
        0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
    };
    var same = base;
    const equal_ctx = cases.Case{ .length = 16, .alignment = 0, .offset = 0, .seed = 0 };
    try cases.expect_address16_equal(&base, &same, true, equal_ctx);
    for (0..16) |byte_index| {
        for (0..8) |bit_index| {
            var flipped = base;
            flipped[byte_index] ^= @as(u8, 1) << @as(u3, @intCast(bit_index));
            const ctx = cases.Case{ .length = 16, .alignment = 0, .offset = byte_index * 8 + bit_index, .seed = 0 };
            try cases.expect_address16_equal(&base, &flipped, false, ctx);
        }
    }
    var first = cases.GuardedBuffer{};
    var second = cases.GuardedBuffer{};
    for (0..cases.max_offset + 1) |offset| {
        const second_offset = (offset + 7) % (cases.max_offset + 1);
        first.prepare(16, offset, cases.sentinel, 0);
        second.prepare(16, second_offset, cases.sentinel, 0);
        @memcpy(first.slice(), &base);
        @memcpy(second.slice(), &base);
        const a: *const [16]u8 = @ptrCast(first.slice().ptr);
        const b: *const [16]u8 = @ptrCast(second.slice().ptr);
        const ctx = cases.Case{ .length = 16, .alignment = offset % 32, .offset = offset, .seed = 0 };
        try cases.expect_address16_equal(a, b, true, ctx);
        second.slice()[15] ^= 0x80;
        try cases.expect_address16_equal(a, b, false, ctx);
        try cases.expect_guards("address16_equal/guards", &first, cases.sentinel, ctx);
        try cases.expect_guards("address16_equal/guards", &second, cases.sentinel, ctx);
    }
}

test "UDP SIMD: dns_address_equal compares IPv4 and IPv6 metadata and bytes" {
    const ipv4 = DnsAddress.ipv4(.{ 192, 168, 1, 10 }, 443);
    const ipv6 = DnsAddress.ipv6(
        .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        53,
        0x1234,
        7,
    );
    const ctx = cases.Case{ .length = 16, .alignment = 0, .offset = 0, .seed = 0 };
    try cases.expect_dns_equal(ipv4, ipv4, true, ctx);
    try cases.expect_dns_equal(ipv6, ipv6, true, ctx);
    try cases.expect_dns_equal(ipv4, ipv6, false, ctx);

    var variant = ipv6;
    variant.family = .ipv4;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.socket_type = .dgram;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.protocol = .udp;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.port = 54;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.flowinfo = 0x1235;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.scope_id = 8;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv6;
    variant.addr[15] ^= 0x02;
    try cases.expect_dns_equal(ipv6, variant, false, ctx);
    variant = ipv4;
    variant.addr[0] = 0;
    try cases.expect_dns_equal(ipv4, variant, false, ctx);
    variant = ipv4;
    variant.socket_type = .stream;
    variant.protocol = .tcp;
    variant.flowinfo = 1;
    variant.scope_id = 2;
    try cases.expect_dns_equal(ipv4, variant, false, ctx);
}
