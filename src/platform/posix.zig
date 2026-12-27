//! Shared POSIX helpers and runtime wrappers.
//!
//! Pure helpers compile and run on every target. Runtime wrappers are selected
//! at comptime through `Runtime` and return `NotSupported` off POSIX.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");

pub const is_posix: bool = switch (builtin.target.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos, .haiku => true,
    else => false,
};

/// Owned POSIX file descriptor value; negative values are invalid.
pub const Fd = struct {
    value: i32 = invalid_value,

    pub const invalid_value: i32 = -1;

    pub const invalid: Fd = .{};

    pub fn is_valid(self: Fd) bool {
        return self.value >= 0;
    }

    pub fn raw(self: Fd) i32 {
        return self.value;
    }
};

fn is_again(errno: std.posix.E) bool {
    if (errno == .AGAIN) return true;
    if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
        return errno == std.posix.E.WOULDBLOCK;
    }
    return false;
}

fn is_not_supported(errno: std.posix.E) bool {
    if (errno == .OPNOTSUPP) return true;
    if (comptime @hasField(std.posix.E, "NOTSUP")) {
        return errno == std.posix.E.NOTSUP;
    }
    return false;
}

/// Maps a POSIX errno value into the public typed error taxonomy.
pub fn map_errno(errno: std.posix.E) errors.Error {
    if (is_again(errno)) return error.WouldBlock;
    if (is_not_supported(errno)) return error.NotSupported;
    return switch (errno) {
        .INTR => error.Interrupted,
        .PIPE => error.BrokenPipe,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionReset,
        .TIMEDOUT => error.Timeout,
        .CANCELED => error.Canceled,
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.NotFound,
        .EXIST => error.AlreadyExists,
        .INVAL => error.InvalidArgument,
        .NOMEM => error.OutOfMemory,
        else => error.Os,
    };
}

/// Maps a raw OS code without panicking on unassigned POSIX errno values.
pub fn map_posix_raw(raw: errors.RawOsCode) errors.Error {
    if (raw.domain != .posix) return error.Os;
    const errno = std.enums.fromInt(std.posix.E, raw.value) orelse return error.Os;
    return map_errno(errno);
}

/// Preserves the raw POSIX errno alongside the mapped typed failure.
pub fn failure_from_errno(errno: std.posix.E) errors.Failure {
    return .{
        .kind = map_errno(errno),
        .os = .{
            .domain = .posix,
            .value = @intCast(@backingInt(errno)),
        },
    };
}

pub const max_path_len: usize = 4096;

/// Rejects empty, overlong, or interior-NUL paths before OS calls.
pub fn validate_path(path: []const u8) errors.Error!void {
    if (path.len == 0) return error.InvalidArgument;
    if (path.len > max_path_len) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
}

/// Converts a nanosecond timeout to poll milliseconds with ceil and saturation.
pub fn timeout_ns_to_poll_ms(timeout_ns: ?u64) i32 {
    const timeout = timeout_ns orelse return -1;
    if (timeout == 0) return 0;
    const quotient = timeout / 1_000_000;
    const remainder = timeout % 1_000_000;
    const rounded = quotient + @intFromBool(remainder != 0);
    const max_ms: u64 = @intCast(std.math.maxInt(i32));
    if (rounded > max_ms) return std.math.maxInt(i32);
    return @intCast(rounded);
}

fn sys_rc(raw: if (builtin.link_libc) isize else usize) isize {
    if (builtin.link_libc) return raw;
    return @bitCast(raw);
}

fn fcntl_call(fd: Fd, cmd: i32, arg: usize) isize {
    if (builtin.link_libc) {
        std.debug.assert(arg <= std.math.maxInt(c_int));
        const arg_c: c_int = @intCast(arg);
        return sys_rc(std.posix.system.fcntl(fd.value, cmd, arg_c));
    }
    return sys_rc(std.posix.system.fcntl(fd.value, cmd, arg));
}

fn check_success(rc: isize) errors.Error!void {
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) return;
    return map_errno(errno);
}

// Linux direct syscalls return encoded -errno values even with libc linked.
fn linux_sys_result(rc: usize) errors.Error!void {
    const errno = std.os.linux.errno(rc);
    if (errno != .SUCCESS) return map_errno(errno);
    std.debug.assert(@as(isize, @bitCast(rc)) >= 0);
}

// Darwin has no MSG_NOSIGNAL; suppress SIGPIPE per socket instead.
pub fn set_nosigpipe_failure(fd: Fd) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (comptime @hasDecl(std.posix.SO, "NOSIGPIPE")) {
        var enable: c_int = 1;
        const opt = std.posix.SO.NOSIGPIPE;
        const len: std.posix.socklen_t = @intCast(@sizeOf(c_int));
        const bytes: [*]const u8 = @ptrCast(&enable);
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.setsockopt(fd.value, std.posix.SOL.SOCKET, opt, @ptrCast(bytes), len))
        else
            sys_rc(std.posix.system.setsockopt(fd.value, std.posix.SOL.SOCKET, opt, bytes, len));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return failure_from_errno(errno);
    }
    return null;
}

pub fn set_socket_bool_failure(fd: Fd, optname: u32, enable: bool) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    var value: c_int = @intFromBool(enable);
    const len: std.posix.socklen_t = @intCast(@sizeOf(c_int));
    const bytes: [*]const u8 = @ptrCast(&value);
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.setsockopt(fd.value, std.posix.SOL.SOCKET, optname, @ptrCast(bytes), len))
    else
        sys_rc(std.posix.system.setsockopt(fd.value, std.posix.SOL.SOCKET, optname, bytes, len));
    const errno = std.posix.errno(rc);
    if (errno != .SUCCESS) return failure_from_errno(errno);
    return null;
}

pub fn set_nonblocking_failure(fd: Fd) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    const flags_rc = fcntl_call(fd, std.posix.F.GETFL, 0);
    const flags_errno = std.posix.errno(flags_rc);
    if (flags_errno != .SUCCESS) return failure_from_errno(flags_errno);
    std.debug.assert(flags_rc >= 0);
    const flags: usize = @intCast(flags_rc);
    const nonblock: usize = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    const rc = fcntl_call(fd, std.posix.F.SETFL, flags | nonblock);
    const errno = std.posix.errno(rc);
    if (errno != .SUCCESS) return failure_from_errno(errno);
    return null;
}

pub fn set_cloexec_failure(fd: Fd) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    const flags_rc = fcntl_call(fd, std.posix.F.GETFD, 0);
    const flags_errno = std.posix.errno(flags_rc);
    if (flags_errno != .SUCCESS) return failure_from_errno(flags_errno);
    std.debug.assert(flags_rc >= 0);
    const flags: usize = @intCast(flags_rc);
    const cloexec: usize = @intCast(std.posix.FD_CLOEXEC);
    const rc = fcntl_call(fd, std.posix.F.SETFD, flags | cloexec);
    const errno = std.posix.errno(rc);
    if (errno != .SUCCESS) return failure_from_errno(errno);
    return null;
}

/// Applies the adopted/created socket invariant in one place; callers close
/// newly created descriptors on the first failure.
pub fn configure_socket_failure(fd: Fd) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (try set_nonblocking_failure(fd)) |failure| return failure;
    if (try set_cloexec_failure(fd)) |failure| return failure;
    if (try set_nosigpipe_failure(fd)) |failure| return failure;
    return null;
}

pub const PosixRuntime = struct {
    pub const ConnectOutcome = enum {
        connected,
        in_progress,
    };

    pub const IoOutcome = union(enum) {
        progress: usize,
        end_of_stream,
        would_block,
    };

    pub const ShutdownHow = enum {
        read,
        write,
        both,
    };

    pub const SocketOpenResult = union(enum) {
        fd: Fd,
        failure: errors.Failure,
    };

    pub const GetsocknameResult = union(enum) {
        address: std.posix.sockaddr.in,
        failure: errors.Failure,
    };

    pub const MonotonicClock = struct {
        pub fn now(self: *const @This()) u64 {
            _ = self;
            var ts: std.posix.timespec = undefined;
            const rc = sys_rc(std.posix.system.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts));
            // CLOCK_MONOTONIC with a valid timespec cannot fail on supported POSIX targets.
            std.debug.assert(std.posix.errno(rc) == .SUCCESS);
            std.debug.assert(ts.sec >= 0);
            std.debug.assert(ts.nsec >= 0);
            std.debug.assert(ts.nsec < 1_000_000_000);
            const sec: u64 = @intCast(ts.sec);
            const nsec: u64 = @intCast(ts.nsec);
            return (sec *| 1_000_000_000) +| nsec;
        }
    };

    pub fn set_nonblocking(fd: Fd) errors.Error!void {
        if (try set_nonblocking_failure(fd)) |failure| return failure.kind;
    }

    pub fn set_cloexec(fd: Fd) errors.Error!void {
        if (try set_cloexec_failure(fd)) |failure| return failure.kind;
    }

    pub fn close_fd(fd: Fd) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        return check_success(sys_rc(std.posix.system.close(fd.value)));
    }

    pub fn dup_cloexec(fd: Fd) errors.Error!Fd {
        if (!fd.is_valid()) return error.InvalidArgument;
        const rc = sys_rc(std.posix.system.dup(fd.value));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return map_errno(errno);
        std.debug.assert(rc >= 0);
        const duplicate: Fd = .{ .value = @intCast(rc) };
        // Best-effort cleanup; the cloexec failure propagates to the caller.
        errdefer close_fd(duplicate) catch {};

        try set_cloexec(duplicate);
        return duplicate;
    }

    pub fn pipe_nonblocking() errors.Error![2]Fd {
        var raw: [2]std.posix.fd_t = undefined;
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.pipe2(&raw, .{ .CLOEXEC = true, .NONBLOCK = true });
            try linux_sys_result(rc);
            std.debug.assert(raw[0] >= 0 and raw[1] >= 0);
            return .{ .{ .value = @intCast(raw[0]) }, .{ .value = @intCast(raw[1]) } };
        }

        const rc = sys_rc(std.posix.system.pipe(&raw));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return map_errno(errno);

        const read_fd: Fd = .{ .value = @intCast(raw[0]) };
        const write_fd: Fd = .{ .value = @intCast(raw[1]) };
        // Partial setup failures close both newly created descriptors.
        errdefer close_fd(read_fd) catch {};
        errdefer close_fd(write_fd) catch {};

        try set_nonblocking(read_fd);
        try set_cloexec(read_fd);
        try set_nonblocking(write_fd);
        try set_cloexec(write_fd);
        return .{ read_fd, write_fd };
    }

    pub fn socket_nonblocking_result(domain: u32, socket_type: u32, protocol: u32) errors.Error!SocketOpenResult {
        if (comptime builtin.target.os.tag == .linux) {
            const flags = socket_type | std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC;
            const rc = std.os.linux.socket(domain, flags, protocol);
            const errno = std.os.linux.errno(rc);
            if (errno != .SUCCESS) return .{ .failure = failure_from_errno(errno) };
            std.debug.assert(@as(isize, @bitCast(rc)) >= 0);
            return .{ .fd = .{ .value = @intCast(rc) } };
        }

        const rc = sys_rc(std.posix.system.socket(domain, socket_type, protocol));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return .{ .failure = failure_from_errno(errno) };
        std.debug.assert(rc >= 0);
        const fd: Fd = .{ .value = @intCast(rc) };
        if (try configure_socket_failure(fd)) |failure| {
            // Capture the raw failure before closing the unconfigured descriptor.
            close_fd(fd) catch {};
            return .{ .failure = failure };
        }
        return .{ .fd = fd };
    }

    pub fn socket_nonblocking(domain: u32, socket_type: u32, protocol: u32) errors.Error!Fd {
        return switch (try socket_nonblocking_result(domain, socket_type, protocol)) {
            .fd => |fd| fd,
            .failure => |failure| failure.kind,
        };
    }

    pub fn bind_ephemeral_loopback(fd: Fd) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        var address: std.posix.sockaddr.in = .{
            .port = 0,
            .addr = std.mem.nativeToBig(u32, 0x7f00_0001),
        };

        const address_ptr: *const std.posix.sockaddr = @ptrCast(&address);
        const len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
        return check_success(sys_rc(std.posix.system.bind(fd.value, address_ptr, len)));
    }

    pub fn listen(fd: Fd, backlog: u32) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (backlog > std.math.maxInt(i32)) return error.InvalidArgument;
        const rc = sys_rc(std.posix.system.listen(fd.value, @intCast(backlog)));
        return check_success(rc);
    }

    pub fn accept_nonblocking(listener: Fd) errors.Error!Fd {
        if (!listener.is_valid()) return error.InvalidArgument;
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.accept4(
                listener.value,
                null,
                null,
                std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC,
            );
            try linux_sys_result(rc);
            return .{ .value = @intCast(rc) };
        }

        const rc = sys_rc(std.posix.system.accept(listener.value, null, null));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return map_errno(errno);
        std.debug.assert(rc >= 0);
        const peer: Fd = .{ .value = @intCast(rc) };
        // Partial setup failures close the accepted descriptor.
        errdefer close_fd(peer) catch {};

        if (try configure_socket_failure(peer)) |failure| return failure.kind;
        return peer;
    }

    pub fn connect_nonblocking(fd: Fd, address: *const std.posix.sockaddr.in) errors.Error!ConnectOutcome {
        if (!fd.is_valid()) return error.InvalidArgument;
        const address_ptr: *const std.posix.sockaddr = @ptrCast(address);
        const len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.connect(fd.value, address_ptr, len))
        else
            sys_rc(std.posix.system.connect(fd.value, @ptrCast(address_ptr), len));

        const errno = std.posix.errno(rc);
        if (errno == .SUCCESS) return .connected;
        // POSIX connect(2): EINTR leaves the attempt running asynchronously, so
        // the caller polls writability and reads SO_ERROR like EINPROGRESS.
        if (errno == .INPROGRESS or errno == .INTR or is_again(errno)) return .in_progress;
        if (comptime @hasField(std.posix.E, "ALREADY")) {
            if (errno == .ALREADY) return .in_progress;
        }
        return map_errno(errno);
    }

    pub fn getsockname_result(fd: Fd) errors.Error!GetsocknameResult {
        if (!fd.is_valid()) return error.InvalidArgument;
        var address: std.posix.sockaddr.in = .{ .port = 0, .addr = 0 };
        var len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
        const address_ptr: *std.posix.sockaddr = @ptrCast(&address);
        const rc = sys_rc(std.posix.system.getsockname(fd.value, address_ptr, &len));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return .{ .failure = failure_from_errno(errno) };
        return .{ .address = address };
    }

    pub fn getsockname(fd: Fd) errors.Error!std.posix.sockaddr.in {
        return switch (try getsockname_result(fd)) {
            .address => |address| address,
            .failure => |failure| failure.kind,
        };
    }

    pub fn get_socket_error(fd: Fd) errors.Error!i32 {
        if (!fd.is_valid()) return error.InvalidArgument;
        var value: i32 = 0;
        var len: std.posix.socklen_t = @intCast(@sizeOf(i32));
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.getsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.ERROR,
                @ptrCast(&value),
                &len,
            ))
        else
            sys_rc(std.posix.system.getsockopt(
                fd.value,
                std.posix.SOL.SOCKET,
                std.posix.SO.ERROR,
                @as([*]u8, @ptrCast(&value)),
                &len,
            ));
        const errno = std.posix.errno(rc);
        if (errno != .SUCCESS) return map_errno(errno);

        return value;
    }

    pub fn shutdown_socket(fd: Fd, how: ShutdownHow) errors.Error!void {
        if (!fd.is_valid()) return error.InvalidArgument;
        const how_raw: i32 = switch (how) {
            .read => std.posix.SHUT.RD,
            .write => std.posix.SHUT.WR,
            .both => std.posix.SHUT.RDWR,
        };
        return check_success(sys_rc(std.posix.system.shutdown(fd.value, how_raw)));
    }

    fn read_result(rc: isize) errors.Error!IoOutcome {
        const errno = std.posix.errno(rc);
        if (errno == .SUCCESS) {
            std.debug.assert(rc >= 0);
            if (rc == 0) return .end_of_stream;
            return .{ .progress = @intCast(rc) };
        }
        if (is_again(errno)) return .would_block;
        return map_errno(errno);
    }

    fn write_result(rc: isize) errors.Error!IoOutcome {
        const errno = std.posix.errno(rc);
        if (errno == .SUCCESS) {
            std.debug.assert(rc >= 0);
            return .{ .progress = @intCast(rc) };
        }
        if (is_again(errno)) return .would_block;
        return map_errno(errno);
    }

    pub fn read_nonblocking(fd: Fd, buf: []u8) errors.Error!IoOutcome {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (buf.len == 0) return .{ .progress = 0 };
        return read_result(sys_rc(std.posix.system.read(fd.value, buf.ptr, buf.len)));
    }

    pub fn write_nonblocking(fd: Fd, buf: []const u8) errors.Error!IoOutcome {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (buf.len == 0) return .{ .progress = 0 };
        return write_result(sys_rc(std.posix.system.write(fd.value, buf.ptr, buf.len)));
    }

    /// Stream-socket receive. Zero bytes means `.end_of_stream`; datagram
    /// sockets use a dedicated datagram recv path in M7.
    pub fn recv_nonblocking(fd: Fd, buf: []u8) errors.Error!IoOutcome {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (buf.len == 0) return .{ .progress = 0 };
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.recvfrom(fd.value, @ptrCast(&buf[0]), buf.len, 0, null, null))
        else
            sys_rc(std.posix.system.recvfrom(fd.value, buf.ptr, buf.len, 0, null, null));
        return read_result(rc);
    }

    pub fn send_nonblocking(fd: Fd, buf: []const u8) errors.Error!IoOutcome {
        if (!fd.is_valid()) return error.InvalidArgument;
        if (buf.len == 0) return .{ .progress = 0 };
        const flags: u32 = if (comptime @hasDecl(std.posix.MSG, "NOSIGNAL"))
            std.posix.MSG.NOSIGNAL
        else
            0;
        const rc = if (builtin.link_libc)
            sys_rc(std.posix.system.sendto(fd.value, @ptrCast(&buf[0]), buf.len, flags, null, 0))
        else
            sys_rc(std.posix.system.sendto(fd.value, buf.ptr, buf.len, flags, null, 0));
        return write_result(rc);
    }
};

pub const UnsupportedRuntime = struct {
    pub const ConnectOutcome = PosixRuntime.ConnectOutcome;
    pub const IoOutcome = PosixRuntime.IoOutcome;
    pub const ShutdownHow = PosixRuntime.ShutdownHow;
    pub const SocketOpenResult = PosixRuntime.SocketOpenResult;
    pub const GetsocknameResult = PosixRuntime.GetsocknameResult;

    pub fn set_nonblocking(_: Fd) errors.Error!void {
        return error.NotSupported;
    }

    pub fn set_socket_bool_failure(_: Fd, _: u32, _: bool) errors.Error!?errors.Failure {
        return error.NotSupported;
    }

    pub fn set_cloexec(_: Fd) errors.Error!void {
        return error.NotSupported;
    }

    pub fn close_fd(_: Fd) errors.Error!void {
        return error.NotSupported;
    }

    pub fn dup_cloexec(_: Fd) errors.Error!Fd {
        return error.NotSupported;
    }

    pub fn pipe_nonblocking() errors.Error![2]Fd {
        return error.NotSupported;
    }

    pub fn socket_nonblocking_result(_: u32, _: u32, _: u32) errors.Error!SocketOpenResult {
        return error.NotSupported;
    }

    pub fn socket_nonblocking(_: u32, _: u32, _: u32) errors.Error!Fd {
        return error.NotSupported;
    }

    pub fn bind_ephemeral_loopback(_: Fd) errors.Error!void {
        return error.NotSupported;
    }

    pub fn listen(_: Fd, _: u32) errors.Error!void {
        return error.NotSupported;
    }

    pub fn accept_nonblocking(_: Fd) errors.Error!Fd {
        return error.NotSupported;
    }

    pub fn connect_nonblocking(_: Fd, _: *const std.posix.sockaddr.in) errors.Error!ConnectOutcome {
        return error.NotSupported;
    }

    pub fn getsockname_result(_: Fd) errors.Error!GetsocknameResult {
        return error.NotSupported;
    }

    pub fn getsockname(_: Fd) errors.Error!std.posix.sockaddr.in {
        return error.NotSupported;
    }

    pub fn get_socket_error(_: Fd) errors.Error!i32 {
        return error.NotSupported;
    }

    pub fn shutdown_socket(_: Fd, _: ShutdownHow) errors.Error!void {
        return error.NotSupported;
    }

    pub fn read_nonblocking(_: Fd, _: []u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn write_nonblocking(_: Fd, _: []const u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn recv_nonblocking(_: Fd, _: []u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }

    pub fn send_nonblocking(_: Fd, _: []const u8) errors.Error!IoOutcome {
        return error.NotSupported;
    }
};

/// Monotonic clock seam; only POSIX targets define a concrete clock.
pub const MonotonicClock = if (is_posix) PosixRuntime.MonotonicClock else void;

pub const Runtime = if (is_posix) PosixRuntime else UnsupportedRuntime;
