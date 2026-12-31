//! Shared process platform types and bounded wait policy.
//!
//! Native state is a portable record so deterministic seams and every target
//! share one layout without per-target conditional fields in the driver.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");

pub const max_argv: usize = 128;
pub const max_executable_len: usize = 4096;
pub const max_argument_len: usize = 32768;
pub const wait_slice_ms: u32 = 10;
pub const max_stop_slices: u32 = 128;

/// Caller-owned native state; native modules only use the fields for their OS.
pub const State = struct {
    pid: i32 = 0,
    fd: i32 = -1,
    handle: usize = 0,
    process_id: u32 = 0,
    registration: contract.RegistrationId = .invalid,
    persistent: bool = false,
    watching: bool = false,
    worker_wait: bool = false,
    reaped: bool = false,
    early_exit: bool = false,
    early_status: u32 = 0,
    token: u64 = 0,
    /// Serializes fallback worker reaping against loop-thread signaling so a
    /// stale PID is never signaled after waitpid released it.
    wait_lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

/// Platform-specific identity accepted by adopt; callers supply one native
/// handle or child pid they already own.
pub const NativeId = struct {
    pid: u32 = 0,
    handle: ?*anyopaque = null,
};

/// Portable exit status; signal is zero for a normal exit.
pub const ExitStatus = struct {
    code: u32 = 0,
    signal: u32 = 0,
};

/// Result of stopping one process exit registration.
pub const StopOutcome = enum(u8) {
    stopped = 0,
    cancelling = 1,
    cancel_retry = 2,
};

/// Caller-owned cancellation and shutdown flags observed by bounded wait workers.
pub const WaitFlags = struct {
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    lifecycle: ?*const std.atomic.Value(u8) = null,
    /// Adopted children are never killed implicitly by cancel/close.
    terminate_on_stop: bool = true,
};

pub fn validate_common(
    executable: []const u8,
    argv: []const []const u8,
) errors.Error!void {
    if (executable.len == 0 or executable.len > max_executable_len) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, executable, 0) != null) return error.InvalidArgument;
    if (argv.len > max_argv) return error.InvalidArgument;
    for (argv) |argument| {
        if (argument.len > max_argument_len) return error.InvalidArgument;
        if (std.mem.indexOfScalar(u8, argument, 0) != null) return error.InvalidArgument;
    }
}

pub fn argument_count(argv: []const []const u8) usize {
    return if (argv.len == 0) 1 else argv.len;
}

comptime {
    std.debug.assert(@sizeOf(ExitStatus) == 8);
    std.debug.assert(@sizeOf(StopOutcome) == 1);
    std.debug.assert(@sizeOf(State) <= 128);
}
