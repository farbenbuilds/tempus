//! Bounded intrusive FIFO for zero-delay timer arms that are already in key order.
//!
//! Links live in caller-owned timers, so append, detach, and pop are O(1)
//! without tombstones or per-timer allocation. Heaps and this FIFO merge by
//! the same deadline and sequence comparator so firing order is identical.

const std = @import("std");

pub const no_index: u32 = std.math.maxInt(u32);

pub fn key_less(
    a_deadline: u64,
    a_sequence: u64,
    b_deadline: u64,
    b_sequence: u64,
    next_sequence: u64,
) bool {
    if (a_deadline != b_deadline) return a_deadline < b_deadline;
    if (a_sequence == b_sequence) return false;
    // Age relative to the next sequence is a strict total order over u64:
    // older live timers sort before newer ones across wrap and half-range.
    return (next_sequence -% a_sequence) > (next_sequence -% b_sequence);
}

pub fn Fifo(comptime Timer: type) type {
    return struct {
        const Self = @This();
        head: ?*Timer = null,
        tail: ?*Timer = null,
        live: u32 = 0,
        capacity_max: u32 = 0,

        pub fn bind(self: *Self, capacity_max: u32) void {
            std.debug.assert(capacity_max > 0);
            self.* = .{ .capacity_max = capacity_max };
        }

        pub fn deinit(self: *Self) void {
            std.debug.assert(self.live == 0 and self.head == null and self.tail == null);
            self.* = .{};
        }

        pub fn count(self: *const Self) u32 {
            return self.live;
        }

        pub fn is_empty(self: *const Self) bool {
            return self.live == 0;
        }

        pub fn front(self: *const Self) ?*Timer {
            return self.head;
        }

        pub fn eligible(
            self: *const Self,
            deadline_ns: u64,
            sequence: u64,
            now_ns: ?u64,
            next_sequence: u64,
        ) bool {
            const now = now_ns orelse return false;
            if (deadline_ns != now) return false;
            if (self.live >= self.capacity_max) return false;
            const last_timer = self.tail orelse return true;
            return !key_less(
                deadline_ns,
                sequence,
                last_timer.deadline_ns,
                last_timer.sequence,
                next_sequence,
            );
        }

        pub fn append(
            self: *Self,
            timer: *Timer,
            deadline_ns: u64,
            repeat_ns: u64,
            sequence: u64,
        ) void {
            std.debug.assert(self.live < self.capacity_max);
            std.debug.assert(timer.heap_index == no_index and !timer.pending_queued);
            std.debug.assert(timer.pending_prev == null and timer.pending_next == null);
            timer.deadline_ns = deadline_ns;
            timer.repeat_ns = repeat_ns;
            timer.sequence = sequence;
            timer.pending_prev = self.tail;
            timer.pending_next = null;
            timer.pending_queued = true;
            if (self.tail) |tail| {
                std.debug.assert(tail.pending_next == null);
                tail.pending_next = timer;
            } else {
                std.debug.assert(self.head == null);
                self.head = timer;
            }
            self.tail = timer;
            self.live += 1;
            std.debug.assert(self.head != null and self.tail != null);
            std.debug.assert(timer.pending_queued);
        }

        pub fn detach(self: *Self, timer: *Timer) void {
            std.debug.assert(timer.pending_queued);
            std.debug.assert(timer.heap_index == no_index);
            std.debug.assert(self.live > 0);
            const prev = timer.pending_prev;
            const next = timer.pending_next;
            if (prev) |previous| {
                std.debug.assert(previous.pending_next == timer);
                previous.pending_next = next;
            } else {
                std.debug.assert(self.head == timer);
                self.head = next;
            }
            if (next) |following| {
                std.debug.assert(following.pending_prev == timer);
                following.pending_prev = prev;
            } else {
                std.debug.assert(self.tail == timer);
                self.tail = prev;
            }
            timer.pending_prev = null;
            timer.pending_next = null;
            timer.pending_queued = false;
            self.live -= 1;
            std.debug.assert((self.head == null) == (self.tail == null));
            if (self.live == 0) {
                std.debug.assert(self.head == null and self.tail == null);
            }
        }

        pub fn pop_front(self: *Self) *Timer {
            std.debug.assert(self.live > 0);
            const timer = self.head;
            std.debug.assert(timer != null);
            const result = timer.?;
            self.detach(result);
            return result;
        }
    };
}
