const std = @import("std");
const tempus = @import("tempus");

const platform_fs_event = tempus.platform.fs_event;
const EventFlags = platform_fs_event.EventFlags;
const StopOutcome = platform_fs_event.StopOutcome;
const State = platform_fs_event.State;

/// Deterministic filesystem-event backend with injected changes and cancellation.
///
/// Registrations are keyed by the loop token; tests can inject portable events,
/// readiness with stale tokens, cancel retries, and delayed cancel completion
/// without touching a kernel watcher or wall time.
pub const FakeFsEventBackend = struct {
    pub const Event = tempus.ReadyEvent;

    const capacity = 16;
    const change_capacity = 8;

    pub const InjectedChange = struct {
        flags: EventFlags = .{},
        path: []const u8 = &.{},
        result: ?tempus.Result = null,
    };

    const Registration = struct {
        token: u64 = 0,
        active: bool = false,
        cancel_pending: bool = false,
        changes: [change_capacity]InjectedChange = @splat(.{}),
        change_len: usize = 0,
        delivery_index: usize = 0,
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
    start_thread: std.Thread.Id = 0,
    start_calls: u32 = 0,
    stop_calls: u32 = 0,
    retry_cancel_calls: u32 = 0,
    finish_stop_calls: u32 = 0,
    rearm_calls: u32 = 0,
    next_event_calls: u32 = 0,
    wake_calls: u32 = 0,
    polls: u32 = 0,
    delivery_token: u64 = 0,
    last_timeout_ns: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeFsEventBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeFsEventBackend) void {
        std.debug.assert(self.active_registrations == 0);
        std.debug.assert(self.pending_cancels == 0);
        self.* = .{};
    }

    pub fn active_count(self: *const FakeFsEventBackend) u32 {
        return self.active_registrations;
    }

    pub fn pending_cancel_count(self: *const FakeFsEventBackend) u32 {
        return self.pending_cancels;
    }

    pub fn poll_event_limit(_: *const FakeFsEventBackend) u32 {
        return capacity;
    }

    fn find_any(self: *FakeFsEventBackend, token: u64) ?*Registration {
        for (&self.registrations) |*registration| {
            if (!registration.active and !registration.cancel_pending) continue;
            if (registration.token != token) continue;
            return registration;
        }
        return null;
    }

    fn push_ready(self: *FakeFsEventBackend, event: Event) tempus.Error!void {
        if (self.event_len >= capacity) return error.QueueFull;
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    fn deactivate(self: *FakeFsEventBackend, registration: *Registration) void {
        if (registration.cancel_pending) {
            std.debug.assert(self.pending_cancels > 0);
            self.pending_cancels -= 1;
        }
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;
        const generation_token = registration.token;
        registration.* = .{ .token = generation_token };
    }

    pub fn fs_event_validate(self: *const FakeFsEventBackend) tempus.Error!void {
        if (!self.supported) return error.NotSupported;
    }

    pub fn fs_event_start(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
        buffer: []u8,
    ) tempus.Result {
        _ = state;
        _ = buffer;
        self.start_calls += 1;
        self.start_thread = std.Thread.getCurrentId();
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
            registration.* = .{ .token = token, .active = true };
            self.active_registrations += 1;
            return .{ .progress = .{ .amount = 0 } };
        }
        return .{ .failure = .{ .kind = error.QueueFull } };
    }

    fn begin_cancel(self: *FakeFsEventBackend, token: u64) StopOutcome {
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

    pub fn fs_event_stop(
        self: *FakeFsEventBackend,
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

    pub fn fs_event_retry_cancel(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
    ) tempus.Error!StopOutcome {
        _ = state;
        self.retry_cancel_calls += 1;
        return self.begin_cancel(token);
    }

    pub fn fs_event_finish_stop(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
    ) void {
        _ = state;
        self.finish_stop_calls += 1;
        const registration = self.find_any(token) orelse return;
        if (!registration.cancel_pending) return;
        self.deactivate(registration);
    }

    pub fn fs_event_rearm(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
        buffer: []u8,
    ) tempus.Result {
        _ = state;
        _ = buffer;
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
        return .{ .progress = .{ .amount = 0 } };
    }

    pub fn fs_event_begin_delivery(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
        pending_result_code: i32,
        pending_flags: u16,
    ) void {
        _ = state;
        _ = pending_result_code;
        _ = pending_flags;
        self.delivery_token = token;
    }

    pub fn fs_event_next(
        self: *FakeFsEventBackend,
        state: *State,
        token: u64,
        pending_result_code: i32,
        pending_flags: u16,
        buffer: []u8,
        name_buffer: []u8,
        event_out: *platform_fs_event.Event,
    ) platform_fs_event.NextOutcome {
        _ = state;
        _ = pending_result_code;
        _ = pending_flags;
        _ = buffer;
        self.next_event_calls += 1;
        if (self.next_failure) |failure| {
            self.next_failure = null;
            return .{ .failure = failure };
        }
        if (self.delivery_token != token) return .none;
        const registration = self.find_any(token) orelse return .none;
        if (registration.delivery_index >= registration.change_len) return .none;
        const change = registration.changes[registration.delivery_index];
        registration.delivery_index += 1;
        if (change.path.len > name_buffer.len) {
            return .{ .failure = .{ .kind = error.BufferTooSmall } };
        }
        @memcpy(name_buffer[0..change.path.len], change.path);
        event_out.* = .{
            .flags = change.flags,
            .path = name_buffer[0..change.path.len],
        };
        if (change.result) |result| event_out.result = result;
        return .event;
    }

    pub fn inject_change(
        self: *FakeFsEventBackend,
        token: u64,
        change: InjectedChange,
    ) tempus.Error!void {
        const registration = self.find_any(token) orelse return error.InvalidArgument;
        if (!registration.active) return error.InvalidArgument;
        if (registration.change_len >= change_capacity) return error.QueueFull;
        registration.changes[registration.change_len] = change;
        registration.change_len += 1;
        try self.push_ready(.{ .token = token, .result_code = 0 });
    }

    pub fn inject_ready(self: *FakeFsEventBackend, token: u64, result_code: i32) tempus.Error!void {
        try self.push_ready(.{ .token = token, .result_code = result_code });
    }

    pub fn inject_cancel_complete(self: *FakeFsEventBackend, token: u64) tempus.Error!void {
        var event: Event = .{ .token = token, .result_code = -125 };
        event.set_flags(.{ .canceled = true });
        try self.push_ready(event);
    }

    pub fn poll(self: *FakeFsEventBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(self: *FakeFsEventBackend) void {
        self.wake_calls += 1;
    }
};
