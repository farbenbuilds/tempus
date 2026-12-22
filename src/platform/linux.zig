//! Compile-time Linux backend selection over the tagged implementation union.
//!
//! The selector picks io_uring or epoll once at loop init from a single setup
//! and opcode probe. Automatic fallback is limited to unavailable, blocked, or
//! missing-baseline rings; resource and unexpected failures propagate.

const std = @import("std");
const errors = @import("../error.zig");
const contract = @import("contract.zig");
const epoll = @import("epoll.zig");
const io_uring = @import("io_uring.zig");
const posix = @import("posix.zig");

pub const RegistrationId = epoll.RegistrationId;

/// Test-only deterministic probe seam for selection and fallback tests.
pub const ProbeOverride = struct {
    status: contract.RingSetupStatus,
    capabilities: contract.RingCapabilities = .{},
};

/// Per-loop Linux configuration with explicit backend preference.
pub const Config = struct {
    preference: contract.LinuxBackendPreference = .auto,
    io_uring: io_uring.Config = .{},
    epoll: epoll.Config = .{},
    probe_override: ?ProbeOverride = null,
};

/// Tagged backend union; the arm is selected once at init with no live switch.
pub const Impl = union(enum) {
    io_uring: io_uring.IoUringBackend,
    epoll: epoll.EpollBackend,
};

/// Linux backend selector and dispatcher satisfying the loop backend contract.
pub const Backend = struct {
    pub const Event = contract.ReadyEvent;

    impl: Impl,

    pub fn init(gpa: std.mem.Allocator) errors.Error!Backend {
        return init_with_config(gpa, .{});
    }

    fn init_selected(
        gpa: std.mem.Allocator,
        config: Config,
        kind: contract.BackendKind,
    ) errors.Error!Backend {
        switch (kind) {
            .io_uring => {
                const backend = try io_uring.IoUringBackend.init_with_config(gpa, config.io_uring);
                return .{ .impl = .{ .io_uring = backend } };
            },
            .epoll => {
                const backend = try epoll.EpollBackend.init_with_config(gpa, config.epoll);
                return .{ .impl = .{ .epoll = backend } };
            },
            else => return error.NotSupported,
        }
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: Config) errors.Error!Backend {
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
            .ready => |backend| return .{ .impl = .{ .io_uring = backend } },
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
};

comptime {
    contract.validate_backend(Backend);
}
