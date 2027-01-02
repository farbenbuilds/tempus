//! Loop-owned generation-tagged socket operation driver for TCP streams and UDP.
//!
//! Direct backends execute socket operations on their native completion path.
//! Readiness backends share one one-shot waiter per socket, try nonblocking I/O
//! immediately, rearm after would-block, and keep stable operation storage
//! until each terminal completion is routed to its transport callback.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const contract = @import("../platform/contract.zig");
const socket_mod = @import("../platform/socket.zig");
const pipe_mod = @import("../platform/pipe.zig");
const types = @import("stream_driver/types.zig");
const pipe_driver = @import("stream_driver/pipe.zig");
const attach = @import("stream_driver/attach.zig");
const Liveness = @import("stream_driver/liveness.zig").Liveness;

pub const token_flag = types.token_flag;
pub const wait_bit = types.wait_bit;
pub const token_generation_max = types.token_generation_max;
pub const OpKind = types.OpKind;
pub const CancelOutcome = types.CancelOutcome;
pub const DatagramInfo = types.DatagramInfo;
pub const CompletionCallback = types.CompletionCallback;
pub const TokenInfo = types.TokenInfo;
pub const encode_token = types.encode_token;
pub const decode_token = types.decode_token;
pub const SlotState = types.SlotState;
pub const Mode = types.Mode;
const Slot = types.Slot;
const WaitSlot = types.WaitSlot;
const clear_wait = types.clear_wait;
const canceled_result = types.canceled_result;
const discard_accepted = types.discard_accepted;
const direction_interest = types.direction_interest;
const next_generation = types.next_generation;
pub const encode_wait_token = types.encode_wait_token;
pub const decode_wait_token = types.decode_wait_token;
const try_ready_syscall = types.try_ready_syscall;
const deliver = types.deliver;

pub fn Driver(comptime Backend: type) type {
    const has_stream = @hasDecl(Backend, "stream_supports_direct") and
        @hasDecl(Backend, "stream_submit_accept") and
        @hasDecl(Backend, "stream_submit_connect") and
        @hasDecl(Backend, "stream_submit_send") and
        @hasDecl(Backend, "stream_submit_recv") and
        @hasDecl(Backend, "stream_submit_sendmsg") and
        @hasDecl(Backend, "stream_submit_recvmsg") and
        @hasDecl(Backend, "stream_watch") and
        @hasDecl(Backend, "stream_rearm") and
        @hasDecl(Backend, "stream_cancel") and
        @hasDecl(Backend, "stream_finish");
    const has_pipe = has_stream and @hasDecl(Backend, "stream_pipe_supports_direct") and
        @hasDecl(Backend, "stream_submit_pipe_read") and
        @hasDecl(Backend, "stream_submit_pipe_write") and
        @hasDecl(Backend, "stream_watch_pipe") and
        @hasDecl(Backend, "stream_rearm") and
        @hasDecl(Backend, "stream_cancel") and
        @hasDecl(Backend, "stream_finish");

    return struct {
        const Self = @This();

        slots: []Slot = &.{},
        waits: []WaitSlot = &.{},
        liveness: Liveness = .{},

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (capacity_max == 0) return error.InvalidArgument;
            const slots = try gpa.alloc(Slot, @intCast(capacity_max));
            errdefer gpa.free(slots);
            const waits = try gpa.alloc(WaitSlot, @intCast(capacity_max));
            for (slots) |*slot| slot.* = .{};
            for (waits) |*wait| wait.* = .{};
            self.* = .{ .slots = slots, .waits = waits, .liveness = .{} };
        }

        /// Frees driver storage; requires no active slots or waiters.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(self.liveness.live_slots == 0 and self.liveness.live_waits == 0);
            std.debug.assert(self.liveness.retry_waits == 0 and self.liveness.teardown_waits == 0);
            self.liveness.assert_consistent(self.slots);
            for (self.waits) |wait| std.debug.assert(!wait.active);
            if (self.waits.len > 0) gpa.free(self.waits);
            if (self.slots.len > 0) gpa.free(self.slots);
            self.* = .{};
        }

        pub fn active_count(self: *const Self) u32 {
            return self.liveness.live_slots;
        }
        pub fn has_pending_cancels(self: *const Self) bool {
            return self.liveness.has_pending_cancels();
        }
        pub fn close_pending_count(self: *const Self) u32 {
            return self.liveness.teardown_waits;
        }

        fn find_free(self: *Self) ?*Slot {
            for (self.slots) |*slot| {
                if (slot.state == .unused) return slot;
            }
            return null;
        }

        fn find_by_token(self: *Self, token: u64) ?*Slot {
            const info = decode_token(token) orelse return null;
            if (info.index >= self.slots.len) return null;
            const slot = &self.slots[info.index];
            if (slot.state == .unused or slot.generation != info.generation) return null;
            return slot;
        }

        fn is_waiting(slot: *const Slot, wait: *const WaitSlot) bool {
            return attach.slot_waits_on(slot, wait);
        }

        fn finish_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
        ) errors.Error!void {
            return attach.finish_wait(Loop, loop, &self.liveness, wait);
        }

        const direct_supported = types.direct_supported;
        const direction_matches = types.direction_matches;

        /// Submits a socket operation on stable driver storage; loop-thread-only.
        pub fn submit(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            kind: OpKind,
            sock: *socket_mod.Socket,
            bound: *handle.Handle,
            buffer: []const u8,
            endpoint: contract.Endpoint,
            native: ?*anyopaque,
            context: *anyopaque,
            callback: CompletionCallback,
        ) errors.Error!u64 {
            if (comptime has_stream) {
                if (!sock.is_valid()) return error.InvalidArgument;
                if ((kind == .send or kind == .recv) and buffer.len == 0) return error.InvalidArgument;
                const needs_native = kind == .connect or kind == .sendmsg or kind == .recvmsg;
                if (needs_native != (native != null)) return error.InvalidArgument;
                const slot = self.find_free() orelse return error.QueueFull;
                const generation = next_generation(slot.generation);
                const token = encode_token(types.slot_index(self.slots, slot), generation);
                slot.* = .{
                    .token = token,
                    .generation = generation,
                    .kind = kind,
                    .socket = sock,
                    .bound_handle = bound,
                    .context = context,
                    .callback = callback,
                    .buffer = @constCast(buffer),
                    .native = native,
                };
                self.liveness.set_slot_state(slot, .active);
                errdefer {
                    if (kind == .accept) socket_mod.cleanup_accept(&slot.accept_state);
                    self.liveness.clear_slot(slot);
                }
                try attach.prepare_slot(slot, kind, buffer, endpoint);

                if (direct_supported(Backend, &loop.backend, kind)) {
                    slot.mode = .direct;
                    if (try types.submit_direct(
                        Backend,
                        &loop.backend,
                        slot,
                        kind,
                        sock,
                        native,
                        token,
                    )) {
                        self.liveness.set_slot_state(slot, .pending_complete);
                    }
                    return token;
                }
                return attach.submit_readiness(
                    self.slots,
                    self.waits,
                    Loop,
                    loop,
                    slot,
                    kind,
                    sock,
                    endpoint,
                    has_pipe,
                    &self.liveness,
                );
            } else return error.NotSupported;
        }

        /// Submits a pipe operation on stable driver storage; loop-thread-only.
        pub fn submit_pipe(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            kind: OpKind,
            pipe: *pipe_mod.Handle,
            bound: *handle.Handle,
            buffer: []const u8,
            context: *anyopaque,
            callback: CompletionCallback,
        ) errors.Error!u64 {
            if (comptime has_pipe) {
                return pipe_driver.submit(
                    self.slots,
                    self.waits,
                    Loop,
                    loop,
                    kind,
                    pipe,
                    bound,
                    buffer,
                    context,
                    callback,
                    &self.liveness,
                );
            } else return error.NotSupported;
        }

        fn sync_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
            force_rearm: bool,
        ) errors.Error!void {
            return attach.sync_wait(self.slots, Loop, loop, &self.liveness, wait, force_rearm);
        }

        fn fail_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
            err: errors.Error,
        ) errors.Error!void {
            try self.finish_wait(Loop, loop, wait);
            var index: usize = 0;
            while (index < self.slots.len) : (index += 1) {
                const slot = &self.slots[index];
                if (!is_waiting(slot, wait)) continue;
                slot.waiting = false;
                slot.wait = null;
                try deliver(Loop, slot, .{ .failure = .{ .kind = err } }, 0, &self.liveness);
            }
        }

        fn detach_wait_slot(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
        ) errors.Error!void {
            const wait = slot.wait orelse return;
            std.debug.assert(wait.waiters > 0);
            slot.waiting = false;
            slot.wait = null;
            wait.waiters -= 1;
            self.sync_wait(Loop, loop, wait, false) catch |err| {
                slot.waiting = true;
                slot.wait = wait;
                wait.waiters += 1;
                return err;
            };
        }

        /// Cancels one active socket operation; loop-thread-only.
        pub fn cancel(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            token: u64,
        ) errors.Error!CancelOutcome {
            if (comptime has_stream) {
                const slot = self.find_by_token(token) orelse return error.InvalidArgument;
                switch (slot.state) {
                    .unused => return error.InvalidArgument,
                    .pending_complete => {
                        discard_accepted(slot);
                        slot.result = canceled_result();
                        return .accepted;
                    },
                    .cancel_pending => return .accepted,
                    .cancel_retry, .active => {},
                }
                if (slot.mode == .readiness) {
                    if (slot.waiting) try self.detach_wait_slot(Loop, loop, slot);
                    slot.result = canceled_result();
                    self.liveness.set_slot_state(slot, .pending_complete);
                    return .accepted;
                }
                Backend.stream_cancel(&loop.backend, token) catch |err| switch (err) {
                    error.Busy => return .busy,
                    else => return err,
                };
                self.liveness.set_slot_state(slot, .cancel_pending);
                return .accepted;
            } else return error.NotSupported;
        }

        /// Best-effort close cancellation for every slot and persistent wait bound to a handle.
        pub fn cancel_for_handle(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            h: *handle.Handle,
        ) void {
            if (comptime !has_stream) return;
            if (comptime has_stream) {
                if (self.liveness.live_waits != 0) {
                    for (self.waits) |*wait| {
                        if (!wait.active or wait.bound_handle != h) continue;
                        self.liveness.mark_wait_teardown(wait);
                    }
                }
                if (self.liveness.live_slots != 0) {
                    for (self.slots) |*slot| {
                        if (slot.state == .unused or slot.bound_handle != h) continue;
                        if (slot.state == .pending_complete) continue;
                        if (slot.state != .active and slot.state != .cancel_retry) continue;
                        self.cancel_slot_for_handle(Loop, loop, slot);
                    }
                }
                if (self.liveness.live_waits != 0) {
                    for (self.waits) |*wait| {
                        if (!wait.active or wait.bound_handle != h) continue;
                        if (attach.wait_has_waiters(wait)) continue;
                        self.finish_wait(Loop, loop, wait) catch {
                            // Record for retry_cancels; close stays gated on this wait.
                            attach.note_wait_failure(&self.liveness, wait);
                        };
                    }
                }
            }
        }

        fn cancel_slot_for_handle(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
        ) void {
            if (slot.mode != .readiness) {
                self.cancel_direct_slot(Loop, loop, slot);
                return;
            }
            if (slot.waiting) {
                self.detach_wait_slot(Loop, loop, slot) catch {
                    self.liveness.set_slot_state(slot, .cancel_retry);
                    return;
                };
            }
            slot.result = canceled_result();
            self.liveness.set_slot_state(slot, .pending_complete);
        }

        fn cancel_direct_slot(self: *Self, comptime Loop: type, loop: *Loop, slot: *Slot) void {
            Backend.stream_cancel(&loop.backend, slot.token) catch |err| switch (err) {
                error.Busy => {
                    self.liveness.set_slot_state(slot, .cancel_pending);
                    return;
                },
                else => {
                    self.liveness.set_slot_state(slot, .cancel_retry);
                    return;
                },
            };
            self.liveness.set_slot_state(slot, .cancel_pending);
        }

        /// Retries pending close cancellations and dirty waits; loop-thread-only.
        pub fn retry_cancels(self: *Self, comptime Loop: type, loop: *Loop) errors.Error!void {
            if (comptime !has_stream) return;
            if (comptime has_stream) {
                if (self.liveness.retry_waits != 0) {
                    try attach.retry_waits(self.slots, self.waits, Loop, loop, &self.liveness);
                }
                if (self.liveness.live_slots == 0) return;
                if (!self.liveness.has_cancel_retry()) return;
                for (self.slots) |*slot| {
                    if (slot.state != .cancel_retry) continue;
                    try self.retry_cancel_slot(Loop, loop, slot);
                }
            }
        }

        fn retry_cancel_slot(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
        ) errors.Error!void {
            if (slot.mode == .readiness) {
                if (slot.waiting) {
                    self.detach_wait_slot(Loop, loop, slot) catch |err| {
                        if (slot.wait) |wait| {
                            if (wait.teardown and wait.retry_attempts >= attach.max_wait_retries) {
                                attach.force_teardown_wait(
                                    self.slots,
                                    Loop,
                                    loop,
                                    &self.liveness,
                                    wait,
                                );
                            }
                        }
                        return err;
                    };
                }
                slot.result = canceled_result();
                self.liveness.set_slot_state(slot, .pending_complete);
                return;
            }
            Backend.stream_cancel(&loop.backend, slot.token) catch |err| switch (err) {
                error.QueueFull => return,
                error.Busy => {
                    self.liveness.set_slot_state(slot, .cancel_pending);
                    return;
                },
                else => return err,
            };
            self.liveness.set_slot_state(slot, .cancel_pending);
        }

        pub fn run_ready(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            io: std.Io,
        ) errors.Error!void {
            _ = loop;
            _ = io;
            if (comptime !has_stream) return;
            if (comptime has_stream) {
                self.liveness.assert_invariants(self.slots.len);
                if (self.liveness.live_slots == 0 or !self.liveness.has_pending_complete()) return;
                // Index loop is bounded by the driver slot capacity.
                var index: usize = 0;
                while (index < self.slots.len) : (index += 1) {
                    const slot = &self.slots[index];
                    if (slot.state != .pending_complete) continue;
                    const result = slot.result;
                    const accepted_raw = slot.accepted_raw;
                    try deliver(Loop, slot, result, accepted_raw, &self.liveness);
                }
            }
        }

        fn finish_direct_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
            event: Backend.Event,
        ) errors.Error!void {
            const result = Backend.event_result(&loop.backend, event);
            const finalized = types.finalize_direct_result(
                slot,
                result,
                event.get_flags().datagram_truncated,
            );
            try Backend.stream_finish(&loop.backend, event.token);
            try deliver(Loop, slot, finalized.result, finalized.accepted_raw, &self.liveness);
        }

        fn finish_wait_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
            event: Backend.Event,
        ) errors.Error!void {
            if (event.get_flags().canceled) {
                return self.fail_wait(Loop, loop, wait, error.Canceled);
            }
            const event_interest = event.get_interest();
            // Index loop is bounded by the driver slot capacity.
            var index: usize = 0;
            while (index < self.slots.len) : (index += 1) {
                const slot = &self.slots[index];
                if (slot.state != .active or !slot.waiting or slot.wait != wait) continue;
                if (!direction_matches(slot.kind, event_interest)) continue;
                if (!try try_ready_syscall(slot)) continue;
                if (slot.kind == .connect and event.result_code < 0) {
                    switch (slot.result) {
                        .progress => slot.result = Backend.event_result(&loop.backend, event),
                        .failure => {},
                    }
                }
                slot.waiting = false;
                slot.wait = null;
                std.debug.assert(wait.waiters > 0);
                wait.waiters -= 1;
                try deliver(Loop, slot, slot.result, slot.accepted_raw, &self.liveness);
            }
            try self.sync_wait(Loop, loop, wait, true);
        }

        fn process_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            event: Backend.Event,
        ) errors.Error!void {
            if (decode_wait_token(event.token)) |info| {
                return self.process_wait_event(Loop, loop, event, info);
            }
            if (decode_token(event.token)) |info| {
                return self.process_direct_event(Loop, loop, event, info);
            }
        }

        fn process_wait_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            event: Backend.Event,
            info: TokenInfo,
        ) errors.Error!void {
            if (info.index >= self.waits.len) return;
            const wait = &self.waits[info.index];
            if (!wait.active or wait.generation != info.generation) return;
            try self.finish_wait_event(Loop, loop, wait, event);
        }

        fn process_direct_event(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            event: Backend.Event,
            info: TokenInfo,
        ) errors.Error!void {
            if (info.index >= self.slots.len) return;
            const slot = &self.slots[info.index];
            if (slot.state == .unused or slot.generation != info.generation or slot.mode != .direct) return;
            try self.finish_direct_event(Loop, loop, slot, event);
        }

        /// Processes a bounded backend event batch on the loop thread.
        pub fn process_events(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            io: std.Io,
            events: []const Backend.Event,
            processed: *usize,
        ) errors.Error!void {
            _ = io;
            if (comptime !has_stream) {
                processed.* = events.len;
                return;
            }
            if (comptime has_stream) {
                if (self.liveness.live_slots == 0) {
                    processed.* = events.len;
                    return;
                }
                for (events, 0..) |event, index| {
                    try self.process_event(Loop, loop, event);
                    processed.* = index + 1;
                }
            }
        }
    };
}
