//! Intrusive registered-handle walk list helpers.

const std = @import("std");
const handle = @import("../core/handle.zig");
const snapshot = @import("snapshot.zig");

/// Links a newly registered handle at the head of the loop walk list.
pub fn link(walk_head: *?*handle.Handle, h: *handle.Handle) void {
    h.walk_prev = null;
    h.walk_next = walk_head.*;
    if (walk_head.*) |head| head.walk_prev = h;
    walk_head.* = h;
    std.debug.assert(walk_head.* == h);
}

/// Snapshot-safe iterator over registered handles in the intrusive walk list.
pub const Walk = struct {
    current: ?*handle.Handle = null,

    /// Yields the current handle and advances before the caller may close it.
    pub fn next(self: *Walk) ?*handle.Handle {
        const current = self.current orelse return null;
        // Capture the successor before yielding so the caller may close it.
        self.current = current.walk_next;
        return current;
    }
};

/// Unlinks a closing handle before its close callback may free it.
pub fn unlink(walk_head: *?*handle.Handle, h: *handle.Handle) void {
    if (h.walk_prev) |prev| {
        prev.walk_next = h.walk_next;
    } else {
        std.debug.assert(walk_head.* == h);
        walk_head.* = h.walk_next;
    }
    if (h.walk_next) |next| next.walk_prev = h.walk_prev;
    h.walk_prev = null;
    h.walk_next = null;
}

fn apply_alive_delta(comptime Loop: type, loop: *Loop, delta: i8) void {
    if (delta > 0) loop.alive_handles += @intCast(delta);
    if (delta < 0) {
        const amount: u32 = @intCast(-@as(i16, delta));
        std.debug.assert(loop.alive_handles >= amount);
        loop.alive_handles -= amount;
    }
    std.debug.assert(loop.alive_handles <= loop.config.handle_capacity_max);
}

fn adjust_kind_count(
    counts: *[handle.kind_count]u32,
    kind: handle.HandleKind,
    delta: i8,
) void {
    const index: usize = @intCast(@backingInt(kind));
    std.debug.assert(index < handle.kind_count);
    if (delta > 0) {
        const amount: u32 = @intCast(delta);
        std.debug.assert(counts[index] <= std.math.maxInt(u32) - amount);
        counts[index] += amount;
        return;
    }
    if (delta < 0) {
        const amount: u32 = @intCast(-@as(i16, delta));
        std.debug.assert(counts[index] >= amount);
        counts[index] -= amount;
    }
}

fn apply_kind_counts(
    comptime Loop: type,
    loop: *Loop,
    previous: handle.HotRecord,
    next: handle.HotRecord,
    slot_index: usize,
) void {
    const previous_active = previous.get_state() == .active;
    const next_active = next.get_state() == .active;
    if (previous_active and (!next_active or previous.get_kind() != next.get_kind())) {
        adjust_kind_count(&loop.active_kind_counts, previous.get_kind(), -1);
        snapshot.set_active_kind(Loop, loop, previous.get_kind(), slot_index, false);
    }
    if (next_active and (!previous_active or previous.get_kind() != next.get_kind())) {
        adjust_kind_count(&loop.active_kind_counts, next.get_kind(), 1);
        snapshot.set_active_kind(Loop, loop, next.get_kind(), slot_index, true);
    }
    const previous_closing = previous.get_state() == .closing;
    const next_closing = next.get_state() == .closing;
    if (previous_closing and (!next_closing or previous.get_kind() != next.get_kind())) {
        adjust_kind_count(&loop.closing_kind_counts, previous.get_kind(), -1);
        snapshot.set_closing_kind(Loop, loop, previous.get_kind(), slot_index, false);
    }
    if (next_closing and (!previous_closing or previous.get_kind() != next.get_kind())) {
        adjust_kind_count(&loop.closing_kind_counts, next.get_kind(), 1);
        snapshot.set_closing_kind(Loop, loop, next.get_kind(), slot_index, true);
    }
}

pub fn apply_transition(
    comptime Loop: type,
    loop: *Loop,
    h: *handle.Handle,
    tr: handle.Transition,
) void {
    std.debug.assert(h.slot.is_valid());
    const index: usize = @intCast(h.slot.index);
    std.debug.assert(index < loop.handle_hot.len);
    if (tr.effects.has(.release_descriptor)) {
        std.debug.assert(tr.effects.has(.enqueue_close));
    }
    const previous = loop.handle_hot[index];
    loop.handle_hot[index] = tr.hot;
    apply_kind_counts(Loop, loop, previous, tr.hot, index);
    apply_alive_delta(Loop, loop, tr.alive_delta);
    if (tr.effects.has(.enqueue_close)) loop.close.enqueue(h, loop.config.handle_capacity_max);
}
