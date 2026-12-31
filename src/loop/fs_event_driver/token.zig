//! Loop observer token encoding shared by fs_event registration and routing.
//!
//! Generation-tagged tokens keep stale watcher readiness isolated after stop
//! and restart while sharing the observer namespace with poll descriptors.
//! fs_event owns index bit 31, process owns bit 30, and signal watchers reserve
//! bit 29; decoders reject other marker bits so categories stay disjoint.

const std = @import("std");
const contract = @import("../../platform/contract.zig");

const token_flag: u64 = contract.TokenNamespace.observer_flag;
const token_generation_max: u32 = contract.TokenNamespace.generation_max;
const index_marker: u32 = 1 << 31;
const process_marker: u32 = 1 << 30;
const signal_marker: u32 = 1 << 29;
const other_markers: u32 = process_marker | signal_marker;
const index_max: u32 = (1 << 29) - 1;

pub fn encode(index: u32, generation: u32) u64 {
    std.debug.assert(index <= index_max);
    return contract.TokenNamespace.encode(token_flag, index | index_marker, generation);
}

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn decode(raw: u64) ?TokenInfo {
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    if ((decoded.index & index_marker) == 0) return null;
    if ((decoded.index & other_markers) != 0) return null;
    return .{ .index = decoded.index & index_max, .generation = decoded.generation };
}

pub fn next_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}
