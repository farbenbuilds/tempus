//! Cross-platform stream descriptor wrapper for pipes, Unix sockets, terminals,
//! and Windows named pipes.
//!
//! POSIX descriptors are nonblocking and CLOEXEC; sockets suppress SIGPIPE with
//! MSG_NOSIGNAL or SO_NOSIGPIPE where available, while pipe writes block SIGPIPE
//! only on the calling thread around the syscall on Linux and other targets
//! without a per-descriptor option, and use per-descriptor F_SETNOSIGPIPE where
//! available. No process-wide signal action is changed.
//! Windows handles must be overlapped; synchronous handles are rejected before
//! adoption. Handles are closed once; all descriptors and handles are invalid
//! after close.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const posix = @import("posix.zig");
const posix_net = @import("posix/net.zig");

pub const is_windows: bool = builtin.target.os.tag == .windows;
const windows_sys = if (is_windows) @import("windows/sys.zig") else struct {};
const windows_pipe = if (is_windows) @import("windows/pipe.zig") else struct {};

pub const Kind = enum(u8) {
    unix_socket = 0,
    anonymous_read = 1,
    anonymous_write = 2,
    named_pipe = 3,
    terminal = 4,
    console = 5,

    pub fn readable(self: Kind) bool {
        return self != .anonymous_write;
    }

    pub fn writable(self: Kind) bool {
        return self != .anonymous_read;
    }

    pub fn supports_shutdown(self: Kind) bool {
        return self == .unix_socket;
    }

    pub fn supports_async_stream(self: Kind) bool {
        return self != .console;
    }
};

pub const IoOutcome = posix_net.IoResult;

fn sys_rc(raw: if (builtin.link_libc) isize else usize) isize {
    if (builtin.link_libc) return raw;
    return @bitCast(raw);
}

fn is_again(errno: std.posix.E) bool {
    if (errno == .AGAIN) return true;
    if (comptime @hasField(std.posix.E, "WOULDBLOCK")) return errno == std.posix.E.WOULDBLOCK;
    return false;
}

fn read_result(fd: posix.Fd, buf: []u8) errors.Error!IoOutcome {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (buf.len == 0) return .{ .progress = 0 };
    const rc = sys_rc(std.posix.system.read(fd.value, buf.ptr, buf.len));
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) {
        std.debug.assert(rc >= 0);
        if (rc == 0) return .end_of_stream;
        return .{ .progress = @intCast(rc) };
    }
    if (is_again(errno)) return .would_block;
    return .{ .failure = posix.failure_from_errno(errno) };
}

const is_linux = builtin.target.os.tag == .linux;
const has_fd_nosigpipe = blk: {
    if (is_windows or is_linux) break :blk false;
    break :blk @hasDecl(std.c.F, "SETNOSIGPIPE");
};
const thread_sigpipe_supported = blk: {
    if (is_windows or is_linux or has_fd_nosigpipe) break :blk false;
    break :blk switch (builtin.target.os.tag) {
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        .freebsd,
        .netbsd,
        .openbsd,
        .dragonfly,
        .illumos,
        => true,
        else => false,
    };
};
const max_signal_retries: usize = 16;

const LinuxSigpipe = if (is_linux) struct {
    const linux = std.os.linux;

    fn timedwait_number() linux.SYS {
        const uses_kernel_timespec = builtin.cpu.arch == .hexagon or
            builtin.cpu.arch == .riscv32 or switch (builtin.abi) {
            .gnux32, .muslx32, .x32 => true,
            else => false,
        };
        if (comptime @hasField(linux.SYS, "rt_sigtimedwait")) {
            if (comptime uses_kernel_timespec and @hasField(linux.SYS, "rt_sigtimedwait_time64")) {
                return .rt_sigtimedwait_time64;
            }
            return .rt_sigtimedwait;
        }
        return .rt_sigtimedwait_time64;
    }

    fn pipe_mask() linux.sigset_t {
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .PIPE);
        return mask;
    }

    fn set_mask(how: u32, set: *const linux.sigset_t, old: ?*linux.sigset_t) errors.Error!void {
        const rc = linux.sigprocmask(how, set, old);
        const errno = linux.errno(rc);
        if (errno != .SUCCESS) return posix.map_errno(errno);
    }

    fn restore_mask(previous: *const linux.sigset_t) errors.Error!void {
        return set_mask(linux.SIG.SETMASK, previous, null);
    }

    fn pending_pipe() errors.Error!bool {
        var pending: linux.sigset_t = undefined;
        const rc = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
        const errno = linux.errno(rc);
        if (errno != .SUCCESS) return posix.map_errno(errno);
        return linux.sigismember(&pending, .PIPE);
    }

    fn consume_pending(mask: *const linux.sigset_t) errors.Error!void {
        var info: linux.siginfo_t = undefined;
        var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
        const number = timedwait_number();
        var attempts: usize = 0;
        while (attempts < max_signal_retries) : (attempts += 1) {
            const rc = linux.syscall4(
                number,
                @intFromPtr(mask),
                @intFromPtr(&info),
                @intFromPtr(&timeout),
                linux.NSIG / 8,
            );
            const errno = linux.errno(rc);
            if (errno == .SUCCESS or is_again(errno)) return;
            if (errno == .INTR) continue;
            return posix.map_errno(errno);
        }
        return error.Interrupted;
    }

    fn write(fd: posix.Fd, buf: []const u8) errors.Error!IoOutcome {
        const mask = pipe_mask();
        var previous: linux.sigset_t = undefined;
        try set_mask(linux.SIG.BLOCK, &mask, &previous);
        const pending_before = pending_pipe() catch |err| {
            // Mask restoration failure wins so the caller is not left masked.
            restore_mask(&previous) catch |restore_err| return restore_err;
            return err;
        };

        const rc = sys_rc(std.posix.system.write(fd.value, buf.ptr, buf.len));
        const errno = std.posix.errno(rc);
        var consume_error: ?errors.Error = null;
        if (errno == .PIPE and !pending_before) {
            consume_pending(&mask) catch |err| {
                consume_error = err;
            };
        }
        try restore_mask(&previous);
        if (consume_error) |err| return err;
        if (errno == .SUCCESS) {
            std.debug.assert(rc >= 0);
            return .{ .progress = @intCast(rc) };
        }
        if (is_again(errno)) return .would_block;
        return .{ .failure = posix.failure_from_errno(errno) };
    }
} else struct {};

const PosixThreadSigpipe = if (thread_sigpipe_supported) struct {
    extern "c" fn sigpending(set: *std.c.sigset_t) c_int;

    fn error_number(code: c_int) errors.Error {
        if (code < 0) return error.Os;
        const raw: u32 = @intCast(code);
        const errno = std.enums.fromInt(std.posix.E, raw) orelse return error.Os;
        return posix.map_errno(errno);
    }

    fn check_sigset_call(rc: c_int) errors.Error!void {
        if (rc == 0) return;
        return posix.map_errno(std.posix.errno(rc));
    }

    fn pipe_mask() errors.Error!std.c.sigset_t {
        var mask: std.c.sigset_t = undefined;
        try check_sigset_call(std.c.sigemptyset(&mask));
        try check_sigset_call(std.c.sigaddset(&mask, std.c.SIG.PIPE));
        return mask;
    }

    fn pending_set() errors.Error!std.c.sigset_t {
        var pending: std.c.sigset_t = undefined;
        try check_sigset_call(sigpending(&pending));
        return pending;
    }

    fn pending_pipe(pending: *const std.c.sigset_t) errors.Error!bool {
        const member = std.c.sigismember(pending, std.c.SIG.PIPE);
        if (member < 0) return posix.map_errno(std.posix.errno(member));
        return member == 1;
    }

    fn restore_mask(previous: *const std.c.sigset_t) errors.Error!void {
        var current: std.c.sigset_t = undefined;
        const rc = std.c.pthread_sigmask(@intCast(std.c.SIG.SETMASK), previous, &current);
        if (rc != 0) return error_number(rc);
    }

    fn consume_pending(mask: std.c.sigset_t) errors.Error!void {
        const pending = try pending_set();
        if (!try pending_pipe(&pending)) return;
        var wait_mask = mask;
        var attempts: usize = 0;
        while (attempts < max_signal_retries) : (attempts += 1) {
            var received: c_int = 0;
            const rc = std.c.sigwait(&wait_mask, &received);
            if (rc == 0) {
                std.debug.assert(received == @as(c_int, @intCast(@backingInt(std.c.SIG.PIPE))));
                return;
            }
            const wait_error = error_number(rc);
            if (wait_error == error.Interrupted) continue;
            return wait_error;
        }
        return error.Interrupted;
    }

    fn write(fd: posix.Fd, buf: []const u8) errors.Error!IoOutcome {
        const mask = try pipe_mask();
        var previous: std.c.sigset_t = undefined;
        const block_rc = std.c.pthread_sigmask(@intCast(std.c.SIG.BLOCK), &mask, &previous);
        if (block_rc != 0) return error_number(block_rc);
        const pending_before = blk: {
            const pending = pending_set() catch |err| {
                // Mask restoration failure wins so the caller is not left masked.
                restore_mask(&previous) catch |restore_err| return restore_err;
                return err;
            };
            break :blk pending_pipe(&pending) catch |err| {
                // Mask restoration failure wins so the caller is not left masked.
                restore_mask(&previous) catch |restore_err| return restore_err;
                return err;
            };
        };

        const rc = sys_rc(std.posix.system.write(fd.value, buf.ptr, buf.len));
        const errno = std.posix.errno(rc);
        var consume_error: ?errors.Error = null;
        if (errno == .PIPE and !pending_before) {
            consume_pending(mask) catch |err| {
                consume_error = err;
            };
        }
        try restore_mask(&previous);
        if (consume_error) |err| return err;
        if (errno == .SUCCESS) {
            std.debug.assert(rc >= 0);
            return .{ .progress = @intCast(rc) };
        }
        if (is_again(errno)) return .would_block;
        return .{ .failure = posix.failure_from_errno(errno) };
    }
} else struct {};

fn write_result(fd: posix.Fd, buf: []const u8) errors.Error!IoOutcome {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (buf.len == 0) return .{ .progress = 0 };
    if (comptime is_linux) {
        return LinuxSigpipe.write(fd, buf);
    } else if (comptime has_fd_nosigpipe) {
        const rc = sys_rc(std.posix.system.write(fd.value, buf.ptr, buf.len));
        const errno = std.posix.errno(rc);
        if (errno == .SUCCESS) {
            std.debug.assert(rc >= 0);
            return .{ .progress = @intCast(rc) };
        }
        if (is_again(errno)) return .would_block;
        return .{ .failure = posix.failure_from_errno(errno) };
    } else if (comptime thread_sigpipe_supported) {
        return PosixThreadSigpipe.write(fd, buf);
    } else {
        return error.NotSupported;
    }
}

fn set_fd_nosigpipe_failure(fd: posix.Fd) errors.Error!?errors.Failure {
    if (comptime is_linux) return null;
    if (comptime has_fd_nosigpipe) {
        const rc = std.c.fcntl(fd.value, @intCast(std.c.F.SETNOSIGPIPE), @as(c_int, 1));
        if (rc != -1) return null;
        return posix.failure_from_errno(std.posix.errno(rc));
    }
    if (comptime thread_sigpipe_supported) return null;
    return error.NotSupported;
}

pub const PosixHandle = struct {
    fd: posix.Fd = .invalid,
    kind: Kind = .unix_socket,

    pub const invalid: PosixHandle = .{};

    pub fn is_valid(self: PosixHandle) bool {
        return self.fd.is_valid();
    }

    pub fn raw(self: PosixHandle) usize {
        if (!self.fd.is_valid()) return 0;
        return @intCast(self.fd.value);
    }

    pub fn posix_fd(self: PosixHandle) posix.Fd {
        return self.fd;
    }

    pub fn configure(self: PosixHandle) errors.Error!void {
        if (!self.fd.is_valid()) return error.InvalidArgument;
        switch (self.kind) {
            .unix_socket => {
                if (try posix.configure_socket_failure(self.fd)) |failure| return failure.kind;
            },
            .anonymous_read => {
                try posix.Runtime.set_nonblocking(self.fd);
                try posix.Runtime.set_cloexec(self.fd);
            },
            .anonymous_write, .terminal => {
                try posix.Runtime.set_nonblocking(self.fd);
                try posix.Runtime.set_cloexec(self.fd);
                if (try set_fd_nosigpipe_failure(self.fd)) |failure| return failure.kind;
            },
            .named_pipe, .console => return error.NotSupported,
        }
    }

    pub fn close(self: *PosixHandle) void {
        const fd = self.fd;
        self.fd = .invalid;
        if (!fd.is_valid()) return;
        // Best-effort close: the wrapper is invalidated even if the kernel
        // reports an error; callers still own nothing after close.
        posix.Runtime.close_fd(fd) catch {};
    }

    pub fn from_fd(fd: posix.Fd, kind: Kind) errors.Error!PosixHandle {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (kind == .named_pipe or kind == .console) return error.NotSupported;
        const handle: PosixHandle = .{ .fd = fd, .kind = kind };
        try handle.configure();
        return handle;
    }

    pub fn from_raw(raw_value: usize, kind: Kind) errors.Error!PosixHandle {
        if (raw_value > @as(usize, std.math.maxInt(i32))) return error.InvalidArgument;
        return from_fd(.{ .value = @intCast(raw_value) }, kind);
    }

    pub fn read_now(self: PosixHandle, buf: []u8) errors.Error!IoOutcome {
        if (!self.fd.is_valid()) return error.InvalidArgument;
        if (!self.kind.readable()) return error.InvalidArgument;
        return switch (self.kind) {
            .unix_socket => posix_net.recv_result(self.fd, buf),
            else => read_result(self.fd, buf),
        };
    }

    pub fn write_now(self: PosixHandle, buf: []const u8) errors.Error!IoOutcome {
        if (!self.fd.is_valid()) return error.InvalidArgument;
        if (!self.kind.writable()) return error.InvalidArgument;
        return switch (self.kind) {
            .unix_socket => posix_net.send_result(self.fd, buf),
            else => write_result(self.fd, buf),
        };
    }

    pub fn shutdown_write(self: PosixHandle) errors.Error!?errors.Failure {
        if (!self.kind.supports_shutdown()) return error.NotSupported;
        if (!self.fd.is_valid()) return error.InvalidArgument;
        return posix_net.shutdown_result(self.fd, .write);
    }
};

pub const WindowsHandle = struct {
    bound: if (is_windows) windows_sys.BoundHandle else void =
        if (is_windows) .{ .handle = .invalid } else {},
    kind: Kind = .named_pipe,

    pub const invalid: WindowsHandle = .{};

    pub fn is_valid(self: WindowsHandle) bool {
        if (comptime !is_windows) return false;
        return self.bound.is_valid();
    }

    pub fn raw(self: WindowsHandle) usize {
        if (comptime !is_windows) return 0;
        return @intFromPtr(self.bound.raw());
    }

    pub fn configure(self: WindowsHandle) errors.Error!void {
        if (comptime !is_windows) return error.NotSupported;
        if (!self.bound.is_valid()) return error.InvalidArgument;
        switch (self.kind) {
            .named_pipe => try windows_pipe.validate_overlapped_named_pipe(self.bound.handle),
            .console => try windows_pipe.validate_console(self.bound.handle),
            else => return error.NotSupported,
        }
    }

    pub fn close(self: *WindowsHandle) void {
        if (comptime !is_windows) {
            self.* = .invalid;
            return;
        }
        // Best-effort close: the bound wrapper is invalidated even if
        // CloseHandle reports a failure.
        if (self.bound.is_valid()) self.bound.close() catch {};
        self.bound = .{ .handle = .invalid };
    }

    pub fn from_raw(raw_value: usize, kind: Kind) errors.Error!WindowsHandle {
        if (comptime !is_windows) return error.NotSupported;
        if (raw_value == 0) return error.InvalidArgument;
        const raw_handle: windows_sys.windows.HANDLE = @ptrFromInt(raw_value);
        if (raw_handle == windows_sys.windows.INVALID_HANDLE_VALUE) return error.InvalidArgument;
        const handle: WindowsHandle = .{
            .bound = windows_sys.BoundHandle.init(windows_sys.Handle.from_raw(raw_handle)),
            .kind = kind,
        };
        try handle.configure();
        return handle;
    }

    pub fn read_now(_: WindowsHandle, _: []u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn write_now(_: WindowsHandle, _: []const u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn shutdown_write(_: WindowsHandle) errors.Error!?errors.Failure {
        return error.NotSupported;
    }
};

pub const Handle = if (is_windows) WindowsHandle else PosixHandle;

pub const PipeEnds = struct {
    read: Handle,
    write: Handle,

    pub fn close(self: *PipeEnds) void {
        self.read.close();
        self.write.close();
    }
};

pub const UnixPair = struct {
    client: Handle,
    peer: Handle,

    pub fn close(self: *UnixPair) void {
        self.client.close();
        self.peer.close();
    }
};

fn create_pipe_posix() errors.Error!PipeEnds {
    const fds = try posix.Runtime.pipe_nonblocking();
    errdefer {
        // Best-effort cleanup of both newly created descriptors on setup failure.
        posix.Runtime.close_fd(fds[0]) catch {};
        posix.Runtime.close_fd(fds[1]) catch {};
    }
    const read_handle = try PosixHandle.from_fd(fds[0], .anonymous_read);
    const write_handle = try PosixHandle.from_fd(fds[1], .anonymous_write);
    return .{ .read = read_handle, .write = write_handle };
}

pub fn create_pipe() errors.Error!PipeEnds {
    if (comptime is_windows) {
        return error.NotSupported;
    } else {
        return create_pipe_posix();
    }
}

fn create_unix_pair_posix() errors.Error!UnixPair {
    if (comptime @TypeOf(std.posix.system.socketpair) == void) return error.NotSupported;
    var raw: [2]std.posix.fd_t = undefined;
    const rc = sys_rc(std.posix.system.socketpair(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM,
        0,
        &raw,
    ));
    const errno = std.posix.errno(rc);
    if (errno != .SUCCESS) return posix.map_errno(errno);
    std.debug.assert(rc >= 0);
    const first_fd: posix.Fd = .{ .value = @intCast(raw[0]) };
    const second_fd: posix.Fd = .{ .value = @intCast(raw[1]) };
    errdefer {
        // Best-effort cleanup of both socketpair descriptors on setup failure.
        posix.Runtime.close_fd(first_fd) catch {};
        posix.Runtime.close_fd(second_fd) catch {};
    }
    const first = try PosixHandle.from_fd(first_fd, .unix_socket);
    const second = try PosixHandle.from_fd(second_fd, .unix_socket);
    return .{ .client = first, .peer = second };
}

pub fn create_unix_pair() errors.Error!UnixPair {
    if (comptime is_windows) {
        return error.NotSupported;
    } else {
        return create_unix_pair_posix();
    }
}

/// Readiness-only direct pipe hook; the backend pointer is type-erased because
/// the Linux backend imports this module. Direct pipe submission is unsupported.
pub fn pipe_direct_unsupported(_: *const anyopaque) bool {
    return false;
}

pub fn pipe_read_unsupported(
    _: *const anyopaque,
    _: *Handle,
    _: []u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn pipe_write_unsupported(
    _: *const anyopaque,
    _: *Handle,
    _: []const u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

/// Backend-shaped wrappers around the readiness-only stubs.
///
/// The backend type is supplied by the caller so this module does not import
/// the Linux backend; direct pipe submission is always rejected.
pub fn UnsupportedPipeHooks(comptime Backend: type) type {
    return struct {
        pub fn supports_direct(backend: *const Backend) bool {
            return pipe_direct_unsupported(backend);
        }

        pub fn read(
            backend: *Backend,
            handle: *Handle,
            buf: []u8,
            token: u64,
        ) errors.Error!void {
            return pipe_read_unsupported(backend, handle, buf, token);
        }

        pub fn write(
            backend: *Backend,
            handle: *Handle,
            buf: []const u8,
            token: u64,
        ) errors.Error!void {
            return pipe_write_unsupported(backend, handle, buf, token);
        }
    };
}
