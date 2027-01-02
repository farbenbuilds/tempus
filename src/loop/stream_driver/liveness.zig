//! Driver liveness bookkeeping and exact slot-state counters.
//!
//! All slot state transitions go through `set_slot_state` so hot loop queries
//! can skip full slot scans and never mutate diagnostics.

const std = @import("std");
const errors = @import("../../core/error.zig");
const types = @import("types.zig");
const Slot = types.Slot;
const SlotState = types.SlotState;

pub const Liveness = struct {
    live_slots: u32 = 0,
    live_waits: u32 = 0,
    pending_complete_count: u32 = 0,
    cancel_pending_count: u32 = 0,
    cancel_retry_count: u32 = 0,
    retry_waits: u32 = 0,
    teardown_waits: u32 = 0,
    last_failure: ?errors.Failure = null,

    pub fn has_pending_cancels(self: *const Liveness) bool {
        return self.pending_complete_count != 0 or
            self.cancel_pending_count != 0 or
            self.cancel_retry_count != 0 or
            self.retry_waits != 0 or
            self.teardown_waits != 0;
    }

    pub fn mark_wait_teardown(self: *Liveness, wait: *types.WaitSlot) void {
        if (wait.teardown) return;
        std.debug.assert(self.teardown_waits < std.math.maxInt(u32));
        wait.teardown = true;
        self.teardown_waits += 1;
        assert_counters(self);
    }

    pub fn mark_wait_retry(self: *Liveness, wait: *types.WaitSlot) void {
        if (wait.needs_retry) return;
        std.debug.assert(self.retry_waits < std.math.maxInt(u32));
        wait.needs_retry = true;
        self.retry_waits += 1;
        assert_counters(self);
    }

    pub fn clear_wait_retry(self: *Liveness, wait: *types.WaitSlot) void {
        if (!wait.needs_retry) return;
        std.debug.assert(self.retry_waits > 0);
        wait.needs_retry = false;
        self.retry_waits -= 1;
        assert_counters(self);
    }

    pub fn release_wait(self: *Liveness, wait: *types.WaitSlot) void {
        if (wait.needs_retry) {
            std.debug.assert(self.retry_waits > 0);
            self.retry_waits -= 1;
        }
        if (wait.teardown) {
            std.debug.assert(self.teardown_waits > 0);
            self.teardown_waits -= 1;
        }
        std.debug.assert(self.live_waits > 0);
        self.live_waits -= 1;
        assert_counters(self);
    }

    pub fn record_failure(self: *Liveness, failure: errors.Failure) void {
        self.last_failure = failure;
    }

    pub fn has_pending_complete(self: *const Liveness) bool {
        return self.pending_complete_count != 0;
    }

    pub fn has_cancel_retry(self: *const Liveness) bool {
        return self.cancel_retry_count != 0;
    }

    pub fn set_slot_state(self: *Liveness, slot: *Slot, state: SlotState) void {
        const previous = slot.state;
        if (previous == state) return;
        switch (previous) {
            .unused, .active => {},
            .pending_complete => {
                std.debug.assert(self.pending_complete_count > 0);
                self.pending_complete_count -= 1;
            },
            .cancel_pending => {
                std.debug.assert(self.cancel_pending_count > 0);
                self.cancel_pending_count -= 1;
            },
            .cancel_retry => {
                std.debug.assert(self.cancel_retry_count > 0);
                self.cancel_retry_count -= 1;
            },
        }
        switch (state) {
            .unused, .active => {},
            .pending_complete => self.pending_complete_count += 1,
            .cancel_pending => self.cancel_pending_count += 1,
            .cancel_retry => self.cancel_retry_count += 1,
        }
        if (previous == .unused and state != .unused) {
            std.debug.assert(self.live_slots < std.math.maxInt(u32));
            self.live_slots += 1;
        }
        if (previous != .unused and state == .unused) {
            std.debug.assert(self.live_slots > 0);
            self.live_slots -= 1;
        }
        slot.state = state;
        assert_counters(self);
    }

    pub fn clear_slot(self: *Liveness, slot: *Slot) void {
        std.debug.assert(slot.state != .unused);
        self.set_slot_state(slot, .unused);
        const generation = slot.generation;
        slot.* = .{ .generation = generation };
    }

    pub fn assert_invariants(self: *const Liveness, slot_capacity: usize) void {
        std.debug.assert(self.live_slots <= slot_capacity);
        assert_counters(self);
    }

    pub fn assert_consistent(self: *const Liveness, slots: []const Slot) void {
        self.assert_invariants(slots.len);
        var live: u32 = 0;
        var pending_complete: u32 = 0;
        var cancel_pending: u32 = 0;
        var cancel_retry: u32 = 0;
        for (slots) |slot| switch (slot.state) {
            .unused => {},
            .active => live += 1,
            .pending_complete => {
                live += 1;
                pending_complete += 1;
            },
            .cancel_pending => {
                live += 1;
                cancel_pending += 1;
            },
            .cancel_retry => {
                live += 1;
                cancel_retry += 1;
            },
        };
        std.debug.assert(live == self.live_slots);
        std.debug.assert(pending_complete == self.pending_complete_count);
        std.debug.assert(cancel_pending == self.cancel_pending_count);
        std.debug.assert(cancel_retry == self.cancel_retry_count);
    }

    fn assert_counters(self: *const Liveness) void {
        std.debug.assert(self.pending_complete_count <= self.live_slots);
        std.debug.assert(self.cancel_pending_count <= self.live_slots);
        std.debug.assert(self.cancel_retry_count <= self.live_slots);
        const pending: u64 = @as(u64, self.pending_complete_count) +
            self.cancel_pending_count + self.cancel_retry_count;
        std.debug.assert(pending <= self.live_slots);
        std.debug.assert(self.retry_waits <= self.live_waits);
        std.debug.assert(self.teardown_waits <= self.live_waits);
    }
};
