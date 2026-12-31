//! Signal watcher handles over the loop completion phase.
//!
//! Watchers are caller-owned with a stable address until their close callback
//! returns. Callbacks run only on the loop thread in the completions phase and
//! may repeat for subsequent signal deliveries. Stop and close drain pending
//! native cancellation without invoking callbacks inline.
//!
//! Callers must quiesce signal senders across start and teardown. The default
//! `.auto` scope selects thread-directed loop-thread ownership on Linux and
//! process-wide delivery on kqueue and Windows console watchers; explicit
//! incompatible scopes are rejected before acceptance. On Linux thread scope
//! blocks only the watched loop-thread bit, process scope requires the caller
//! to block the signal in every thread, and the executor fallback requires
//! process scope with bounded caller-executor sigtimedwait slices.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_signal = @import("../platform/signal.zig");
const signal_driver = @import("../loop/signal_driver.zig");

pub const Kind = platform_signal.Kind;
pub const Scope = platform_signal.Scope;
pub const Plan = platform_signal.Plan;
pub const Options = platform_signal.Options;
pub const Event = platform_signal.Event;
pub const Capabilities = platform_signal.Capabilities;
pub const capabilities = platform_signal.capabilities;
pub const executor_fallback_supported = platform_signal.executor_fallback_supported;

pub const Status = enum(u8) {
    idle = 0,
    armed = 1,
    ready = 2,
    delivering = 3,
    cancelling = 4,
};

pub const Callback = *const fn (*Signal) void;

/// Caller-owned signal watcher; keep it stable until the close callback returns.
pub const Signal = struct {
    const Self = @This();

    handle: handle.Handle align(16) = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    kind: Kind = .interrupt,
    last_event: Event = .{},
    state: Status = .idle,
    native: platform_signal.State = .{},
    token: u64 = 0,
    generation: u32 = 0,
    work_generation: u32 = 0,
    rearm_pending: bool = false,
    rearm_attempts: u32 = 0,
    cancel_retry: bool = false,
    cancel_attempts: u32 = 0,
    pending_result_code: i32 = 0,
    pending_flags: u16 = 0,
    pending_failure: ?errors.Failure = null,
    loop_ptr: ?*anyopaque = null,
    scope: Scope = .thread,
    plan: Plan = .auto,
    last_failure_value: ?errors.Failure = null,
    work: work_mod.Work = .{},
    fallback_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fallback_pending: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    wake_fn: ?platform_signal.WakeFn = null,
    executor_lifecycle: ?*const std.atomic.Value(u8) = null,

    /// Initializes a caller-owned watcher; register and start it on the loop thread.
    pub fn init_in_place(
        self: *Self,
        callback: Callback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place(.signal, close_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn is_active(self: *const Self) bool {
        return self.state != .idle;
    }

    pub fn last_failure(self: *const Self) ?errors.Failure {
        return self.last_failure_value;
    }
};

fn SignalDriver(comptime Loop: type, comptime Backend: type) type {
    return struct {
        const Self = @This();

        pub const Executor = executor_mod.ExecutorType(Loop);

        loop: *Loop,
        executor: *Executor,

        /// Binds caller-owned loop and executor storage; no allocation occurs.
        pub fn init_in_place(self: *Self, loop: *Loop, executor: *Executor) errors.Error!void {
            if (executor.loop != loop) return error.InvalidArgument;
            self.* = .{ .loop = loop, .executor = executor };
        }

        /// Arms a watcher for one portable signal kind; callbacks are deferred.
        pub fn start(self: *Self, watcher: *Signal, kind: Kind) errors.Error!void {
            return self.start_with_options(watcher, kind, .{});
        }

        /// Arms a watcher with an explicit plan and delivery scope; senders
        /// must be quiesced across start and teardown.
        pub fn start_with_options(
            self: *Self,
            watcher: *Signal,
            kind: Kind,
            options: Options,
        ) errors.Error!void {
            return signal_driver.start(Loop, Backend, self.loop, self.executor, watcher, kind, options);
        }

        /// Stops a watcher; pending native cancellation drains on later turns.
        pub fn stop(self: *Self, watcher: *Signal) errors.Error!void {
            return signal_driver.stop(Loop, Backend, self.loop, watcher);
        }
    };
}

/// Comptime-specialized signal watcher driver over one loop and caller executor.
pub fn SignalType(comptime Loop: type) type {
    return SignalDriver(Loop, platform_signal.NativeBackend(Loop));
}

/// Comptime deterministic signal seam over the supplied loop backend hooks.
/// The backend must be the Loop backend type so every loop phase uses it.
pub fn SignalTypeWith(comptime Loop: type, comptime Backend: type) type {
    comptime {
        if (Backend != @TypeOf(@as(Loop, undefined).backend)) {
            @compileError("signal Backend must match the Loop backend type");
        }
    }
    return SignalDriver(Loop, platform_signal.NativeBackend(Loop));
}

comptime {
    std.debug.assert(@offsetOf(Signal, "handle") == 0);
}
