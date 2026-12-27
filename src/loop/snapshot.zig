//! Bounded fair snapshots over the loop's contiguous handle table.
//!
//! Each category keeps a rotation cursor in loop-owned state. A phase snapshots
//! at most its budget from the cursor onward, tagging every entry with the
//! handle's slot generation so a stopped, closed, or reused slot is rejected
//! before its callback runs.

const std = @import("std");
const handle = @import("../core/handle.zig");
const async_mod = @import("async.zig");

pub const Entry = struct {
    handle: *handle.Handle,
    slot: handle.SlotId,
};

pub fn take_handles(
    comptime Loop: type,
    loop: *Loop,
    kind: handle.HandleKind,
    out: []Entry,
    cursor: *u32,
    budget: u32,
    require_async_pending: bool,
) u32 {
    const capacity = loop.handle_hot.len;
    if (capacity == 0) return 0;
    std.debug.assert(capacity == loop.handle_ptrs.len);
    std.debug.assert(budget > 0 and out.len >= budget);
    const capacity_u32: u32 = @intCast(capacity);
    var start = cursor.* % capacity_u32;
    var count: u32 = 0;
    var scanned: u32 = 0;
    while (scanned < capacity_u32 and count < budget) : (scanned += 1) {
        const hot = loop.handle_hot[start];
        const registered = hot.is_registered();
        const active = registered and hot.get_state() == .active;
        const kinds_match = active and hot.get_kind() == kind;
        const pointer = loop.handle_ptrs[start];
        var eligible = kinds_match and pointer != null;
        if (eligible and require_async_pending) {
            const async_handle: *async_mod.Async = @fieldParentPtr("handle", pointer.?);
            eligible = async_handle.state() == .active and async_handle.is_pending();
        }
        if (eligible) {
            out[count] = .{ .handle = pointer.?, .slot = hot.slot_id() };
            count += 1;
        }
        start += 1;
        if (start >= capacity_u32) start = 0;
    }
    cursor.* = start;
    return count;
}

/// Rechecks a snapshot entry against its generation and current loop state.
pub fn resolve_active(
    comptime Loop: type,
    loop: *Loop,
    entry: Entry,
    kind: handle.HandleKind,
) ?*handle.Handle {
    if (!entry.slot.is_valid()) return null;
    if (!entry.handle.slot.eql(entry.slot)) return null;
    // Stale snapshot after close or slot reuse is skipped.
    const hot = loop.validated_hot(entry.handle) catch return null;
    if (!hot.slot_id().eql(entry.slot)) return null;
    if (hot.get_state() != .active or hot.get_kind() != kind) return null;
    return entry.handle;
}
