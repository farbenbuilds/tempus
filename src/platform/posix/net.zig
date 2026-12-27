//! POSIX socket result helpers preserving raw errno failures for TCP and UDP.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");

pub const IoResult = union(enum) {
    progress: usize,
    end_of_stream,
    would_block,
    failure: errors.Failure,
};

pub const AcceptResult = union(enum) {
    accepted: posix.Fd,
    would_block,
    failure: errors.Failure,
};

pub const ConnectStart = union(enum) {
    connected,
    in_progress,
    failure: errors.Failure,
};

pub const DatagramIoOutcome = union(enum) {
    progress: usize,
    would_block,
    failure: errors.Failure,
};

fn sys_rc(raw: if (builtin.link_libc) isize else usize) isize {
    if (builtin.link_libc) return raw;
    return @bitCast(raw);
}

fn is_again(errno: std.posix.E) bool {
    if (errno == .AGAIN) return true;
    if (comptime @hasField(std.posix.E, "WOULDBLOCK")) return errno == std.posix.E.WOULDBLOCK;
    return false;
}

fn io_result_from_rc(rc: isize, allow_eof: bool) IoResult {
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) {
        std.debug.assert(rc >= 0);
        if (allow_eof and rc == 0) return .end_of_stream;
        return .{ .progress = @intCast(rc) };
    }
    if (is_again(errno)) return .would_block;
    return .{ .failure = posix.failure_from_errno(errno) };
}

pub fn bind_ipv4_failure(
    fd: posix.Fd,
    address: *const std.posix.sockaddr.in,
) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    const address_ptr: *const std.posix.sockaddr = @ptrCast(address);
    const len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
    const rc = sys_rc(std.posix.system.bind(fd.value, address_ptr, len));
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) return null;
    return posix.failure_from_errno(errno);
}

pub fn bind_ipv4(fd: posix.Fd, address: *const std.posix.sockaddr.in) errors.Error!void {
    if (try bind_ipv4_failure(fd, address)) |failure| return failure.kind;
}

pub fn shutdown_result(
    fd: posix.Fd,
    how: posix.PosixRuntime.ShutdownHow,
) errors.Error!?errors.Failure {
    if (!fd.is_valid()) return error.InvalidArgument;
    const how_raw: i32 = switch (how) {
        .read => std.posix.SHUT.RD,
        .write => std.posix.SHUT.WR,
        .both => std.posix.SHUT.RDWR,
    };
    const rc = sys_rc(std.posix.system.shutdown(fd.value, how_raw));
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) return null;
    return posix.failure_from_errno(errno);
}

pub fn accept_result(fd: posix.Fd) errors.Error!AcceptResult {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (comptime builtin.target.os.tag == .linux) {
        const rc = std.os.linux.accept4(
            fd.value,
            null,
            null,
            std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC,
        );
        const errno = std.os.linux.errno(rc);
        if (errno != .SUCCESS) {
            if (is_again(errno)) return .would_block;
            return .{ .failure = posix.failure_from_errno(errno) };
        }
        std.debug.assert(rc <= @as(usize, std.math.maxInt(i32)));
        return .{ .accepted = .{ .value = @intCast(rc) } };
    }
    const rc = sys_rc(std.posix.system.accept(fd.value, null, null));
    const errno = std.posix.errno(rc);
    if (errno != .SUCCESS) {
        if (is_again(errno)) return .would_block;
        return .{ .failure = posix.failure_from_errno(errno) };
    }
    std.debug.assert(rc >= 0);
    const peer: posix.Fd = .{ .value = @intCast(rc) };
    if (try posix.configure_socket_failure(peer)) |failure| {
        // Best-effort close after capturing the setup failure; the failure wins.
        posix.Runtime.close_fd(peer) catch {};
        return .{ .failure = failure };
    }
    return .{ .accepted = peer };
}

pub fn connect_start(fd: posix.Fd, address: *const std.posix.sockaddr.in) errors.Error!ConnectStart {
    if (!fd.is_valid()) return error.InvalidArgument;
    const address_ptr: *const std.posix.sockaddr = @ptrCast(address);
    const len: std.posix.socklen_t = @intCast(@sizeOf(std.posix.sockaddr.in));
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.connect(fd.value, address_ptr, len))
    else
        sys_rc(std.posix.system.connect(fd.value, @ptrCast(address_ptr), len));
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) return .connected;
    // EINTR leaves connect running asynchronously; the caller polls writability.
    if (errno == .INPROGRESS or errno == .INTR or is_again(errno)) return .in_progress;
    if (comptime @hasField(std.posix.E, "ALREADY")) {
        if (errno == .ALREADY) return .in_progress;
    }
    return .{ .failure = posix.failure_from_errno(errno) };
}

pub fn recv_result(fd: posix.Fd, buf: []u8) errors.Error!IoResult {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (buf.len == 0) return .{ .progress = 0 };
    const rc = if (builtin.link_libc)
        sys_rc(std.posix.system.recvfrom(fd.value, @ptrCast(&buf[0]), buf.len, 0, null, null))
    else
        sys_rc(std.posix.system.recvfrom(fd.value, buf.ptr, buf.len, 0, null, null));
    return io_result_from_rc(rc, true);
}

pub fn send_result(fd: posix.Fd, buf: []const u8) errors.Error!IoResult {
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
    return io_result_from_rc(rc, false);
}

fn sendmsg_rc(fd: posix.Fd, msg: *const std.posix.msghdr_const, flags: u32) errors.Error!isize {
    if (comptime builtin.link_libc) {
        return sys_rc(std.posix.system.sendmsg(fd.value, msg, flags));
    }
    if (comptime builtin.target.os.tag == .linux) {
        return sys_rc(std.os.linux.sendmsg(fd.value, msg, flags));
    }
    return error.NotSupported;
}

fn recvmsg_rc(fd: posix.Fd, msg: *std.posix.msghdr, flags: u32) errors.Error!isize {
    if (comptime builtin.link_libc) {
        if (comptime builtin.target.os.tag == .windows) return error.NotSupported;
        return sys_rc(std.posix.system.recvmsg(fd.value, msg, flags));
    }
    if (comptime builtin.target.os.tag == .linux) {
        return sys_rc(std.os.linux.recvmsg(fd.value, msg, flags));
    }
    return error.NotSupported;
}

/// Sends one complete datagram through a caller-owned stable msghdr.
pub fn sendmsg_datagram(
    fd: posix.Fd,
    msg: *const std.posix.msghdr_const,
    flags: u32,
) errors.Error!DatagramIoOutcome {
    if (!fd.is_valid()) return error.InvalidArgument;
    const rc = try sendmsg_rc(fd, msg, flags);
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) {
        std.debug.assert(rc >= 0);
        return .{ .progress = @intCast(rc) };
    }
    if (is_again(errno)) return .would_block;
    return .{ .failure = posix.failure_from_errno(errno) };
}

/// Receives one datagram through a caller-owned stable msghdr.
pub fn recvmsg_datagram(
    fd: posix.Fd,
    msg: *std.posix.msghdr,
    flags: u32,
) errors.Error!DatagramIoOutcome {
    if (!fd.is_valid()) return error.InvalidArgument;
    const rc = try recvmsg_rc(fd, msg, flags);
    const errno = std.posix.errno(rc);
    if (errno == .SUCCESS) {
        std.debug.assert(rc >= 0);
        return .{ .progress = @intCast(rc) };
    }
    if (is_again(errno)) return .would_block;
    return .{ .failure = posix.failure_from_errno(errno) };
}
