//! Loop observer token encoding for process exit readiness.
//!
//! fs_event owns observer index bit 31, process owns bit 30, and signal
//! watchers reserve bit 29. Decoders enforce mutually exclusive marker bits so
//! a token from another observer category can never route to a process handle.

const std = @import("std");
const contract = @import("../../platform/contract.zig");

const token_flag: u64 = contract.TokenNamespace.observer_flag;
const token_generation_max: u32 = contract.TokenNamespace.generation_max;
const index_marker: u32 = 1 << 30;
const fs_event_marker: u32 = 1 << 31;
const signal_marker: u32 = 1 << 29;
const other_markers: u32 = fs_event_marker | signal_marker;
pub const index_max: u32 = (1 << 29) - 1;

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

comptime {
    std.debug.assert((index_marker & fs_event_marker) == 0);
    std.debug.assert((index_marker & signal_marker) == 0);
    std.debug.assert((fs_event_marker & signal_marker) == 0);
}
