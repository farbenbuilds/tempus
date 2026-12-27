//! BSD and macOS kqueue readiness backend with EVFILT_USER wake.
//!
//! Storage is allocated once at init. Registrations use generation-tagged
//! dense slots, and cancellation flushes ready events before removing filters
//! so an already ready target keeps its result. Every kevent change is
//! submitted before returning, so a cancel always removes filters that were
//! already applied to the kernel.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const socket_mod = @import("socket.zig");

const c = std.c;
const Err = errors.Error;
const RegistrationId = contract.RegistrationId;
const types = @import("kqueue/types.zig");
const BackendConfig = types.BackendConfig;
pub const HotSlot = types.HotSlot;
const Change = types.Change;
const ChangeFilter = types.ChangeFilter;
const ChangeFlags = types.ChangeFlags;
const ChangeFflags = types.ChangeFflags;
const Decoded = types.Decoded;
const slot_unused = types.slot_unused;
const slot_registered = types.slot_registered;
const slot_reported_flag = types.slot_reported_flag;
pub const read_filter_bit = types.read_filter_bit;
pub const write_filter_bit = types.write_filter_bit;
const validate_interest = types.validate_interest;
const filter_bits = types.filter_bits;
const encode_udata = types.encode_udata;
const decode_udata = types.decode_udata;
const generation_matches = types.generation_matches;
const merge_event = types.merge_event;
const translate_slot = types.translate_slot;

pub const Config = types.BackendConfig;

fn close_fd_internal(fd: posix.Fd) void {
    posix.Runtime.close_fd(fd) catch {
        // Owned kqueue descriptor cleanup is best-effort during teardown.
        std.debug.assert(false);
    };
}

fn clear_slot(slot: *HotSlot) void {
    std.debug.assert(slot.state == slot_registered);
    const generation = RegistrationId.next_generation(slot.generation);
    slot.* = .{
        .token = 0,
        .generation = generation,
        .fd = -1,
        .interest = 0,
        .filters = 0,
        .state = slot_unused,
        .flags = 0,
    };
}

/// BSD and macOS kqueue backend driven by one kqueue descriptor and EVFILT_USER.
pub const KqueueBackend = struct {
    pub const Event = contract.ReadyEvent;
    pub const Config = BackendConfig;
    pub const Fd = posix.Fd;
    pub const Interest = contract.Interest;

    gpa: std.mem.Allocator,
    kq_fd: posix.Fd,
    config: BackendConfig,
    slots: []HotSlot,
    raw_events: []Change,
    ready_events: []Event,
    cancel_queue: []Event,
    cancel_head: u32,
    cancel_len: u32,
    flushed_events: []Event,
    flushed_len: u32,
    active_registrations: u32,

    pub fn init(gpa: std.mem.Allocator) errors.Error!KqueueBackend {
        return init_with_config(gpa, .{});
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: BackendConfig) errors.Error!KqueueBackend {
        if (comptime @sizeOf(usize) < 8) return error.NotSupported;
        try config.validate();
        const kq_raw = c.kqueue();
        if (kq_raw < 0) return posix.map_errno(std.posix.errno(kq_raw));
        const kq_fd: posix.Fd = .{ .value = @intCast(kq_raw) };
        errdefer close_fd_internal(kq_fd);
        try posix.Runtime.set_cloexec(kq_fd);
        try types.submit_user_change(kq_fd, c.EV.ADD | c.EV.CLEAR, 0);

        const slot_count: usize = @intCast(config.max_registrations);
        const batch_cap: usize = @intCast(config.event_batch_max);
        const raw_capacity = try types.raw_scratch_capacity(config);
        const slots = try gpa.alloc(HotSlot, slot_count);
        errdefer gpa.free(slots);
        const raw_events = try gpa.alloc(Change, raw_capacity);
        errdefer gpa.free(raw_events);
        const ready_events = try gpa.alloc(Event, batch_cap);
        errdefer gpa.free(ready_events);
        const cancel_queue = try gpa.alloc(Event, slot_count);
        errdefer gpa.free(cancel_queue);
        const flushed_events = try gpa.alloc(Event, slot_count);
        errdefer gpa.free(flushed_events);

        for (slots) |*slot| {
            slot.* = .{
                .token = 0,
                .generation = 0,
                .fd = -1,
                .interest = 0,
                .filters = 0,
                .state = slot_unused,
                .flags = 0,
            };
        }
        for (raw_events) |*raw| raw.* = std.mem.zeroes(Change);
        for (ready_events) |*event| event.* = .{};
        for (cancel_queue) |*event| event.* = .{};
        for (flushed_events) |*event| event.* = .{};

        return .{
            .gpa = gpa,
            .kq_fd = kq_fd,
            .config = config,
            .slots = slots,
            .raw_events = raw_events,
            .ready_events = ready_events,
            .cancel_queue = cancel_queue,
            .cancel_head = 0,
            .cancel_len = 0,
            .flushed_events = flushed_events,
            .flushed_len = 0,
            .active_registrations = 0,
        };
    }

    pub fn deinit(self: *KqueueBackend) void {
        std.debug.assert(self.active_registrations == 0);
        std.debug.assert(self.cancel_len == 0);
        std.debug.assert(self.flushed_len == 0);
        close_fd_internal(self.kq_fd);
        self.gpa.free(self.flushed_events);
        self.gpa.free(self.cancel_queue);
        self.gpa.free(self.ready_events);
        self.gpa.free(self.raw_events);
        self.gpa.free(self.slots);
    }

    fn resolve_slot(self: *KqueueBackend, id: RegistrationId) errors.Error!*HotSlot {
        if (!id.is_valid()) return error.InvalidArgument;
        const index: usize = @intCast(id.index);
        if (index >= self.slots.len) return error.InvalidArgument;
        const slot = &self.slots[index];
        if (slot.state != slot_registered) return error.InvalidArgument;
        if (slot.generation != id.generation) return error.InvalidArgument;
        return slot;
    }

    fn find_free_slot(self: *KqueueBackend) ?usize {
        for (self.slots, 0..) |slot, index| {
            if (slot.state == slot_unused) return index;
        }
        return null;
    }

    fn fd_already_registered(self: *const KqueueBackend, fd: i32) bool {
        for (self.slots) |slot| {
            if (slot.state == slot_registered and slot.fd == fd) return true;
        }
        return false;
    }

    fn token_in_use(self: *const KqueueBackend, token: u64) bool {
        for (self.slots) |slot| {
            if (slot.state == slot_registered and slot.token == token) return true;
        }
        const capacity: usize = self.cancel_queue.len;
        var offset: usize = 0;
        while (offset < self.cancel_len) : (offset += 1) {
            const index = (@as(usize, self.cancel_head) + offset) % capacity;
            if (self.cancel_queue[index].token == token) return true;
        }
        for (self.flushed_events[0..self.flushed_len]) |event| {
            if (event.token == token) return true;
        }
        return false;
    }

    pub fn register_fd(
        self: *KqueueBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!RegistrationId {
        if (!fd.is_valid()) return error.InvalidArgument;
        try validate_interest(interest);
        if (self.fd_already_registered(fd.raw())) return error.AlreadyExists;
        if (self.token_in_use(token)) return error.AlreadyExists;
        const used: usize = @as(usize, self.active_registrations) + @as(usize, self.cancel_len);
        if (used >= self.slots.len) return error.QueueFull;
        const index = self.find_free_slot() orelse return error.QueueFull;
        const slot = &self.slots[index];
        std.debug.assert(slot.state == slot_unused);
        const generation = RegistrationId.next_generation(slot.generation);
        const udata = try encode_udata(@intCast(index), generation);
        // Advance the generation before any kernel change so failed rollback
        // cleanup can never alias a later registration on this slot.
        slot.generation = generation;
        const bits = filter_bits(interest);
        var pending: HotSlot = .{
            .token = token,
            .generation = generation,
            .fd = fd.raw(),
            .interest = @backingInt(interest),
            .filters = 0,
            .state = slot_unused,
            .flags = 0,
        };
        types.add_slot_bits(self.kq_fd, &self.config, &pending, interest, bits, udata) catch |add_err| {
            types.remove_slot_bits(self.kq_fd, &self.config, &pending, pending.filters) catch |cleanup_err| {
                return cleanup_err;
            };
            return add_err;
        };
        slot.* = .{
            .token = token,
            .generation = generation,
            .fd = fd.raw(),
            .interest = @backingInt(interest),
            .filters = pending.filters,
            .state = slot_registered,
            .flags = 0,
        };
        self.active_registrations += 1;
        std.debug.assert(self.active_registrations <= self.slots.len);
        return .{ .index = @intCast(index), .generation = generation };
    }

    pub fn update_fd(self: *KqueueBackend, id: RegistrationId, interest: contract.Interest) errors.Error!void {
        try validate_interest(interest);
        const slot = try self.resolve_slot(id);
        const old_interest: contract.Interest = @fromBackingInt(slot.interest);
        const old_bits = slot.filters;
        const new_bits = filter_bits(interest);
        if (@backingInt(old_interest) == @backingInt(interest) and old_bits == new_bits) return;
        const udata = try encode_udata(id.index, id.generation);
        const flags_changed = old_interest.oneshot != interest.oneshot;
        const remove_bits: u8 = if (flags_changed) old_bits else old_bits & ~new_bits;
        const add_bits: u8 = if (flags_changed) new_bits else new_bits & ~old_bits;
        if (remove_bits != 0) {
            types.remove_slot_bits(self.kq_fd, &self.config, slot, remove_bits) catch |remove_err| {
                const removed_now = old_bits & ~slot.filters;
                var rollback_err: ?errors.Error = null;
                if (removed_now != 0) {
                    types.add_slot_bits(self.kq_fd, &self.config, slot, old_interest, removed_now, udata) catch |err| {
                        rollback_err = err;
                    };
                }
                if (rollback_err) |err| return err;
                return remove_err;
            };
        }
        const removed_now = old_bits & ~slot.filters;
        if (add_bits != 0) {
            types.add_slot_bits(self.kq_fd, &self.config, slot, interest, add_bits, udata) catch |add_err| {
                var rollback_err: ?errors.Error = null;
                const added_now = slot.filters & add_bits;
                if (added_now != 0) {
                    types.remove_slot_bits(self.kq_fd, &self.config, slot, added_now) catch |err| {
                        rollback_err = err;
                    };
                }
                if (removed_now != 0) {
                    types.add_slot_bits(self.kq_fd, &self.config, slot, old_interest, removed_now, udata) catch |err| {
                        rollback_err = rollback_err orelse err;
                    };
                }
                if (rollback_err) |err| return err;
                return add_err;
            };
        }
        slot.interest = @backingInt(interest);
        std.debug.assert(slot.filters == new_bits);
        if (!self.flushed_has_token(slot.token)) slot.flags &= ~slot_reported_flag;
    }

    pub fn unregister_fd(self: *KqueueBackend, id: RegistrationId) errors.Error!void {
        const slot = try self.resolve_slot(id);
        try types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters);
        clear_slot(slot);
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;
        self.prune_flushed();
    }

    fn event_token_is_registered(self: *const KqueueBackend, token: u64) bool {
        for (self.slots) |slot| {
            if (slot.state == slot_registered and slot.token == token) return true;
        }
        return false;
    }

    fn flushed_has_token(self: *const KqueueBackend, token: u64) bool {
        for (self.flushed_events[0..self.flushed_len]) |event| {
            if (event.token == token) return true;
        }
        return false;
    }

    fn retain_event(self: *KqueueBackend, event: contract.ReadyEvent) void {
        for (self.flushed_events[0..self.flushed_len]) |*existing| {
            if (merge_event(existing, event)) return;
        }
        std.debug.assert(self.flushed_len < self.flushed_events.len);
        self.flushed_events[self.flushed_len] = event;
        self.flushed_len += 1;
    }

    fn prune_flushed(self: *KqueueBackend) void {
        var write_index: usize = 0;
        for (self.flushed_events[0..self.flushed_len]) |event| {
            if (!self.event_token_is_registered(event.token)) continue;
            self.flushed_events[write_index] = event;
            write_index += 1;
        }
        self.flushed_len = @intCast(write_index);
    }

    fn flush_ready(self: *KqueueBackend, target_token: u64, target_ready: *bool) errors.Error!void {
        self.prune_flushed();
        // One snapshot captures every registered filter plus user wake without
        // re-polling unchanged level readiness.
        const raw_count = try types.wait_raw(self.kq_fd, self.raw_events, self.raw_events.len, 0);
        var first_error: ?errors.Error = null;
        for (self.raw_events[0..raw_count]) |raw| {
            if (raw.filter == c.EVFILT.USER) continue;
            if (raw.filter != c.EVFILT.READ and raw.filter != c.EVFILT.WRITE) continue;
            const decoded = decode_udata(@intCast(raw.udata)) orelse continue;
            const index: usize = @intCast(decoded.index);
            if (index >= self.slots.len) continue;
            const slot = &self.slots[index];
            if (slot.state != slot_registered) continue;
            if (!generation_matches(slot.generation, decoded.generation)) continue;
            const slot_interest: contract.Interest = @fromBackingInt(slot.interest);
            const event = translate_slot(slot, raw) orelse continue;
            if (event.token == target_token) target_ready.* = true;
            // Retain before fallible cleanup so consumed readiness is kept.
            self.retain_event(event);
            slot.flags |= slot_reported_flag;
            if (slot_interest.oneshot and slot.filters != 0) {
                types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters) catch |err| {
                    first_error = first_error orelse err;
                };
            }
        }
        if (first_error) |err| return err;
    }

    pub fn cancel(self: *KqueueBackend, id: RegistrationId) errors.Error!void {
        const slot = try self.resolve_slot(id);
        if (@as(usize, self.cancel_len) >= self.cancel_queue.len) return error.QueueFull;
        const token = slot.token;
        if ((slot.flags & slot_reported_flag) != 0) {
            try types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters);
            return error.Busy;
        }
        var target_ready = self.flushed_has_token(token);
        try self.flush_ready(token, &target_ready);
        if (target_ready) {
            try types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters);
            return error.Busy;
        }
        try types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters);
        clear_slot(slot);
        std.debug.assert(self.active_registrations > 0);
        self.active_registrations -= 1;

        var canceled: Event = .{
            .token = token,
            .result_code = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED))),
        };
        canceled.set_flags(.{ .canceled = true });
        const capacity: usize = self.cancel_queue.len;
        const tail: usize = (@as(usize, self.cancel_head) + @as(usize, self.cancel_len)) % capacity;
        self.cancel_queue[tail] = canceled;
        self.cancel_len += 1;
        std.debug.assert(self.cancel_len <= self.cancel_queue.len);
    }

    pub fn close_fd_after_unregister(self: *KqueueBackend, id: RegistrationId, fd: posix.Fd) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        const slot = try self.resolve_slot(id);
        if (slot.fd != fd.raw()) return error.InvalidArgument;
        try self.unregister_fd(id);
        try posix.Runtime.close_fd(fd);
    }

    pub fn wake(self: *KqueueBackend) void {
        types.submit_user_change(self.kq_fd, 0, c.NOTE.TRIGGER) catch {
            // The owned kqueue descriptor remains valid while polling; a failed trigger is a bug.
            std.debug.assert(false);
        };
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *KqueueBackend, timeout_ns: ?u64) errors.Error![]const Event {
        const batch_max: usize = @intCast(self.config.event_batch_max);
        std.debug.assert(batch_max > 0 and batch_max == self.ready_events.len);
        var out_len: usize = 0;

        const saved_cancel_head = self.cancel_head;
        const saved_cancel_len = self.cancel_len;
        errdefer {
            self.cancel_head = saved_cancel_head;
            self.cancel_len = saved_cancel_len;
        }

        const cancel_capacity: usize = self.cancel_queue.len;
        while (out_len < batch_max and self.cancel_len > 0) : (out_len += 1) {
            std.debug.assert(cancel_capacity > 0);
            const head: usize = @intCast(self.cancel_head);
            self.ready_events[out_len] = self.cancel_queue[head];
            self.cancel_head = @intCast((head + 1) % cancel_capacity);
            self.cancel_len -= 1;
        }

        const pending_before = @min(batch_max - out_len, @as(usize, self.flushed_len));
        const remaining = batch_max - out_len - pending_before;
        if (remaining > 0) {
            const effective_ns: ?u64 = if (out_len > 0 or pending_before > 0) 0 else timeout_ns;
            const raw_count = try types.wait_raw(self.kq_fd, self.raw_events, remaining, effective_ns);
            var first_error: ?errors.Error = null;
            for (self.raw_events[0..raw_count]) |raw| {
                if (raw.filter == c.EVFILT.USER) continue;
                if (raw.filter != c.EVFILT.READ and raw.filter != c.EVFILT.WRITE) continue;
                const decoded = decode_udata(@intCast(raw.udata)) orelse continue;
                const index: usize = @intCast(decoded.index);
                if (index >= self.slots.len) continue;
                const slot = &self.slots[index];
                if (slot.state != slot_registered) continue;
                if (!generation_matches(slot.generation, decoded.generation)) continue;
                const slot_interest: contract.Interest = @fromBackingInt(slot.interest);
                const event = translate_slot(slot, raw) orelse continue;
                // Retain every dequeued event before any fallible cleanup so an
                // error never loses a consumed kernel event or duplicates it later.
                self.retain_event(event);
                slot.flags |= slot_reported_flag;
                if (slot_interest.oneshot and slot.filters != 0) {
                    types.remove_slot_bits(self.kq_fd, &self.config, slot, slot.filters) catch |err| {
                        first_error = first_error orelse err;
                    };
                }
            }
            if (first_error) |err| return err;
        }

        const flushed_take = @min(batch_max - out_len, @as(usize, self.flushed_len));
        for (self.flushed_events[0..flushed_take], 0..) |event, index| {
            self.ready_events[out_len + index] = event;
        }
        out_len += flushed_take;
        if (flushed_take > 0) {
            const remaining_flushed: usize = @as(usize, self.flushed_len) - flushed_take;
            const destination = self.flushed_events[0..remaining_flushed];
            const source = self.flushed_events[flushed_take..self.flushed_len];
            std.mem.copyForwards(Event, destination, source);
            self.flushed_len = @intCast(remaining_flushed);
        }
        return self.ready_events[0..out_len];
    }

    pub fn active_count(self: *const KqueueBackend) u32 {
        return self.active_registrations;
    }

    pub fn pending_cancel_count(self: *const KqueueBackend) u32 {
        return self.cancel_len;
    }

    pub fn active_kind(self: *const KqueueBackend) contract.BackendKind {
        _ = self;
        return .kqueue;
    }

    pub fn poll_event_limit(self: *const KqueueBackend) u32 {
        return self.config.event_batch_max;
    }

    pub fn watch_fd(self: *KqueueBackend, fd: posix.Fd, interest: contract.Interest, token: u64) errors.Error!void {
        _ = try self.register_fd(fd, interest, token);
    }

    pub fn submit_read(
        self: *KqueueBackend,
        fd: posix.Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        _ = self;
        _ = fd;
        _ = buf;
        _ = offset;
        _ = token;
        return error.NotSupported;
    }

    pub fn rearm_token(
        self: *KqueueBackend,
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

    pub fn cancel_token(self: *KqueueBackend, token: u64) errors.Error!void {
        for (self.slots, 0..) |slot, index| {
            if (slot.state != slot_registered or slot.token != token) continue;
            const id: RegistrationId = .{ .index = @intCast(index), .generation = slot.generation };
            try self.cancel(id);
            return;
        }
        return error.InvalidArgument;
    }

    pub fn finish_token(self: *KqueueBackend, token: u64) errors.Error!void {
        for (self.slots, 0..) |slot, index| {
            if (slot.state != slot_registered or slot.token != token) continue;
            const id: RegistrationId = .{ .index = @intCast(index), .generation = slot.generation };
            return self.unregister_fd(id);
        }
        // Canceled registrations were cleared before poll delivered Canceled.
        return error.InvalidArgument;
    }

    pub fn event_result(self: *const KqueueBackend, event: Event) errors.Result {
        _ = self;
        return types.event_result(event);
    }

    pub const stream_supports_direct = types.stream_always_false;
    pub const stream_submit_accept = types.stream_unsupported_accept;
    pub const stream_submit_connect = types.stream_unsupported_connect;
    pub const stream_submit_send = types.stream_unsupported_send;
    pub const stream_submit_recv = types.stream_unsupported_recv;

    pub const stream_submit_sendmsg = types.stream_unsupported_sendmsg;
    pub const stream_submit_recvmsg = types.stream_unsupported_recvmsg;
    pub const stream_pipe_supports_direct = types.stream_pipe_always_false;
    pub const stream_submit_pipe_read = types.stream_unsupported_pipe_read;
    pub const stream_submit_pipe_write = types.stream_unsupported_pipe_write;
    pub const stream_watch_pipe = types.stream_watch_pipe;

    pub fn stream_watch(
        self: *KqueueBackend,
        sock: *socket_mod.Socket,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid()) return error.InvalidArgument;
        return self.watch_fd(sock.fd, interest, token);
    }

    pub fn stream_rearm(
        self: *KqueueBackend,
        token: u64,
        interest: contract.Interest,
    ) errors.Error!void {
        return self.rearm_token(token, interest);
    }

    pub fn stream_cancel(self: *KqueueBackend, token: u64) errors.Error!void {
        return self.cancel_token(token);
    }

    pub fn stream_finish(self: *KqueueBackend, token: u64) errors.Error!void {
        return self.finish_token(token);
    }
};

pub const Backend = KqueueBackend;

comptime {
    contract.validate_full_backend(KqueueBackend);
}
