//! Bounded Linux executor fallback for process-directed blocked signals.
//!
//! Native signalfd remains the default Linux plan. This fallback is used only
//! when a caller explicitly selects the executor plan for process-directed
//! delivery, or when auto selection with process scope finds signalfd
//! unavailable. The caller must block the watched signal in every thread and
//! quiesce senders across start and teardown; this module verifies the calling
//! thread's block bit and never changes any thread signal mask. The caller
//! executor runs a bounded sigtimedwait slice loop and never blocks the loop.
//! Watcher-generated pending signals are drained on stop, close, and shutdown.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");
const types = @import("types.zig");

const linux = std.os.linux;
const Kind = types.Kind;

pub const wait_slice_ns: u64 = 2 * std.time.ns_per_ms;

pub fn validate_kind(kind: Kind) errors.Error!linux.SIG {
    return switch (kind) {
        .interrupt => .INT,
        .terminate => .TERM,
        .hangup => .HUP,
        .quit => .QUIT,
        .user1 => .USR1,
        .user2 => .USR2,
        .child => .CHLD,
        .console_break, .console_close, .console_logoff, .console_shutdown => error.NotSupported,
    };
}

fn current_mask() errors.Error!linux.sigset_t {
    var current = linux.sigemptyset();
    const rc = linux.sigprocmask(linux.SIG.BLOCK, null, &current);
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) return posix.map_errno(errno);
    return current;
}

/// Verifies the calling thread blocks the signal; callers must block all threads.
pub fn require_process_blocked(kind: Kind) errors.Error!void {
    const sig = try validate_kind(kind);
    const current = try current_mask();
    if (!linux.sigismember(&current, sig)) return error.InvalidArgument;
}

pub fn process_blocked(kind: Kind) errors.Error!bool {
    const sig = try validate_kind(kind);
    const current = try current_mask();
    return linux.sigismember(&current, sig);
}

fn close_internal(fd: linux.fd_t) void {
    std.debug.assert(fd >= 0);
    const rc = linux.close(fd);
    const errno = linux.errno(rc);
    std.debug.assert(errno == .SUCCESS or errno == .INTR);
}

/// Probes signalfd availability without consuming any pending signal.
pub fn signalfd_available(kind: Kind) bool {
    const sig = validate_kind(kind) catch return false;
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    const flags: u32 = @intCast(linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
    const raw_fd = linux.signalfd(-1, &mask, flags);
    const errno = linux.errno(raw_fd);
    if (errno != .SUCCESS) return false;
    close_internal(@intCast(raw_fd));
    return true;
}

/// Drains pending process-directed signals generated while the watcher was armed.
pub fn drain_pending(kind: Kind) void {
    _ = validate_kind(kind) catch return;
    var drained: usize = 0;
    while (drained < 64) : (drained += 1) {
        switch (wait_once(kind, 0)) {
            .signal => continue,
            .timeout => return,
            .failure => return,
        }
    }
}

pub const WaitOutcome = union(enum) {
    signal,
    timeout,
    failure: errors.Failure,
};

/// Consumes one pending watched signal without changing the thread mask.
pub fn consume_pending(sig: linux.SIG) void {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    var info: linux.siginfo_t = undefined;
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        const rc = linux.syscall4(
            timedwait_number(),
            @intFromPtr(&mask),
            @intFromPtr(&info),
            @intFromPtr(&timeout),
            linux.NSIG / 8,
        );
        const errno = linux.errno(rc);
        if (errno == .SUCCESS or errno == .AGAIN) return;
        if (errno == .INTR) continue;
        return;
    }
}

fn timedwait_number() linux.SYS {
    const uses_kernel_timespec = builtin.cpu.arch == .hexagon or
        builtin.cpu.arch == .riscv32 or switch (builtin.abi) {
        .gnux32, .muslx32, .x32 => true,
        else => false,
    };
    if (comptime @hasField(linux.SYS, "rt_sigtimedwait")) {
        if (comptime uses_kernel_timespec and @hasField(linux.SYS, "rt_sigtimedwait_time64")) {
            return .rt_sigtimedwait_time64;
        }
        return .rt_sigtimedwait;
    }
    return .rt_sigtimedwait_time64;
}

/// One bounded sigtimedwait slice; callers must have the signal blocked.
pub fn wait_once(kind: Kind, timeout_ns: u64) WaitOutcome {
    const sig = validate_kind(kind) catch return .{ .failure = .{ .kind = error.NotSupported } };
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, sig);
    var info: linux.siginfo_t = undefined;
    const bounded_ns: u64 = @min(timeout_ns, std.time.ns_per_s);
    var timeout: linux.timespec = .{ .sec = 0, .nsec = @intCast(bounded_ns) };
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        const rc = linux.syscall4(
            timedwait_number(),
            @intFromPtr(&mask),
            @intFromPtr(&info),
            @intFromPtr(&timeout),
            linux.NSIG / 8,
        );
        const errno = linux.errno(rc);
        if (errno == .SUCCESS) return .signal;
        if (errno == .AGAIN) return .timeout;
        if (errno == .INTR) return .timeout;
        return .{ .failure = posix.failure_from_errno(errno) };
    }
    return .timeout;
}
