//! Caller-owned process handle, event, and option types.
//!
//! Spawn and adopt input/scratch are borrowed until completion or close.
//! Callbacks run only on the loop thread in the completions phase. Successful
//! POSIX adoption reaps normal exit exclusively; rejected adoption keeps
//! caller ownership, and adopted cancel/close never kills or reaps the child.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request_mod = @import("../core/request.zig");
const work_mod = @import("../executor/work.zig");
const platform_process = @import("../platform/process.zig");
const token_mod = @import("../loop/process_driver/token.zig");

pub const NativeId = platform_process.NativeId;
pub const ExitStatus = platform_process.ExitStatus;
pub const CancelOutcome = request_mod.CancelOutcome;

pub const Status = enum(u8) {
    idle = 0,
    spawning = 1,
    watching = 2,
    ready = 3,
    delivering = 4,
    cancelling = 5,
};

pub const Options = struct {
    executable: []const u8 = &.{},
    argv: []const []const u8 = &.{},
};

pub const Event = struct {
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
    exit: ExitStatus = .{},
    spawned: bool = false,
};

/// Retained ownership record for a spawned child whose bounded cleanup
/// retries were exhausted. The record exposes the native PID or Windows HANDLE
/// and the preserved typed raw failure; callers resolve it with driver
/// `retry_cleanup` (nonblocking terminate/reap) or `take_cleanup` (take the
/// native reference) before reusing the Process handle.
pub const CleanupRecord = struct {
    failure: errors.Failure,
    pid: ?u32 = null,
    handle: ?*anyopaque = null,
};

pub const Callback = *const fn (*Process) void;

/// Caller-owned process handle; keep it stable until its close callback returns.
pub const Process = struct {
    handle: handle.Handle align(32) = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    seam_data: ?*anyopaque = null,
    state: Status = .idle,
    last_event: Event = .{},
    last_failure: ?errors.Failure = null,
    options: Options = .{},
    scratch: []u8 = &.{},
    native: platform_process.State = .{},
    token: u64 = 0,
    generation: u32 = 0,
    adopted: bool = false,
    stop_requested: bool = false,
    cancel_requested: bool = false,
    pending_failure: ?errors.Failure = null,
    pending_cancel: bool = false,
    cancel_retry: bool = false,
    wait_submit_pending: bool = false,
    cleanup_pending: bool = false,
    cleanup_attempts: u32 = 0,
    cleanup_exhausted: bool = false,
    cleanup_failure: ?errors.Failure = null,
    wait_active: bool = false,
    stop_attempts: u32 = 0,
    terminate_sent: bool = false,
    no_reap_ready: bool = false,
    pid_value: u32 = 0,
    has_pid: bool = false,
    flags: platform_process.WaitFlags = .{},
    executor: ?*anyopaque = null,
    wait_worker: ?work_mod.WorkFn = null,
    wait_policy: ?*const fn (*const platform_process.State) bool = null,
    spawn_work: work_mod.Work = .{},
    wait_work: work_mod.Work = .{},

    /// Initializes a caller-owned handle; register and start it on the loop thread.
    pub fn init_in_place(
        self: *Process,
        callback: Callback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place(.process, close_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn is_active(self: *const Process) bool {
        return self.state != .idle;
    }

    pub fn result(self: *const Process) errors.Result {
        return self.last_event.result;
    }

    pub fn exit_status(self: *const Process) ExitStatus {
        return self.last_event.exit;
    }

    pub fn pid(self: *const Process) ?u32 {
        return if (self.has_pid) self.pid_value else null;
    }

    /// Returns the retained cleanup record after bounded cleanup exhaustion.
    /// The native PID/HANDLE and raw failure stay available even after close
    /// until caller recovery or `take_cleanup` releases ownership.
    pub fn cleanup_record(self: *const Process) ?CleanupRecord {
        if (!self.cleanup_exhausted) return null;
        const failure_value: errors.Failure = self.cleanup_failure orelse errors.Failure{ .kind = error.Busy };
        const pid_value: ?u32 = if (self.native.process_id != 0)
            self.native.process_id
        else if (self.native.pid > 0)
            @intCast(self.native.pid)
        else
            null;
        const handle_value: ?*anyopaque = if (self.native.handle != 0)
            @ptrFromInt(self.native.handle)
        else
            null;
        return .{ .failure = failure_value, .pid = pid_value, .handle = handle_value };
    }
};

comptime {
    std.debug.assert(@offsetOf(Process, "handle") == 0);
}

fn from_field_pointer(address: usize) *Process {
    return @ptrFromInt(address);
}

pub fn from_handle(h: *handle.Handle) *Process {
    std.debug.assert(@intFromPtr(h) >= @offsetOf(Process, "handle"));
    return from_field_pointer(@intFromPtr(h) - @offsetOf(Process, "handle"));
}

pub fn from_spawn_work(w: *work_mod.Work) *Process {
    std.debug.assert(@intFromPtr(w) >= @offsetOf(Process, "spawn_work"));
    return from_field_pointer(@intFromPtr(w) - @offsetOf(Process, "spawn_work"));
}

pub fn from_wait_work(w: *work_mod.Work) *Process {
    std.debug.assert(@intFromPtr(w) >= @offsetOf(Process, "wait_work"));
    return from_field_pointer(@intFromPtr(w) - @offsetOf(Process, "wait_work"));
}

pub fn reset_wait_flags(flags: *platform_process.WaitFlags) void {
    flags.cancel.store(false, .release);
    flags.stop.store(false, .release);
    flags.lifecycle = null;
    flags.terminate_on_stop = true;
}

pub fn clear_runtime(process: *Process) void {
    const generation = token_mod.next_generation(process.generation);
    process.state = .idle;
    process.options = .{};
    process.scratch = &.{};
    process.native = .{};
    process.token = 0;
    process.generation = generation;
    process.adopted = false;
    process.stop_requested = false;
    process.cancel_requested = false;
    process.pending_failure = null;
    process.pending_cancel = false;
    process.cancel_retry = false;
    process.wait_submit_pending = false;
    process.cleanup_pending = false;
    process.cleanup_attempts = 0;
    process.cleanup_exhausted = false;
    process.cleanup_failure = null;
    process.wait_active = false;
    process.stop_attempts = 0;
    process.terminate_sent = false;
    process.no_reap_ready = false;
    process.pid_value = 0;
    process.has_pid = false;
    process.executor = null;
    process.wait_worker = null;
    process.wait_policy = null;
    reset_wait_flags(&process.flags);
}

/// Clears transient runtime fields after exhaustion while preserving the
/// retained cleanup record and native child ownership. If a callback already
/// resolved or took the record, falls back to a full clear.
pub fn clear_runtime_keep_cleanup(process: *Process) void {
    if (!process.cleanup_exhausted) {
        clear_runtime(process);
        return;
    }
    const native = process.native;
    const terminate_sent = process.terminate_sent;
    const cleanup_failure_value = process.cleanup_failure;
    clear_runtime(process);
    process.native = native;
    process.terminate_sent = terminate_sent;
    process.cleanup_exhausted = true;
    process.cleanup_failure = cleanup_failure_value;
}

pub fn reset_for_start(process: *Process) void {
    clear_runtime(process);
    process.last_event = .{};
    process.last_failure = null;
}

pub fn assign_new_token(process: *Process) errors.Error!void {
    const generation = token_mod.next_generation(process.generation);
    const index = process.handle.slot.index;
    if (index > token_mod.index_max) return error.QueueFull;
    process.generation = generation;
    process.token = token_mod.encode(index, generation);
}
