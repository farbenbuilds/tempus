//! Linux epoll and eventfd readiness backend.
//!
//! All storage is allocated once at init. Registrations use generation-tagged
//! dense slots, and cancellation queues a deferred ready event instead of
//! invoking any callback inline.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const wake_gate_mod = @import("wake_gate.zig");
const fault_mod = @import("epoll_fault.zig");
const metrics_mod = @import("../loop/metrics.zig");

const linux = std.os.linux;

pub const RegistrationId = contract.RegistrationId;

const slot_unused: u8 = 0;

const slot_registered: u8 = 1;

const wake_retry_max: usize = 8;

const wake_drain_max: usize = 4;

const max_registrations_limit: u32 = 1 << 24;

/// Fixed capacities for the epoll backend; per-operation work never allocates.
pub const Config = struct {
    max_registrations: u32 = 1024,
    event_batch_max: u32 = 64,

    pub fn validate(self: Config) errors.Error!void {
        if (self.max_registrations == 0 or self.max_registrations > max_registrations_limit) {
            return error.InvalidArgument;
        }
        if (self.event_batch_max == 0) return error.InvalidArgument;
    }
};

/// Hot per-registration slot stored in the backend's contiguous slot array.
pub const HotSlot = extern struct {
    token: u64 align(8),
    generation: u32,
    fd: i32,
    interest: u8,
    state: u8,
    /// Persistent stream sockets use edge-triggered registration without oneshot.
    edge: bool,
    reserved: u8,
};

comptime {
    std.debug.assert(@sizeOf(HotSlot) == 24);
    std.debug.assert(@alignOf(HotSlot) == 8);
    std.debug.assert(@offsetOf(HotSlot, "token") == 0);
    std.debug.assert(@offsetOf(HotSlot, "generation") == 8);
    std.debug.assert(@offsetOf(HotSlot, "fd") == 12);
    std.debug.assert(@offsetOf(HotSlot, "interest") == 16);
    std.debug.assert(@offsetOf(HotSlot, "state") == 17);
    std.debug.assert(@offsetOf(HotSlot, "edge") == 18);
    std.debug.assert(@offsetOf(HotSlot, "reserved") == 19);
}

fn close_internal(fd: linux.fd_t) void {
    std.debug.assert(fd >= 0);
    const rc = linux.close(fd);
    const errno = linux.errno(rc);
    // Linux closes the descriptor even when interrupted; EBADF signals a bug.
    std.debug.assert(errno == .SUCCESS or errno == .INTR);
}

fn validate_interest(interest: contract.Interest) errors.Error!void {
    if (!interest.readable and !interest.writable) return error.InvalidArgument;
}

fn epoll_mask(interest: contract.Interest, edge: bool) u32 {
    var mask: u32 = 0;
    if (interest.readable) mask |= linux.EPOLL.IN;
    if (interest.writable) mask |= linux.EPOLL.OUT;
    if (interest.rdhup) mask |= linux.EPOLL.RDHUP;
    if (edge) {
        std.debug.assert(!interest.oneshot);
        mask |= linux.EPOLL.ET;
    } else if (interest.oneshot) {
        mask |= linux.EPOLL.ONESHOT;
    }
    return mask;
}

fn translate_events(raw_events: u32) contract.Interest {
    var interest: contract.Interest = .{};
    if ((raw_events & linux.EPOLL.IN) != 0) interest.readable = true;
    if ((raw_events & linux.EPOLL.OUT) != 0) interest.writable = true;
    if ((raw_events & linux.EPOLL.ERR) != 0) interest.error_event = true;
    if ((raw_events & linux.EPOLL.HUP) != 0) interest.hangup = true;
    if ((raw_events & linux.EPOLL.RDHUP) != 0) interest.rdhup = true;
    return interest;
}

fn clear_slot(slot: *HotSlot) void {
    std.debug.assert(slot.state == slot_registered);
    const generation = RegistrationId.next_generation(slot.generation);
    slot.* = .{
        .token = 0,
        .generation = generation,
        .fd = -1,
        .interest = 0,
        .state = slot_unused,
        .edge = false,
        .reserved = 0,
    };
}

/// Linux epoll fallback backend driven by a single epoll descriptor and eventfd.
pub const EpollBackend = struct {
    pub const Event = contract.ReadyEvent;

    gpa: std.mem.Allocator,
    epoll_fd: linux.fd_t,
    wake_fd: linux.fd_t,
    config: Config,
    slots: []HotSlot,
    raw_events: []linux.epoll_event,
    ready_events: []contract.ReadyEvent,
    cancel_queue: []contract.ReadyEvent,
    cancel_head: u32,
    cancel_len: u32,
    active_registrations: u32,
    counters: metrics_mod.BackendCounters = .{},
    wake_gate: wake_gate_mod.WakeGate = .{},
    wake_metrics: wake_gate_mod.WakeMetrics = .{},
    faults: fault_mod.Faults = .{},

    pub fn init(gpa: std.mem.Allocator) errors.Error!EpollBackend {
        return init_with_config(gpa, .{});
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: Config) errors.Error!EpollBackend {
        try config.validate();

        const epoll_raw = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        const epoll_errno = linux.errno(epoll_raw);
        if (epoll_errno != .SUCCESS) return posix.map_errno(epoll_errno);
        const epoll_fd: linux.fd_t = @intCast(epoll_raw);
        errdefer close_internal(epoll_fd);

        const wake_raw = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        const wake_errno = linux.errno(wake_raw);
        if (wake_errno != .SUCCESS) return posix.map_errno(wake_errno);
        const wake_fd: linux.fd_t = @intCast(wake_raw);
        errdefer close_internal(wake_fd);

        var wake_event: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = contract.UserData.encode(0, 0, .wake) },
        };

        const ctl_rc = linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_ADD, wake_fd, &wake_event);
        const ctl_errno = linux.errno(ctl_rc);
        if (ctl_errno != .SUCCESS) return posix.map_errno(ctl_errno);

        const slot_count: usize = @intCast(config.max_registrations);
        const batch_cap: usize = @intCast(config.event_batch_max);
        const slots = try gpa.alloc(HotSlot, slot_count);
        errdefer gpa.free(slots);
        const raw_events = try gpa.alloc(linux.epoll_event, batch_cap);
        errdefer gpa.free(raw_events);
        const ready_events = try gpa.alloc(contract.ReadyEvent, batch_cap);
        errdefer gpa.free(ready_events);
        const cancel_queue = try gpa.alloc(contract.ReadyEvent, slot_count);
        errdefer gpa.free(cancel_queue);

        for (slots) |*slot| {
            slot.* = .{
                .token = 0,
                .generation = 0,
                .fd = -1,
                .interest = 0,
                .state = slot_unused,
                .edge = false,
                .reserved = 0,
            };
        }
        for (ready_events) |*event| event.* = .{};
        for (cancel_queue) |*event| event.* = .{};

        return .{
            .gpa = gpa,
            .epoll_fd = epoll_fd,
            .wake_fd = wake_fd,
            .config = config,
            .slots = slots,
            .raw_events = raw_events,
            .ready_events = ready_events,
            .cancel_queue = cancel_queue,
            .cancel_head = 0,
            .cancel_len = 0,
            .active_registrations = 0,
        };
    }

    pub fn deinit(self: *EpollBackend) void {
        std.debug.assert(self.active_registrations == 0);
        std.debug.assert(self.cancel_len == 0);
        std.debug.assert(self.wake_gate.current_state() != .sleeping);
        close_internal(self.wake_fd);
        close_internal(self.epoll_fd);
        self.gpa.free(self.cancel_queue);
        self.gpa.free(self.ready_events);
        self.gpa.free(self.raw_events);
        self.gpa.free(self.slots);
    }

    fn resolve_slot(self: *EpollBackend, id: RegistrationId) errors.Error!*HotSlot {
        if (!id.is_valid()) return error.InvalidArgument;
        const index: usize = @intCast(id.index);
        if (index >= self.slots.len) return error.InvalidArgument;
        const slot = &self.slots[index];
        if (slot.state != slot_registered) return error.InvalidArgument;
        if (slot.generation != id.generation) return error.InvalidArgument;
        return slot;
    }

    fn find_free_slot(self: *EpollBackend) ?usize {
        for (self.slots, 0..) |slot, index| {
            if (slot.state == slot_unused) return index;
        }
        return null;
    }

    fn token_in_use(self: *const EpollBackend, token: u64) bool {
        for (self.slots) |slot| {
            if (slot.state == slot_registered and slot.token == token) return true;
        }
        const capacity: usize = self.cancel_queue.len;
        var offset: usize = 0;
        while (offset < self.cancel_len) : (offset += 1) {
            const index = (@as(usize, self.cancel_head) + offset) % capacity;
            if (self.cancel_queue[index].token == token) return true;
        }
        return false;
    }

    fn delete_fd(self: *EpollBackend, fd: linux.fd_t) errors.Error!void {
        self.counters.syscalls += 1;
        if (fault_mod.take_finish(self)) return self.faults.last_failure.?.kind;
        const rc = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
        const errno = linux.errno(rc);
        switch (errno) {
            .SUCCESS, .NOENT, .BADF => return,
            else => return fault_mod.map_errno(self, errno),
        }
    }

    fn remove_slot(self: *EpollBackend, slot: *HotSlot) errors.Error!void {
        try self.delete_fd(slot.fd);
        clear_slot(slot);
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;
    }

    pub fn register_fd(
        self: *EpollBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!RegistrationId {
        var ignored: ?errors.Failure = null;
        return self.register_fd_mode(fd, interest, token, &ignored, false);
    }

    pub fn register_fd_failure(
        self: *EpollBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
        failure: *?errors.Failure,
    ) errors.Error!RegistrationId {
        return self.register_fd_mode(fd, interest, token, failure, false);
    }

    /// Registers a persistent edge-triggered stream socket; one add per lifecycle.
    pub fn register_stream_fd(
        self: *EpollBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!RegistrationId {
        var ignored: ?errors.Failure = null;
        return self.register_fd_mode(fd, interest, token, &ignored, true);
    }

    fn register_fd_mode(
        self: *EpollBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
        failure: *?errors.Failure,
        edge: bool,
    ) errors.Error!RegistrationId {
        failure.* = null;
        if (!fd.is_valid()) return error.InvalidArgument;
        try validate_interest(interest);
        if (edge and interest.oneshot) return error.InvalidArgument;
        if (self.token_in_use(token)) return error.AlreadyExists;
        // Active slots plus undelivered cancels are bounded by max_registrations.
        const used: usize = @as(usize, self.active_registrations) + @as(usize, self.cancel_len);
        if (used >= self.slots.len) return error.QueueFull;
        const index = self.find_free_slot() orelse return error.QueueFull;
        const slot = &self.slots[index];
        std.debug.assert(slot.state == slot_unused);
        const generation = RegistrationId.next_generation(slot.generation);
        const index_u24: u24 = @intCast(index);
        var event: linux.epoll_event = .{
            .events = epoll_mask(interest, edge),
            .data = .{ .u64 = contract.UserData.encode(index_u24, generation, .oneshot) },
        };

        self.counters.register_calls += 1;
        self.counters.syscalls += 1;
        const rc = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd.raw(), &event);
        const errno = linux.errno(rc);
        if (errno != .SUCCESS) {
            const value = posix.failure_from_errno(errno);
            failure.* = value;
            return value.kind;
        }
        slot.* = .{
            .token = token,
            .generation = generation,
            .fd = fd.raw(),
            .interest = @backingInt(interest),
            .state = slot_registered,
            .edge = edge,
            .reserved = 0,
        };
        self.active_registrations += 1;
        std.debug.assert(self.active_registrations <= self.slots.len);
        return .{ .index = @intCast(index), .generation = generation };
    }

    pub fn update_fd(self: *EpollBackend, id: RegistrationId, interest: contract.Interest) errors.Error!void {
        try validate_interest(interest);
        const slot = try self.resolve_slot(id);
        if (slot.edge) {
            if (interest.oneshot) return error.InvalidArgument;
            // Persistent edge slots only touch the kernel on an interest delta.
            if (@backingInt(interest) == slot.interest) return;
        }
        var event: linux.epoll_event = .{
            .events = epoll_mask(interest, slot.edge),
            .data = .{
                .u64 = contract.UserData.encode(@intCast(id.index), id.generation, .oneshot),
            },
        };

        self.counters.update_calls += 1;
        self.counters.syscalls += 1;
        if (fault_mod.take_rearm(self)) return self.faults.last_failure.?.kind;
        const rc = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_MOD, slot.fd, &event);
        const errno = linux.errno(rc);
        if (errno != .SUCCESS) return fault_mod.map_errno(self, errno);
        slot.interest = @backingInt(interest);
    }

    pub fn unregister_fd(self: *EpollBackend, id: RegistrationId) errors.Error!void {
        const slot = try self.resolve_slot(id);
        self.counters.unregister_calls += 1;
        try self.remove_slot(slot);
    }

    pub fn cancel(self: *EpollBackend, id: RegistrationId) errors.Error!void {
        const slot = try self.resolve_slot(id);
        if (@as(usize, self.cancel_len) >= self.cancel_queue.len) return error.QueueFull;
        self.counters.cancel_calls += 1;
        const token = slot.token;
        try self.remove_slot(slot);

        var canceled: contract.ReadyEvent = .{
            .token = token,
            .result_code = -@as(i32, @intCast(@backingInt(linux.E.CANCELED))),
        };
        canceled.set_flags(.{ .canceled = true });
        const capacity: usize = self.cancel_queue.len;
        const tail: usize = (@as(usize, self.cancel_head) + @as(usize, self.cancel_len)) % capacity;
        self.cancel_queue[tail] = canceled;
        self.cancel_len += 1;
        self.counters.deferred_cancels += 1;
        std.debug.assert(self.cancel_len <= self.cancel_queue.len);
    }

    pub fn close_fd_after_unregister(self: *EpollBackend, id: RegistrationId, fd: posix.Fd) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        const slot = try self.resolve_slot(id);
        if (slot.fd != fd.raw()) return error.InvalidArgument;
        try self.unregister_fd(id);
        try posix.Runtime.close_fd(fd);
    }

    pub fn wake(self: *EpollBackend) void {
        self.wake_metrics.record_call();
        if (!self.wake_gate.notify()) return;
        const value: u64 = 1;
        const bytes: [*]const u8 = @ptrCast(&value);
        const size: usize = @sizeOf(u64);
        var attempt: usize = 0;
        while (attempt < wake_retry_max) : (attempt += 1) {
            self.wake_metrics.record_syscalls(1);
            const rc = linux.write(self.wake_fd, bytes, size);
            const errno = linux.errno(rc);
            switch (errno) {
                .SUCCESS, .AGAIN => return,
                .INTR => continue,
                else => {
                    // The owned eventfd stays valid and nonblocking while polling.
                    std.debug.assert(false);
                    return;
                },
            }
        }
        // Bounded retries exhausted on repeated EINTR; return without panicking.
    }

    fn drain_wake(self: *EpollBackend) void {
        var value: u64 = 0;
        const bytes: [*]u8 = @ptrCast(&value);
        var attempt: usize = 0;
        while (attempt < wake_drain_max) : (attempt += 1) {
            self.counters.wake_syscalls += 1;
            self.counters.syscalls += 1;
            const rc = linux.read(self.wake_fd, bytes, @sizeOf(u64));
            const errno = linux.errno(rc);
            switch (errno) {
                .SUCCESS => {
                    std.debug.assert(rc == @sizeOf(u64));
                    return;
                },
                .AGAIN => return,
                .INTR => continue,
                else => {
                    std.debug.assert(false);
                    return;
                },
            }
        }
        // Bounded retries exhausted on repeated EINTR; leave the wake pending.
    }

    fn wait_raw(self: *EpollBackend, max_events: usize, timeout_ms: i32) errors.Error!usize {
        std.debug.assert(max_events > 0 and max_events <= self.raw_events.len);
        const max_events_u32: u32 = @intCast(max_events);
        self.counters.poll_syscalls += 1;
        self.counters.syscalls += 1;
        // At most one epoll_wait per poll(); EINTR returns no events so timeouts
        // are never extended across retries.
        const rc = linux.epoll_wait(self.epoll_fd, self.raw_events.ptr, max_events_u32, timeout_ms);
        const errno = linux.errno(rc);
        if (errno == .SUCCESS) {
            std.debug.assert(rc <= max_events);
            return rc;
        }
        if (errno == .INTR) return 0;
        return posix.map_errno(errno);
    }

    fn translate_oneshot(
        self: *const EpollBackend,
        decoded: contract.UserData.Decoded,
        raw_events: u32,
    ) ?contract.ReadyEvent {
        const index: usize = @intCast(decoded.index);
        if (index >= self.slots.len) return null;
        const slot = self.slots[index];
        if (slot.state != slot_registered) return null;
        if (slot.generation != decoded.generation) return null;
        return .{
            .token = slot.token,
            .interest = @backingInt(translate_events(raw_events)),
            .flags = @backingInt(contract.ReadyFlags{}),
            .reserved = 0,
            .result_code = 0,
        };
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *EpollBackend, timeout_ns: ?u64) errors.Error![]const contract.ReadyEvent {
        const batch_max: usize = @intCast(self.config.event_batch_max);
        std.debug.assert(batch_max > 0 and batch_max == self.ready_events.len);
        self.counters.poll_calls += 1;
        var out_len: usize = 0;

        // Restore deferred cancels if the wait fails so cancellation events are never lost.
        const saved_cancel_head = self.cancel_head;
        const saved_cancel_len = self.cancel_len;
        errdefer {
            self.cancel_head = saved_cancel_head;
            self.cancel_len = saved_cancel_len;
        }

        // Deferred cancels drain first in FIFO order and never invoke callbacks.
        const cancel_capacity: usize = self.cancel_queue.len;
        while (out_len < batch_max and self.cancel_len > 0) : (out_len += 1) {
            std.debug.assert(cancel_capacity > 0);
            const head: usize = @intCast(self.cancel_head);
            self.ready_events[out_len] = self.cancel_queue[head];
            self.cancel_head = @intCast((head + 1) % cancel_capacity);
            self.cancel_len -= 1;
        }

        const remaining = batch_max - out_len;
        if (remaining > 0) {
            // Ready deferred cancels must not block the poll waiting for new I/O.
            const requested_ms: i32 = if (out_len > 0) 0 else posix.timeout_ns_to_poll_ms(timeout_ns);
            var raw_count: usize = 0;
            if (requested_ms == 0) {
                raw_count = try self.wait_raw(remaining, 0);
                _ = self.wake_gate.consume_awake();
            } else if (self.wake_gate.enter_sleep()) {
                // Preserve a pending notification only on a wait error.
                errdefer self.wake_gate.exit_sleep();
                raw_count = try self.wait_raw(remaining, requested_ms);
                self.wake_gate.exit_sleep();
                _ = self.wake_gate.consume_awake();
            } else {
                // A pending notification downgrades the blocking wait to zero.
                raw_count = try self.wait_raw(remaining, 0);
            }
            var index: usize = 0;
            while (index < raw_count and out_len < batch_max) : (index += 1) {
                const raw = self.raw_events[index];
                const decoded = contract.UserData.decode(raw.data.u64) orelse continue;
                switch (decoded.tag) {
                    .wake => self.drain_wake(),
                    .oneshot => {
                        const event = self.translate_oneshot(decoded, raw.events) orelse continue;
                        self.ready_events[out_len] = event;
                        out_len += 1;
                    },
                    .timeout, .cancel, .multishot => continue,
                }
            }
        }
        self.counters.ready_events += @as(u64, @intCast(out_len));
        return self.ready_events[0..out_len];
    }

    /// Returns loop-thread counters merged with cross-thread wake atomics.
    pub fn metrics(self: *const EpollBackend) metrics_mod.BackendCounters {
        var result = self.counters;
        const wake_writes = self.wake_metrics.load_syscalls();
        result.wake_calls += self.wake_metrics.load_calls();
        // Loop-thread drain reads live in counters.wake_syscalls; wake writes
        // are cross-thread atomic attempts, and both count toward syscalls.
        result.wake_syscalls += wake_writes;
        result.syscalls += wake_writes;
        return result;
    }

    pub fn active_count(self: *const EpollBackend) u32 {
        return self.active_registrations;
    }

    pub fn finish_token_strict(self: *EpollBackend, token: u64) errors.Error!void {
        for (self.slots) |*slot| {
            if (slot.fd < 0 or slot.token != token) continue;
            self.counters.finish_calls += 1;
            return self.remove_slot(slot);
        }
        return error.InvalidArgument;
    }

    pub fn rearm_token(
        self: *EpollBackend,
        token: u64,
        interest: contract.Interest,
    ) errors.Error!void {
        for (self.slots, 0..) |slot, index| {
            if (slot.state != slot_registered or slot.token != token) continue;
            const id: RegistrationId = .{ .index = @intCast(index), .generation = slot.generation };
            return self.update_fd(id, interest);
        }
        return error.InvalidArgument;
    }

    pub fn finish_token_force(self: *EpollBackend, token: u64) void {
        fault_mod.finish_token_force(self, token, slot_registered);
    }

    pub fn pending_cancel_count(self: *const EpollBackend) u32 {
        return self.cancel_len;
    }
};

comptime {
    contract.validate_backend(EpollBackend);
}
