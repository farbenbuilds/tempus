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

fn set_kind_bit(
    bits: []u64,
    capacity: usize,
    kind: handle.HandleKind,
    slot_index: usize,
    active: bool,
) void {
    const words = (capacity + 63) / 64;
    const base = @as(usize, @intCast(@backingInt(kind))) * words;
    std.debug.assert(bits.len == @as(usize, handle.kind_count) * words);
    std.debug.assert(slot_index < capacity);
    const word = &bits[base + (slot_index >> 6)];
    const mask: u64 = @as(u64, 1) << @intCast(slot_index & 63);
    if (active) {
        std.debug.assert((word.* & mask) == 0);
        word.* |= mask;
    } else {
        std.debug.assert((word.* & mask) != 0);
        word.* &= ~mask;
    }
}

pub fn set_active_kind(
    comptime Loop: type,
    loop: *Loop,
    kind: handle.HandleKind,
    slot_index: usize,
    active: bool,
) void {
    set_kind_bit(loop.active_bits, loop.handle_hot.len, kind, slot_index, active);
}

pub fn set_closing_kind(
    comptime Loop: type,
    loop: *Loop,
    kind: handle.HandleKind,
    slot_index: usize,
    closing: bool,
) void {
    set_kind_bit(loop.closing_bits, loop.handle_hot.len, kind, slot_index, closing);
}

fn next_kind_in_range(
    bits: []const u64,
    capacity: usize,
    kind: handle.HandleKind,
    start_index: usize,
    end_index: usize,
) ?usize {
    if (start_index >= end_index) return null;
    std.debug.assert(end_index <= capacity);
    const words = (capacity + 63) / 64;
    const base = @as(usize, @intCast(@backingInt(kind))) * words;
    std.debug.assert(bits.len == @as(usize, handle.kind_count) * words);
    const first_word = start_index >> 6;
    const last_word = (end_index - 1) >> 6;
    var word_index = first_word;
    while (word_index <= last_word) : (word_index += 1) {
        var word_bits = bits[base + word_index];
        if (word_index == first_word) {
            const shift: u6 = @intCast(start_index & 63);
            word_bits &= @as(u64, std.math.maxInt(u64)) << shift;
        }
        if (word_index == last_word) {
            const end_bit = end_index & 63;
            if (end_bit != 0) word_bits &= (@as(u64, 1) << @intCast(end_bit)) - 1;
        }
        if (word_bits != 0) {
            const offset: usize = @intCast(@ctz(word_bits));
            const found = word_index * 64 + offset;
            if (found < capacity) return found;
        }
    }
    return null;
}

pub fn next_closing_in_range(
    comptime Loop: type,
    loop: *const Loop,
    kind: handle.HandleKind,
    start_index: usize,
    end_index: usize,
) ?usize {
    return next_kind_in_range(
        loop.closing_bits,
        loop.handle_hot.len,
        kind,
        start_index,
        end_index,
    );
}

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
    const start: usize = cursor.* % capacity_u32;
    if (loop.active_kind_count(kind) == 0) {
        cursor.* = @intCast(start);
        return 0;
    }
    const words = (capacity + 63) / 64;
    const base = @as(usize, @intCast(@backingInt(kind))) * words;
    var count: u32 = 0;
    var pass: u8 = 0;
    var range_start: usize = start;
    var range_end: usize = capacity;
    // At most two bounded ranges cover the table once before returning the cursor.
    while (true) {
        const first_word = range_start >> 6;
        const last_word = (range_end - 1) >> 6;
        var word_index = first_word;
        while (word_index <= last_word) : (word_index += 1) {
            var word_bits = loop.active_bits[base + word_index];
            if (word_index == first_word) {
                const shift: u6 = @intCast(range_start & 63);
                word_bits &= @as(u64, std.math.maxInt(u64)) << shift;
            }
            if (word_index == last_word) {
                const end_bit = range_end & 63;
                if (end_bit != 0) word_bits &= (@as(u64, 1) << @intCast(end_bit)) - 1;
            }
            // Consume each active word once; the previous per-hit helper restarted
            // its tail scan on every active bit.
            while (word_bits != 0) {
                const offset: usize = @intCast(@ctz(word_bits));
                word_bits &= word_bits - 1;
                const slot_index = word_index * 64 + offset;
                if (slot_index >= capacity) continue;
                const hot = loop.handle_hot[slot_index];
                std.debug.assert(hot.get_state() == .active and hot.get_kind() == kind);
                const pointer = loop.handle_ptrs[slot_index];
                std.debug.assert(pointer != null);
                const h = pointer.?;
                if (require_async_pending) {
                    const async_handle: *async_mod.Async = @fieldParentPtr("handle", h);
                    if (!async_handle.is_pending()) continue;
                    if (async_handle.state() != .active) continue;
                }
                out[count] = .{ .handle = h, .slot = hot.slot_id() };
                count += 1;
                if (count == budget) {
                    cursor.* = @intCast((slot_index + 1) % capacity);
                    return count;
                }
            }
        }
        if (pass == 0 and start != 0) {
            pass = 1;
            range_start = 0;
            range_end = start;
            continue;
        }
        break;
    }
    cursor.* = @intCast(start);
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
