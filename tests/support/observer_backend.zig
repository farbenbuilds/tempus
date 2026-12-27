const std = @import("std");
const tempus = @import("tempus");

/// Deterministic persistent-registration backend for observer and poll tests.
///
/// Registrations are generation tagged and events are queued explicitly so
/// stale-token, close, and readiness ordering can be driven without wall time.
pub const FakeObserverBackend = struct {
    pub const Event = tempus.ReadyEvent;
    pub const Fd = u32;
    pub const Interest = tempus.Interest;

    const capacity = 16;
    const RegistrationId = tempus.platform.contract.RegistrationId;

    const Slot = struct {
        token: u64 = 0,
        fd: u32 = 0,
        interest: Interest = .{},
        active: bool = false,
        armed: bool = true,
        generation: u32 = 0,
    };

    slots: [capacity]Slot = @splat(.{}),
    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    active_registrations: u32 = 0,
    register_calls: u32 = 0,
    update_calls: u32 = 0,
    unregister_calls: u32 = 0,
    polls: u32 = 0,
    wake_count: u32 = 0,
    last_token: u64 = 0,
    last_timeout_ns: ?u64 = null,
    consume_on_poll: bool = true,
    persistent_mode: bool = true,
    fail_register: bool = false,
    fail_update: bool = false,
    fail_update_errors: u32 = 0,
    fail_update_queue_full: u32 = 0,
    fail_watch_queue_full: u32 = 0,
    fail_cancel_queue_full: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeObserverBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeObserverBackend) void {
        std.debug.assert(self.active_registrations == 0);
        self.* = .{};
    }

    pub fn poll_observer_fd_supported(self: *const FakeObserverBackend) bool {
        return self.persistent_mode;
    }

    pub fn poll_event_limit(_: *const FakeObserverBackend) u32 {
        return capacity;
    }

    fn next_generation(current: u32) u32 {
        const next = current +% 1;
        return if (next == 0) 1 else next;
    }

    fn resolve(self: *FakeObserverBackend, id: RegistrationId) ?*Slot {
        if (!id.is_valid()) return null;
        const index: usize = @intCast(id.index);
        if (index >= capacity) return null;
        const slot = &self.slots[index];
        if (!slot.active or slot.generation != id.generation) return null;
        return slot;
    }

    pub fn register_fd(
        self: *FakeObserverBackend,
        fd: Fd,
        interest: Interest,
        token: u64,
    ) tempus.Error!RegistrationId {
        self.register_calls += 1;
        if (self.fail_register) return error.Os;
        if (fd == 0) return error.InvalidArgument;
        if (!interest.readable and !interest.writable) return error.InvalidArgument;
        for (self.slots) |slot| {
            if (slot.active and slot.fd == fd) return error.AlreadyExists;
            if (slot.active and slot.token == token) return error.AlreadyExists;
        }
        if (self.active_registrations >= capacity) return error.QueueFull;
        for (&self.slots, 0..) |*slot, index| {
            if (slot.active) continue;
            const generation = next_generation(slot.generation);
            slot.* = .{
                .token = token,
                .fd = fd,
                .interest = interest,
                .active = true,
                .armed = true,
                .generation = generation,
            };
            self.active_registrations += 1;
            self.last_token = token;
            return .{ .index = @intCast(index), .generation = generation };
        }
        return error.QueueFull;
    }

    pub fn update_fd(
        self: *FakeObserverBackend,
        id: RegistrationId,
        interest: Interest,
    ) tempus.Error!void {
        self.update_calls += 1;
        if (self.fail_update) return error.Os;
        if (self.fail_update_errors > 0) {
            self.fail_update_errors -= 1;
            return error.Os;
        }
        if (self.fail_update_queue_full > 0) {
            self.fail_update_queue_full -= 1;
            return error.QueueFull;
        }
        const slot = self.resolve(id) orelse return error.InvalidArgument;
        if (!interest.readable and !interest.writable) return error.InvalidArgument;
        slot.interest = interest;
        slot.armed = true;
    }

    pub fn unregister_fd(self: *FakeObserverBackend, id: RegistrationId) tempus.Error!void {
        const slot = self.resolve(id) orelse return error.InvalidArgument;
        self.unregister_calls += 1;
        slot.active = false;
        slot.armed = false;
        slot.token = 0;
        slot.interest = .{};
        slot.generation = next_generation(slot.generation);
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;
    }

    pub fn cancel(self: *FakeObserverBackend, id: RegistrationId) tempus.Error!void {
        const slot = self.resolve(id) orelse return error.InvalidArgument;
        try self.push(slot.token, .{}, .{ .canceled = true }, -@as(i32, 125));
        try self.unregister_fd(id);
    }

    pub fn token_for_fd(self: *const FakeObserverBackend, fd: Fd) ?u64 {
        for (self.slots) |slot| {
            if (slot.active and slot.fd == fd) return slot.token;
        }
        return null;
    }

    pub fn interest_for_fd(self: *const FakeObserverBackend, fd: Fd) ?Interest {
        for (self.slots) |slot| {
            if (slot.active and slot.fd == fd) return slot.interest;
        }
        return null;
    }

    pub fn push(
        self: *FakeObserverBackend,
        token: u64,
        interest: Interest,
        flags: tempus.ReadyFlags,
        result_code: i32,
    ) tempus.Error!void {
        if (self.event_len >= capacity) return error.QueueFull;
        var event: Event = .{ .token = token, .result_code = result_code };
        event.set_interest(interest);
        event.set_flags(flags);
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    pub fn inject(
        self: *FakeObserverBackend,
        token: u64,
        interest: Interest,
    ) tempus.Error!void {
        try self.push(token, interest, .{}, 0);
    }

    pub fn poll(self: *FakeObserverBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        const result = self.events[0..self.event_len];
        if (!self.persistent_mode) self.complete_oneshots(result);
        if (self.consume_on_poll) self.event_len = 0;
        return result;
    }

    fn complete_oneshots(self: *FakeObserverBackend, events: []const Event) void {
        for (events) |event| {
            for (&self.slots) |*slot| {
                if (!slot.active or slot.token != event.token) continue;
                slot.active = false;
                slot.armed = false;
                slot.token = 0;
                slot.interest = .{};
                slot.generation = next_generation(slot.generation);
                std.debug.assert(self.active_registrations > 0);
                self.active_registrations -= 1;
            }
        }
    }

    pub fn wake(self: *FakeObserverBackend) void {
        self.wake_count += 1;
    }

    pub fn watch_fd(self: *FakeObserverBackend, fd: Fd, interest: Interest, token: u64) tempus.Error!void {
        if (self.fail_watch_queue_full > 0) {
            self.fail_watch_queue_full -= 1;
            return error.QueueFull;
        }
        _ = try self.register_fd(fd, interest, token);
    }

    pub fn submit_read(
        self: *FakeObserverBackend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        _ = self;
        _ = fd;
        _ = buf;
        _ = offset;
        _ = token;
        return error.NotSupported;
    }

    pub fn cancel_token(self: *FakeObserverBackend, token: u64) tempus.Error!void {
        if (self.fail_cancel_queue_full > 0) {
            self.fail_cancel_queue_full -= 1;
            return error.QueueFull;
        }
        for (self.slots, 0..) |slot, index| {
            if (!slot.active or slot.token != token) continue;
            const id: RegistrationId = .{ .index = @intCast(index), .generation = slot.generation };
            try self.cancel(id);
            return;
        }
        return error.InvalidArgument;
    }

    pub fn finish_token(self: *FakeObserverBackend, token: u64) tempus.Error!void {
        for (self.slots, 0..) |slot, index| {
            if (!slot.active or slot.token != token) continue;
            const id: RegistrationId = .{ .index = @intCast(index), .generation = slot.generation };
            try self.unregister_fd(id);
            return;
        }
    }

    pub fn event_result(self: *const FakeObserverBackend, event: Event) tempus.Result {
        _ = self;
        if (event.get_flags().canceled) {
            return .{ .failure = .{ .kind = error.Canceled } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }
        return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = @intCast(-@as(i64, event.result_code)) },
        } };
    }
};
