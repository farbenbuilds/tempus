//! Compile-time Linux backend selection over the tagged implementation union.
//!
//! The selector picks io_uring or epoll once at loop init. Until the io_uring
//! backend lands, the ring probe reports unavailable so auto and forced epoll
//! select epoll and forced io_uring fails with NotSupported.

const std = @import("std");
const errors = @import("../error.zig");
const contract = @import("contract.zig");
const epoll = @import("epoll.zig");
const posix = @import("posix.zig");

pub const RegistrationId = epoll.RegistrationId;

/// Per-loop Linux configuration with explicit backend preference.
pub const Config = struct {
    preference: contract.LinuxBackendPreference = .auto,
    epoll: epoll.Config = .{},
};

/// Tagged backend union; adding io_uring is another comptime-known arm.
pub const Impl = union(enum) {
    epoll: epoll.EpollBackend,
};

/// Linux backend selector and dispatcher satisfying the loop backend contract.
pub const Backend = struct {
    pub const Event = contract.ReadyEvent;

    impl: Impl,

    pub fn init(gpa: std.mem.Allocator) errors.Error!Backend {
        return init_with_config(gpa, .{});
    }

    pub fn init_with_config(gpa: std.mem.Allocator, config: Config) errors.Error!Backend {
        const selected = try contract.decide_linux_backend(config.preference, .unavailable, .{});
        switch (selected) {
            .epoll => {
                const backend = try epoll.EpollBackend.init_with_config(gpa, config.epoll);
                return .{ .impl = .{ .epoll = backend } };
            },
            else => return error.NotSupported,
        }
    }

    pub fn deinit(self: *Backend) void {
        switch (self.impl) {
            .epoll => |*backend| backend.deinit(),
        }
    }

    pub fn active_kind(self: *const Backend) contract.BackendKind {
        return switch (self.impl) {
            .epoll => .epoll,
        };
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *Backend, timeout_ns: ?u64) errors.Error![]const Event {
        switch (self.impl) {
            .epoll => |*backend| return backend.poll(timeout_ns),
        }
    }

    pub fn wake(self: *Backend) void {
        switch (self.impl) {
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
            .epoll => |*backend| return backend.register_fd(fd, interest, token),
        }
    }

    pub fn update_fd(self: *Backend, id: RegistrationId, interest: contract.Interest) errors.Error!void {
        switch (self.impl) {
            .epoll => |*backend| return backend.update_fd(id, interest),
        }
    }

    pub fn unregister_fd(self: *Backend, id: RegistrationId) errors.Error!void {
        switch (self.impl) {
            .epoll => |*backend| return backend.unregister_fd(id),
        }
    }

    pub fn cancel(self: *Backend, id: RegistrationId) errors.Error!void {
        switch (self.impl) {
            .epoll => |*backend| return backend.cancel(id),
        }
    }

    pub fn close_fd_after_unregister(self: *Backend, id: RegistrationId, fd: posix.Fd) errors.Error!void {
        switch (self.impl) {
            .epoll => |*backend| return backend.close_fd_after_unregister(id, fd),
        }
    }

    pub fn active_count(self: *const Backend) u32 {
        return switch (self.impl) {
            .epoll => |backend| backend.active_count(),
        };
    }

    pub fn pending_cancel_count(self: *const Backend) u32 {
        return switch (self.impl) {
            .epoll => |backend| backend.pending_cancel_count(),
        };
    }
};

comptime {
    contract.validate_backend(Backend);
}
