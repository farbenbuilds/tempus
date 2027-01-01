//! Locked bounded FIFO completion queue with batch splicing.
//!
//! Posting threads append finished requests under the queue mutex. The loop
//! thread splices a bounded batch to a local list, releases the lock, and only
//! then invokes user callbacks. Releasing the lock before callbacks lets a
//! callback submit new work without deadlock; completions posted in the
//! meantime stay queued for the next batch.

const std = @import("std");
const errors = @import("error.zig");
const request = @import("request.zig");

/// Detached FIFO batch of completed requests owned by the loop thread.
///
/// Batch methods never invoke user callbacks; the loop decides when each
/// request enters its callback state after popping it.
pub const Batch = struct {
    head: ?*request.Request = null,
    tail: ?*request.Request = null,
    len: u32 = 0,

    pub const empty: Batch = .{};

    pub fn is_empty(self: *const Batch) bool {
        return self.len == 0;
    }

    pub fn count(self: *const Batch) u32 {
        return self.len;
    }

    /// Removes the FIFO head and clears its queue membership before the loop
    /// transitions it to the callback state.
    pub fn pop(self: *Batch) ?*request.Request {
        std.debug.assert((self.len == 0) == (self.head == null and self.tail == null));
        if (self.head == null) {
            std.debug.assert(self.len == 0);
            std.debug.assert(self.tail == null);
            return null;
        }

        const node = self.head.?;
        std.debug.assert(self.len > 0);
        self.head = node.next;
        node.next = null;
        node.set_in_completion_queue_atomic(false);
        self.len -= 1;
        if (self.head == null) {
            std.debug.assert(self.tail == node);
            std.debug.assert(self.len == 0);
            self.tail = null;
        }
        std.debug.assert((self.len == 0) == (self.head == null and self.tail == null));
        std.debug.assert(node.next == null);
        return node;
    }
};

/// Capacity reserved under the queue lock before destructive backend work.
pub const Reservation = struct {
    count: u32,
};

/// Bounded single-consumer completion queue shared between posting threads and
/// the loop thread.
///
/// The lock, head, and drained counter occupy separate cache lines so lock
/// contention and loop-only drain accounting do not share a line with the
/// linked-list head. The pending hint shares the queue-state line with the
/// tail/counters: posting threads publish it under the same lock.
pub const CompletionQueue = struct {
    lock: std.Io.Mutex align(std.atomic.cache_line) = .init,
    head: ?*request.Request align(std.atomic.cache_line) = null,
    tail: ?*request.Request = null,
    len: u32 = 0,
    reserved: u32 = 0,
    capacity_max: u32 = 0,
    pending: std.atomic.Value(bool) = .init(false),
    drained_total: u64 align(std.atomic.cache_line) = 0,

    /// Initializes an in-place queue with a fixed bound.
    ///
    /// A zero bound is rejected with error.InvalidArgument so misconfiguration
    /// returns a typed error instead of disabling the bound.
    pub fn init_in_place(self: *CompletionQueue, capacity_max: u32) errors.Error!void {
        if (capacity_max == 0) return error.InvalidArgument;
        self.* = .{ .capacity_max = capacity_max };
        std.debug.assert(self.capacity_max == capacity_max);
        std.debug.assert(self.len == 0);
        std.debug.assert(self.reserved == 0);
        std.debug.assert(self.head == null);
        std.debug.assert(self.tail == null);
        std.debug.assert(self.drained_total == 0);
    }

    fn append_locked(self: *CompletionQueue, req: *request.Request) void {
        std.debug.assert(self.reserved <= self.capacity_max);
        std.debug.assert(self.len < self.capacity_max - self.reserved);
        std.debug.assert(req.next == null);
        const entry_ctrl = req.load_control_atomic();
        std.debug.assert(!entry_ctrl.flags.in_completion_queue);
        req.set_in_completion_queue_atomic(true);
        if (self.tail) |tail| {
            std.debug.assert(tail.next == null);
            tail.next = req;
        } else {
            std.debug.assert(self.head == null);
            std.debug.assert(self.len == 0);
            self.head = req;
        }
        self.tail = req;
        self.len += 1;
        self.pending.store(true, .release);
        std.debug.assert(self.tail == req);
        std.debug.assert(self.head != null);
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        std.debug.assert(req.next == null);
        std.debug.assert(req.load_control_atomic().flags.in_completion_queue);
    }

    /// Appends a finished request at the FIFO tail under the queue lock.
    ///
    /// A full queue rejects with error.QueueFull before touching the queue or
    /// the request. User callbacks never run under the lock.
    pub fn push(self: *CompletionQueue, io: std.Io, req: *request.Request) errors.Error!void {
        std.debug.assert(self.capacity_max > 0);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        std.debug.assert(self.reserved <= self.capacity_max);
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        if (self.len >= self.capacity_max - self.reserved) return error.QueueFull;
        self.append_locked(req);
    }

    /// Reports whether one more completion can be queued.
    pub fn has_capacity(self: *CompletionQueue, io: std.Io) bool {
        return self.has_capacity_for(io, 1);
    }

    /// Reports whether count completions can be queued without exceeding the bound.
    pub fn has_capacity_for(self: *CompletionQueue, io: std.Io, count: u32) bool {
        std.debug.assert(count > 0);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        std.debug.assert(self.reserved <= self.capacity_max);
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        return count <= self.capacity_max - self.reserved - self.len;
    }

    /// Reserves capacity for a contiguous commit before any destructive work.
    ///
    /// Posting threads cannot consume reserved slots, so a later commit cannot
    /// fail or split a target/cancel pair. Release with rollback on error.
    pub fn reserve(self: *CompletionQueue, io: std.Io, count: u32) errors.Error!Reservation {
        std.debug.assert(self.capacity_max > 0);
        std.debug.assert(count > 0);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        std.debug.assert(self.reserved <= self.capacity_max);
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        const available = self.capacity_max - self.reserved - self.len;
        if (count > available) return error.QueueFull;
        self.reserved += count;
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        return .{ .count = count };
    }

    /// Returns an unused reservation after a failed backend transition.
    pub fn rollback(self: *CompletionQueue, io: std.Io, reservation: Reservation) void {
        std.debug.assert(reservation.count > 0);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        std.debug.assert(self.reserved >= reservation.count);
        self.reserved -= reservation.count;
    }

    /// Commits one or two requests contiguously under the queue lock.
    pub fn commit(
        self: *CompletionQueue,
        io: std.Io,
        reservation: Reservation,
        first: *request.Request,
        second: ?*request.Request,
    ) void {
        std.debug.assert(reservation.count == 1 + @as(u32, @intFromBool(second != null)));
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        std.debug.assert(self.reserved >= reservation.count);
        self.reserved -= reservation.count;
        self.append_locked(first);
        if (second) |req| self.append_locked(req);
    }

    /// Detaches up to batch_max requests from the FIFO head and returns them.
    ///
    /// The lock is released before returning so the loop can invoke callbacks
    /// while new completions keep arriving for later batches. Requests pushed
    /// during those callbacks stay queued for the next splice.
    pub fn splice_batch(self: *CompletionQueue, io: std.Io, batch_max: u32) Batch {
        std.debug.assert(self.capacity_max > 0);
        std.debug.assert(batch_max > 0);

        var batch: Batch = .empty;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);

            std.debug.assert((self.len == 0) == (self.head == null and self.tail == null));
            std.debug.assert(self.len <= self.capacity_max);

            const take = @min(self.len, batch_max);
            var taken: u32 = 0;
            while (taken < take) : (taken += 1) {
                std.debug.assert(self.head != null);
                const node = self.head.?;
                self.head = node.next;
                node.next = null;
                if (batch.tail) |tail| {
                    std.debug.assert(tail.next == null);
                    tail.next = node;
                } else {
                    batch.head = node;
                }
                batch.tail = node;
                batch.len += 1;
            }

            std.debug.assert(batch.len == take);
            self.len -= batch.len;
            if (self.len == 0) {
                std.debug.assert(self.head == null);
                self.tail = null;
            } else {
                std.debug.assert(self.head != null);
                std.debug.assert(self.tail != null);
            }
            self.pending.store(self.len != 0, .release);
            std.debug.assert((self.len == 0) == (self.head == null and self.tail == null));
            std.debug.assert((batch.len == 0) == (batch.head == null and batch.tail == null));
            std.debug.assert(batch.tail == null or batch.tail.?.next == null);
        }

        // The drained counter is loop-thread-only diagnostics; updating it
        // outside the lock keeps it off the posting threads' cache lines.
        self.drained_total += batch.len;
        std.debug.assert(batch.len <= batch_max);
        return batch;
    }

    /// Reads the queued count under the lock for loop scheduling decisions.
    pub fn pending_count(self: *CompletionQueue, io: std.Io) u32 {
        std.debug.assert(self.capacity_max > 0);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        std.debug.assert(self.reserved <= self.capacity_max);
        std.debug.assert(self.len <= self.capacity_max - self.reserved);
        return self.len;
    }

    pub fn is_empty(self: *CompletionQueue, io: std.Io) bool {
        return self.pending_count(io) == 0;
    }

    /// Lock-free hint for loop scheduling; true only after a published push
    /// and cleared under the queue lock when the last entry is spliced.
    pub fn has_pending(self: *const CompletionQueue) bool {
        return self.pending.load(.acquire);
    }

    pub fn capacity(self: *const CompletionQueue) u32 {
        return self.capacity_max;
    }
};

comptime {
    const cache_line = std.atomic.cache_line;
    std.debug.assert(@alignOf(CompletionQueue) >= cache_line);
    const lock_offset = @offsetOf(CompletionQueue, "lock");
    const head_offset = @offsetOf(CompletionQueue, "head");
    const drained_offset = @offsetOf(CompletionQueue, "drained_total");
    std.debug.assert(lock_offset % cache_line == 0);
    std.debug.assert(head_offset % cache_line == 0);
    std.debug.assert(head_offset != lock_offset);
    std.debug.assert(drained_offset % cache_line == 0);
    std.debug.assert(drained_offset != head_offset);
    std.debug.assert(drained_offset != lock_offset);
}
