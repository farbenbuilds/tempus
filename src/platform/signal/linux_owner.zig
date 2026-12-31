//! Process-wide Linux signal ownership covering native and executor plans.
//!
//! Native signalfd and bounded executor sigtimedwait watchers cannot safely
//! share one signal: both would race to consume the same pending delivery.
//! A single bounded lock-free bitmask rejects any second watcher before
//! acceptance regardless of loop, thread, or plan.

const std = @import("std");
const errors = @import("../../core/error.zig");
const fallback = @import("fallback.zig");
const types = @import("types.zig");

const linux = std.os.linux;
var claimed_lanes = [2]std.atomic.Value(u32){
    std.atomic.Value(u32).init(0),
    std.atomic.Value(u32).init(0),
};

const Lane = struct {
    index: usize,
    mask: u32,
};

fn lane_for(bit: u6) Lane {
    const lane_index: usize = @intCast(bit >> 5);
    const lane_bit: u5 = @intCast(bit & 31);
    return .{ .index = lane_index, .mask = @as(u32, 1) << lane_bit };
}

fn bit_for(kind: types.Kind) ?u6 {
    const sig = fallback.validate_kind(kind) catch return null;
    const number = @backingInt(sig);
    if (number == 0 or number >= 64) return null;
    return @intCast(number);
}

pub fn claim_bit(bit: u6) errors.Error!void {
    const lane = lane_for(bit);
    const claimed = &claimed_lanes[lane.index];
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const snapshot = claimed.load(.acquire);
        if ((snapshot & lane.mask) != 0) return error.AlreadyExists;
        if (claimed.cmpxchgWeak(snapshot, snapshot | lane.mask, .acq_rel, .acquire) == null) return;
    }
    return error.Busy;
}

pub fn release_bit(bit: u6) void {
    const lane = lane_for(bit);
    _ = claimed_lanes[lane.index].fetchAnd(~lane.mask, .acq_rel);
}

pub fn claim(kind: types.Kind) errors.Error!void {
    const bit = bit_for(kind) orelse return error.NotSupported;
    return claim_bit(bit);
}

pub fn release(kind: types.Kind) void {
    const sig = fallback.validate_kind(kind) catch return;
    const number = @backingInt(sig);
    if (number == 0 or number >= 64) return;
    release_bit(@intCast(number));
}
