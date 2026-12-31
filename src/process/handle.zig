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
