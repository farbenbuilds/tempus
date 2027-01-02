const std = @import("std");
const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const pipe_mod = @import("../../platform/pipe.zig");
const Liveness = @import("liveness.zig").Liveness;

pub const token_flag: u64 = contract.TokenNamespace.stream_flag;
pub const wait_bit: u64 = contract.TokenNamespace.wait_flag;
pub const token_generation_max: u32 = contract.TokenNamespace.generation_max;
const index_wait_mask: u32 = @intCast(wait_bit);

pub const OpKind = enum(u8) {
    accept = 0,
    connect = 1,
    send = 2,
    recv = 3,
    sendmsg = 4,
    recvmsg = 5,
    pipe_read = 6,
    pipe_write = 7,
};

pub const CancelOutcome = enum(u8) {
    accepted = 0,
    busy = 1,
};

pub const DatagramInfo = struct {
    source: contract.Endpoint = .{},
    message_len: u64 = 0,
    truncated: bool = false,
};

pub const CompletionCallback = *const fn (
    context: *anyopaque,
    result: errors.Result,
    accepted_raw: usize,
    datagram: DatagramInfo,
) errors.Error!void;

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn encode_token(index: u32, generation: u32) u64 {
    std.debug.assert(index < index_wait_mask);
    return contract.TokenNamespace.encode(token_flag, index, generation);
}

pub fn decode_token(raw: u64) ?TokenInfo {
    if ((raw & wait_bit) != 0) return null;
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    return .{ .index = decoded.index, .generation = decoded.generation };
}

pub fn encode_wait_token(index: u32, generation: u32) u64 {
    std.debug.assert(index < index_wait_mask);
    return encode_token(index, generation) | wait_bit;
}

pub fn decode_wait_token(raw: u64) ?TokenInfo {
    if ((raw & wait_bit) == 0) return null;
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    return .{ .index = decoded.index & ~index_wait_mask, .generation = decoded.generation };
}

pub fn contract_op(kind: OpKind) ?contract.StreamOp {
    return switch (kind) {
        .accept => .accept,
        .connect => .connect,
        .send => .send,
        .recv => .recv,
        .sendmsg => .sendmsg,
        .recvmsg => .recvmsg,
        .pipe_read, .pipe_write => null,
    };
}

pub fn direct_supported(comptime Backend: type, backend: *const Backend, kind: OpKind) bool {
    const op = contract_op(kind) orelse return false;
    if (comptime @hasDecl(Backend, "stream_supports_kind")) {
        return Backend.stream_supports_kind(backend, op);
    }
    return Backend.stream_supports_direct(backend);
}

pub fn direction_matches(kind: OpKind, interest: contract.Interest) bool {
    if (interest.error_event or interest.hangup or interest.rdhup) return true;
    return switch (kind) {
        .accept, .recv, .recvmsg, .pipe_read => interest.readable,
        .send, .connect, .sendmsg, .pipe_write => interest.writable,
    };
}

pub const FinalizedResult = struct {
    result: errors.Result,
    accepted_raw: usize,
};

pub fn slot_index(slots: []const Slot, slot: *const Slot) u32 {
    std.debug.assert(slots.len > 0);
    const base = @intFromPtr(slots.ptr);
    const address = @intFromPtr(slot);
    std.debug.assert(address >= base);
    const span = address - base;
    std.debug.assert(span % @sizeOf(Slot) == 0);
    const index = span / @sizeOf(Slot);
    std.debug.assert(index < slots.len);
    return @intCast(index);
}

pub fn finalize_direct_result(
    slot: *Slot,
    result: errors.Result,
    truncated_hint: bool,
) FinalizedResult {
    return switch (slot.kind) {
        .accept => finalize_accept(slot, result),
        .connect => finalize_connect(slot, result),
        .recv, .pipe_read => finalize_receive(result),
        .recvmsg => finalize_recvmsg(slot, result, truncated_hint),
        .send, .sendmsg, .pipe_write => .{ .result = result, .accepted_raw = 0 },
    };
}

fn finalize_accept(slot: *Slot, result: errors.Result) FinalizedResult {
    var final_result = result;
    var accepted_raw: usize = 0;
    switch (result) {
        .progress => |progress| {
            if (comptime socket_mod.is_windows) {
                const listener = slot.socket orelse {
                    socket_mod.cleanup_accept(&slot.accept_state);
                    return .{
                        .result = .{ .failure = .{ .kind = error.InvalidArgument } },
                        .accepted_raw = 0,
                    };
                };
                accepted_raw = socket_mod.take_accepted(&slot.accept_state, listener) catch |err| blk: {
                    socket_mod.cleanup_accept(&slot.accept_state);
                    final_result = .{ .failure = .{ .kind = err } };
                    break :blk 0;
                };
                switch (final_result) {
                    .progress => final_result = .{ .progress = .{ .amount = 0 } },
                    .failure => {},
                }
            } else {
                accepted_raw = @intCast(progress.amount);
                final_result = .{ .progress = .{ .amount = 0 } };
            }
        },
        .failure => socket_mod.cleanup_accept(&slot.accept_state),
    }
    return .{ .result = final_result, .accepted_raw = accepted_raw };
}

fn finalize_connect(slot: *Slot, result: errors.Result) FinalizedResult {
    var final_result = result;
    switch (result) {
        .progress => {
            if (comptime socket_mod.is_windows) {
                if (slot.socket) |sock| {
                    sock.finish_connect() catch |err| {
                        final_result = .{ .failure = .{ .kind = err } };
                    };
                }
            }
            switch (final_result) {
                .progress => final_result = .{ .progress = .{ .amount = 0 } },
                .failure => {},
            }
        },
        .failure => {},
    }
    return .{ .result = final_result, .accepted_raw = 0 };
}

fn finalize_receive(result: errors.Result) FinalizedResult {
    const final_result: errors.Result = switch (result) {
        .progress => |progress| if (progress.amount == 0)
            .{ .failure = .{ .kind = error.EndOfStream } }
        else
            result,
        .failure => result,
    };
    return .{ .result = final_result, .accepted_raw = 0 };
}

fn finalize_recvmsg(slot: *Slot, result: errors.Result, truncated_hint: bool) FinalizedResult {
    var final_result = result;
    switch (result) {
        .progress => |progress| {
            const state = datagram_recv_state(slot) orelse {
                return .{
                    .result = .{ .failure = .{ .kind = error.InvalidArgument } },
                    .accepted_raw = 0,
                };
            };
            final_result = if (socket_mod.finish_datagram_recv(
                state,
                slot.buffer.len,
                @intCast(progress.amount),
                truncated_hint,
            )) |info|
                .{ .progress = .{ .amount = @intCast(info.copied) } }
            else |err|
                .{ .failure = .{ .kind = err } };
        },
        .failure => {},
    }
    return .{ .result = final_result, .accepted_raw = 0 };
}

/// Submits a direct socket operation for an active slot; caller validates kind.
/// Returns true when the slot completed immediately and must enter pending_complete.
pub fn submit_direct(
    comptime Backend: type,
    backend: *Backend,
    slot: *Slot,
    kind: OpKind,
    sock: *socket_mod.Socket,
    native: ?*anyopaque,
    token: u64,
) errors.Error!bool {
    switch (kind) {
        .accept => try Backend.stream_submit_accept(backend, sock, &slot.accept_state, token),
        .connect => {
            const address: *socket_mod.ConnectAddressState =
                @ptrCast(@alignCast(native orelse return error.InvalidArgument));
            const address_ptr: *const anyopaque = @ptrCast(&address.bytes);
            try Backend.stream_submit_connect(backend, sock, address_ptr, address.len, token);
        },
        .send => try Backend.stream_submit_send(backend, sock, slot.buffer, token),
        .recv => try Backend.stream_submit_recv(backend, sock, slot.buffer, token),
        .sendmsg => {
            const state = datagram_send_state(slot) orelse return error.InvalidArgument;
            try Backend.stream_submit_sendmsg(backend, sock, state, slot.buffer, token);
        },
        .recvmsg => {
            const state = datagram_recv_state(slot) orelse return error.InvalidArgument;
            const outcome = try Backend.stream_submit_recvmsg(backend, sock, state, slot.buffer, token);
            if (outcome == .immediate_truncated) {
                try complete_truncated_recvmsg(slot, state, slot.buffer.len);
                return true;
            }
        },
        .pipe_read, .pipe_write => return error.InvalidArgument,
    }
    return false;
}

fn complete_truncated_recvmsg(
    slot: *Slot,
    state: *socket_mod.DatagramRecvState,
    buffer_len: usize,
) errors.Error!void {
    const info = try socket_mod.finish_datagram_recv(state, buffer_len, buffer_len, true);
    slot.result = .{ .progress = .{ .amount = @intCast(info.copied) } };
}

pub fn next_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}

pub const SlotState = enum(u8) {
    unused = 0,
    active = 1,
    pending_complete = 2,
    cancel_pending = 3,
    cancel_retry = 4,
};

pub const Mode = enum(u8) {
    direct = 0,
    readiness = 1,
};

pub const Slot = struct {
    token: u64 = 0,
    generation: u32 = 0,
    state: SlotState = .unused,
    mode: Mode = .direct,
    kind: OpKind = .recv,
    socket: ?*socket_mod.Socket = null,
    pipe: ?*pipe_mod.Handle = null,
    bound_handle: ?*handle.Handle = null,
    context: ?*anyopaque = null,
    callback: ?CompletionCallback = null,
    buffer: []u8 = &.{},
    /// Request-owned native datagram or connect metadata; null for accept/read/write.
    native: ?*anyopaque = null,
    accept_state: socket_mod.AcceptState = .{},
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
    accepted_raw: usize = 0,
    waiting: bool = false,
    wait: ?*WaitSlot = null,
};

pub fn datagram_send_state(slot: *const Slot) ?*socket_mod.DatagramSendState {
    if (slot.kind != .sendmsg) return null;
    const raw = slot.native orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub fn datagram_recv_state(slot: *const Slot) ?*socket_mod.DatagramRecvState {
    if (slot.kind != .recvmsg) return null;
    const raw = slot.native orelse return null;
    return @ptrCast(@alignCast(raw));
}

comptime {
    // Request-owned native storage keeps the hot slot below the pre-UDP size
    // (128 bytes on 64-bit POSIX, 304 on 64-bit Windows) without embedded msghdr storage.
    if (@sizeOf(usize) == 8) {
        if (socket_mod.is_windows) {
            std.debug.assert(@sizeOf(Slot) == 288);
        } else {
            std.debug.assert(@sizeOf(Slot) == 112);
        }
    }
}

pub const WaitSlot = struct {
    token: u64 = 0,
    generation: u32 = 0,
    waiters: u32 = 0,
    active: bool = false,
    socket: ?*socket_mod.Socket = null,
    pipe: ?*pipe_mod.Handle = null,
    bound_handle: ?*handle.Handle = null,
    interest: contract.Interest = .{},
    persistent: bool = false,
    needs_rearm: bool = false,
    teardown: bool = false,
    needs_retry: bool = false,
    retry_attempts: u8 = 0,
};

/// Closes an accepted descriptor that was never handed to a completion callback.
pub fn discard_accepted(slot: *Slot) void {
    if (slot.accepted_raw == 0) return;
    const raw = slot.accepted_raw;
    slot.accepted_raw = 0;
    var socket = socket_mod.Socket.from_raw(raw) catch {
        // Invariant: accepted_raw came from a successful backend accept.
        std.debug.assert(false);
        return;
    };
    socket.close();
}

pub fn clear_wait(wait: *WaitSlot) void {
    std.debug.assert(wait.active);
    const generation = wait.generation;
    wait.* = .{ .generation = generation };
}

pub fn canceled_result() errors.Result {
    return .{ .failure = .{ .kind = error.Canceled } };
}

pub fn direction_interest(kind: OpKind) contract.Interest {
    return switch (kind) {
        .accept, .recv, .recvmsg, .pipe_read => .{ .readable = true, .oneshot = true },
        .send, .connect, .sendmsg, .pipe_write => .{ .writable = true, .oneshot = true },
    };
}

fn try_pipe_syscall(pipe: *pipe_mod.Handle, kind: OpKind, buffer: []u8, result: *errors.Result) errors.Error!bool {
    switch (kind) {
        .pipe_read => {
            const outcome = pipe.read_now(buffer) catch |err| {
                result.* = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |amount| {
                    result.* = if (amount == 0)
                        .{ .failure = .{ .kind = error.EndOfStream } }
                    else
                        .{ .progress = .{ .amount = amount } };
                    return true;
                },
                .end_of_stream => {
                    result.* = .{ .failure = .{ .kind = error.EndOfStream } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    result.* = .{ .failure = failure };
                    return true;
                },
            }
        },
        .pipe_write => {
            const outcome = pipe.write_now(buffer) catch |err| {
                result.* = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |amount| {
                    result.* = .{ .progress = .{ .amount = amount } };
                    return true;
                },
                .end_of_stream => {
                    result.* = .{ .failure = .{ .kind = error.EndOfStream } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    result.* = .{ .failure = failure };
                    return true;
                },
            }
        },
        else => return error.InvalidArgument,
    }
}

pub fn try_ready_syscall(slot: *Slot) errors.Error!bool {
    std.debug.assert(slot.state == .active or slot.state == .cancel_retry);
    if (slot.pipe) |pipe| {
        return try_pipe_syscall(pipe, slot.kind, slot.buffer, &slot.result);
    }
    const sock = slot.socket orelse return error.InvalidArgument;
    switch (slot.kind) {
        .accept => {
            const outcome = sock.accept_now() catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .accepted_raw => |raw| {
                    slot.accepted_raw = raw;
                    slot.result = .{ .progress = .{ .amount = 0 } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .connect => {
            const outcome = sock.connect_check() catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .connected => {
                    slot.result = .{ .progress = .{ .amount = 0 } };
                    return true;
                },
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .send => {
            const outcome = sock.send_now(slot.buffer) catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |amount| {
                    slot.result = .{ .progress = .{ .amount = amount } };
                    return true;
                },
                .end_of_stream => {
                    slot.result = .{ .failure = .{ .kind = error.EndOfStream } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .recv => {
            const outcome = sock.recv_now(slot.buffer) catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |amount| {
                    slot.result = if (amount == 0)
                        .{ .failure = .{ .kind = error.EndOfStream } }
                    else
                        .{ .progress = .{ .amount = amount } };
                    return true;
                },
                .end_of_stream => {
                    slot.result = .{ .failure = .{ .kind = error.EndOfStream } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .sendmsg => {
            const state = datagram_send_state(slot) orelse {
                slot.result = .{ .failure = .{ .kind = error.InvalidArgument } };
                return true;
            };
            const outcome = sock.send_datagram_now(state, slot.buffer) catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |amount| {
                    slot.result = .{ .progress = .{ .amount = amount } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .recvmsg => {
            const state = datagram_recv_state(slot) orelse {
                slot.result = .{ .failure = .{ .kind = error.InvalidArgument } };
                return true;
            };
            const outcome = sock.recv_datagram_now(state, slot.buffer) catch |err| {
                slot.result = .{ .failure = .{ .kind = err } };
                return true;
            };
            switch (outcome) {
                .progress => |info| {
                    slot.result = .{ .progress = .{ .amount = @intCast(info.copied) } };
                    return true;
                },
                .would_block => return false,
                .failure => |failure| {
                    slot.result = .{ .failure = failure };
                    return true;
                },
            }
        },
        .pipe_read, .pipe_write => return error.InvalidArgument,
    }
}

/// Clears a completed slot before invoking its transport completion callback.
pub fn deliver(
    comptime Loop: type,
    slot: *Slot,
    result: errors.Result,
    accepted_raw: usize,
    liveness: *Liveness,
) errors.Error!void {
    _ = Loop;
    std.debug.assert(slot.state != .unused);
    const callback = slot.callback orelse return error.InvalidArgument;
    const context = slot.context orelse return error.InvalidArgument;
    const datagram: DatagramInfo = if (slot.kind == .recvmsg) blk: {
        const state = datagram_recv_state(slot) orelse break :blk .{};
        break :blk .{
            .source = state.source,
            .message_len = state.message_len,
            .truncated = state.truncated,
        };
    } else .{};
    slot.waiting = false;
    slot.wait = null;
    liveness.clear_slot(slot);
    try callback(context, result, accepted_raw, datagram);
}
