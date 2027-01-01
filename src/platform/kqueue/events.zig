//! Kqueue ready-event snapshot translation and retained-ready bookkeeping.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const kqueue = @import("../kqueue.zig");
const types = @import("types.zig");
const kqueue_signal = @import("signal.zig");
const wake_ops = @import("wake.zig");

const c = std.c;

/// Merges a newly observed ready event into the retained ready list.
pub fn retain_event(backend: *kqueue.KqueueBackend, event: contract.ReadyEvent) void {
    for (backend.flushed_events[0..backend.flushed_len]) |*existing| {
        if (types.merge_event(existing, event)) return;
    }
    std.debug.assert(backend.flushed_len < backend.flushed_events.len);
    backend.flushed_events[backend.flushed_len] = event;
    backend.flushed_len += 1;
}

/// Drops retained ready events whose registrations are no longer active.
pub fn prune_flushed(backend: *kqueue.KqueueBackend) void {
    var write_index: usize = 0;
    for (backend.flushed_events[0..backend.flushed_len]) |event| {
        var registered = false;
        for (backend.slots) |slot| {
            if (slot.state == types.slot_registered and slot.token == event.token) {
                registered = true;
                break;
            }
        }
        if (!registered) continue;
        backend.flushed_events[write_index] = event;
        write_index += 1;
    }
    backend.flushed_len = @intCast(write_index);
}

/// Target registration whose readiness is reported during a cancel flush.
pub const Target = struct {
    token: u64,
    ready: *bool,
};

/// Translates raw interest filters into retained ready events, skipping USER
/// wake records so the wake gate remains independent of kernel retrieval.
pub fn process_raw(
    backend: *kqueue.KqueueBackend,
    raw_events: []const types.Change,
    target: ?Target,
) errors.Error!void {
    var first_error: ?errors.Error = null;
    for (raw_events) |raw| {
        if (raw.filter == c.EVFILT.USER) continue;
        if (!types.is_interest_filter(raw.filter)) continue;
        const decoded = types.decode_udata(@intCast(raw.udata)) orelse continue;
        const index: usize = @intCast(decoded.index);
        if (index >= backend.slots.len) continue;
        const slot = &backend.slots[index];
        if (slot.state != types.slot_registered) continue;
        if (!types.generation_matches(slot.generation, decoded.generation)) continue;
        const slot_interest: contract.Interest = @fromBackingInt(slot.interest);
        const event = kqueue_signal.translate_slot(slot, raw) orelse continue;
        if (target) |wanted| {
            wanted.ready.* = wanted.ready.* or event.token == wanted.token;
        }
        // Retain every dequeued event before any fallible cleanup so an
        // error never loses a consumed kernel event or duplicates it later.
        retain_event(backend, event);
        slot.flags |= types.slot_reported_flag;
        types.remove_oneshot_filters(backend.kq_fd, &backend.config, slot, slot_interest, &first_error);
    }
    if (first_error) |err| return err;
}

/// Captures one nonblocking snapshot for cancel without touching the wake gate.
pub fn flush_ready(
    backend: *kqueue.KqueueBackend,
    target_token: u64,
    target_ready: *bool,
) errors.Error!void {
    prune_flushed(backend);
    // One snapshot captures every registered filter plus user wake without
    // re-polling unchanged level readiness.
    const raw_count = try wake_ops.wait_counted(backend, backend.raw_events.len, 0);
    const target: Target = .{ .token = target_token, .ready = target_ready };
    try process_raw(backend, backend.raw_events[0..raw_count], target);
}
