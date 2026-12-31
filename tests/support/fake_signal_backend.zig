const std = @import("std");
const tempus = @import("tempus");

const platform_signal = tempus.platform.signal;
const Kind = platform_signal.Kind;
const StopOutcome = platform_signal.StopOutcome;
const State = platform_signal.State;

/// Deterministic signal watcher backend with injected deliveries and faults.
///
/// Registrations are keyed by loop token; tests inject portable signal events,
/// stale tokens, failures, and delayed cancellation without OS signal traffic.
pub const FakeSignalBackend = struct {
    pub const Event = tempus.ReadyEvent;

    const capacity = 32;
    const event_capacity = 20;

    pub const InjectedEvent = struct {
        count: u32 = 1,
        result: ?tempus.Result = null,
    };

    const Registration = struct {
        token: u64 = 0,
        kind: Kind = .interrupt,
        active: bool = false,
        cancel_pending: bool = false,
        events: [event_capacity]InjectedEvent = @splat(.{}),
        event_len: usize = 0,
    };

    registrations: [capacity]Registration = @splat(.{}),
    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    active_registrations: u32 = 0,
    pending_cancels: u32 = 0,
    supported: bool = true,
    async_cancel: bool = false,
    fail_start_error: ?tempus.Error = null,
    fail_start_failure: ?tempus.Failure = null,
    fail_rearm_queue_full: u32 = 0,
    fail_rearm_failure: ?tempus.Failure = null,
    next_failure: ?tempus.Failure = null,
    fail_cancel_queue_full: u32 = 0,
    validate_calls: u32 = 0,
    start_calls: u32 = 0,
    stop_calls: u32 = 0,
    retry_cancel_calls: u32 = 0,
    finish_stop_calls: u32 = 0,
    rearm_calls: u32 = 0,
    next_event_calls: u32 = 0,
    begin_delivery_calls: u32 = 0,
    wake_calls: u32 = 0,
    polls: u32 = 0,
    delivery_token: u64 = 0,
    last_timeout_ns: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeSignalBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeSignalBackend) void {
        std.debug.assert(self.active_registrations == 0);
        std.debug.assert(self.pending_cancels == 0);
        self.* = .{};
    }

    pub fn active_count(self: *const FakeSignalBackend) u32 {
        return self.active_registrations;
    }

    pub fn pending_cancel_count(self: *const FakeSignalBackend) u32 {
        return self.pending_cancels;
    }

    pub fn poll_event_limit(_: *const FakeSignalBackend) u32 {
        return capacity;
    }

    fn find_any(self: *FakeSignalBackend, token: u64) ?*Registration {
        for (&self.registrations) |*registration| {
            if (!registration.active and !registration.cancel_pending) continue;
            if (registration.token != token) continue;
            return registration;
        }
        return null;
    }

    fn push_ready(self: *FakeSignalBackend, event: Event) tempus.Error!void {
        if (self.event_len >= capacity) return error.QueueFull;
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    fn deactivate(self: *FakeSignalBackend, registration: *Registration) void {
        if (registration.cancel_pending) {
            std.debug.assert(self.pending_cancels > 0);
            self.pending_cancels -= 1;
        }
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;
        const generation_token = registration.token;
        registration.* = .{ .token = generation_token };
    }

    pub fn signal_validate(self: *FakeSignalBackend, kind: Kind) tempus.Error!void {
        self.validate_calls += 1;
        _ = kind;
        if (!self.supported) return error.NotSupported;
    }

    pub fn signal_start(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
        kind: Kind,
    ) tempus.Result {
        _ = state;
        self.start_calls += 1;
        if (self.fail_start_failure) |failure| {
            self.fail_start_failure = null;
            return .{ .failure = failure };
        }
        if (self.fail_start_error) |err| {
            self.fail_start_error = null;
            return .{ .failure = .{ .kind = err } };
        }
        if (!self.supported) return .{ .failure = .{ .kind = error.NotSupported } };
        if (self.find_any(token) != null) return .{ .failure = .{ .kind = error.AlreadyExists } };
        for (&self.registrations) |*registration| {
            if (registration.active or registration.cancel_pending) continue;
            registration.* = .{ .token = token, .kind = kind, .active = true };
            self.active_registrations += 1;
            return .{ .progress = .{ .amount = 0 } };
        }
        return .{ .failure = .{ .kind = error.QueueFull } };
    }

    pub fn signal_discard(self: *FakeSignalBackend, state: *State) void {
        _ = state;
        _ = self;
    }

    fn begin_cancel(self: *FakeSignalBackend, token: u64) StopOutcome {
        const registration = self.find_any(token) orelse return .stopped;
        if (registration.cancel_pending) return .cancelling;
        if (self.fail_cancel_queue_full > 0) {
            self.fail_cancel_queue_full -= 1;
            return .cancel_retry;
        }
        registration.cancel_pending = true;
        self.pending_cancels += 1;
        return .cancelling;
    }

    pub fn signal_stop(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
        completed: bool,
    ) tempus.Error!StopOutcome {
        _ = state;
        self.stop_calls += 1;
        const registration = self.find_any(token) orelse return .stopped;
        if (completed or !self.async_cancel) {
            self.deactivate(registration);
            return .stopped;
        }
        return self.begin_cancel(token);
    }

    pub fn signal_retry_cancel(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
    ) tempus.Error!StopOutcome {
        _ = state;
        self.retry_cancel_calls += 1;
        return self.begin_cancel(token);
    }

    pub fn signal_finish_stop(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
    ) void {
        _ = state;
        self.finish_stop_calls += 1;
        const registration = self.find_any(token) orelse return;
        self.deactivate(registration);
    }

    pub fn signal_rearm(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
    ) tempus.Result {
        _ = state;
        self.rearm_calls += 1;
        if (self.fail_rearm_queue_full > 0) {
            self.fail_rearm_queue_full -= 1;
            return .{ .failure = .{ .kind = error.QueueFull } };
        }
        if (self.fail_rearm_failure) |failure| {
            self.fail_rearm_failure = null;
            return .{ .failure = failure };
        }
        const registration = self.find_any(token) orelse {
            return .{ .failure = .{ .kind = error.InvalidArgument } };
        };
        if (!registration.active) return .{ .failure = .{ .kind = error.InvalidArgument } };
        if (registration.event_len > 0) {
            self.push_ready(.{ .token = token, .result_code = 0 }) catch {
                return .{ .failure = .{ .kind = error.QueueFull } };
            };
        }
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn signal_begin_delivery(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
        pending_result_code: i32,
        pending_flags: u16,
    ) void {
        _ = state;
        _ = pending_result_code;
        _ = pending_flags;
        self.begin_delivery_calls += 1;
        self.delivery_token = token;
    }

    pub fn signal_next(
        self: *FakeSignalBackend,
        state: *State,
        token: u64,
        pending_result_code: i32,
        pending_flags: u16,
        event_out: *platform_signal.Event,
    ) platform_signal.NextOutcome {
        _ = state;
        _ = pending_flags;
        self.next_event_calls += 1;
        if (self.next_failure) |failure| {
            self.next_failure = null;
            return .{ .failure = failure };
        }
        if (pending_result_code < 0) {
            const code: u32 = @intCast(-@as(i64, pending_result_code));
            return .{ .failure = .{
                .kind = error.Os,
                .os = .{ .domain = .posix, .value = code },
            } };
        }
        if (self.delivery_token != token) return .none;
        const registration = self.find_any(token) orelse return .none;
        if (registration.event_len == 0) return .none;
        const change = registration.events[0];
        var index: usize = 1;
        while (index < registration.event_len) : (index += 1) {
            registration.events[index - 1] = registration.events[index];
        }
        registration.event_len -= 1;
        if (change.result) |result| {
            switch (result) {
                .failure => |failure| return .{ .failure = failure },
                .progress => {},
            }
        }
        event_out.* = .{ .kind = registration.kind, .count = change.count };
        return .event;
    }

    pub fn inject_event(
        self: *FakeSignalBackend,
        token: u64,
        change: InjectedEvent,
    ) tempus.Error!void {
        const registration = self.find_any(token) orelse return error.InvalidArgument;
        if (!registration.active) return error.InvalidArgument;
        if (registration.event_len >= event_capacity) return error.QueueFull;
        registration.events[registration.event_len] = change;
        registration.event_len += 1;
        try self.push_ready(.{ .token = token, .result_code = 0 });
    }

    pub fn inject_signal(self: *FakeSignalBackend, token: u64, count: u32) tempus.Error!void {
        try self.inject_event(token, .{ .count = count });
    }

    pub fn inject_result(
        self: *FakeSignalBackend,
        token: u64,
        result: tempus.Result,
    ) tempus.Error!void {
        try self.inject_event(token, .{ .result = result });
    }

    pub fn inject_ready(self: *FakeSignalBackend, token: u64, result_code: i32) tempus.Error!void {
        try self.push_ready(.{ .token = token, .result_code = result_code });
    }

    pub fn inject_cancel_complete(self: *FakeSignalBackend, token: u64) tempus.Error!void {
        var event: Event = .{ .token = token, .result_code = -125 };
        event.set_flags(.{ .canceled = true });
        try self.push_ready(event);
    }

    pub fn poll(self: *FakeSignalBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(self: *FakeSignalBackend) void {
        self.wake_calls += 1;
    }
};
