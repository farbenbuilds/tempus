const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

fn expected_isa() tempus.simd.Isa {
    return switch (builtin.cpu.arch) {
        .x86_64 => if (std.Target.x86.featureSetHas(builtin.cpu.features, .avx2))
            .x86_avx2
        else if (std.Target.x86.featureSetHas(builtin.cpu.features, .sse2))
            .x86_sse2
        else
            .scalar,
        .aarch64, .aarch64_be => if (std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon))
            .aarch64_neon
        else
            .scalar,
        .arm, .armeb => if (std.Target.arm.featureSetHas(builtin.cpu.features, .neon))
            .arm_neon
        else
            .scalar,
        .riscv64 => if (std.Target.riscv.featureSetHas(builtin.cpu.features, .v))
            .riscv_vector
        else
            .scalar,
        else => .scalar,
    };
}

test "SIMD surface: root and stream exports expose M13 modules" {
    try std.testing.expect(@hasDecl(tempus, "simd"));
    try std.testing.expect(@hasDecl(tempus, "stream_simd"));
    try std.testing.expect(@hasDecl(tempus, "udp_simd"));
    try std.testing.expect(@hasDecl(tempus.stream, "simd"));
    try std.testing.expect(@hasDecl(tempus.udp, "simd"));
    try std.testing.expect(tempus.stream_simd == tempus.stream.simd);
    try std.testing.expect(tempus.udp_simd == tempus.udp.simd);
    try std.testing.expect(@hasDecl(tempus.simd, "Isa"));
    try std.testing.expect(@hasDecl(tempus.simd, "active_isa"));
    try std.testing.expect(@hasDecl(tempus.simd, "active_width"));
    try std.testing.expect(@hasDecl(tempus.simd, "vector_enabled"));
    try std.testing.expect(@hasDecl(tempus.simd, "width_supported"));
    try std.testing.expect(@hasDecl(tempus.simd, "is_aligned"));
    try std.testing.expect(@hasDecl(tempus.simd, "load_unaligned"));
    try std.testing.expect(@hasDecl(tempus.simd, "load_aligned"));
    try std.testing.expect(@hasDecl(tempus.simd, "store_unaligned"));
    try std.testing.expect(@hasDecl(tempus.simd, "store_aligned"));
    try std.testing.expect(@hasDecl(tempus.simd, "mask_bits"));
    try std.testing.expect(@hasDecl(tempus.simd, "first_set_bit"));
}

test "SIMD surface: stream SIMD module exports required kernels" {
    const module = tempus.stream_simd;
    const declarations = [_][]const u8{
        "ByteRange",
        "HeaderRules",
        "find_byte_scalar",
        "find_byte_vector",
        "find_byte",
        "find_delimiter_scalar",
        "find_delimiter_vector",
        "find_delimiter",
        "find_crlf_scalar",
        "find_crlf_vector",
        "find_crlf",
        "validate_byte_range_scalar",
        "validate_byte_range_vector",
        "validate_byte_range",
        "validate_header_scalar",
        "validate_header_vector",
        "validate_header",
        "validate_length",
        "checksum32_scalar",
        "checksum32_vector",
        "checksum32",
        "validate_checksum_scalar",
        "validate_checksum",
        "copy_scalar",
        "copy_vector",
        "copy",
        "gather_scalar",
        "gather_vector",
        "gather",
        "scatter_scalar",
        "scatter_vector",
        "scatter",
    };
    inline for (declarations) |name| {
        try std.testing.expect(@hasDecl(module, name));
    }
    const defaults = module.HeaderRules{};
    try std.testing.expectEqual(@as(u8, 0x20), defaults.min);
    try std.testing.expectEqual(@as(u8, 0x7e), defaults.max);
    try std.testing.expect(defaults.reject_crlf);
    const range: module.ByteRange = .{ .min = 1, .max = 2 };
    try std.testing.expectEqual(@as(u8, 1), range.min);
    try std.testing.expectEqual(@as(u8, 2), range.max);
}

test "SIMD surface: UDP SIMD module exports required kernels" {
    const module = tempus.udp_simd;
    const declarations = [_][]const u8{
        "no_match",
        "endpoint_equal_scalar",
        "endpoint_equal_vector",
        "endpoint_equal",
        "endpoint_match_scalar",
        "endpoint_match_vector",
        "endpoint_match",
        "endpoint_match_batch_scalar",
        "endpoint_match_batch_vector",
        "endpoint_match_batch",
        "address16_equal_scalar",
        "address16_equal_vector",
        "address16_equal",
        "dns_address_equal_scalar",
        "dns_address_equal",
    };
    inline for (declarations) |name| {
        try std.testing.expect(@hasDecl(module, name));
    }
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), module.no_match);
}

test "SIMD surface: comptime ISA selection and width invariants hold" {
    const simd = tempus.simd;
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(simd.Isa));
    try std.testing.expectEqual(@as(u8, 0), @backingInt(simd.Isa.scalar));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(simd.Isa.x86_sse2));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(simd.Isa.x86_avx2));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(simd.Isa.aarch64_neon));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(simd.Isa.arm_neon));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(simd.Isa.riscv_vector));
    try std.testing.expectEqual(expected_isa(), simd.active_isa);
    const expected_width: usize = switch (expected_isa()) {
        .x86_avx2 => 32,
        .x86_sse2, .aarch64_neon, .arm_neon, .riscv_vector => 16,
        .scalar => 0,
    };
    try std.testing.expectEqual(expected_width, simd.active_width);
    try std.testing.expectEqual(expected_isa() != .scalar, simd.vector_enabled);
    try std.testing.expectEqual(simd.active_isa != .scalar, simd.vector_enabled);
    try std.testing.expectEqual(simd.active_width != 0, simd.vector_enabled);
    if (simd.vector_enabled) {
        try std.testing.expect(simd.active_width == 16 or simd.active_width == 32);
        try std.testing.expect(simd.width_supported(simd.active_width));
    } else {
        try std.testing.expectEqual(@as(usize, 0), simd.active_width);
    }
    try std.testing.expect(simd.width_supported(16));
    try std.testing.expect(simd.width_supported(32));
    try std.testing.expect(!simd.width_supported(0));
    try std.testing.expect(!simd.width_supported(8));
    try std.testing.expect(!simd.width_supported(64));
}

test "SIMD surface: lane helpers load store align mask and find bits" {
    const simd = tempus.simd;
    var storage: [96]u8 align(32) = @splat(0);
    try std.testing.expect(simd.is_aligned(1, &storage));
    try std.testing.expect(simd.is_aligned(16, &storage));
    try std.testing.expect(simd.is_aligned(32, &storage));
    try std.testing.expect(!simd.is_aligned(16, storage[1..].ptr));
    try std.testing.expect(!simd.is_aligned(32, storage[16..].ptr));
    try std.testing.expect(simd.is_aligned(16, storage[16..].ptr));

    const pattern = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const loaded = simd.load_unaligned(16, &pattern);
    simd.store_unaligned(16, storage[1..].ptr, loaded);
    try std.testing.expectEqualSlices(u8, &pattern, storage[1..17]);

    const repeated: @Vector(32, u8) = @splat(0x3c);
    simd.store_aligned(32, &storage, repeated);
    const loaded_aligned = simd.load_aligned(32, &storage);
    try std.testing.expect(@reduce(.And, loaded_aligned == repeated));
    const zeroes: @Vector(16, u8) = @splat(0);
    simd.store_aligned(16, &storage, zeroes);
    try std.testing.expect(@reduce(.And, simd.load_aligned(16, &storage) == zeroes));

    simd.store_unaligned(32, storage[3..].ptr, repeated);
    try std.testing.expect(@reduce(.And, simd.load_unaligned(32, storage[3..].ptr) == repeated));

    const zeros16: @Vector(16, u8) = @splat(0);
    const ones16: @Vector(16, u8) = @splat(1);
    try std.testing.expectEqual(@as(u16, 0), simd.mask_bits(16, zeros16 == ones16));
    const all_equal = zeros16 == @as(@Vector(16, u8), @splat(0));
    try std.testing.expectEqual(@as(u16, 0xffff), simd.mask_bits(16, all_equal));
    const zeros32: @Vector(32, u8) = @splat(0);
    const ones32: @Vector(32, u8) = @splat(1);
    try std.testing.expectEqual(@as(u32, 0), simd.mask_bits(32, zeros32 == ones32));
    const all_equal32 = zeros32 == @as(@Vector(32, u8), @splat(0));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), simd.mask_bits(32, all_equal32));
    try std.testing.expectEqual(@as(usize, 0), simd.first_set_bit(16, 0x0001));
    try std.testing.expectEqual(@as(usize, 15), simd.first_set_bit(16, 0x8000));
    try std.testing.expectEqual(@as(usize, 31), simd.first_set_bit(32, 0x8000_0000));
}
