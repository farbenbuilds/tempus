//! Windows IOCP completion backend with bounded overlapped slots and wake.
//!
//! Every overlapped operation owns a stable loop-allocated slot until its
//! matching completion packet is reaped. CancelIoEx only marks the slot; the
//! slot and caller buffer remain live until the completion record arrives.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const sys = @import("windows/sys.zig");
const socket_mod = @import("socket.zig");
const datagram = @import("windows/datagram.zig");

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
const error_operation_aborted = sys.error_operation_aborted;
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
};

/// Stable overlapped slot; OVERLAPPED is first so a packet pointer resolves to
/// its owning slot without a lookup table or per-request allocation.
pub const OpSlot = extern struct {
    overlapped: Overlapped = .{},
    token: u64 = 0,
    generation: u32 = 0,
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
        if (!handle.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .handle_read, handle.handle.completion_key());
        sys.bind_handle(self.port, handle) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_read(handle.handle, buf, offset, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn submit_write(
        self: *IocpBackend,
        handle: *BoundHandle,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        if (!handle.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .handle_write, handle.handle.completion_key());
        sys.bind_handle(self.port, handle) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_write(handle.handle, buf, offset, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn submit_socket_recv(
        self: *IocpBackend,
        socket: *BoundSocket,
        buf: []u8,
        token: u64,
    ) errors.Error!void {
        if (!socket.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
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
        if (!socket.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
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
            .cancel_requested, .completed => return error.Busy,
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

    pub fn wake(self: *IocpBackend) void {
        sys.post_wake(self.port);
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *IocpBackend, timeout_ns: ?u64) errors.Error![]const Event {
        const removed = try sys.poll_entries(self.port, self.raw_entries, timeout_ns);
        var out_len: usize = 0;
        for (self.raw_entries[0..removed]) |entry| {
            const overlapped = entry.overlapped orelse continue;
            const base = @intFromPtr(self.slots.ptr);
            const address = @intFromPtr(overlapped);
            if (address < base) continue;
            const offset = address - base;
            if (offset % @sizeOf(OpSlot) != 0) continue;
            const index = offset / @sizeOf(OpSlot);
            if (index >= self.slots.len) continue;
            const slot = &self.slots[index];
            const state = slot_state(slot.*);
            if (state != .active and state != .cancel_requested) continue;
            if (entry.completion_key != slot.handle_value) continue;

            var datagram_truncated = false;
            const result_code: i32 = switch (slot_kind(slot.*)) {
                .handle_read, .handle_write => blk: {
                    const raw_handle: sys.windows.HANDLE = @ptrFromInt(slot.handle_value);
                    break :blk sys.handle_result(raw_handle, &slot.overlapped);
                },
                .socket_recv, .socket_send, .socket_accept, .socket_connect => blk: {
                    const socket = Socket.from_raw(slot.handle_value);
                    break :blk sys.socket_result(socket, &slot.overlapped);
                },
                .socket_send_to => blk: {
                    const socket = Socket.from_raw(slot.handle_value);
                    break :blk sys.socket_result(socket, &slot.overlapped);
                },
                .socket_recv_from => blk: {
                    const socket = Socket.from_raw(slot.handle_value);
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
                std.debug.assert(self.pending_cancels > 0);
                self.pending_cancels -= 1;
            }
            var event: Event = .{ .token = slot.token, .result_code = result_code };
            if (result_code == -@as(i32, @intCast(error_operation_aborted))) {
                event.set_flags(.{ .canceled = true });
            }
            if (datagram_truncated) event.set_flags(.{ .datagram_truncated = true });
            std.debug.assert(out_len < self.ready_events.len);
            self.ready_events[out_len] = event;
            out_len += 1;
        }
        return self.ready_events[0..out_len];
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

    pub fn watch_fd(self: *IocpBackend, fd: Fd, interest: contract.Interest, token: u64) errors.Error!void {
        _ = self;
        if (!fd.is_valid()) return error.InvalidArgument;
        _ = interest;
        _ = token;
        return error.NotSupported;
    }

    pub fn register_fd(
        self: *IocpBackend,
        fd: Fd,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!RegistrationId {
        _ = self;
        if (!fd.is_valid()) return error.InvalidArgument;
        _ = interest;
        _ = token;
        return error.NotSupported;
    }

    pub fn update_fd(self: *IocpBackend, id: RegistrationId, interest: contract.Interest) errors.Error!void {
        _ = self;
        _ = id;
        _ = interest;
        return error.NotSupported;
    }

    pub fn unregister_fd(self: *IocpBackend, id: RegistrationId) errors.Error!void {
        _ = self;
        _ = id;
        return error.NotSupported;
    }

    pub fn cancel(self: *IocpBackend, id: RegistrationId) errors.Error!void {
        _ = self;
        _ = id;
        return error.NotSupported;
    }

    pub fn close_fd_after_unregister(self: *IocpBackend, id: RegistrationId, fd: Fd) errors.Error!void {
        _ = self;
        _ = id;
        _ = fd;
        return error.NotSupported;
    }

    pub fn event_result(self: *const IocpBackend, event: Event) errors.Result {
        _ = self;
        return sys.event_result(event);
    }

    pub fn stream_supports_direct(_: *const IocpBackend) bool {
        // IOCP has no descriptor readiness path; direct stream submissions
        // probe AcceptEx/ConnectEx before associating a wrapper with the port.
        return true;
    }

    pub fn stream_submit_accept(
        self: *IocpBackend,
        listener: *socket_mod.Socket,
        state: *socket_mod.AcceptState,
        token: u64,
    ) errors.Error!void {
        try socket_mod.validate_overlapped_accept(listener, state);
        const fail_extension = (self.config.test_fail_extension_bits & test_extension_accept_bit) != 0;
        const accept_ex = try socket_mod.probe_overlapped_accept(listener, fail_extension);
        const slot = try self.reserve_slot(token, .socket_accept, listener.raw());
        sys.bind_socket(self.port, &listener.bound) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        socket_mod.submit_overlapped_accept(
            listener,
            state,
            accept_ex,
            @ptrCast(&slot.overlapped),
        ) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn stream_submit_connect(
        self: *IocpBackend,
        sock: *socket_mod.Socket,
        address: *const anyopaque,
        address_len: u32,
        token: u64,
    ) errors.Error!void {
        try socket_mod.validate_overlapped_connect(sock, address_len);
        const fail_extension = (self.config.test_fail_extension_bits & test_extension_connect_bit) != 0;
        const connect_ex = try socket_mod.probe_overlapped_connect(sock, fail_extension);
        const slot = try self.reserve_slot(token, .socket_connect, sock.raw());
        socket_mod.bind_connect_ephemeral(sock) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.bind_socket(self.port, &sock.bound) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        socket_mod.submit_overlapped_connect(
            sock,
            address,
            address_len,
            connect_ex,
            @ptrCast(&slot.overlapped),
        ) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn stream_submit_send(
        self: *IocpBackend,
        sock: *socket_mod.Socket,
        buf: []const u8,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .socket_send, sock.raw());
        sys.bind_socket(self.port, &sock.bound) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_socket_send(sock.bound.socket, buf, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub fn stream_submit_recv(
        self: *IocpBackend,
        sock: *socket_mod.Socket,
        buf: []u8,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid() or buf.len == 0 or buf.len > std.math.maxInt(u32)) return error.InvalidArgument;
        const slot = try self.reserve_slot(token, .socket_recv, sock.raw());
        sys.bind_socket(self.port, &sock.bound) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
        sys.submit_socket_recv(sock.bound.socket, buf, &slot.overlapped) catch |err| {
            self.rollback_slot(slot);
            return err;
        };
    }

    pub const stream_submit_sendmsg = datagram.stream_submit_sendmsg;
    pub const stream_submit_recvmsg = datagram.stream_submit_recvmsg;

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
