//! Windows IOCP completion backend with bounded overlapped slots and wake.
//!
//! Every overlapped operation owns a stable loop-allocated slot until its
//! matching completion packet is reaped. CancelIoEx only marks the slot; the
//! slot and caller buffer remain live until the completion record arrives.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
pub const sys = @import("windows/sys.zig");
const socket_mod = @import("socket.zig");
const datagram = @import("windows/datagram.zig");
const wake_gate_mod = @import("wake_gate.zig");
const metrics_mod = @import("../loop/metrics.zig");
const wake_ops = @import("windows/wake.zig");
const readiness_ops = @import("windows/readiness.zig");

pub const net = @import("windows/net.zig");

const Err = errors.Error;
const RegistrationId = contract.RegistrationId;

pub const Handle = sys.Handle;
pub const Socket = sys.Socket;
pub const Binding = sys.Binding;
pub const BoundHandle = sys.BoundHandle;
pub const BoundSocket = sys.BoundSocket;
pub const Overlapped = sys.Overlapped;
pub const MonotonicClock = sys.MonotonicClock;
pub const windows = sys.windows;
pub const AcceptState = socket_mod.AcceptState;

const max_ops_limit: u32 = 1 << 20;
const max_batch_limit: u32 = 1 << 20;
pub const test_extension_accept_bit: u8 = 1 << 0;
pub const test_extension_connect_bit: u8 = 1 << 1;
const test_extension_mask: u8 = test_extension_accept_bit | test_extension_connect_bit;

/// Fixed capacities for the IOCP backend; per-operation work never allocates.
pub const BackendConfig = struct {
    max_ops: u32 = 64,
    event_batch_max: u32 = 64,
    /// Test-only fault injection for extension lookup failures before bind.
    test_fail_extension_bits: u8 = 0,

    pub fn validate(self: BackendConfig) errors.Error!void {
        if (self.max_ops == 0 or self.max_ops > max_ops_limit) return error.InvalidArgument;
        if (self.event_batch_max == 0 or self.event_batch_max > max_batch_limit) {
            return error.InvalidArgument;
        }
        if ((self.test_fail_extension_bits & ~test_extension_mask) != 0) return error.InvalidArgument;
    }
};

pub const Config = BackendConfig;

pub const OpState = enum(u8) {
    unused = 0,
    active = 1,
    cancel_requested = 2,
    completed = 3,
    immediate = 4,
};

pub const OpKind = enum(u8) {
    handle_read = 0,
    handle_write = 1,
    socket_recv = 2,
    socket_send = 3,
    socket_accept = 4,
    socket_connect = 5,
    socket_send_to = 6,
    socket_recv_from = 7,
    fs_event = 8,
};

/// Stable overlapped slot; OVERLAPPED is first so a packet pointer resolves to
/// its owning slot without a lookup table or per-request allocation.
pub const OpSlot = extern struct {
    overlapped: Overlapped = .{},
    token: u64 = 0,
    generation: u32 = 0,
    immediate_code: u32 = 0,
    handle_value: usize = 0,
    kind: u8 = 0,
    state: u8 = 0,
    reserved: u16 = 0,
    datagram_len: u32 = 0,
};

comptime {
    std.debug.assert(@offsetOf(OpSlot, "overlapped") == 0);
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@offsetOf(OpSlot, "token") == @sizeOf(Overlapped));
        std.debug.assert(@offsetOf(OpSlot, "generation") == @sizeOf(Overlapped) + 8);
        std.debug.assert(@offsetOf(OpSlot, "immediate_code") == @sizeOf(Overlapped) + 12);
        std.debug.assert(@offsetOf(OpSlot, "handle_value") == @sizeOf(Overlapped) + 16);
        std.debug.assert(@offsetOf(OpSlot, "datagram_len") == 60 and @sizeOf(OpSlot) == 64);
    }
}

fn clear_slot(slot: *OpSlot) void {
    std.debug.assert(slot.state != @backingInt(OpState.unused));
    const generation = RegistrationId.next_generation(slot.generation);
    slot.* = .{ .generation = generation };
    std.debug.assert(slot.state == @backingInt(OpState.unused));
}

fn slot_state(slot: OpSlot) OpState {
    return @fromBackingInt(slot.state);
}

fn slot_kind(slot: OpSlot) OpKind {
    return @fromBackingInt(slot.kind);
}

/// Windows IOCP backend; all buffers and slots are allocated once at init.
pub const IocpBackend = struct {
    pub const Event = contract.ReadyEvent;
    pub const Config = BackendConfig;
    pub const Fd = *BoundHandle;
    pub const Interest = contract.Interest;

    gpa: std.mem.Allocator,
    port: sys.windows.HANDLE,
    config: BackendConfig,
    slots: []OpSlot,
    raw_entries: []sys.OverlappedEntry,
    ready_events: []Event,
    active_ops: u32,
    pending_cancels: u32,
    counters: metrics_mod.BackendCounters = .{},
    wake_gate: wake_gate_mod.WakeGate = .{},
    wake_metrics: wake_gate_mod.WakeMetrics = .{},

    pub fn init(gpa: std.mem.Allocator) errors.Error!IocpBackend {
        return init_with_config(gpa, .{});
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: BackendConfig) errors.Error!IocpBackend {
        try config.validate();
        const port = try sys.create_completion_port();
        errdefer sys.windows.CloseHandle(port);

        const slot_count: usize = @intCast(config.max_ops);
        const batch_cap: usize = @intCast(config.event_batch_max);
        const slots = try gpa.alloc(OpSlot, slot_count);
        errdefer gpa.free(slots);
        const raw_entries = try gpa.alloc(sys.OverlappedEntry, batch_cap);
        errdefer gpa.free(raw_entries);
        const ready_events = try gpa.alloc(Event, batch_cap);
        errdefer gpa.free(ready_events);

        for (slots) |*slot| slot.* = .{};
        for (raw_entries) |*entry| entry.* = .{};
        for (ready_events) |*event| event.* = .{};

        return .{
            .gpa = gpa,
            .port = port,
            .config = config,
            .slots = slots,
            .raw_entries = raw_entries,
            .ready_events = ready_events,
            .active_ops = 0,
            .pending_cancels = 0,
        };
    }

    pub fn deinit(self: *IocpBackend) void {
        std.debug.assert(self.active_ops == 0);
        std.debug.assert(self.pending_cancels == 0);
        std.debug.assert(self.wake_gate.current_state() != .sleeping);
        sys.windows.CloseHandle(self.port);
        self.gpa.free(self.ready_events);
        self.gpa.free(self.raw_entries);
        self.gpa.free(self.slots);
    }

    fn find_free_slot(self: *IocpBackend) ?usize {
        for (self.slots, 0..) |slot, index| {
            if (slot.state == @backingInt(OpState.unused)) return index;
        }
        return null;
    }

    pub fn reserve_slot(
        self: *IocpBackend,
        token: u64,
        kind: OpKind,
        handle_value: usize,
    ) errors.Error!*OpSlot {
        for (self.slots) |slot| {
            if (slot.state != @backingInt(OpState.unused) and slot.token == token) {
                return error.AlreadyExists;
            }
        }
        if (self.active_ops >= self.slots.len) return error.QueueFull;
        const index = self.find_free_slot() orelse return error.QueueFull;
        const slot = &self.slots[index];
        std.debug.assert(slot.state == @backingInt(OpState.unused));
        const generation = RegistrationId.next_generation(slot.generation);
        slot.* = .{
            .token = token,
            .generation = generation,
            .handle_value = handle_value,
            .kind = @backingInt(kind),
            .state = @backingInt(OpState.active),
        };
        self.active_ops += 1;
        std.debug.assert(self.active_ops <= self.slots.len);
        return slot;
    }

    pub fn rollback_slot(self: *IocpBackend, slot: *OpSlot) void {
        std.debug.assert(slot_state(slot.*) == .active);
        clear_slot(slot);
        std.debug.assert(self.active_ops > 0);
        self.active_ops -= 1;
    }

    pub fn bind_handle(self: *IocpBackend, handle: *BoundHandle) errors.Error!void {
        return sys.bind_handle(self.port, handle);
    }

    pub fn bind_socket(self: *IocpBackend, socket: *BoundSocket) errors.Error!void {
        return sys.bind_socket(self.port, socket);
    }

    pub fn submit_read(
        self: *IocpBackend,
        handle: *BoundHandle,
        buf: []u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        if (!handle.is_valid() or buf.len == 0 or buf.len > sys.max_transfer_len) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .handle_read, handle.handle.completion_key());
        sys.bind_handle(self.port, handle) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        const outcome = sys.submit_read(handle.handle, buf, offset, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        switch (outcome) {
            .pending => {},
            .failure => |code| {
                slot.immediate_code = code;
                slot.state = @backingInt(OpState.immediate);
            },
        }
    }

    pub fn submit_write(
        self: *IocpBackend,
        handle: *BoundHandle,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        if (!handle.is_valid() or buf.len == 0 or buf.len > sys.max_transfer_len) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .handle_write, handle.handle.completion_key());
        sys.bind_handle(self.port, handle) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        const outcome = sys.submit_write(handle.handle, buf, offset, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        switch (outcome) {
            .pending => {},
            .failure => |code| {
                slot.immediate_code = code;
                slot.state = @backingInt(OpState.immediate);
            },
        }
    }

    pub fn submit_socket_recv(
        self: *IocpBackend,
        socket: *BoundSocket,
        buf: []u8,
        token: u64,
    ) errors.Error!void {
        if (!socket.is_valid() or buf.len == 0 or buf.len > sys.max_transfer_len) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .socket_recv, socket.socket.completion_key());
        sys.bind_socket(self.port, socket) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_socket_recv(socket.socket, buf, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn submit_socket_send(
        self: *IocpBackend,
        socket: *BoundSocket,
        buf: []const u8,
        token: u64,
    ) errors.Error!void {
        if (!socket.is_valid() or buf.len == 0 or buf.len > sys.max_transfer_len) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .socket_send, socket.socket.completion_key());
        sys.bind_socket(self.port, socket) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_socket_send(socket.socket, buf, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    fn find_slot_by_token(self: *IocpBackend, token: u64) ?*OpSlot {
        for (self.slots) |*slot| {
            if (slot.state == @backingInt(OpState.unused)) continue;
            if (slot.token == token) return slot;
        }
        return null;
    }

    pub fn cancel_token(self: *IocpBackend, token: u64) errors.Error!void {
        const slot = self.find_slot_by_token(token) orelse return error.InvalidArgument;
        switch (slot_state(slot.*)) {
            .unused => return error.InvalidArgument,
            .cancel_requested, .completed, .immediate => return error.Busy,
            .active => {},
        }
        const raw_handle: sys.windows.HANDLE = @ptrFromInt(slot.handle_value);
        const code = sys.cancel_io(raw_handle, &slot.overlapped);
        if (code != 0 and code != sys.error_not_found) return sys.map_error(code);
        slot.state = @backingInt(OpState.cancel_requested);
        self.pending_cancels += 1;
        std.debug.assert(self.pending_cancels <= self.slots.len);
    }

    pub fn finish_token(self: *IocpBackend, token: u64) errors.Error!void {
        const slot = self.find_slot_by_token(token) orelse return error.InvalidArgument;
        if (slot_state(slot.*) != .completed) return error.Busy;
        clear_slot(slot);
        std.debug.assert(self.active_ops > 0);
        self.active_ops -= 1;
    }

    /// Reuses a completed slot for one rearm attempt; a failed submit restores it.
    pub fn reopen_completed_slot(
        self: *IocpBackend,
        token: u64,
        kind: OpKind,
        handle_value: usize,
    ) errors.Error!*OpSlot {
        const slot = self.find_slot_by_token(token) orelse return error.InvalidArgument;
        if (slot_state(slot.*) != .completed) return error.Busy;
        slot.* = .{
            .token = token,
            .generation = slot.generation,
            .handle_value = handle_value,
            .kind = @backingInt(kind),
            .state = @backingInt(OpState.active),
        };
        return slot;
    }

    /// Restores a reopened slot after a synchronous rearm submission failure.
    pub fn restore_completed_slot(self: *IocpBackend, slot: *OpSlot) void {
        _ = self;
        std.debug.assert(slot_state(slot.*) == .active);
        slot.overlapped = .{};
        slot.state = @backingInt(OpState.completed);
    }

    pub fn wake(self: *IocpBackend) void {
        self.wake_metrics.record_call();
        if (!self.wake_gate.notify()) return;
        sys.post_wake(self.port);
        self.wake_metrics.record_syscalls(1);
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *IocpBackend, timeout_ns: ?u64) errors.Error![]const Event {
        self.counters.poll_calls += 1;
        var out_len: usize = 0;
        for (self.slots) |*slot| {
            if (slot.state != @backingInt(OpState.immediate)) continue;
            if (out_len >= self.ready_events.len) break;
            slot.state = @backingInt(OpState.completed);
            self.ready_events[out_len] = .{
                .token = slot.token,
                .result_code = -@as(i32, @intCast(slot.immediate_code)),
            };
            out_len += 1;
        }
        if (out_len > 0) {
            self.counters.ready_events += @as(u64, @intCast(out_len));
            return self.ready_events[0..out_len];
        }

        const removed = try wake_ops.wait(self, timeout_ns);
        out_len = wake_ops.translate(self, removed);
        self.counters.ready_events += @as(u64, @intCast(out_len));
        return self.ready_events[0..out_len];
    }

    /// Returns loop-thread counters merged with cross-thread wake post atomics.
    pub fn metrics(self: *const IocpBackend) metrics_mod.BackendCounters {
        return wake_ops.metrics(self);
    }

    pub fn active_count(self: *const IocpBackend) u32 {
        return self.active_ops;
    }

    pub fn pending_cancel_count(self: *const IocpBackend) u32 {
        return self.pending_cancels;
    }

    pub fn active_kind(self: *const IocpBackend) contract.BackendKind {
        _ = self;
        return .iocp;
    }

    pub fn poll_observer_fd_supported(self: *const IocpBackend) bool {
        _ = self;
        return false;
    }

    pub fn poll_event_limit(self: *const IocpBackend) u32 {
        return self.config.event_batch_max;
    }

    pub const watch_fd = readiness_ops.watch_fd;
    pub const register_fd = readiness_ops.register_fd;
    pub const update_fd = readiness_ops.update_fd;
    pub const unregister_fd = readiness_ops.unregister_fd;
    pub const cancel = readiness_ops.cancel;
    pub const close_fd_after_unregister = readiness_ops.close_fd_after_unregister;

    pub fn event_result(self: *const IocpBackend, event: Event) errors.Result {
        const slot = self.find_slot_const(event.token) orelse {
            return sys.event_result(event);
        };
        const direction: sys.ErrorDirection = switch (slot_kind(slot.*)) {
            .handle_read => .read,
            .handle_write => .write,
            else => .neutral,
        };
        return sys.event_result_for_direction(event, direction);
    }

    fn find_slot_const(self: *const IocpBackend, token: u64) ?*const OpSlot {
        for (self.slots, 0..) |slot, index| {
            if (slot.state == @backingInt(OpState.unused)) continue;
            if (slot.token != token) continue;
            return &self.slots[index];
        }
        return null;
    }

    const stream = @import("windows/stream.zig");
    pub const stream_supports_direct = stream.supports_direct;
    pub const stream_submit_accept = stream.submit_accept;
    pub const stream_submit_connect = stream.submit_connect;
    pub const stream_submit_send = stream.submit_send;
    pub const stream_submit_recv = stream.submit_recv;
    pub const stream_submit_sendmsg = datagram.stream_submit_sendmsg;
    pub const stream_submit_recvmsg = datagram.stream_submit_recvmsg;
    pub const stream_pipe_supports_direct = stream.supports_direct;
    pub const stream_submit_pipe_read = stream.submit_pipe_read;
    pub const stream_submit_pipe_write = stream.submit_pipe_write;
    pub const stream_watch_pipe = stream.watch_pipe;

    pub fn stream_watch(
        self: *IocpBackend,
        sock: *socket_mod.Socket,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!void {
        _ = self;
        _ = sock;
        _ = interest;
        _ = token;
        return error.NotSupported;
    }

    pub fn stream_rearm(
        self: *IocpBackend,
        token: u64,
        interest: contract.Interest,
    ) errors.Error!void {
        _ = self;
        _ = token;
        _ = interest;
        return error.NotSupported;
    }

    pub fn stream_cancel(self: *IocpBackend, token: u64) errors.Error!void {
        return self.cancel_token(token);
    }

    pub fn stream_finish(self: *IocpBackend, token: u64) errors.Error!void {
        return self.finish_token(token);
    }
};

pub const Backend = IocpBackend;

comptime {
    contract.validate_full_backend(IocpBackend);
}
