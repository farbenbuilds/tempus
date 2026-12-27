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
const types = @import("stream_driver/types.zig");

pub const token_flag = types.token_flag;
pub const wait_bit = types.wait_bit;
pub const token_generation_max = types.token_generation_max;
pub const OpKind = types.OpKind;
pub const CancelOutcome = types.CancelOutcome;
pub const CompletionCallback = types.CompletionCallback;
pub const TokenInfo = types.TokenInfo;
pub const encode_token = types.encode_token;
pub const decode_token = types.decode_token;
pub const SlotState = types.SlotState;
pub const Mode = types.Mode;
const Slot = types.Slot;
const WaitSlot = types.WaitSlot;
const clear_slot = types.clear_slot;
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

    return struct {
        const Self = @This();

        slots: []Slot = &.{},
        waits: []WaitSlot = &.{},

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (capacity_max == 0) return error.InvalidArgument;
            const slots = try gpa.alloc(Slot, @intCast(capacity_max));
            errdefer gpa.free(slots);
            const waits = try gpa.alloc(WaitSlot, @intCast(capacity_max));
            for (slots) |*slot| slot.* = .{};
            for (waits) |*wait| wait.* = .{};
            self.* = .{ .slots = slots, .waits = waits };
        }
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(self.active_count() == 0);
            for (self.waits) |wait| std.debug.assert(!wait.active);
            if (self.waits.len > 0) gpa.free(self.waits);
            if (self.slots.len > 0) gpa.free(self.slots);
            self.* = .{};
        }

        pub fn active_count(self: *const Self) u32 {
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.state != .unused) count += 1;
            }
            return count;
        }
        pub fn has_pending_cancels(self: *const Self) bool {
            for (self.slots) |slot| {
                if (slot.state == .cancel_pending or slot.state == .cancel_retry or
                    slot.state == .pending_complete) return true;
            }
            return false;
        }

        fn find_free(self: *Self) ?*Slot {
            for (self.slots) |*slot| {
                if (slot.state == .unused) return slot;
            }
            return null;
        }

        fn find_free_wait(self: *Self) ?*WaitSlot {
            for (self.waits) |*wait| {
                if (!wait.active) return wait;
            }
            return null;
        }

        fn find_wait_for_socket(self: *Self, sock: *socket_mod.Socket) ?*WaitSlot {
            for (self.waits) |*wait| {
                if (wait.active and wait.socket == sock) return wait;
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

        fn slot_index(self: *const Self, slot: *const Slot) u32 {
            return @intCast((@intFromPtr(slot) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot));
        }

        fn wait_index(self: *const Self, wait: *const WaitSlot) u32 {
            return @intCast((@intFromPtr(wait) - @intFromPtr(self.waits.ptr)) / @sizeOf(WaitSlot));
        }

        fn is_waiting(slot: *const Slot, wait: *const WaitSlot) bool {
            return slot.waiting and slot.wait == wait and
                (slot.state == .active or slot.state == .cancel_retry);
        }

        fn combine_interest(self: *const Self, wait: *const WaitSlot) contract.Interest {
            var merged = contract.Interest{ .oneshot = true };
            for (self.slots) |*slot| {
                if (!is_waiting(slot, wait)) continue;
                const dir = direction_interest(slot.kind);
                if (dir.readable) merged.readable = true;
                if (dir.writable) merged.writable = true;
            }
            return merged;
        }

        fn has_waiters(self: *const Self, wait: *const WaitSlot) bool {
            for (self.slots) |*slot| {
                if (is_waiting(slot, wait)) return true;
            }
            return false;
        }

        const direct_supported = types.direct_supported;
        const direction_matches = types.direction_matches;

        fn attach_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
        ) errors.Error!void {
            const sock = slot.socket orelse return error.InvalidArgument;
            const dir = direction_interest(slot.kind);
            if (self.find_wait_for_socket(sock)) |wait| {
                var merged = wait.interest;
                if (dir.readable) merged.readable = true;
                if (dir.writable) merged.writable = true;
                const changed = @backingInt(merged) != @backingInt(wait.interest);
                if (changed or wait.needs_rearm) {
                    wait.needs_rearm = true;
                    try Backend.stream_rearm(&loop.backend, wait.token, merged);
                    wait.interest = merged;
                    wait.needs_rearm = false;
                }
                slot.wait = wait;
                slot.waiting = true;
                return;
            }
            const wait = self.find_free_wait() orelse return error.QueueFull;
            const generation = next_generation(wait.generation);
            const token = encode_wait_token(self.wait_index(wait), generation);
            var initial = contract.Interest{ .oneshot = true };
            if (dir.readable) initial.readable = true;
            if (dir.writable) initial.writable = true;
            wait.* = .{
                .token = token,
                .generation = generation,
                .active = true,
                .socket = sock,
                .interest = initial,
            };
            Backend.stream_watch(&loop.backend, sock, initial, token) catch |err| {
                clear_wait(wait);
                return err;
            };
            slot.wait = wait;
            slot.waiting = true;
        }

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
            if (comptime !has_stream) return error.NotSupported;
            if (comptime has_stream) {
                if (!sock.is_valid()) return error.InvalidArgument;
                if ((kind == .send or kind == .recv) and buffer.len == 0) return error.InvalidArgument;
                const needs_native = kind == .connect or kind == .sendmsg or kind == .recvmsg;
                if (needs_native != (native != null)) return error.InvalidArgument;
                const slot = self.find_free() orelse return error.QueueFull;
                const generation = next_generation(slot.generation);
                const token = encode_token(self.slot_index(slot), generation);
                slot.* = .{
                    .token = token,
                    .generation = generation,
                    .state = .active,
                    .kind = kind,
                    .socket = sock,
                    .bound_handle = bound,
                    .context = context,
                    .callback = callback,
                    .buffer = @constCast(buffer),
                    .native = native,
                };
                errdefer {
                    if (kind == .accept) socket_mod.cleanup_accept(&slot.accept_state);
                    clear_slot(slot);
                }
                if (kind == .accept) try socket_mod.prepare_accept(&slot.accept_state);
                if (kind == .sendmsg) {
                    const state = types.datagram_send_state(slot) orelse return error.InvalidArgument;
                    try socket_mod.prepare_datagram_send(state, buffer, endpoint);
                }
                if (kind == .recvmsg) {
                    const state = types.datagram_recv_state(slot) orelse return error.InvalidArgument;
                    try socket_mod.prepare_datagram_recv(state, slot.buffer);
                }

                if (direct_supported(Backend, &loop.backend, kind)) {
                    slot.mode = .direct;
                    switch (kind) {
                        .accept => try Backend.stream_submit_accept(
                            &loop.backend,
                            sock,
                            &slot.accept_state,
                            token,
                        ),
                        .connect => {
                            const address: *socket_mod.ConnectAddressState =
                                @ptrCast(@alignCast(native orelse return error.InvalidArgument));
                            const address_ptr: *const anyopaque = @ptrCast(&address.bytes);
                            try Backend.stream_submit_connect(
                                &loop.backend,
                                sock,
                                address_ptr,
                                address.len,
                                token,
                            );
                        },
                        .send => try Backend.stream_submit_send(&loop.backend, sock, slot.buffer, token),
                        .recv => try Backend.stream_submit_recv(&loop.backend, sock, slot.buffer, token),
                        .sendmsg => {
                            const state = types.datagram_send_state(slot) orelse return error.InvalidArgument;
                            try Backend.stream_submit_sendmsg(
                                &loop.backend,
                                sock,
                                state,
                                slot.buffer,
                                token,
                            );
                        },
                        .recvmsg => {
                            const state = types.datagram_recv_state(slot) orelse return error.InvalidArgument;
                            const outcome = try Backend.stream_submit_recvmsg(
                                &loop.backend,
                                sock,
                                state,
                                slot.buffer,
                                token,
                            );
                            if (outcome == .immediate_truncated) {
                                const buffer_len = slot.buffer.len;
                                const info = try socket_mod.finish_datagram_recv(
                                    state,
                                    buffer_len,
                                    buffer_len,
                                    true,
                                );
                                slot.result = .{ .progress = .{ .amount = @intCast(info.copied) } };
                                slot.state = .pending_complete;
                            }
                        },
                    }
                    return token;
                }

                slot.mode = .readiness;
                if (comptime socket_mod.is_windows) return error.NotSupported;
                if (kind == .connect) {
                    switch (try sock.connect_start(endpoint)) {
                        .connected => {
                            slot.result = .{ .progress = .{ .amount = 0 } };
                            slot.state = .pending_complete;
                            return token;
                        },
                        .failure => |failure| {
                            slot.result = .{ .failure = failure };
                            slot.state = .pending_complete;
                            return token;
                        },
                        .in_progress => {
                            try self.attach_wait(Loop, loop, slot);
                            return token;
                        },
                    }
                }
                if (try try_ready_syscall(slot)) {
                    slot.state = .pending_complete;
                    return token;
                }
                try self.attach_wait(Loop, loop, slot);
                return token;
            }
            unreachable;
        }

        fn sync_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
            force_rearm: bool,
        ) errors.Error!void {
            if (!self.has_waiters(wait)) {
                try Backend.stream_finish(&loop.backend, wait.token);
                clear_wait(wait);
                return;
            }
            const merged = self.combine_interest(wait);
            const changed = @backingInt(merged) != @backingInt(wait.interest);
            if (!force_rearm and !wait.needs_rearm and !changed) return;
            wait.needs_rearm = true;
            try Backend.stream_rearm(&loop.backend, wait.token, merged);
            wait.interest = merged;
            wait.needs_rearm = false;
        }

        fn fail_wait(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            wait: *WaitSlot,
            err: errors.Error,
        ) errors.Error!void {
            try Backend.stream_finish(&loop.backend, wait.token);
            clear_wait(wait);
            var index: usize = 0;
            while (index < self.slots.len) : (index += 1) {
                const slot = &self.slots[index];
                if (!is_waiting(slot, wait)) continue;
                slot.waiting = false;
                slot.wait = null;
                try deliver(Loop, slot, .{ .failure = .{ .kind = err } }, 0);
            }
        }

        fn detach_wait_slot(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            slot: *Slot,
        ) errors.Error!void {
            const wait = slot.wait orelse return;
            slot.waiting = false;
            slot.wait = null;
            self.sync_wait(Loop, loop, wait, false) catch |err| {
                slot.waiting = true;
                slot.wait = wait;
                return err;
            };
        }

        pub fn cancel(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            token: u64,
        ) errors.Error!CancelOutcome {
            if (comptime !has_stream) return error.NotSupported;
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
                    slot.state = .pending_complete;
                    return .accepted;
                }
                Backend.stream_cancel(&loop.backend, token) catch |err| switch (err) {
                    error.Busy => return .busy,
                    else => return err,
                };
                slot.state = .cancel_pending;
                return .accepted;
            }
            unreachable;
        }

        pub fn cancel_for_handle(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            h: *handle.Handle,
        ) void {
            if (comptime !has_stream) return;
            if (comptime has_stream) {
                for (self.slots) |*slot| {
                    if (slot.state == .unused or slot.bound_handle != h) continue;
                    if (slot.state == .pending_complete) continue;
                    if (slot.state != .active and slot.state != .cancel_retry) continue;
                    if (slot.mode == .readiness) {
                        if (slot.waiting) {
                            self.detach_wait_slot(Loop, loop, slot) catch {
                                slot.state = .cancel_retry;
                                continue;
                            };
                        }
                        slot.result = canceled_result();
                        slot.state = .pending_complete;
                        continue;
                    }
                    Backend.stream_cancel(&loop.backend, slot.token) catch |err| switch (err) {
                        error.Busy => {
                            slot.state = .cancel_pending;
                        },
                        else => {
                            slot.state = .cancel_retry;
                        },
                    };
                    if (slot.state == .active) slot.state = .cancel_pending;
                }
            }
        }

        pub fn retry_cancels(self: *Self, comptime Loop: type, loop: *Loop) errors.Error!void {
            if (comptime !has_stream) return;
            if (comptime has_stream) {
                for (self.waits) |*wait| {
                    if (!wait.active) continue;
                    if (!self.has_waiters(wait)) {
                        try self.sync_wait(Loop, loop, wait, false);
                        continue;
                    }
                    const merged = self.combine_interest(wait);
                    if (wait.needs_rearm or @backingInt(merged) != @backingInt(wait.interest)) {
                        try self.sync_wait(Loop, loop, wait, false);
                    }
                }
                for (self.slots) |*slot| {
                    if (slot.state != .cancel_retry) continue;
                    if (slot.mode == .readiness) {
                        if (slot.waiting) try self.detach_wait_slot(Loop, loop, slot);
                        slot.result = canceled_result();
                        slot.state = .pending_complete;
                        continue;
                    }
                    Backend.stream_cancel(&loop.backend, slot.token) catch |err| switch (err) {
                        error.QueueFull => continue,
                        error.Busy => {
                            slot.state = .cancel_pending;
                            continue;
                        },
                        else => return err,
                    };
                    slot.state = .cancel_pending;
                }
            }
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
                var index: usize = 0;
                while (index < self.slots.len) : (index += 1) {
                    const slot = &self.slots[index];
                    if (slot.state != .pending_complete) continue;
                    const result = slot.result;
                    const accepted_raw = slot.accepted_raw;
                    try deliver(Loop, slot, result, accepted_raw);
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
            _ = self;
            const result = Backend.event_result(&loop.backend, event);
            const finalized = types.finalize_direct_result(
                slot,
                result,
                event.get_flags().datagram_truncated,
            );
            try Backend.stream_finish(&loop.backend, event.token);
            try deliver(Loop, slot, finalized.result, finalized.accepted_raw);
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
                try deliver(Loop, slot, slot.result, slot.accepted_raw);
            }
            try self.sync_wait(Loop, loop, wait, true);
        }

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
                for (events, 0..) |event, index| {
                    if (decode_wait_token(event.token)) |info| {
                        if (info.index < self.waits.len) {
                            const wait = &self.waits[info.index];
                            if (wait.active and wait.generation == info.generation) {
                                try self.finish_wait_event(Loop, loop, wait, event);
                            }
                        }
                    } else if (decode_token(event.token)) |info| {
                        if (info.index < self.slots.len) {
                            const slot = &self.slots[info.index];
                            if (slot.state != .unused and slot.generation == info.generation and
                                slot.mode == .direct)
                            {
                                try self.finish_direct_event(Loop, loop, slot, event);
                            }
                        }
                    }
                    processed.* = index + 1;
                }
            }
        }
    };
}
