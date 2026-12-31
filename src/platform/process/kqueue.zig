//! BSD and macOS process lifecycle using EVFILT_PROC NOTE_EXIT.
//!
//! Each process owns one backend slot with one-shot EVFILT_PROC NOTE_EXIT
//! registration and reaps the child with WNOHANG in the completion phase.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const kqueue_types = @import("../kqueue/types.zig");
const posix_native = @import("posix.zig");
const types = @import("types.zig");

const c = std.c;

fn failure(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

pub fn validate_backend(_: anytype) errors.Error!void {
    if (comptime @sizeOf(usize) < 8) return error.NotSupported;
}

/// Raw POSIX ESRCH is the only attach failure repaired as an early-exit race;
/// ENOENT/NotFound and other attach errors must be returned unchanged.
pub fn is_registration_miss(failure_value: errors.Failure) bool {
    if (failure_value.os.domain != .posix) return false;
    const esrch_value: u32 = @intCast(@backingInt(std.posix.E.SRCH));
    return failure_value.os.value == esrch_value;
}

pub fn spawn(
    state: *types.State,
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Result {
    state.* = .{};
    const result = posix_native.spawn_raw(state, executable, argv, scratch);
    switch (result) {
        .failure => return result,
        .progress => {},
    }
    state.worker_wait = false;
    return result;
}

pub fn adopt(state: *types.State, id: types.NativeId) errors.Result {
    state.* = .{};
    const result = posix_native.adopt(state, id);
    switch (result) {
        .failure => return result,
        .progress => {},
    }
    state.worker_wait = false;
    return result;
}

pub fn needs_worker_wait(state: *const types.State) bool {
    return state.worker_wait or state.early_exit;
}

fn token_in_use(backend: anytype, token: u64) bool {
    for (backend.slots) |slot| {
        if (slot.state == kqueue_types.slot_registered and slot.token == token) return true;
    }
    return false;
}

fn pid_in_use(backend: anytype, pid: i32) bool {
    for (backend.slots) |slot| {
        if (kqueue_types.slot_conflicts_with_pid(slot, pid)) return true;
    }
    return false;
}

pub fn arm(
    backend: anytype,
    state: *types.State,
    token: u64,
    _: ?*anyopaque,
) errors.Result {
    if (comptime !(@hasField(@TypeOf(backend.*), "kq_fd") and
        @hasField(@TypeOf(backend.*), "slots") and
        @hasField(@TypeOf(backend.*), "active_registrations")))
    {
        return .{ .failure = failure(error.NotSupported) };
    }
    if (state.worker_wait or state.early_exit) return .{ .progress = .{ .amount = 0 } };
    if (state.pid <= 0) return .{ .failure = failure(error.InvalidArgument) };
    if (token_in_use(backend, token)) return .{ .failure = failure(error.AlreadyExists) };
    if (pid_in_use(backend, state.pid)) return .{ .failure = failure(error.AlreadyExists) };
    if (backend.active_registrations >= backend.slots.len) {
        return .{ .failure = failure(error.QueueFull) };
    }
    var slot_index: usize = 0;
    while (slot_index < backend.slots.len) : (slot_index += 1) {
        if (backend.slots[slot_index].state == kqueue_types.slot_unused) break;
    }
    if (slot_index >= backend.slots.len) return .{ .failure = failure(error.QueueFull) };
    const slot = &backend.slots[slot_index];
    const generation = contract.RegistrationId.next_generation(slot.generation);
    const udata = kqueue_types.encode_udata(@intCast(slot_index), generation) catch |err| {
        return .{ .failure = failure(err) };
    };
    slot.generation = generation;
    if ((backend.config.test_fail_filter_bits & kqueue_types.proc_filter_bit) != 0) {
        return .{ .failure = failure(error.Os) };
    }
    const changes = [1]kqueue_types.Change{kqueue_types.make_change(
        @intCast(state.pid),
        c.EVFILT.PROC,
        c.EV.ADD | c.EV.ONESHOT,
        @intCast(c.NOTE.EXIT),
        udata,
    )};
    var pending: ?errors.Failure = null;
    kqueue_types.apply_changes_failure(backend.kq_fd, changes[0..], &pending) catch |err| {
        // Best-effort filter cleanup after failed registration; watcher is rejected.
        kqueue_types.delete_filter(backend.kq_fd, @intCast(state.pid), c.EVFILT.PROC) catch {};
        const failure_value = pending orelse failure(err);
        if (is_registration_miss(failure_value)) {
            if (posix_native.reap_registration_miss(state)) {
                return .{ .progress = .{ .amount = 0 } };
            }
            if (!state.reaped) {
                // The child may be exiting to a zombie that WNOHANG cannot see yet.
                state.worker_wait = true;
                return .{ .progress = .{ .amount = 0 } };
            }
        }
        return .{ .failure = failure_value };
    };
    slot.* = .{
        .token = token,
        .generation = generation,
        .fd = state.pid,
        .interest = @backingInt(contract.Interest{ .oneshot = true }),
        .filters = kqueue_types.proc_filter_bit,
        .state = kqueue_types.slot_registered,
        .flags = 0,
    };
    backend.active_registrations += 1;
    state.registration = .{ .index = @intCast(slot_index), .generation = generation };
    state.persistent = false;
    state.watching = true;
    state.token = token;
    return .{ .progress = .{ .amount = 0 } };
}

pub fn stop(
    backend: anytype,
    state: *types.State,
    token: u64,
    completed: bool,
    _: ?*anyopaque,
) errors.Error!types.StopOutcome {
    _ = token;
    _ = completed;
    if (comptime !@hasDecl(@TypeOf(backend.*), "unregister_fd")) {
        return .stopped;
    }
    if (state.registration.is_valid()) {
        const id = state.registration;
        try backend.unregister_fd(id);
        state.registration = .invalid;
    }
    state.watching = false;
    state.token = 0;
    return .stopped;
}

pub fn retry_cancel(
    backend: anytype,
    state: *types.State,
    token: u64,
    ctx: ?*anyopaque,
) errors.Error!types.StopOutcome {
    return stop(backend, state, token, true, ctx);
}

pub fn finish_stop(
    backend: anytype,
    state: *types.State,
    _: u64,
    _: ?*anyopaque,
) void {
    if (comptime !@hasDecl(@TypeOf(backend.*), "unregister_fd")) return;
    if (state.registration.is_valid()) {
        const id = state.registration;
        state.registration = .invalid;
        backend.unregister_fd(id) catch {
            // Best-effort teardown: the slot is cleared by the stopped watcher.
        };
    }
    state.watching = false;
    state.token = 0;
}

pub fn reap(state: *types.State, wait_result: ?errors.Result, _: ?*anyopaque) errors.Result {
    return posix_native.reap_posix(state, wait_result);
}

pub fn kill(state: *types.State, signal: ?u32, _: ?*anyopaque) errors.Result {
    if (state.reaped or state.early_exit) return .{ .failure = failure(error.InvalidArgument) };
    return posix_native.kill_raw(state, signal);
}

pub fn terminate(state: *types.State, ctx: ?*anyopaque) errors.Result {
    return kill(state, null, ctx);
}

pub fn wait(
    state: *types.State,
    flags: *const types.WaitFlags,
    _: ?*anyopaque,
) errors.Result {
    return posix_native.wait_worker(state, flags);
}

pub fn discard(state: *types.State) void {
    state.* = .{};
}

pub fn relinquish(state: *types.State) void {
    state.* = .{};
}

pub fn decode_exit(result: errors.Result) types.ExitStatus {
    return posix_native.decode_exit(result);
}
