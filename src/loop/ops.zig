//! Generation-tagged loop operation table and comptime backend op driver.
//!
//! Backends opt into loop-managed operations by declaring all optional op
//! hooks. Backends without them compile with fallback types and never allocate
//! an op table.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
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

    pub fn init_in_place(self: *Table, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
        if (capacity_max == 0) return error.InvalidArgument;
        const slots = try gpa.alloc(Slot, @intCast(capacity_max));
        for (slots) |*slot| slot.* = .{};
        self.* = .{ .slots = slots };
    }

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        if (self.slots.len > 0) gpa.free(self.slots);
        self.* = .{};
    }

    pub fn active_count(self: *const Table) u32 {
        var count: u32 = 0;
        for (self.slots) |slot| {
            if (slot.state != .unused) count += 1;
        }
        return count;
    }

    pub fn reserve(self: *Table) errors.Error!Reservation {
        for (self.slots, 0..) |*slot, raw_index| {
            if (slot.state != .unused) continue;
            const generation = next_generation(slot.generation);
            slot.* = .{ .generation = generation, .state = .reserved };
            const index: u32 = @intCast(raw_index);
            return .{ .index = index, .token = Token.encode(index, generation) };
        }
        return error.QueueFull;
    }

    pub fn commit(self: *Table, r: Reservation, req: *request.Request, h: *handle.Handle) void {
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        const decoded = Token.decode(r.token).?;
        std.debug.assert(slot.generation == decoded.generation);
        slot.request = req;
        slot.handle = h;
        slot.state = .active;
    }

    pub fn abort(self: *Table, r: Reservation) void {
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        slot.* = .{ .generation = slot.generation, .state = .unused };
    }

    pub fn resolve(self: *Table, token: u64) ?*Slot {
        const decoded = Token.decode(token) orelse return null;
        if (decoded.index >= self.slots.len) return null;
        const slot = &self.slots[decoded.index];
        if (slot.state == .unused or slot.state == .reserved) return null;
        if (slot.generation != decoded.generation) return null;
        return slot;
    }

    pub fn clear(self: *Table, index: u32) void {
        const slot = &self.slots[index];
        std.debug.assert(slot.state != .unused and slot.state != .reserved);
        slot.* = .{ .generation = next_generation(slot.generation), .state = .unused };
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
        std.debug.assert(loop.pending_requests > 0);
        if (req.handle) |h| {
            loop.handle_finish_op(h) catch {
                std.debug.assert(false);
            };
        }
        loop.pending_requests -= 1;
        req.hot.sequence = 0;
        return true;
    }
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
        std.debug.assert(loop.pending_requests > 0);
        if (req.handle) |h| {
            loop.handle_finish_op(h) catch {
                std.debug.assert(false);
            };
        }
        loop.pending_requests -= 1;
        req.hot.sequence = 0;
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

fn snapshot_request(req: *request.Request) request.HotRecord {
    const ctrl = req.load_control_atomic();
    return .{
        .control = @backingInt(ctrl),
        .generation = req.hot.generation,
        .sequence = req.hot.sequence,
    };
}

fn store_completion(req: *request.Request, tr: request.Transition, result: errors.Result) void {
    req.result = result;
    req.hot.generation = tr.hot.generation;
    req.hot.sequence = tr.hot.sequence;
    req.store_control_atomic(tr.hot.get_control());
}

fn has_all_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") and @hasDecl(Backend, "Interest") and
        @hasDecl(Backend, "watch_fd") and @hasDecl(Backend, "submit_read") and
        @hasDecl(Backend, "cancel_token") and @hasDecl(Backend, "finish_token") and
        @hasDecl(Backend, "event_result") and @hasDecl(Backend, "poll_event_limit");
}

fn has_any_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") or @hasDecl(Backend, "Interest") or
        @hasDecl(Backend, "watch_fd") or @hasDecl(Backend, "submit_read") or
        @hasDecl(Backend, "cancel_token") or @hasDecl(Backend, "finish_token") or
        @hasDecl(Backend, "event_result");
}

pub fn Driver(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const has_ops = has_all_ops(Backend);

        comptime {
            if (has_any_ops(Backend) and !has_ops) {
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
        ) errors.Error!*handle.Handle {
            for (self.table.slots) |slot| {
                if (slot.state != .unused and slot.request == req) return error.Busy;
            }

            const h = req.handle orelse return error.InvalidArgument;
            const hot = try loop.validated_hot(h);
            switch (hot.get_state()) {
                .closing, .closed => return error.Closing,
                .active => {},
                .idle, .unused => return error.InvalidArgument,
            }
            if (req.load_control_atomic().state != .active) return error.InvalidArgument;
            return h;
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
                const h = try self.validate_request_op(Loop, loop, req);
                const reservation = try self.table.reserve();
                Backend.watch_fd(&loop.backend, fd, interest, reservation.token) catch |err| {
                    self.table.abort(reservation);
                    return err;
                };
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
                Backend.submit_read(&loop.backend, fd, buf, offset, reservation.token) catch |err| {
                    self.table.abort(reservation);
                    return err;
                };
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn has_pending_cancels(self: *const Self) bool {
            if (comptime has_ops) {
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
            const target_handle = target.handle orelse return error.InvalidArgument;
            if (cancel.handle == null or cancel.handle != target_handle) return error.InvalidArgument;
            if (cancel.load_control_atomic().state != .idle) return error.Busy;

            const previous_hot = cancel.hot;
            const previous_result = cancel.result;
            loop.submit_request(cancel) catch |err| return err;
            loop.activate_request(cancel) catch |err| {
                self.rollback_cancel_request(Loop, loop, cancel, previous_hot, previous_result);
                return err;
            };
            slot.cancel = cancel;
            slot.state = .cancel_pending;
            const token = Token.encode(index, slot.generation);
            Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                error.QueueFull => return .accepted,
                error.Busy => {
                    slot.state = .cancel_requested;
                    return .accepted;
                },
                else => {
                    slot.cancel = null;
                    slot.state = .active;
                    self.rollback_cancel_request(Loop, loop, cancel, previous_hot, previous_result);
                    return err;
                },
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
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .active or slot.handle != h) continue;
                    slot.state = .cancel_pending;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                        error.Busy => {
                            slot.state = .cancel_requested;
                            continue;
                        },
                        else => continue,
                    };
                    slot.state = .cancel_requested;
                }
            }
        }

        pub fn retry_cancels(self: *Self, comptime Loop: type, loop: *Loop) errors.Error!void {
            if (comptime has_ops) {
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .cancel_pending) continue;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                        error.QueueFull => continue,
                        error.Busy => {
                            slot.state = .cancel_requested;
                            continue;
                        },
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
            const hot = snapshot_request(req);
            const target_tr = try request.transition_post_completion(hot);
            const cancel_req = slot.cancel;
            var cancel_tr: ?request.Transition = null;
            if (cancel_req) |cr| cancel_tr = try request.transition_post_completion(snapshot_request(cr));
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
