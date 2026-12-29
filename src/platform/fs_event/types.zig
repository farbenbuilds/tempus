//! Shared filesystem event types and bounded-storage validation.

const std = @import("std");
const errors = @import("../../core/error.zig");
const fs_types = @import("../fs/types.zig");

pub const max_name_len: usize = fs_types.max_path_len;

/// Portable change flags independent of the native notification vocabulary.
pub const EventFlags = packed struct(u16) {
    create: bool = false,
    delete: bool = false,
    modify: bool = false,
    rename: bool = false,
    attrib: bool = false,
    revoked: bool = false,
    overflow: bool = false,
    reserved: u9 = 0,
};

pub const Options = struct {
    /// Recursive directory watches are reported only where the platform supports them.
    recursive: bool = false,
};

/// Explicit per-target watcher capabilities for caller-visible differences.
pub const Capabilities = struct {
    file: bool = false,
    directory: bool = false,
    recursive: bool = false,
    child_names: bool = false,
};

pub const Event = struct {
    flags: EventFlags = .{},
    path: []const u8 = &.{},
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
};

/// Result of starting a watcher stop or cancellation attempt.
pub const StopOutcome = enum(u8) {
    stopped = 0,
    cancelling = 1,
    cancel_retry = 2,
};

/// One delivery step: no record, one record in event_out, or a raw failure.
pub const NextOutcome = union(enum) {
    none,
    event,
    failure: errors.Failure,
};

pub fn validate_path(path: []const u8) errors.Error!void {
    return fs_types.validate_path(path);
}

comptime {
    std.debug.assert(@sizeOf(EventFlags) == 2);
    std.debug.assert(@backingInt(EventFlags{}) == 0);
    std.debug.assert(@sizeOf(Options) == 1);
    std.debug.assert(@sizeOf(StopOutcome) == 1);
}
