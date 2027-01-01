//! Bounded FIFO for zero-delay timer arms that are already in key order.
//!
//! The FIFO only stores sorted immediate timers; heaps and this FIFO merge by
//! the same deadline and sequence comparator so firing order is identical.

const std = @import("std");

pub const no_index: u32 = std.math.maxInt(u32);

pub fn key_less(a_deadline: u64, a_sequence: u64, b_deadline: u64, b_sequence: u64) bool {
    if (a_deadline != b_deadline) return a_deadline < b_deadline;
    // Signed wrap distance keeps older sequences first across maxInt(u64) -> 0.
    const distance: i64 = @as(i64, @bitCast(a_sequence -% b_sequence));
    return distance < 0;
}

pub fn Fifo(comptime Timer: type) type {
    return struct {
        const Self = @This();
        slots: []?*Timer = &.{},
        head: u32 = 0,
        tail: u32 = 0,
        ring_len: u32 = 0,
        live: u32 = 0,
        capacity_max: u32 = 0,

        pub fn bind(self: *Self, slots: []?*Timer, capacity_max: u32) void {
            std.debug.assert(capacity_max > 0);
            std.debug.assert(slots.len == @as(usize, @intCast(capacity_max)));
            self.* = .{ .slots = slots, .capacity_max = capacity_max };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(self.live == 0);
            if (self.slots.len > 0) gpa.free(self.slots);
            self.* = .{};
        }

        pub fn count(self: *const Self) u32 {
            return self.live;
        }

        pub fn is_empty(self: *const Self) bool {
            return self.live == 0;
        }

        fn next_index(self: *const Self, index: u32) u32 {
            std.debug.assert(index < self.capacity_max);
            const next = index + 1;
            return if (next == self.capacity_max) 0 else next;
        }

        fn previous_index(self: *const Self, index: u32) u32 {
            std.debug.assert(index < self.capacity_max);
            return if (index == 0) self.capacity_max - 1 else index - 1;
        }

        fn reset(self: *Self) void {
            std.debug.assert(self.live == 0);
            self.head = 0;
            self.tail = 0;
            self.ring_len = 0;
        }

        pub fn front(self: *const Self) ?*Timer {
            if (self.live == 0) return null;
            std.debug.assert(self.ring_len >= self.live);
            var index = self.head;
            var remaining = self.ring_len;
            while (remaining > 0) : (remaining -= 1) {
                if (self.slots[index]) |timer| return timer;
                index = self.next_index(index);
            }
            return null;
        }

        fn last(self: *const Self) ?*Timer {
            if (self.live == 0) return null;
            var index = self.tail;
            var remaining = self.ring_len;
            while (remaining > 0) : (remaining -= 1) {
                index = self.previous_index(index);
                if (self.slots[index]) |timer| return timer;
            }
            return null;
        }

        pub fn eligible(
            self: *const Self,
            deadline_ns: u64,
            sequence: u64,
            now_ns: ?u64,
        ) bool {
            const now = now_ns orelse return false;
            if (deadline_ns != now) return false;
            if (self.ring_len >= self.capacity_max) return false;
            if (self.live == 0) return true;
            const last_timer = self.last() orelse return false;
            if (key_less(
                deadline_ns,
                sequence,
                last_timer.deadline_ns,
                last_timer.sequence,
            )) return false;
            return true;
        }

        pub fn append(
            self: *Self,
            timer: *Timer,
            deadline_ns: u64,
            repeat_ns: u64,
            sequence: u64,
        ) void {
            std.debug.assert(self.ring_len < self.capacity_max);
            std.debug.assert(timer.heap_index == no_index and timer.pending_index == no_index);
            const index = self.tail;
            std.debug.assert(self.slots[index] == null);
            self.slots[index] = timer;
            timer.pending_index = index;
            timer.deadline_ns = deadline_ns;
            timer.repeat_ns = repeat_ns;
            timer.sequence = sequence;
            self.tail = self.next_index(index);
            self.ring_len += 1;
            self.live += 1;
            std.debug.assert(timer.pending_index < self.capacity_max);
            std.debug.assert(self.slots[timer.pending_index] == timer);
        }

        pub fn detach(self: *Self, timer: *Timer) void {
            const index = timer.pending_index;
            std.debug.assert(index < self.capacity_max);
            std.debug.assert(timer.heap_index == no_index);
            std.debug.assert(self.live > 0);
            std.debug.assert(self.slots[index] == timer);
            self.slots[index] = null;
            timer.pending_index = no_index;
            self.live -= 1;
            if (self.live == 0) self.reset();
        }

        pub fn pop_front(self: *Self) *Timer {
            std.debug.assert(self.live > 0);
            std.debug.assert(self.ring_len >= self.live);
            while (self.ring_len > 0) {
                const index = self.head;
                const maybe_timer = self.slots[index];
                self.slots[index] = null;
                self.head = self.next_index(index);
                self.ring_len -= 1;
                if (maybe_timer) |timer| {
                    std.debug.assert(timer.pending_index == index);
                    std.debug.assert(timer.heap_index == no_index);
                    timer.pending_index = no_index;
                    self.live -= 1;
                    if (self.live == 0) self.reset();
                    return timer;
                }
            }
            // The caller only pops after front observed a live pending timer.
            std.debug.assert(false);
            unreachable;
        }
    };
}
