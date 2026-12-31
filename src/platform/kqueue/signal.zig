//! Kqueue EVFILT.SIGNAL registration, removal, and event translation.
//!
//! Signal filters reuse the kqueue backend's bounded generation-tagged slots
//! without opening descriptors; the slot fd field stores the negated native
//! signal number while the signal filter bit identifies the filter kind. The
//! module also owns a bounded, refcounted process-wide disposition guard
//! because EVFILT_SIGNAL observes process signals without suppressing normal
//! delivery; custom handlers are preserved and teardown retries guard release.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const types = @import("types.zig");

const c = std.c;
const signal_filter_bit = types.signal_filter_bit;
const max_guard_signals = 128;

var guard_refs: [max_guard_signals]u32 = @splat(0);
var guard_changed: [max_guard_signals]bool = @splat(false);
var guard_previous: [max_guard_signals]c.Sigaction = undefined;
var guard_lock = std.atomic.Value(bool).init(false);

const guard_attempts: usize = 4096;

fn try_lock_guard() bool {
    var attempt: usize = 0;
    while (attempt < guard_attempts) : (attempt += 1) {
        if (guard_lock.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return true;
        if ((attempt & 255) == 255) {
            std.Thread.yield() catch {}; // Best-effort scheduling hint while waiting for the short lock.
        }
    }
    return false;
}

fn unlock_guard() void {
    guard_lock.store(false, .release);
}

fn guard_index(sig: c.SIG) ?usize {
    const value: usize = @intCast(@backingInt(sig));
    if (value == 0 or value >= max_guard_signals) return null;
    return value;
}

fn acquire_guard(sig: c.SIG) ?errors.Failure {
    if (!try_lock_guard()) return .{ .kind = error.Busy };
    defer unlock_guard();
    const index = guard_index(sig) orelse return .{ .kind = error.NotSupported };
    if (guard_refs[index] == 0 and guard_changed[index]) return .{ .kind = error.Busy };
    if (guard_refs[index] > 0) {
        guard_refs[index] += 1;
        return null;
    }
    var old: c.Sigaction = undefined;
    const read_rc = c.sigaction(sig, null, &old);
    if (read_rc != 0) return posix.failure_from_errno(std.posix.errno(read_rc));
    guard_refs[index] = 1;
    guard_changed[index] = false;
    if (sig == c.SIG.CHLD) {
        if (old.handler.handler == c.SIG.IGN) {
            guard_refs[index] = 0;
            return .{ .kind = error.NotSupported };
        }
        return null;
    }
    if (old.handler.handler != c.SIG.DFL) return null;
    var action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    action.handler.handler = c.SIG.IGN;
    action.mask = std.posix.sigemptyset();
    action.flags = 0;
    const set_rc = c.sigaction(sig, &action, null);
    if (set_rc != 0) {
        guard_refs[index] = 0;
        return posix.failure_from_errno(std.posix.errno(set_rc));
    }
    guard_previous[index] = old;
    guard_changed[index] = true;
    return null;
}

fn release_guard(sig: c.SIG) ?errors.Failure {
    if (!try_lock_guard()) return .{ .kind = error.Busy };
    defer unlock_guard();
    const index = guard_index(sig) orelse return .{ .kind = error.NotSupported };
    if (guard_refs[index] > 0) guard_refs[index] -= 1;
    if (guard_refs[index] != 0) return null;
    if (!guard_changed[index]) return null;
    const restore_rc = c.sigaction(sig, &guard_previous[index], null);
    if (restore_rc != 0) return posix.failure_from_errno(std.posix.errno(restore_rc));
    guard_changed[index] = false;
    return null;
}

pub fn translate_slot(slot: *const types.HotSlot, raw: types.Change) ?contract.ReadyEvent {
    if (raw.filter != c.EVFILT.SIGNAL) return types.translate_slot(slot, raw);
    var interest: contract.Interest = .{};
    interest.readable = true;
    var event: contract.ReadyEvent = .{ .token = slot.token, .result_code = 0 };
    const data_type = @TypeOf(raw.data);
    const max_count: data_type = std.math.maxInt(i32);
    const bounded = if (raw.data > 0) @min(raw.data, max_count) else 1;
    event.result_code = @intCast(bounded);
    if ((raw.flags & c.EV.ERROR) != 0) {
        if (raw.data > 0) event.result_code = -@as(i32, @intCast(raw.data));
    }
    event.set_interest(interest);
    return event;
}

fn token_in_use(backend: anytype, token: u64) bool {
    for (backend.slots) |slot| {
        if (slot.state != types.slot_registered) continue;
        if (slot.token == token) return true;
    }
    const capacity: usize = backend.cancel_queue.len;
    var offset: usize = 0;
    while (offset < backend.cancel_len) : (offset += 1) {
        const index = (@as(usize, backend.cancel_head) + offset) % capacity;
        if (backend.cancel_queue[index].token == token) return true;
    }
    for (backend.flushed_events[0..backend.flushed_len]) |event| {
        if (event.token == token) return true;
    }
    return false;
}

fn signal_in_use(backend: anytype, signal_number: i32) bool {
    for (backend.slots) |slot| {
        if (slot.state != types.slot_registered) continue;
        if ((slot.filters & signal_filter_bit) == 0) continue;
        if (slot.fd == -signal_number) return true;
    }
    return false;
}

fn delete_signal_filter(backend: anytype, signal_number: i32) errors.Error!void {
    if ((backend.config.test_fail_remove_bits & signal_filter_bit) != 0) {
        if (backend.config.test_fail_remove_after > 0) {
            backend.config.test_fail_remove_after -= 1;
        } else {
            return error.Os;
        }
    }
    return types.delete_filter(backend.kq_fd, signal_number, c.EVFILT.SIGNAL);
}

fn delete_and_release_guard(
    backend: anytype,
    signal_number: i32,
    sig: c.SIG,
) errors.Error!void {
    if (!try_lock_guard()) return error.Busy;
    defer unlock_guard();
    try delete_signal_filter(backend, signal_number);
    const index = guard_index(sig) orelse return error.InvalidArgument;
    if (guard_refs[index] > 0) guard_refs[index] -= 1;
    if (guard_refs[index] != 0) return;
    if (!guard_changed[index]) return;
    const restore_rc = c.sigaction(sig, &guard_previous[index], null);
    if (restore_rc != 0) return posix.failure_from_errno(std.posix.errno(restore_rc)).kind;
    guard_changed[index] = false;
}

pub fn register(
    backend: anytype,
    signal_number: i32,
    sig: c.SIG,
    token: u64,
    failure: *?errors.Failure,
) errors.Error!contract.RegistrationId {
    failure.* = null;
    if (signal_number <= 0) return error.InvalidArgument;
    if (signal_in_use(backend, signal_number)) return error.AlreadyExists;
    if (token_in_use(backend, token)) return error.AlreadyExists;
    const used: usize = @as(usize, backend.active_registrations) + @as(usize, backend.cancel_len);
    if (used >= backend.slots.len) return error.QueueFull;
    var free_index: ?usize = null;
    for (backend.slots, 0..) |slot, index| {
        if (slot.state == types.slot_unused) {
            free_index = index;
            break;
        }
    }
    const index = free_index orelse return error.QueueFull;
    const slot = &backend.slots[index];
    const generation = contract.RegistrationId.next_generation(slot.generation);
    const udata = try types.encode_udata(@intCast(index), generation);
    if ((backend.config.test_fail_filter_bits & signal_filter_bit) != 0) return error.Os;
    if (acquire_guard(sig)) |guard_failure| {
        failure.* = guard_failure;
        return guard_failure.kind;
    }
    slot.generation = generation;
    const changes = [1]types.Change{types.make_change(
        @intCast(signal_number),
        c.EVFILT.SIGNAL,
        c.EV.ADD | c.EV.CLEAR,
        0,
        udata,
    )};
    types.apply_changes_failure(backend.kq_fd, changes[0..], failure) catch |err| {
        // Best-effort cleanup after a failed add; the watcher is rejected.
        types.delete_filter(backend.kq_fd, signal_number, c.EVFILT.SIGNAL) catch {};
        var attempts: usize = 0;
        while (attempts < 16) : (attempts += 1) {
            if (release_guard(sig)) |release_failure| {
                if (release_failure.kind != error.Busy) {
                    if (failure.* == null) failure.* = release_failure;
                    return err;
                }
                std.Thread.yield() catch {}; // Best-effort retry while guard lock is busy.
                continue;
            }
            return err;
        }
        if (failure.* == null) failure.* = .{ .kind = error.Busy };
        return err;
    };
    slot.* = .{
        .token = token,
        .generation = generation,
        .fd = -signal_number,
        .interest = @backingInt(contract.Interest{ .readable = true }),
        .filters = signal_filter_bit,
        .state = types.slot_registered,
        .flags = 0,
    };
    backend.active_registrations += 1;
    std.debug.assert(backend.active_registrations <= backend.slots.len);
    return .{ .index = @intCast(index), .generation = generation };
}

fn release_slot(backend: anytype, index: usize) void {
    const slot = &backend.slots[index];
    std.debug.assert(slot.state == types.slot_registered);
    const token = slot.token;
    const generation = contract.RegistrationId.next_generation(slot.generation);
    slot.* = .{
        .token = 0,
        .generation = generation,
        .fd = -1,
        .interest = 0,
        .filters = 0,
        .state = types.slot_unused,
        .flags = 0,
    };
    std.debug.assert(backend.active_registrations > 0);
    backend.active_registrations -= 1;
    var kept: u32 = 0;
    for (backend.flushed_events[0..backend.flushed_len]) |event| {
        if (event.token == token) continue;
        backend.flushed_events[kept] = event;
        kept += 1;
    }
    backend.flushed_len = kept;
}

pub fn unregister(backend: anytype, id: contract.RegistrationId) errors.Error!void {
    if (!id.is_valid()) return error.InvalidArgument;
    const index: usize = @intCast(id.index);
    if (index >= backend.slots.len) return error.InvalidArgument;
    const slot = &backend.slots[index];
    if (slot.state != types.slot_registered) return error.InvalidArgument;
    if (slot.generation != id.generation) return error.InvalidArgument;
    if ((slot.filters & signal_filter_bit) == 0) return error.InvalidArgument;
    const signal_number = -slot.fd;
    const number_u32: u32 = @intCast(signal_number);
    const sig: c.SIG = std.enums.fromInt(c.SIG, number_u32) orelse {
        return error.InvalidArgument;
    };
    try delete_and_release_guard(backend, signal_number, sig);
    release_slot(backend, index);
}

/// Best-effort teardown after bounded retry exhaustion; never leaves the slot live.
pub fn force_unregister(backend: anytype, id: contract.RegistrationId) void {
    if (!id.is_valid()) return;
    const index: usize = @intCast(id.index);
    if (index >= backend.slots.len) return;
    const slot = &backend.slots[index];
    if (slot.state != types.slot_registered) return;
    if (slot.generation != id.generation) return;
    if ((slot.filters & signal_filter_bit) == 0) return;
    const signal_number = -slot.fd;
    const number_u32: u32 = @intCast(signal_number);
    const sig: c.SIG = std.enums.fromInt(c.SIG, number_u32) orelse return;
    delete_signal_filter(backend, signal_number) catch {
        // Best-effort teardown: the slot and guard are still released.
    };
    var attempts: usize = 0;
    while (attempts < 16) : (attempts += 1) {
        if (release_guard(sig)) |failure| {
            if (failure.kind != error.Busy) break;
            std.Thread.yield() catch {
                // Best-effort scheduling hint while waiting for the short lock.
            };
            continue;
        }
        break;
    }
    release_slot(backend, index);
}
