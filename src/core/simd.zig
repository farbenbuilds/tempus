//! Shared comptime ISA selection and portable vector lane helpers.
//!
//! ISA selection happens only at comptime from the target architecture and
//! feature set. Every vector kernel keeps a scalar oracle and handles aligned
//! vector bodies with scalar heads and tails so no byte outside the caller
//! slice is read or written.

const std = @import("std");
const builtin = @import("builtin");

/// Comptime-selected portable vector ISA family.
pub const Isa = enum(u8) {
    scalar = 0,
    x86_sse2 = 1,
    x86_avx2 = 2,
    aarch64_neon = 3,
    arm_neon = 4,
    riscv_vector = 5,
};

fn detect_isa() Isa {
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

/// ISA selected at comptime for the current target.
pub const active_isa: Isa = detect_isa();

/// Preferred vector width in bytes for `active_isa`, or 0 for scalar.
pub const active_width: usize = switch (active_isa) {
    .x86_avx2 => 32,
    .x86_sse2, .aarch64_neon, .arm_neon, .riscv_vector => 16,
    .scalar => 0,
};

/// True when the comptime target selects a vector ISA path.
pub const vector_enabled: bool = active_isa != .scalar;

/// Accepts only the portable 16-byte and 32-byte vector widths.
pub fn width_supported(comptime width: usize) bool {
    return width == 16 or width == 32;
}

/// Checks pointer alignment for a power-of-two alignment in bytes.
pub fn is_aligned(comptime alignment: usize, ptr: [*]const u8) bool {
    comptime {
        if (alignment == 0 or (alignment & (alignment - 1)) != 0) {
            @compileError("alignment must be a nonzero power of two");
        }
    }
    return @intFromPtr(ptr) % alignment == 0;
}

/// Loads `width` bytes without alignment assumptions.
pub fn load_unaligned(comptime width: usize, ptr: [*]const u8) @Vector(width, u8) {
    comptime {
        std.debug.assert(width_supported(width));
    }
    return @as(*align(1) const [width]u8, @ptrCast(ptr)).*;
}

/// Loads `width` bytes from a pointer aligned to `width`.
pub fn load_aligned(comptime width: usize, ptr: [*]const u8) @Vector(width, u8) {
    comptime {
        std.debug.assert(width_supported(width));
    }
    std.debug.assert(is_aligned(width, ptr));
    return @as(*align(width) const [width]u8, @ptrCast(@alignCast(ptr))).*;
}

/// Stores `width` bytes without alignment assumptions.
pub fn store_unaligned(comptime width: usize, dst: [*]u8, value: @Vector(width, u8)) void {
    comptime {
        std.debug.assert(width_supported(width));
    }
    @as(*align(1) [width]u8, @ptrCast(dst)).* = value;
}

/// Stores `width` bytes to a pointer aligned to `width`.
pub fn store_aligned(comptime width: usize, dst: [*]u8, value: @Vector(width, u8)) void {
    comptime {
        std.debug.assert(width_supported(width));
    }
    std.debug.assert(is_aligned(width, dst));
    @as(*align(width) [width]u8, @ptrCast(@alignCast(dst))).* = value;
}

/// Packs lane predicate bits into an unsigned width-bit mask.
pub fn mask_bits(comptime width: usize, cond: @Vector(width, bool)) @Int(.unsigned, width) {
    comptime {
        std.debug.assert(width_supported(width));
    }
    return @bitCast(cond);
}

/// Index of the lowest set bit; the caller guarantees at least one bit is set.
pub fn first_set_bit(comptime width: usize, bits: @Int(.unsigned, width)) usize {
    comptime {
        std.debug.assert(width_supported(width));
    }
    std.debug.assert(bits != 0);
    return @ctz(bits);
}

comptime {
    std.debug.assert(@sizeOf(Isa) == 1);
    std.debug.assert(@backingInt(Isa.scalar) == 0);
    std.debug.assert(@backingInt(Isa.x86_sse2) == 1);
    std.debug.assert(@backingInt(Isa.x86_avx2) == 2);
    std.debug.assert(@backingInt(Isa.aarch64_neon) == 3);
    std.debug.assert(@backingInt(Isa.arm_neon) == 4);
    std.debug.assert(@backingInt(Isa.riscv_vector) == 5);
    std.debug.assert(active_width == 0 or active_width == 16 or active_width == 32);
    std.debug.assert(active_isa == .scalar or width_supported(active_width));
    std.debug.assert(vector_enabled == (active_isa != .scalar));
    std.debug.assert(vector_enabled == (active_width != 0));
}
