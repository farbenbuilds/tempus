//! Windows console control-event watcher over IOCP wake publication.
//!
//! A bounded static registry holds only atomics and the loop completion-port
//! handle value, never caller handle storage. The console handler marks pending
//! counts and posts a completion-port wake without invoking user callbacks.
//! Teardown atomically withdraws the slot and waits for any in-flight handler
//! invocation before the loop can release the port.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const windows_backend = @import("../windows.zig");
const sys = @import("../windows/sys.zig");
const types = @import("types.zig");

const windows = std.os.windows;
const Kind = types.Kind;
const StopOutcome = types.StopOutcome;

pub const capabilities: types.Capabilities = .{ .native = true, .console = true };

const max_console_watchers: usize = 16;
const invalid_slot: u32 = std.math.maxInt(u32);

const Slot = struct {
    active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    kind: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    pending: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    port: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    generation: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

var registry: [max_console_watchers]Slot = @splat(.{});
var registry_lock = std.atomic.Value(bool).init(false);
var handler_installed = std.atomic.Value(bool).init(false);
var handler_inflight = std.atomic.Value(u32).init(0);

extern "kernel32" fn SetConsoleCtrlHandler(
    handler_routine: ?*const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn PostQueuedCompletionStatus(
    completion_port: windows.HANDLE,
    bytes_transferred: windows.DWORD,
    completion_key: usize,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

pub const State = struct {
    slot_index: u32 = invalid_slot,
    generation: u32 = 0,
    kind: Kind = .interrupt,
    delivered: bool = false,

    fn is_registered(self: State) bool {
        return self.slot_index != invalid_slot and self.generation != 0;
    }
};

fn native_ctrl(kind: Kind) errors.Error!windows.DWORD {
    return switch (kind) {
        .interrupt => 0,
        .console_break => 1,
        .console_close => 2,
        .console_logoff => 5,
        .console_shutdown => 6,
        .terminate, .hangup, .quit, .user1, .user2, .child => error.NotSupported,
    };
}

fn ctrl_kind(ctrl_type: windows.DWORD) ?Kind {
    return switch (ctrl_type) {
        0 => .interrupt,
        1 => .console_break,
        2 => .console_close,
        5 => .console_logoff,
        6 => .console_shutdown,
        else => null,
    };
}

pub fn validate(kind: Kind) errors.Error!void {
    _ = try native_ctrl(kind);
}

const lock_attempts: usize = 4096;
const quiesce_attempts: usize = 65536;

fn try_lock_registry() bool {
    var attempt: usize = 0;
    while (attempt < lock_attempts) : (attempt += 1) {
        if (registry_lock.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return true;
        if ((attempt & 255) == 255) {
            std.Thread.yield() catch {}; // Best-effort scheduling hint while waiting for the short lock.
        }
    }
    return false;
}

fn unlock_registry() void {
    registry_lock.store(false, .release);
}

fn wait_handler_quiescent() bool {
    var attempt: usize = 0;
    while (attempt < quiesce_attempts) : (attempt += 1) {
        if (handler_inflight.load(.acquire) == 0) return true;
        if ((attempt & 255) == 255) {
            std.Thread.yield() catch {}; // Best-effort scheduling hint while draining the short handler.
        }
    }
    return handler_inflight.load(.acquire) == 0;
}

fn console_handler(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
    _ = handler_inflight.fetchAdd(1, .acq_rel);
    defer _ = handler_inflight.fetchSub(1, .acq_rel);
    if (!handler_installed.load(.acquire)) return windows.BOOL.FALSE;
    const kind = ctrl_kind(ctrl_type) orelse return windows.BOOL.FALSE;
    var handled = false;
    for (&registry) |*slot| {
        if (!slot.active.load(.acquire)) continue;
        if (slot.generation.load(.acquire) == 0) continue;
        if (slot.kind.load(.acquire) != @backingInt(kind)) continue;
        const pending_limit: u32 = @intCast(std.math.maxInt(i32));
        types.saturating_increment(&slot.pending, pending_limit);
        const port = slot.port.load(.acquire);
        if (port != 0) {
            const handle: windows.HANDLE = @ptrFromInt(port);
            const ok = PostQueuedCompletionStatus(handle, 0, std.math.maxInt(usize), null);
            if (!ok.toBool()) {
                // Best-effort wake: pending state keeps teardown bounded; no handler abort.
            }
        }
        handled = true;
    }
    return if (handled) windows.BOOL.TRUE else windows.BOOL.FALSE;
}

pub fn start(
    backend: *windows_backend.Backend,
    state: *State,
    token: u64,
    kind: Kind,
) errors.Result {
    _ = token;
    _ = native_ctrl(kind) catch |err| {
        return .{ .failure = .{ .kind = err } };
    };
    const port_value = @intFromPtr(backend.port);
    if (!try_lock_registry()) return .{ .failure = .{ .kind = error.Busy } };
    defer unlock_registry();
    var free_index: ?usize = null;
    for (&registry, 0..) |*slot, index| {
        if (!slot.active.load(.acquire)) {
            free_index = index;
            break;
        }
    }
    const index = free_index orelse return .{ .failure = .{ .kind = error.QueueFull } };
    const slot = &registry[index];
    const generation = contract.RegistrationId.next_generation(slot.generation.load(.acquire));
    if (!handler_installed.load(.acquire)) {
        handler_installed.store(true, .release);
        const ok = SetConsoleCtrlHandler(console_handler, windows.BOOL.TRUE);
        if (!ok.toBool()) {
            handler_installed.store(false, .release);
            return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
        }
    }
    slot.generation.store(generation, .release);
    slot.kind.store(@backingInt(kind), .release);
    slot.pending.store(0, .release);
    slot.port.store(port_value, .release);
    slot.active.store(true, .release);
    state.* = .{
        .slot_index = @intCast(index),
        .generation = generation,
        .kind = kind,
        .delivered = false,
    };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn discard(state: *State) void {
    state.* = .{};
}

pub fn stop(
    backend: anytype,
    state: *State,
    token: u64,
    completed: bool,
) errors.Error!StopOutcome {
    _ = backend;
    _ = token;
    _ = completed;
    if (!state.is_registered()) {
        state.* = .{};
        return .stopped;
    }
    const index: usize = @intCast(state.slot_index);
    const generation = state.generation;
    if (index >= registry.len) {
        state.* = .{};
        return .stopped;
    }
    if (!try_lock_registry()) return error.Busy;
    defer unlock_registry();
    const slot = &registry[index];
    if (!slot.active.load(.acquire)) {
        state.* = .{};
        return .stopped;
    }
    if (slot.generation.load(.acquire) != generation) {
        state.* = .{};
        return .stopped;
    }
    slot.active.store(false, .release);
    if (!wait_handler_quiescent()) {
        slot.active.store(true, .release);
        return error.Busy;
    }
    slot.pending.store(0, .release);
    state.* = .{};
    var any_active = false;
    for (&registry) |*candidate| {
        if (candidate.active.load(.acquire)) {
            any_active = true;
            break;
        }
    }
    if (!any_active and handler_installed.load(.acquire)) {
        if (SetConsoleCtrlHandler(console_handler, windows.BOOL.FALSE).toBool()) {
            handler_installed.store(false, .release);
        } else {
            // Best-effort teardown: the handler remains installed with no active
            // slots, so it returns FALSE and is removed on a later stop.
        }
    }
    return .stopped;
}

pub fn retry_cancel(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Error!StopOutcome {
    return stop(backend, state, token, true);
}

pub fn finish_stop(
    backend: anytype,
    state: *State,
    token: u64,
) void {
    // Best-effort cancellation teardown: the slot is withdrawn on stop.
    _ = stop(backend, state, token, true) catch StopOutcome.stopped;
}

pub fn rearm(
    backend: anytype,
    state: *State,
    token: u64,
) errors.Result {
    _ = backend;
    _ = token;
    if (!state.is_registered()) return .{ .failure = .{ .kind = error.InvalidArgument } };
    return .{ .progress = .{ .amount = 0 } };
}

pub fn collect_pending(backend: anytype, state: *State) ?u32 {
    _ = backend;
    if (!state.is_registered()) return null;
    const index: usize = @intCast(state.slot_index);
    if (index >= registry.len) return null;
    const slot = &registry[index];
    if (!slot.active.load(.acquire)) return null;
    if (slot.generation.load(.acquire) != state.generation) return null;
    const count = slot.pending.swap(0, .acq_rel);
    if (count == 0) return null;
    return count;
}

pub fn begin_delivery(
    backend: anytype,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
) void {
    _ = backend;
    _ = token;
    _ = pending_result_code;
    _ = pending_flags;
    state.delivered = false;
}

pub fn next_event(
    backend: anytype,
    state: *State,
    token: u64,
    pending_result_code: i32,
    pending_flags: u16,
    event_out: *types.Event,
) types.NextOutcome {
    _ = backend;
    _ = token;
    _ = pending_flags;
    if (state.delivered) return .none;
    state.delivered = true;
    if (pending_result_code < 0) {
        const code: u32 = @intCast(-@as(i64, pending_result_code));
        return .{ .failure = sys.failure_from_code(code) };
    }
    const count: u32 = if (pending_result_code > 0) @intCast(pending_result_code) else 1;
    event_out.* = .{ .kind = state.kind, .count = count };
    return .event;
}

/// Test seam invoking the same handler body the OS would call without raising
/// a shared console control event.
pub fn test_deliver(kind: Kind) bool {
    const ctrl = native_ctrl(kind) catch return false;
    return console_handler(ctrl).toBool();
}
