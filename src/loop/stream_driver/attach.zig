const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const types = @import("types.zig");
const Liveness = @import("liveness.zig").Liveness;

pub const max_wait_retries: u8 = 8;

pub fn stream_persistent_supported(comptime Backend: type, backend: *const Backend) bool {
    if (comptime @hasDecl(Backend, "stream_persistent_supported")) {
        return Backend.stream_persistent_supported(backend);
    }
    return false;
}

pub fn slot_waits_on(slot: *const types.Slot, wait: *const types.WaitSlot) bool {
    return slot.waiting and slot.wait == wait and
        (slot.state == .active or slot.state == .cancel_retry);
}

pub fn wait_has_waiters(wait: *const types.WaitSlot) bool {
    return wait.waiters != 0;
}

pub fn wait_interest(slots: []const types.Slot, wait: *const types.WaitSlot) contract.Interest {
    var merged = contract.Interest{ .oneshot = !wait.persistent };
    for (slots) |*slot| {
        if (!slot_waits_on(slot, wait)) continue;
        const direction = types.direction_interest(slot.kind);
        if (direction.readable) merged.readable = true;
        if (direction.writable) merged.writable = true;
    }
    return merged;
}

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

pub fn note_wait_failure(liveness: *Liveness, wait: *types.WaitSlot) void {
    liveness.mark_wait_retry(wait);
    wait.retry_attempts +|= 1;
}

pub fn rearm_wait(
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
    wait: *types.WaitSlot,
    interest: contract.Interest,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    var failure: ?errors.Failure = null;
    const outcome = if (comptime @hasDecl(Backend, "stream_rearm_failure"))
        Backend.stream_rearm_failure(&loop.backend, wait.token, interest, &failure)
    else
        Backend.stream_rearm(&loop.backend, wait.token, interest);
    outcome catch |err| {
        liveness.record_failure(failure orelse .{ .kind = err });
        return err;
    };
}

pub fn finish_wait(
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
    wait: *types.WaitSlot,
) errors.Error!void {
    const Backend = @TypeOf(loop.backend);
    var failure: ?errors.Failure = null;
    const outcome = if (comptime @hasDecl(Backend, "stream_finish_failure"))
        Backend.stream_finish_failure(&loop.backend, wait.token, &failure)
    else
        Backend.stream_finish(&loop.backend, wait.token);
    outcome catch |err| {
        liveness.record_failure(failure orelse .{ .kind = err });
        return err;
    };
    liveness.release_wait(wait);
    types.clear_wait(wait);
}

pub fn sync_wait(
    slots: []types.Slot,
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
    wait: *types.WaitSlot,
    force_rearm: bool,
) errors.Error!void {
    if (!wait_has_waiters(wait)) {
        // Persistent epoll socket waits stay registered between round trips;
        // edge-triggering suppresses idle readiness spin.
        if (wait.persistent and !wait.teardown) {
            wait.needs_rearm = false;
            wait.retry_attempts = 0;
            liveness.clear_wait_retry(wait);
            return;
        }
        finish_wait(Loop, loop, liveness, wait) catch |err| {
            note_wait_failure(liveness, wait);
            return err;
        };
        return;
    }
    const merged = wait_interest(slots, wait);
    const changed = @backingInt(merged) != @backingInt(wait.interest);
    if (wait.teardown and wait.persistent) {
        // The shared wait is being deleted; skip intermediate MOD churn.
        wait.needs_rearm = false;
        liveness.clear_wait_retry(wait);
        return;
    }
    if (wait.persistent) {
        // Edge-triggered persistent waits need no MOD after an event;
        // only an actual direction delta changes kernel interest.
        if (!changed and !wait.needs_rearm) {
            wait.retry_attempts = 0;
            liveness.clear_wait_retry(wait);
            return;
        }
    } else if (!force_rearm and !wait.needs_rearm and !changed) {
        wait.retry_attempts = 0;
        liveness.clear_wait_retry(wait);
        return;
    }
    wait.needs_rearm = true;
    rearm_wait(Loop, loop, liveness, wait, merged) catch |err| {
        note_wait_failure(liveness, wait);
        return err;
    };
    wait.interest = merged;
    wait.needs_rearm = false;
    wait.retry_attempts = 0;
    liveness.clear_wait_retry(wait);
}

pub fn force_teardown_wait(
    slots: []types.Slot,
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
    wait: *types.WaitSlot,
) void {
    const Backend = @TypeOf(loop.backend);
    for (slots) |*slot| {
        if (!slot_waits_on(slot, wait)) continue;
        slot.waiting = false;
        slot.wait = null;
        slot.result = types.canceled_result();
        liveness.set_slot_state(slot, .pending_complete);
    }
    if (comptime @hasDecl(Backend, "stream_force_finish")) {
        Backend.stream_force_finish(&loop.backend, wait.token);
    }
    liveness.release_wait(wait);
    types.clear_wait(wait);
}

pub fn retry_waits(
    slots: []types.Slot,
    waits: []types.WaitSlot,
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
) errors.Error!void {
    if (liveness.retry_waits == 0) return;
    for (waits) |*wait| {
        if (!wait.active or !wait.needs_retry) continue;
        sync_wait(slots, Loop, loop, liveness, wait, false) catch |err| {
            if (wait.active and wait.teardown and
                wait.retry_attempts >= max_wait_retries)
            {
                force_teardown_wait(slots, Loop, loop, liveness, wait);
            }
            return err;
        };
    }
}

fn reclaim_idle_wait(
    comptime Loop: type,
    loop: *Loop,
    liveness: *Liveness,
    waits: []types.WaitSlot,
) errors.Error!bool {
    var first_error: ?errors.Error = null;
    for (waits) |*wait| {
        if (!wait.active) continue;
        if (!wait.persistent or wait.teardown) continue;
        if (wait.needs_retry or wait_has_waiters(wait)) continue;
        finish_wait(Loop, loop, liveness, wait) catch |err| {
            if (first_error == null) first_error = err;
            continue;
        };
        return true;
    }
    if (first_error) |err| return err;
    return false;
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

/// Selects readiness completion for an accepted slot without replay.
/// The slot keeps stable driver storage until its terminal callback.
pub fn submit_readiness(
    slots: []types.Slot,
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
        return submit_connect_readiness(slots, waits, Loop, loop, slot, sock, endpoint, has_pipe, liveness);
    }
    if (try types.try_ready_syscall(slot)) {
        liveness.set_slot_state(slot, .pending_complete);
        return slot.token;
    }
    try attach_wait(slots, waits, Loop, loop, slot, has_pipe, liveness);
    return slot.token;
}

fn submit_connect_readiness(
    slots: []types.Slot,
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
            try attach_wait(slots, waits, Loop, loop, slot, has_pipe, liveness);
            return slot.token;
        },
    }
}

/// Attaches a driver-owned slot to its shared readiness wait on the loop thread.
pub fn attach_wait(
    slots: []types.Slot,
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
    const persistent = if (sock != null)
        stream_persistent_supported(@TypeOf(loop.backend), &loop.backend)
    else
        false;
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
        var merged = wait_interest(slots, wait);
        if (dir.readable) merged.readable = true;
        if (dir.writable) merged.writable = true;
        const changed = @backingInt(merged) != @backingInt(wait.interest);
        if (changed or wait.needs_rearm) {
            wait.needs_rearm = true;
            rearm_wait(Loop, loop, liveness, wait, merged) catch |err| {
                note_wait_failure(liveness, wait);
                return err;
            };
            wait.interest = merged;
            wait.needs_rearm = false;
        }
        wait.retry_attempts = 0;
        liveness.clear_wait_retry(wait);
        slot.wait = wait;
        slot.waiting = true;
        wait.waiters += 1;
        return;
    }
    var attempt: usize = 0;
    // Bounded by the wait slot capacity plus reclamation passes.
    while (attempt <= waits.len) : (attempt += 1) {
        var free_wait: ?*types.WaitSlot = null;
        for (waits) |*wait| {
            if (!wait.active) {
                free_wait = wait;
                break;
            }
        }
        const wait = free_wait orelse {
            if (try reclaim_idle_wait(Loop, loop, liveness, waits)) continue;
            return error.QueueFull;
        };
        const generation = types.next_generation(wait.generation);
        const token = types.encode_wait_token(wait_index(waits, wait), generation);
        var initial = contract.Interest{ .oneshot = !persistent };
        if (dir.readable) initial.readable = true;
        if (dir.writable) initial.writable = true;
        wait.* = .{
            .token = token,
            .generation = generation,
            .active = true,
            .socket = sock,
            .pipe = pipe,
            .bound_handle = slot.bound_handle,
            .interest = initial,
            .persistent = persistent,
        };
        if (sock) |s| {
            loop.backend.stream_watch(s, initial, token) catch |err| {
                types.clear_wait(wait);
                if (err == error.QueueFull and
                    try reclaim_idle_wait(Loop, loop, liveness, waits))
                {
                    continue;
                }
                return err;
            };
        } else if (comptime has_pipe) {
            loop.backend.stream_watch_pipe(pipe.?, initial, token) catch |err| {
                types.clear_wait(wait);
                if (err == error.QueueFull and
                    try reclaim_idle_wait(Loop, loop, liveness, waits))
                {
                    continue;
                }
                return err;
            };
        } else {
            types.clear_wait(wait);
            return error.NotSupported;
        }
        liveness.live_waits += 1;
        slot.wait = wait;
        slot.waiting = true;
        wait.waiters = 1;
        return;
    }
    return error.QueueFull;
}
