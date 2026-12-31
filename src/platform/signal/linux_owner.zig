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
var claimed = std.atomic.Value(u64).init(0);

fn bit_for(kind: types.Kind) ?u6 {
    const sig = fallback.validate_kind(kind) catch return null;
    const number = @backingInt(sig);
    if (number == 0 or number >= 64) return null;
    return @intCast(number);
}

pub fn claim(kind: types.Kind) errors.Error!void {
    const bit = bit_for(kind) orelse return error.NotSupported;
    const mask = @as(u64, 1) << bit;
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const snapshot = claimed.load(.acquire);
        if ((snapshot & mask) != 0) return error.AlreadyExists;
        if (claimed.cmpxchgWeak(snapshot, snapshot | mask, .acq_rel, .acquire) == null) return;
    }
    return error.Busy;
}

pub fn release(kind: types.Kind) void {
    const sig = fallback.validate_kind(kind) catch return;
    const number = @backingInt(sig);
    if (number == 0 or number >= 64) return;
    _ = claimed.fetchAnd(~(@as(u64, 1) << @intCast(number)), .acq_rel);
}
