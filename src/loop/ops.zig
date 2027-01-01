//! Generation-tagged loop operation table and comptime backend op driver.
//!
//! Backends opt into loop-managed operations by declaring all optional op
//! hooks. Backends without them compile with fallback types and never allocate
//! an op table.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const loop_config = @import("config.zig");
const contract = @import("../platform/contract.zig");

pub const OpState = enum(u8) {
    unused = 0,
    reserved = 1,
    active = 2,
    cancel_pending = 3,
    cancel_requested = 4,
};

pub const Token = struct {
    /// Observer poll tokens own bit 63; operation tokens never set it.
    pub const observer_namespace_flag: u64 = contract.TokenNamespace.observer_flag;
    pub const generation_max: u32 = contract.TokenNamespace.generation_max;
    pub const stream_namespace_flag: u64 = contract.TokenNamespace.stream_flag;

    pub fn encode(index: u32, generation: u32) u64 {
        const masked = generation & generation_max;
        std.debug.assert(masked != 0);
        const token = contract.TokenNamespace.encode(0, index, masked);
        std.debug.assert((token & contract.TokenNamespace.namespace_mask) == 0);
        return token;
    }

    pub const Decoded = struct {
        index: u32,
        generation: u32,
    };

    pub fn decode(raw: u64) ?Decoded {
        const decoded = contract.TokenNamespace.decode(0, raw) orelse return null;
        return .{ .index = decoded.index, .generation = decoded.generation };
    }
};

pub const Slot = struct {
    request: ?*request.Request = null,
    cancel: ?*request.Request = null,
    handle: ?*handle.Handle = null,
    generation: u32 = 0,
    state: OpState = .unused,
};

pub const Reservation = struct {
    index: u32,
    token: u64,
};

pub const Table = struct {
    slots: []Slot = &.{},
    live_slots: u32 = 0,

    pub fn init_in_place(self: *Table, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
        if (capacity_max == 0) return error.InvalidArgument;
        const slots = try gpa.alloc(Slot, @intCast(capacity_max));
        for (slots) |*slot| slot.* = .{};
        self.* = .{ .slots = slots, .live_slots = 0 };
    }

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        if (self.slots.len > 0) gpa.free(self.slots);
        self.* = .{};
    }

    pub fn active_count(self: *const Table) u32 {
        return self.live_slots;
    }
    pub fn reserve(self: *Table) errors.Error!Reservation {
        for (self.slots, 0..) |*slot, raw_index| {
            if (slot.state != .unused) continue;
            const generation = next_generation(slot.generation);
            slot.* = .{ .generation = generation, .state = .reserved };
            self.live_slots += 1;
            const index: u32 = @intCast(raw_index);
            return .{ .index = index, .token = Token.encode(index, generation) };
        }
        return error.QueueFull;
    }

    pub fn commit(self: *Table, r: Reservation, req: *request.Request, h: ?*handle.Handle) void {
        std.debug.assert(r.index < self.slots.len);
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        const decoded = Token.decode(r.token).?;
        std.debug.assert(decoded.index == r.index);
        std.debug.assert(slot.generation == decoded.generation);
        slot.request = req;
        slot.handle = h;
        slot.state = .active;
    }

    pub fn abort(self: *Table, r: Reservation) void {
        std.debug.assert(r.index < self.slots.len);
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        slot.* = .{ .generation = slot.generation, .state = .unused };
        self.live_slots -= 1;
    }

    /// Resolves an active generation-tagged token without touching freed memory.
    pub fn resolve(self: *Table, token: u64) ?*Slot {
        const decoded = Token.decode(token) orelse return null;
        if (decoded.index >= self.slots.len) return null;
        const slot = &self.slots[decoded.index];
        if (slot.state == .unused or slot.state == .reserved) return null;
        if (slot.generation != decoded.generation) return null;
        return slot;
    }

    /// Clears a completed slot and advances its generation so stale tokens fail.
    pub fn clear(self: *Table, index: u32) void {
        std.debug.assert(index < self.slots.len);
        const slot = &self.slots[index];
        std.debug.assert(slot.state != .unused and slot.state != .reserved);
        slot.* = .{ .generation = next_generation(slot.generation), .state = .unused };
        self.live_slots -= 1;
    }

    pub fn find_by_request(self: *Table, req: *request.Request) ?u32 {
        for (self.slots, 0..) |slot, index| {
            if (slot.state == .unused or slot.request != req) continue;
            return @intCast(index);
        }
        return null;
    }
};

fn next_generation(current: u32) u32 {
    const next = (current +% 1) & Token.generation_max;
    return if (next == 0) 1 else next;
}

pub fn process_events(
    comptime Loop: type,
    comptime Event: type,
    loop: *Loop,
    io: std.Io,
    events: []const Event,
) errors.Error!void {
    var processed: usize = 0;
    loop.ops.process_ready(Loop, loop, io, events, &processed) catch |err| {
        const remaining = events[processed..];
        std.debug.assert(remaining.len <= loop.deferred_events.len);
        std.mem.copyForwards(Event, loop.deferred_events[0..remaining.len], remaining);
        loop.deferred_len = @intCast(remaining.len);
        return err;
    };
    loop.deferred_len = 0;
}

/// Thread-safe cancellation of a submitted or queued request with a deferred callback.
pub fn cancel_submitted_request(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
) errors.Error!request.CancelOutcome {
    const before = req.load_control_atomic();
    const tr = req.try_cancel_atomic();
    if (tr.outcome != .accepted) return tr.outcome;
    const previous_result = req.result;
    req.result = .{ .failure = .{ .kind = error.Canceled } };
    loop.completions.push(io, req) catch |err| {
        req.result = previous_result;
        std.debug.assert(req.cmpxchg_control_atomic(tr.control, before) == null);
        return err;
    };
    loop.backend.wake();
    return tr.outcome;
}

fn release_rolled_back_request(
    comptime Loop: type,
    loop: *Loop,
    req: *request.Request,
) void {
    std.debug.assert(loop.pending_requests > 0);
    if (req.handle) |h| {
        loop.handle_finish_op(h) catch {
            // Invariant: a submitted request's handle is active with a pending op.
            std.debug.assert(false);
        };
    }
    loop.pending_requests -= 1;
    req.hot.sequence = 0;
    req.owner_loop = null;
}

/// Removes a rejected submission before any executor task starts.
///
/// Returns true after resetting a submitted or queued request with no cancel.
/// Returns false without mutating loop, handle, or request when a concurrent
/// cancel already won. Handles bound by submission keep their pending op until
/// the rollback succeeds.
pub fn rollback_submitted_request(
    comptime Loop: type,
    loop: *Loop,
    req: *request.Request,
) bool {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const observed = req.load_control_atomic();
        if (observed.flags.cancel_requested or observed.cancel_outcome == .accepted) return false;
        std.debug.assert(observed.state == .submitted or observed.state == .queued);
        std.debug.assert(!observed.flags.in_completion_queue);
        std.debug.assert(observed.cancel_outcome == .none);
        std.debug.assert(req.next == null);
        if (req.cmpxchg_control_atomic(observed, .{}) != null) continue;
        release_rolled_back_request(Loop, loop, req);
        return true;
    }
    // Only atomic control writers can race; exhausting the bound asserts the
    // invariant and leaves the request untouched for the caller's error path.
    std.debug.assert(false);
    return false;
}

pub const RollbackOutcome = enum { rolled_back, completion_owned, busy, not_in_flight };

/// Removes a rejected request before a transport owns it.
///
/// Covers submitted, queued, or active requests after a failed start hook.
/// Reports whether a concurrent cancel or completion owns the request, or
/// whether bounded CAS contention prevented rollback without mutating it.
pub fn rollback_started_request(
    comptime Loop: type,
    loop: *Loop,
    req: *request.Request,
) RollbackOutcome {
    var attempts: usize = 0;
    while (attempts < request.max_cancel_cas_attempts) : (attempts += 1) {
        const observed = req.load_control_atomic();
        if (observed.flags.cancel_requested or observed.cancel_outcome == .accepted) {
            return .completion_owned;
        }
        switch (observed.state) {
            .submitted, .queued, .active => {},
            .completing, .callback => return .completion_owned,
            .idle => return .not_in_flight,
        }
        std.debug.assert(!observed.flags.in_completion_queue);
        std.debug.assert(observed.cancel_outcome == .none);
        std.debug.assert(req.next == null);
        if (req.cmpxchg_control_atomic(observed, .{}) != null) continue;
        release_rolled_back_request(Loop, loop, req);
        return .rolled_back;
    }
    return .busy;
}

/// Posts a previously accepted cancel as the terminal completion.
///
/// The accepted cancel already stored the completing control state, so this
/// only records the result, queues the request, and wakes the poller.
pub fn publish_canceled_request(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
    result: errors.Result,
) errors.Error!void {
    const ctrl = req.load_control_atomic();
    std.debug.assert(ctrl.state == .completing);
    std.debug.assert(ctrl.flags.cancel_requested);
    std.debug.assert(ctrl.flags.result_ready);
    std.debug.assert(ctrl.cancel_outcome == .accepted);
    std.debug.assert(!ctrl.flags.in_completion_queue);
    const previous_result = req.result;
    req.result = result;
    loop.completions.push(io, req) catch |err| {
        req.result = previous_result;
        return err;
    };
    loop.backend.wake();
}

pub fn post_completion(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    req: *request.Request,
    result: errors.Result,
) errors.Error!void {
    const before = req.load_control_atomic();
    const next = try req.try_post_completion_atomic();
    const previous_result = req.result;
    req.result = result;
    loop.completions.push(io, req) catch |err| {
        req.result = previous_result;
        std.debug.assert(req.cmpxchg_control_atomic(next, before) == null);
        return err;
    };
    loop.backend.wake();
}

fn store_completion(req: *request.Request, tr: request.Transition, result: errors.Result) void {
    req.result = result;
    req.hot.generation = tr.hot.generation;
    req.hot.sequence = tr.hot.sequence;
    req.store_control_atomic(tr.hot.get_control());
}

pub fn Driver(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const has_ops = loop_config.has_all_ops(Backend);
        const has_write_ops = loop_config.has_write_ops(Backend);

        comptime {
            if (loop_config.has_any_ops(Backend) and !has_ops) {
                @compileError("loop Backend must declare all optional op hooks");
            }
        }

        pub const Fd = if (@hasDecl(Backend, "Fd")) Backend.Fd else u8;
        pub const Interest = if (@hasDecl(Backend, "Interest")) Backend.Interest else u8;

        table: Table = .{},

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (comptime has_ops) return self.table.init_in_place(gpa, capacity_max);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            if (comptime has_ops) {
                self.table.deinit(gpa);
                return;
            }
            self.table = .{};
        }

        pub fn active_count(self: *const Self) u32 {
            if (comptime has_ops) return self.table.active_count();
            return 0;
        }

        fn validate_request_op(
            self: *const Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
        ) errors.Error!?*handle.Handle {
            for (self.table.slots) |slot| {
                if (slot.state != .unused and (slot.request == req or slot.cancel == req)) return error.Busy;
            }

            const owner_loop: ?*anyopaque = @ptrCast(loop);
            if (req.handle) |h| {
                const hot = try loop.validated_hot(h);
                switch (hot.get_state()) {
                    .closing, .closed => return error.Closing,
                    .active => {},
                    .idle, .unused => return error.InvalidArgument,
                }
            } else if (req.owner_loop != owner_loop) return error.InvalidArgument;
            if (req.load_control_atomic().state != .active) return error.InvalidArgument;
            return req.handle;
        }

        pub fn watch_fd(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
            fd: Fd,
            interest: Interest,
        ) errors.Error!void {
            if (comptime has_ops) {
                const h = (try self.validate_request_op(Loop, loop, req)) orelse return error.InvalidArgument;
                const reservation = try self.table.reserve();
                errdefer self.table.abort(reservation);
                try Backend.watch_fd(&loop.backend, fd, interest, reservation.token);
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn submit_read(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
            fd: Fd,
            buf: []u8,
            offset: u64,
        ) errors.Error!void {
            if (comptime has_ops) {
                const h = try self.validate_request_op(Loop, loop, req);
                const reservation = try self.table.reserve();
                errdefer self.table.abort(reservation);
                try Backend.submit_read(&loop.backend, fd, buf, offset, reservation.token);
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn submit_write(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
            fd: Fd,
            buf: []const u8,
            offset: u64,
        ) errors.Error!void {
            if (comptime has_ops and has_write_ops) {
                const h = try self.validate_request_op(Loop, loop, req);
                const reservation = try self.table.reserve();
                errdefer self.table.abort(reservation);
                try Backend.submit_write(&loop.backend, fd, buf, offset, reservation.token);
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn has_pending_cancels(self: *const Self) bool {
            if (comptime has_ops) {
                if (self.table.live_slots == 0) return false;
                for (self.table.slots) |slot| {
                    if (slot.state == .cancel_pending) return true;
                }
            }
            return false;
        }

        pub fn cancel_operation(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            target: *request.Request,
            cancel: *request.Request,
        ) errors.Error!request.CancelOutcome {
            if (comptime !has_ops) return error.NotSupported;
            switch (target.load_control_atomic().state) {
                .idle => return .not_submitted,
                .completing, .callback => return .already_completed,
                .submitted, .queued, .active => {},
            }
            const index = self.table.find_by_request(target) orelse return .busy;
            const slot = &self.table.slots[index];
            if (slot.state != .active or slot.cancel != null) return .busy;
            if (cancel.handle != target.handle) return error.InvalidArgument;
            if (cancel.load_control_atomic().state != .idle) return error.Busy;

            const previous_hot = cancel.hot;
            const previous_result = cancel.result;
            loop.submit_request(cancel) catch |err| return err;
            errdefer {
                slot.cancel = null;
                slot.state = .active;
                self.rollback_cancel_request(Loop, loop, cancel, previous_hot, previous_result);
            }
            try loop.activate_request(cancel);
            slot.cancel = cancel;
            slot.state = .cancel_pending;
            const token = Token.encode(index, slot.generation);
            Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                error.QueueFull => return .accepted,
                error.Busy => slot.state = .cancel_requested,
                else => return err,
            };
            slot.state = .cancel_requested;
            return .accepted;
        }

        fn rollback_cancel_request(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            cancel: *request.Request,
            previous_hot: request.HotRecord,
            previous_result: errors.Result,
        ) void {
            _ = self;
            if (cancel.handle) |h| {
                loop.handle_finish_op(h) catch {
                    std.debug.assert(false);
                };
            }
            std.debug.assert(loop.pending_requests > 0);
            loop.pending_requests -= 1;
            cancel.hot = previous_hot;
            cancel.result = previous_result;
            cancel.owner_loop = null;
            cancel.store_control_atomic(previous_hot.get_control());
        }

        /// Best-effort close cancellation: failed attempts stay pending for retry_cancels.
        pub fn cancel_for_handle(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            h: *handle.Handle,
        ) void {
            if (comptime has_ops) {
                if (self.table.live_slots == 0) return;
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .active or slot.handle != h) continue;
                    slot.state = .cancel_pending;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                        error.Busy => slot.state = .cancel_requested,
                        else => continue,
                    };
                    slot.state = .cancel_requested;
                }
            }
        }

        pub fn retry_cancels(self: *Self, comptime Loop: type, loop: *Loop) errors.Error!void {
            if (comptime has_ops) {
                if (self.table.live_slots == 0) return;
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .cancel_pending) continue;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                        error.QueueFull => continue,
                        error.Busy => slot.state = .cancel_requested,
                        else => return err,
                    };
                    slot.state = .cancel_requested;
                }
                return;
            }
        }

        fn process_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            io: std.Io,
            event: Backend.Event,
        ) errors.Error!void {
            const decoded = Token.decode(event.token) orelse return;
            const slot = self.table.resolve(event.token) orelse return;
            if (slot.state != .active and slot.state != .cancel_pending and
                slot.state != .cancel_requested) return;
            const req = slot.request orelse return;
            const index = decoded.index;
            std.debug.assert(index < self.table.slots.len);
            const hot = req.hot_snapshot();
            const target_tr = try request.transition_post_completion(hot);
            const cancel_req = slot.cancel;
            var cancel_tr: ?request.Transition = null;
            if (cancel_req) |cr| cancel_tr = try request.transition_post_completion(cr.hot_snapshot());
            const required: u32 = if (cancel_req != null) 2 else 1;
            const reservation = try loop.completions.reserve(io, required);
            const canceled = event.get_flags().canceled;
            const result: errors.Result = Backend.event_result(&loop.backend, event);
            const finish_result = Backend.finish_token(&loop.backend, event.token);
            if (finish_result) |_| {} else |err| {
                // Canceled registrations were already removed by the backend.
                if (err != error.InvalidArgument or !canceled) {
                    loop.completions.rollback(io, reservation);
                    return err;
                }
            }
            self.table.clear(index);
            store_completion(req, target_tr, result);
            if (cancel_req) |cr| {
                const cancel_result: errors.Result = if (canceled)
                    .{ .progress = .{ .amount = 0 } }
                else
                    .{ .failure = .{ .kind = error.Busy } };
                store_completion(cr, cancel_tr.?, cancel_result);
            }
            loop.completions.commit(io, reservation, req, cancel_req);
        }

        pub fn process_ready(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            io: std.Io,
            events: []const Backend.Event,
            processed: *usize,
        ) errors.Error!void {
            if (comptime has_ops) {
                for (events, 0..) |event, event_index| {
                    try self.process_event(Loop, loop, io, event);
                    processed.* = event_index + 1;
                }
            }
        }
    };
}
