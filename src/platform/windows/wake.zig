//! IOCP wake-gate helpers: gated sleep wait, entry translation, and metrics.
//!
//! Completion packets posted with a null overlapped pointer are wake records.
//! The gate posts at most one wake packet per sleep cycle, and leftover wake
//! packets drain in O(1) without producing ready events or spinning.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const metrics_mod = @import("../../loop/metrics.zig");
const sys = @import("sys.zig");
const windows_mod = @import("../windows.zig");

const IocpBackend = windows_mod.IocpBackend;
const OpSlot = windows_mod.OpSlot;
const OpState = windows_mod.OpState;
const OpKind = windows_mod.OpKind;

fn slot_state(slot: OpSlot) OpState {
    return @fromBackingInt(slot.state);
}

fn slot_kind(slot: OpSlot) OpKind {
    return @fromBackingInt(slot.kind);
}

fn poll_counted(backend: *IocpBackend, timeout_ns: ?u64) errors.Error!usize {
    backend.counters.poll_syscalls += 1;
    backend.counters.syscalls += 1;
    return sys.poll_entries(backend.port, backend.raw_entries, timeout_ns);
}

/// Runs one GQCS wait with gate sleep entry, nonblocking downgrade, and exit on error.
pub fn wait(backend: *IocpBackend, timeout_ns: ?u64) errors.Error!usize {
    const is_blocking = if (timeout_ns) |ns| ns > 0 else true;
    if (!is_blocking) {
        const removed = try poll_counted(backend, 0);
        _ = backend.wake_gate.consume_awake();
        return removed;
    }
    if (backend.wake_gate.enter_sleep()) {
        // Preserve a pending notification only on a wait error.
        errdefer backend.wake_gate.exit_sleep();
        const removed = try poll_counted(backend, timeout_ns);
        backend.wake_gate.exit_sleep();
        _ = backend.wake_gate.consume_awake();
        return removed;
    }
    // A pending notification downgrades the blocking wait to zero.
    return poll_counted(backend, 0);
}

/// Translates completion entries into ready events, skipping wake packets.
pub fn translate(backend: *IocpBackend, removed: usize) usize {
    var out_len: usize = 0;
    for (backend.raw_entries[0..removed]) |entry| {
        const overlapped = entry.overlapped orelse continue;
        const base = @intFromPtr(backend.slots.ptr);
        const address = @intFromPtr(overlapped);
        if (address < base) continue;
        const offset = address - base;
        if (offset % @sizeOf(OpSlot) != 0) continue;
        const index = offset / @sizeOf(OpSlot);
        if (index >= backend.slots.len) continue;
        const slot = &backend.slots[index];
        const state = slot_state(slot.*);
        if (state != .active and state != .cancel_requested) continue;
        if (entry.completion_key != slot.handle_value) continue;

        var datagram_truncated = false;
        const result_code: i32 = switch (slot_kind(slot.*)) {
            .handle_read, .handle_write, .fs_event => blk: {
                const raw_handle: sys.windows.HANDLE = @ptrFromInt(slot.handle_value);
                break :blk sys.handle_result(raw_handle, &slot.overlapped);
            },
            .socket_recv, .socket_send, .socket_accept, .socket_connect => blk: {
                const socket = sys.Socket.from_raw(slot.handle_value);
                break :blk sys.socket_result(socket, &slot.overlapped);
            },
            .socket_send_to => blk: {
                const socket = sys.Socket.from_raw(slot.handle_value);
                break :blk sys.socket_result(socket, &slot.overlapped);
            },
            .socket_recv_from => blk: {
                const socket = sys.Socket.from_raw(slot.handle_value);
                const completion = sys.socket_result_datagram_recv(
                    socket,
                    &slot.overlapped,
                    slot.datagram_len,
                );
                datagram_truncated = completion.truncated;
                break :blk completion.value;
            },
        };
        const was_canceled = state == .cancel_requested;
        slot.state = @backingInt(OpState.completed);
        if (was_canceled) {
            std.debug.assert(backend.pending_cancels > 0);
            backend.pending_cancels -= 1;
        }
        var event: contract.ReadyEvent = .{ .token = slot.token, .result_code = result_code };
        if (result_code == -@as(i32, @intCast(sys.error_operation_aborted))) {
            event.set_flags(.{ .canceled = true });
        }
        if (datagram_truncated) event.set_flags(.{ .datagram_truncated = true });
        std.debug.assert(out_len < backend.ready_events.len);
        backend.ready_events[out_len] = event;
        out_len += 1;
    }
    return out_len;
}

/// Merges loop-thread counters with cross-thread gate-admitted post atomics.
pub fn metrics(backend: *const IocpBackend) metrics_mod.BackendCounters {
    var result = backend.counters;
    const wake_syscalls = backend.wake_metrics.load_syscalls();
    result.wake_calls += backend.wake_metrics.load_calls();
    result.wake_syscalls += wake_syscalls;
    result.syscalls += wake_syscalls;
    return result;
}
