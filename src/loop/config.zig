//! Loop configuration, phase observation, and pure scheduling predicates.

const std = @import("std");
const errors = @import("../core/error.zig");

/// Observable loop iteration categories in execution order.
pub const Phase = enum(u8) {
    update_time = 0,
    timers = 1,
    idle = 2,
    prepare = 3,
    poll = 4,
    completions = 5,
    check = 6,
    close = 7,
};

/// Cold observation hook for phase-order tests; not a platform dispatch table.
pub const PhaseHook = *const fn (?*anyopaque, Phase) void;

/// Loop capacities, per-phase batch bounds, and optional observation hook.
pub const Config = struct {
    handle_capacity_max: u32 = 64,
    timer_capacity_max: u32 = 64,
    completion_capacity_max: u32 = 64,
    op_capacity_max: u32 = 64,
    stream_op_capacity_max: u32 = 64,
    timer_batch_max: u32 = 32,
    idle_batch_max: u32 = 32,
    prepare_batch_max: u32 = 32,
    poll_event_batch_max: u32 = 64,
    completion_batch_max: u32 = 32,
    check_batch_max: u32 = 32,
    async_batch_max: u32 = 32,
    close_batch_max: u32 = 32,
    phase_hook: ?PhaseHook = null,
    phase_hook_context: ?*anyopaque = null,

    /// Rejects zero capacities and zero batch budgets so every bound is explicit.
    pub fn validate(self: Config) errors.Error!void {
        const zero = self.handle_capacity_max == 0 or self.timer_capacity_max == 0 or
            self.completion_capacity_max == 0 or self.op_capacity_max == 0 or
            self.stream_op_capacity_max == 0 or self.timer_batch_max == 0 or self.idle_batch_max == 0 or
            self.prepare_batch_max == 0 or self.poll_event_batch_max == 0 or
            self.completion_batch_max == 0 or self.check_batch_max == 0 or
            self.async_batch_max == 0 or self.close_batch_max == 0;
        if (zero) return error.InvalidArgument;
    }
};

/// Poll wait derived from loop run mode, pending state, and the earliest timer.
pub fn derive_poll_timeout_ns(
    run_now: bool,
    stop_requested: bool,
    has_pending_completions: bool,
    has_closing_handles: bool,
    next_timer_timeout_ns: ?u64,
) ?u64 {
    if (run_now or stop_requested or has_pending_completions or has_closing_handles) return 0;
    return next_timer_timeout_ns;
}

/// The loop stays alive while referenced externally, handles are alive, or requests pend.
pub fn is_alive_state(loop_ref_count: u32, alive_handles: u32, pending_requests: u32) bool {
    return loop_ref_count > 0 or alive_handles > 0 or pending_requests > 0;
}

pub fn has_all_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") and @hasDecl(Backend, "Interest") and
        @hasDecl(Backend, "watch_fd") and @hasDecl(Backend, "submit_read") and
        @hasDecl(Backend, "cancel_token") and @hasDecl(Backend, "finish_token") and
        @hasDecl(Backend, "event_result") and @hasDecl(Backend, "poll_event_limit");
}

pub fn has_write_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "submit_write");
}

pub fn has_any_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") or @hasDecl(Backend, "Interest") or
        @hasDecl(Backend, "watch_fd") or @hasDecl(Backend, "submit_read") or
        @hasDecl(Backend, "submit_write") or
        @hasDecl(Backend, "cancel_token") or @hasDecl(Backend, "finish_token") or
        @hasDecl(Backend, "event_result");
}

comptime {
    std.debug.assert(@sizeOf(Phase) == 1);
    std.debug.assert(@backingInt(Phase.update_time) == 0 and @backingInt(Phase.close) == 7);
}
