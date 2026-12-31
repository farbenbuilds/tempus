//! Loop-side process lifecycle hooks forwarding to the process driver module.
//!
//! Exit readiness is delivered only in the completion phase; generation tokens
//! isolate stale events, and close draining waits for process cleanup state.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const process_driver = @import("../process/driver.zig");

pub fn prepare_close(comptime Loop: type, loop: *Loop, h: *handle.Handle) errors.Error!void {
    return process_driver.prepare_close(Loop, loop, h);
}

pub fn retry_pending(comptime Loop: type, loop: *Loop) errors.Error!void {
    return process_driver.retry_pending(Loop, loop);
}

pub fn process_events(
    comptime Loop: type,
    loop: *Loop,
    events: []const @TypeOf(loop.backend).Event,
) errors.Error!void {
    return process_driver.process_events(Loop, loop, events);
}

pub fn deliver_ready(comptime Loop: type, loop: *Loop, io: std.Io) errors.Error!void {
    return process_driver.deliver_ready(Loop, loop, io);
}

pub fn has_pending_work(comptime Loop: type, loop: *const Loop) bool {
    return process_driver.has_pending_work(Loop, loop);
}

pub fn close_pending_count(comptime Loop: type, loop: *const Loop) u32 {
    return process_driver.close_pending_count(Loop, loop);
}
