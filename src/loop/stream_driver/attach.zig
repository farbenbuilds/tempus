const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const types = @import("types.zig");
const Liveness = @import("liveness.zig").Liveness;

fn wait_index(waits: []const types.WaitSlot, wait: *const types.WaitSlot) u32 {
    std.debug.assert(waits.len > 0);
    const base = @intFromPtr(waits.ptr);
    const address = @intFromPtr(wait);
    std.debug.assert(address >= base);
    const span = address - base;
    std.debug.assert(span % @sizeOf(types.WaitSlot) == 0);
    const index = span / @sizeOf(types.WaitSlot);
    std.debug.assert(index < waits.len);
    return @intCast(index);
}

pub fn prepare_slot(
    slot: *types.Slot,
    kind: types.OpKind,
    buffer: []const u8,
    endpoint: contract.Endpoint,
) errors.Error!void {
    if (kind == .accept) try socket_mod.prepare_accept(&slot.accept_state);
    if (kind == .sendmsg) {
        const state = types.datagram_send_state(slot) orelse return error.InvalidArgument;
        try socket_mod.prepare_datagram_send(state, buffer, endpoint);
    }
    if (kind == .recvmsg) {
        const state = types.datagram_recv_state(slot) orelse return error.InvalidArgument;
        try socket_mod.prepare_datagram_recv(state, slot.buffer);
    }
}

/// Selects one-shot readiness completion for an accepted slot without replay.
/// The slot keeps stable driver storage until its terminal callback.
pub fn submit_readiness(
    waits: []types.WaitSlot,
    comptime Loop: type,
    loop: *Loop,
    slot: *types.Slot,
    kind: types.OpKind,
    sock: *socket_mod.Socket,
    endpoint: contract.Endpoint,
    comptime has_pipe: bool,
    liveness: *Liveness,
) errors.Error!u64 {
    slot.mode = .readiness;
    if (comptime socket_mod.is_windows) return error.NotSupported;
    if (kind == .connect) {
        return submit_connect_readiness(waits, Loop, loop, slot, sock, endpoint, has_pipe, liveness);
    }
    if (try types.try_ready_syscall(slot)) {
        liveness.set_slot_state(slot, .pending_complete);
        return slot.token;
    }
    try attach_wait(waits, Loop, loop, slot, has_pipe, liveness);
    return slot.token;
}

fn submit_connect_readiness(
    waits: []types.WaitSlot,
    comptime Loop: type,
    loop: *Loop,
    slot: *types.Slot,
    sock: *socket_mod.Socket,
    endpoint: contract.Endpoint,
    comptime has_pipe: bool,
    liveness: *Liveness,
) errors.Error!u64 {
    switch (try sock.connect_start(endpoint)) {
        .connected => {
            slot.result = .{ .progress = .{ .amount = 0 } };
            liveness.set_slot_state(slot, .pending_complete);
            return slot.token;
        },
        .failure => |failure| {
            slot.result = .{ .failure = failure };
            liveness.set_slot_state(slot, .pending_complete);
            return slot.token;
        },
        .in_progress => {
            try attach_wait(waits, Loop, loop, slot, has_pipe, liveness);
            return slot.token;
        },
    }
}

/// Attaches a driver-owned slot to its shared one-shot wait slot on the loop thread.
pub fn attach_wait(
    waits: []types.WaitSlot,
    comptime Loop: type,
    loop: *Loop,
    slot: *types.Slot,
    comptime has_pipe: bool,
    liveness: *Liveness,
) errors.Error!void {
    std.debug.assert(!slot.waiting);
    const sock = slot.socket;
    const pipe = slot.pipe;
    if (sock == null and pipe == null) return error.InvalidArgument;
    const dir = types.direction_interest(slot.kind);
    var existing: ?*types.WaitSlot = null;
    for (waits) |*wait| {
        if (!wait.active) continue;
        if (sock) |s| {
            if (wait.socket == s) {
                existing = wait;
                break;
            }
        } else if (comptime has_pipe) {
            if (wait.pipe == pipe.?) {
                existing = wait;
                break;
            }
        }
    }
    if (existing) |wait| {
        var merged = wait.interest;
        if (dir.readable) merged.readable = true;
        if (dir.writable) merged.writable = true;
        const changed = @backingInt(merged) != @backingInt(wait.interest);
        if (changed or wait.needs_rearm) {
            wait.needs_rearm = true;
            try loop.backend.stream_rearm(wait.token, merged);
            wait.interest = merged;
            wait.needs_rearm = false;
        }
        slot.wait = wait;
        slot.waiting = true;
        return;
    }
    var free_wait: ?*types.WaitSlot = null;
    for (waits) |*wait| {
        if (!wait.active) {
            free_wait = wait;
            break;
        }
    }
    const wait = free_wait orelse return error.QueueFull;
    const generation = types.next_generation(wait.generation);
    const token = types.encode_wait_token(wait_index(waits, wait), generation);
    var initial = contract.Interest{ .oneshot = true };
    if (dir.readable) initial.readable = true;
    if (dir.writable) initial.writable = true;
    wait.* = .{
        .token = token,
        .generation = generation,
        .active = true,
        .socket = sock,
        .pipe = pipe,
        .interest = initial,
    };
    if (sock) |s| {
        loop.backend.stream_watch(s, initial, token) catch |err| {
            types.clear_wait(wait);
            return err;
        };
    } else if (comptime has_pipe) {
        loop.backend.stream_watch_pipe(pipe.?, initial, token) catch |err| {
            types.clear_wait(wait);
            return err;
        };
    } else {
        types.clear_wait(wait);
        return error.NotSupported;
    }
    liveness.live_waits += 1;
    slot.wait = wait;
    slot.waiting = true;
}
