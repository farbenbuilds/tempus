//! Intrusive close queue over Handle.close_next.
//!
//! Enqueue happens only while hot bookkeeping records the close; draining and
//! phase-8 descriptor release stay on the loop thread.

const std = @import("std");
const handle = @import("../core/handle.zig");

pub const Queue = struct {
    head: ?*handle.Handle = null,
    tail: ?*handle.Handle = null,
    count: u32 = 0,

    pub fn enqueue(self: *Queue, h: *handle.Handle, capacity_max: u32) void {
        std.debug.assert(h.close_next == null and self.count < capacity_max);
        if (self.tail) |tail| {
            std.debug.assert(tail.close_next == null);
            tail.close_next = h;
        } else {
            std.debug.assert(self.head == null);
            self.head = h;
        }
        self.tail = h;
        self.count += 1;
    }

    pub fn pop_batch(self: *Queue, out: []*handle.Handle) u32 {
        var count: u32 = 0;
        while (count < out.len) : (count += 1) {
            const h = self.head orelse break;
            self.head = h.close_next;
            h.close_next = null;
            if (self.head == null) self.tail = null;
            std.debug.assert(self.count > 0);
            self.count -= 1;
            out[count] = h;
        }
        return count;
    }

    pub fn is_empty(self: *const Queue) bool {
        return self.count == 0;
    }
};
