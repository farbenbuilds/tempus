//! Loop observer token encoding shared by fs_event registration and routing.
//!
//! Generation-tagged tokens keep stale watcher readiness isolated after stop
//! and restart while sharing the observer namespace with poll descriptors.

const std = @import("std");
const contract = @import("../../platform/contract.zig");

const token_flag: u64 = contract.TokenNamespace.observer_flag;
const token_generation_max: u32 = contract.TokenNamespace.generation_max;
const index_marker: u32 = 1 << 31;
const other_observer_markers: u32 = (1 << 30) | (1 << 29);

pub fn encode(index: u32, generation: u32) u64 {
    std.debug.assert(index & index_marker == 0);
    return contract.TokenNamespace.encode(token_flag, index | index_marker, generation);
}

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn decode(raw: u64) ?TokenInfo {
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    if ((decoded.index & index_marker) == 0) return null;
    if ((decoded.index & other_observer_markers) != 0) return null;
    return .{ .index = decoded.index & ~index_marker, .generation = decoded.generation };
}

pub fn next_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}
