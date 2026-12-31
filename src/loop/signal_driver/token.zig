//! Loop observer token encoding shared by signal registration and routing.
//!
//! Signal watchers use observer namespace index bit 29; process watchers reserve
//! bit 30 and fs_event owns bit 31. Decoders require their own marker and reject
//! every other observer marker so stale or cross-category tokens never route.

const std = @import("std");
const contract = @import("../../platform/contract.zig");

const token_flag: u64 = contract.TokenNamespace.observer_flag;
const token_generation_max: u32 = contract.TokenNamespace.generation_max;
const signal_marker: u32 = 1 << 29;
const process_marker: u32 = 1 << 30;
const fs_event_marker: u32 = 1 << 31;
const marker_mask: u32 = signal_marker | process_marker | fs_event_marker;
pub const max_index: u32 = signal_marker - 1;

pub fn encode(index: u32, generation: u32) u64 {
    std.debug.assert(index <= max_index);
    std.debug.assert((index & marker_mask) == 0);
    return contract.TokenNamespace.encode(token_flag, index | signal_marker, generation);
}

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn decode(raw: u64) ?TokenInfo {
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    if ((decoded.index & marker_mask) != signal_marker) return null;
    const index = decoded.index & ~marker_mask;
    if (index > max_index) return null;
    return .{ .index = index, .generation = decoded.generation };
}

pub fn next_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}
