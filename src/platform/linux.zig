//! Compile-time Linux backend selection over the tagged implementation union.
//!
//! The selector picks io_uring or epoll once at loop init from a single setup
//! and opcode probe. Automatic fallback is limited to unavailable, blocked, or
//! missing-baseline rings; resource and unexpected failures propagate.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const epoll = @import("epoll.zig");
const io_uring = @import("io_uring.zig");
const io_uring_state = @import("io_uring/state.zig");
const io_uring_datagram = @import("io_uring/datagram.zig");
const posix = @import("posix.zig");
const socket_mod = @import("socket.zig");
const pipe_mod = @import("pipe.zig");

pub const RegistrationId = epoll.RegistrationId;

/// Test-only deterministic probe seam for selection and fallback tests.
pub const ProbeOverride = struct {
    status: contract.RingSetupStatus,
    capabilities: contract.RingCapabilities = .{},
};

/// Per-loop Linux configuration with explicit backend preference.
const BackendConfig = struct {
    preference: contract.LinuxBackendPreference = .auto,
    io_uring: io_uring.Config = .{},
    epoll: epoll.Config = .{},
    probe_override: ?ProbeOverride = null,
};

pub const Config = BackendConfig;

const StreamWait = struct {
    token: u64 = 0,
    fd: posix.Fd = .invalid,
};

/// Tagged backend union; the arm is selected once at init with no live switch.
pub const Impl = union(enum) {
    io_uring: io_uring.IoUringBackend,
    epoll: epoll.EpollBackend,
};

/// Linux backend selector and dispatcher satisfying the loop backend contract.
pub const Backend = struct {
    pub const Event = contract.ReadyEvent;

    pub const Config = BackendConfig;

    pub const Fd = posix.Fd;

    pub const Interest = contract.Interest;

    impl: Impl,
    stream_gpa: ?std.mem.Allocator = null,
    stream_waits: []StreamWait = &.{},

    pub fn init(gpa: std.mem.Allocator) errors.Error!Backend {
        return init_with_config(gpa, .{});
    }

    fn wrap_io_uring(
        gpa: std.mem.Allocator,
        config: BackendConfig,
        backend_input: io_uring.IoUringBackend,
    ) errors.Error!Backend {
        var backend = backend_input;
        if (config.probe_override) |override| {
            backend.caps = override.capabilities;
        }
        const waits = gpa.alloc(StreamWait, @intCast(config.io_uring.max_oneshot)) catch |err| {
            backend.deinit();
            return err;
        };
        for (waits) |*wait| wait.* = .{};
        return .{ .impl = .{ .io_uring = backend }, .stream_gpa = gpa, .stream_waits = waits };
    }

    fn init_selected(
        gpa: std.mem.Allocator,
        config: BackendConfig,
        kind: contract.BackendKind,
    ) errors.Error!Backend {
        switch (kind) {
            .io_uring => {
                const backend = try io_uring.IoUringBackend.init_with_config(gpa, config.io_uring);
                return wrap_io_uring(gpa, config, backend);
            },
            .epoll => {
                const backend = try epoll.EpollBackend.init_with_config(gpa, config.epoll);
                return .{ .impl = .{ .epoll = backend } };
            },
            else => return error.NotSupported,
        }
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: BackendConfig) errors.Error!Backend {
        if (config.preference == .force_epoll) return init_selected(gpa, config, .epoll);
        try config.epoll.validate();
        if (config.probe_override) |override| {
            const selected = try contract.decide_linux_backend(
                config.preference,
                override.status,
                override.capabilities,
            );
            return init_selected(gpa, config, selected);
        }
        switch (try io_uring.try_init_with_config(gpa, config.io_uring)) {
            .ready => |backend| return wrap_io_uring(gpa, config, backend),
            .probe => |outcome| {
                const selected = try contract.decide_linux_backend(
                    config.preference,
                    outcome.status,
                    outcome.capabilities,
                );
                return init_selected(gpa, config, selected);
            },
        }
    }

    pub fn deinit(self: *Backend) void {
        if (self.stream_waits.len > 0) {
            if (self.stream_gpa) |gpa| gpa.free(self.stream_waits);
        }
        self.stream_waits = &.{};
        self.stream_gpa = null;
        switch (self.impl) {
            .io_uring => |*backend| backend.deinit(),
            .epoll => |*backend| backend.deinit(),
        }
    }

    pub fn active_kind(self: *const Backend) contract.BackendKind {
        return switch (self.impl) {
            .io_uring => .io_uring,
            .epoll => .epoll,
        };
    }

    /// Poll observers use persistent registration on epoll and one-shot rearm on io_uring.
    pub fn poll_observer_fd_supported(self: *const Backend) bool {
        return switch (self.impl) {
            .io_uring => false,
            .epoll => true,
        };
    }

    pub fn capabilities(self: *const Backend) contract.RingCapabilities {
        return switch (self.impl) {
            .io_uring => |backend| backend.capabilities(),
            .epoll => .{},
        };
    }

    pub fn as_io_uring(self: *Backend) ?*io_uring.IoUringBackend {
        return switch (self.impl) {
            .io_uring => |*backend| backend,
            .epoll => null,
        };
    }

    pub fn as_epoll(self: *Backend) ?*epoll.EpollBackend {
        return switch (self.impl) {
            .io_uring => null,
            .epoll => |*backend| backend,
        };
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *Backend, timeout_ns: ?u64) errors.Error![]const Event {
        switch (self.impl) {
            .io_uring => |*backend| return backend.poll(timeout_ns),
            .epoll => |*backend| return backend.poll(timeout_ns),
        }
    }

    pub fn wake(self: *Backend) void {
        switch (self.impl) {
            .io_uring => |*backend| backend.wake(),
            .epoll => |*backend| backend.wake(),
        }
    }

    pub fn register_fd(
        self: *Backend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
    ) errors.Error!RegistrationId {
        switch (self.impl) {
            .io_uring => return error.NotSupported,
            .epoll => |*backend| return backend.register_fd(fd, interest, token),
        }
    }

    pub fn update_fd(self: *Backend, id: RegistrationId, interest: contract.Interest) errors.Error!void {
        switch (self.impl) {
            .io_uring => return error.NotSupported,
            .epoll => |*backend| return backend.update_fd(id, interest),
        }
    }

    pub fn unregister_fd(self: *Backend, id: RegistrationId) errors.Error!void {
        switch (self.impl) {
            .io_uring => return error.NotSupported,
            .epoll => |*backend| return backend.unregister_fd(id),
        }
    }

    pub fn cancel(self: *Backend, id: RegistrationId) errors.Error!void {
        switch (self.impl) {
            .io_uring => return error.NotSupported,
            .epoll => |*backend| return backend.cancel(id),
        }
    }

    pub fn close_fd_after_unregister(self: *Backend, id: RegistrationId, fd: posix.Fd) errors.Error!void {
        switch (self.impl) {
            .io_uring => return error.NotSupported,
            .epoll => |*backend| return backend.close_fd_after_unregister(id, fd),
        }
    }

    pub fn active_count(self: *const Backend) u32 {
        return switch (self.impl) {
            .io_uring => |backend| backend.state.used_user_cq(),
            .epoll => |backend| backend.active_count(),
        };
    }

    pub fn pending_cancel_count(self: *const Backend) u32 {
        return switch (self.impl) {
            .io_uring => |backend| backend.state.in_flight_cancels,
            .epoll => |backend| backend.pending_cancel_count(),
        };
    }

    pub fn watch_fd(self: *Backend, fd: Fd, interest: Interest, token: u64) errors.Error!void {
        switch (self.impl) {
            .io_uring => |*backend| _ = try backend.submit_poll_add(fd, interest, token),
            .epoll => |*backend| _ = try backend.register_fd(fd, interest, token),
        }
    }

    pub fn submit_read(
        self: *Backend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        switch (self.impl) {
            .io_uring => |*backend| _ = try backend.submit_read(fd, buf, offset, token),
            .epoll => return error.NotSupported,
        }
    }

    pub fn submit_write(
        self: *Backend,
        fd: Fd,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) errors.Error!void {
        switch (self.impl) {
            .io_uring => |*backend| _ = try backend.submit_write(fd, buf, offset, token),
            .epoll => return error.NotSupported,
        }
    }

    pub fn cancel_token(self: *Backend, token: u64) errors.Error!void {
        switch (self.impl) {
            .epoll => |*backend| {
                for (backend.slots, 0..) |slot, index| {
                    if (slot.fd < 0 or slot.token != token) continue;
                    const id: epoll.RegistrationId = .{
                        .index = @intCast(index),
                        .generation = slot.generation,
                    };
                    try backend.cancel(id);
                    return;
                }
            },
            .io_uring => |*backend| {
                for (backend.state.oneshots, 0..) |slot, index| {
                    if (slot.get_state() == .unused or slot.token != token) continue;
                    if (slot.get_state() == .cancel_requested) return;
                    const id: io_uring_state.OpId = .{
                        .index = @intCast(index),
                        .generation = slot.generation,
                    };
                    try backend.cancel_oneshot(id);
                    return;
                }
            },
        }
    }

    pub fn finish_token(self: *Backend, token: u64) errors.Error!void {
        switch (self.impl) {
            .io_uring => {},
            .epoll => |*backend| return backend.finish_token_strict(token),
        }
    }

    pub fn event_result(self: *const Backend, event: Event) errors.Result {
        _ = self;
        const canceled_code: u32 = @intCast(@backingInt(std.posix.E.CANCELED));
        if (event.get_flags().canceled) {
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = canceled_code },
            } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }

        const magnitude: u32 = @intCast(-@as(i64, event.result_code));
        if (magnitude == canceled_code) {
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = magnitude },
            } };
        }

        const errno = std.enums.fromInt(std.posix.E, magnitude) orelse return .{
            .failure = .{
                .kind = error.Os,
                .os = .{ .domain = .posix, .value = magnitude },
            },
        };
        return .{ .failure = posix.failure_from_errno(errno) };
    }

    pub fn stream_supports_direct(self: *const Backend) bool {
        return switch (self.impl) {
            .io_uring => |backend| blk: {
                const caps = backend.capabilities();
                break :blk caps.accept and caps.connect and caps.send_recv;
            },
            .epoll => false,
        };
    }

    pub fn stream_supports_kind(self: *const Backend, op: contract.StreamOp) bool {
        return switch (self.impl) {
            .io_uring => |backend| switch (op) {
                .accept => backend.capabilities().accept,
                .connect => backend.capabilities().connect,
                .send, .recv => backend.capabilities().send_recv,
                .sendmsg => backend.capabilities().sendmsg,
                .recvmsg => backend.capabilities().recvmsg,
            },
            .epoll => false,
        };
    }

    fn find_stream_wait(self: *Backend, token: u64) ?*StreamWait {
        for (self.stream_waits) |*wait| {
            if (wait.token == token) return wait;
        }
        return null;
    }

    fn find_free_stream_wait(self: *Backend) ?*StreamWait {
        for (self.stream_waits) |*wait| {
            if (wait.token == 0) return wait;
        }
        return null;
    }

    fn find_poll_slot(backend: *io_uring.IoUringBackend, token: u64) ?io_uring_state.OpId {
        for (backend.state.oneshots, 0..) |slot, index| {
            if (slot.get_state() == .unused or slot.token != token) continue;
            if (slot.op_kind != @backingInt(io_uring_state.OpKind.poll_add)) continue;
            if (slot.get_state() == .cancel_requested or slot.get_flags().discard_completion) continue;
            return .{ .index = @intCast(index), .generation = slot.generation };
        }
        return null;
    }

    fn discard_poll(backend: *io_uring.IoUringBackend, token: u64) errors.Error!void {
        const id = find_poll_slot(backend, token) orelse return;
        const slot = &backend.state.oneshots[@intCast(id.index)];
        var flags = slot.get_flags();
        flags.discard_completion = true;
        slot.set_flags(flags);
        backend.cancel_oneshot(id) catch |err| {
            flags.discard_completion = false;
            slot.set_flags(flags);
            return err;
        };
    }

    pub fn stream_submit_accept(
        self: *Backend,
        sock: *socket_mod.Socket,
        state: *socket_mod.AcceptState,
        token: u64,
    ) errors.Error!void {
        _ = state;
        if (!sock.is_valid()) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().accept) return error.NotSupported;
                const flags: u32 = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
                _ = try backend.submit_accept(sock.fd, null, null, flags, token);
            },
            .epoll => return error.NotSupported,
        }
    }

    pub fn stream_submit_connect(
        self: *Backend,
        sock: *socket_mod.Socket,
        address: *const anyopaque,
        address_len: u32,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid() or address_len == 0) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().connect) return error.NotSupported;
                const server: *const std.posix.sockaddr = @ptrCast(@alignCast(address));
                const len: std.posix.socklen_t = @intCast(address_len);
                _ = try backend.submit_connect(sock.fd, server, len, token);
            },
            .epoll => return error.NotSupported,
        }
    }

    pub fn stream_submit_send(
        self: *Backend,
        sock: *socket_mod.Socket,
        buf: []const u8,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid()) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().send_recv) return error.NotSupported;
                _ = try backend.submit_send(sock.fd, buf, 0, token);
            },
            .epoll => return error.NotSupported,
        }
    }

    pub fn stream_submit_recv(
        self: *Backend,
        sock: *socket_mod.Socket,
        buf: []u8,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid()) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().send_recv) return error.NotSupported;
                _ = try backend.submit_recv(sock.fd, buf, 0, token);
            },
            .epoll => return error.NotSupported,
        }
    }

    pub fn stream_submit_sendmsg(
        self: *Backend,
        sock: *socket_mod.Socket,
        state: *socket_mod.DatagramSendState,
        buf: []const u8,
        token: u64,
    ) errors.Error!void {
        _ = buf;
        if (!sock.is_valid()) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().sendmsg) return error.NotSupported;
                _ = try io_uring_datagram.submit_sendmsg(
                    backend,
                    sock.fd,
                    &state.msg_const,
                    socket_mod.datagram_send_flags(),
                    token,
                );
            },
            .epoll => return error.NotSupported,
        }
    }

    pub fn stream_submit_recvmsg(
        self: *Backend,
        sock: *socket_mod.Socket,
        state: *socket_mod.DatagramRecvState,
        buf: []const u8,
        token: u64,
    ) errors.Error!contract.DatagramSubmitOutcome {
        _ = buf;
        if (!sock.is_valid()) return error.InvalidArgument;
        switch (self.impl) {
            .io_uring => |*backend| {
                if (!backend.capabilities().recvmsg) return error.NotSupported;
                _ = try io_uring_datagram.submit_recvmsg(
                    backend,
                    sock.fd,
                    &state.msg,
                    socket_mod.datagram_recv_flags(),
                    token,
                );
                return .pending;
            },
            .epoll => return error.NotSupported,
        }
    }

    fn stream_watch_fd(
        self: *Backend,
        fd: posix.Fd,
        interest: Interest,
        token: u64,
    ) errors.Error!void {
        switch (self.impl) {
            .epoll => return self.watch_fd(fd, interest, token),
            .io_uring => |*backend| {
                if (self.find_stream_wait(token) != null) return error.AlreadyExists;
                const wait = self.find_free_stream_wait() orelse return error.QueueFull;
                _ = try backend.submit_poll_add(fd, interest, token);
                wait.* = .{ .token = token, .fd = fd };
            },
        }
    }

    pub fn stream_watch(
        self: *Backend,
        sock: *socket_mod.Socket,
        interest: Interest,
        token: u64,
    ) errors.Error!void {
        if (!sock.is_valid()) return error.InvalidArgument;
        return self.stream_watch_fd(sock.fd, interest, token);
    }

    pub fn stream_watch_pipe(
        self: *Backend,
        pipe: *pipe_mod.Handle,
        interest: Interest,
        token: u64,
    ) errors.Error!void {
        if (!pipe.is_valid()) return error.InvalidArgument;
        return self.stream_watch_fd(pipe.posix_fd(), interest, token);
    }

    const PipeHooks = pipe_mod.UnsupportedPipeHooks(Backend);
    pub const stream_pipe_supports_direct = PipeHooks.supports_direct;
    pub const stream_submit_pipe_read = PipeHooks.read;
    pub const stream_submit_pipe_write = PipeHooks.write;

    pub fn stream_rearm(
        self: *Backend,
        token: u64,
        interest: Interest,
    ) errors.Error!void {
        return switch (self.impl) {
            .epoll => |*backend| backend.rearm_token(token, interest),
            .io_uring => |*backend| {
                const wait = self.find_stream_wait(token) orelse return error.InvalidArgument;
                try discard_poll(backend, token);
                _ = try backend.submit_poll_add(wait.fd, interest, token);
            },
        };
    }

    pub fn stream_cancel(self: *Backend, token: u64) errors.Error!void {
        return self.cancel_token(token);
    }

    pub fn stream_finish(self: *Backend, token: u64) errors.Error!void {
        switch (self.impl) {
            .epoll => return self.finish_token(token),
            .io_uring => |*backend| {
                if ((token & contract.TokenNamespace.wait_flag) == 0) return;
                const wait = self.find_stream_wait(token) orelse return error.InvalidArgument;
                try discard_poll(backend, token);
                wait.* = .{};
            },
        }
    }

    pub fn poll_event_limit(self: *const Backend) u32 {
        return switch (self.impl) {
            .io_uring => |backend| backend.config.cq_batch_max,
            .epoll => |backend| backend.config.event_batch_max,
        };
    }
};

comptime {
    contract.validate_full_backend(Backend);
}
