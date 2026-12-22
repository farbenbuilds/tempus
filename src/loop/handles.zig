//! Intrusive registered-handle walk list helpers.

const std = @import("std");
const handle = @import("../handle.zig");

/// Links a newly registered handle at the head of the loop walk list.
pub fn link(walk_head: *?*handle.Handle, h: *handle.Handle) void {
    h.walk_prev = null;
    h.walk_next = walk_head.*;
    if (walk_head.*) |head| head.walk_prev = h;
    walk_head.* = h;
    std.debug.assert(walk_head.* == h);
}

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
