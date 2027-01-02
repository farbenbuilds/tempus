//! Shared bounded helpers for the pinned zix comparison harnesses.

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");

pub const operation_timeout_ms: u32 = 5000;
pub const max_bind_attempts: usize = 8;

var fallback_flag = std.atomic.Value(bool).init(false);
var server_error_flag = std.atomic.Value(bool).init(false);
pub var test_skip_probe: bool = false;
pub var test_force_server_failure: bool = false;

pub fn reset_log_state() void {
    fallback_flag.store(false, .release);
    server_error_flag.store(false, .release);
}

pub fn fallback_detected() bool {
    return fallback_flag.load(.acquire);
}

pub fn server_error_logged() bool {
    return server_error_flag.load(.acquire);
}

pub fn clear_server_error() void {
    server_error_flag.store(false, .release);
}

fn is_fallback_format(comptime format: []const u8) bool {
    return std.mem.indexOf(u8, format, "Falling back to EPOLL") != null or
        std.mem.indexOf(u8, format, "falls back to epoll") != null or
        std.mem.indexOf(u8, format, "io_uring unavailable") != null;
}

/// Intercept zix std.log lines so runtime fallback warnings and errors are
/// observable even when the preflight probe passed, then forward the line.
pub fn log_capture(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (comptime level == .err) server_error_flag.store(true, .release);
    if (comptime is_fallback_format(format)) fallback_flag.store(true, .release);
    std.log.defaultLog(level, scope, format, args);
}

/// Probe both ring sizes zix uses before starting a .URING server. The probe
/// runs outside the timed region; runtime fallback is detected separately.
pub fn io_uring_available() bool {
    if (comptime builtin.os.tag == .linux) {
        var tcp_ring = std.os.linux.IoUring.init(4096, 0) catch return false;
        tcp_ring.deinit();
        var udp_ring = std.os.linux.IoUring.init(256, 0) catch return false;
        udp_ring.deinit();
        return true;
    } else {
        return false;
    }
}

/// Reserve an ephemeral loopback port through std.Io, then release it for a zix
/// server config that requires a non-zero port. A bind race is handled by the
/// caller retrying with a fresh port when the server fails before readiness.
pub fn free_port(io: std.Io, tcp: bool) !u16 {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    if (tcp) {
        var server = try addr.listen(io, .{
            .mode = .stream,
            .protocol = .tcp,
            .reuse_address = false,
        });
        const port = server.socket.address.getPort();
        server.deinit(io);
        return port;
    }
    const socket = try addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
    const port = socket.address.getPort();
    socket.close(io);
    return port;
}

pub fn check_server(
    failed: *const std.atomic.Value(bool),
    deadline_start_ns: u64,
    io: std.Io,
) !void {
    if (fallback_detected()) return error.ZixIoUringFallback;
    if (failed.load(.acquire) or server_error_logged()) return error.ZixServerFailed;
    if (deadline_start_ns != 0 and common.deadline_exceeded(deadline_start_ns, io)) {
        return error.ZixTimeout;
    }
}

pub const socket_impl = if (builtin.os.tag == .linux) struct {
    fn sockaddr(port: u16) std.os.linux.sockaddr.in {
        return .{
            .family = std.os.linux.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = @as(u32, @bitCast([4]u8{ 127, 0, 0, 1 })),
        };
    }

    fn open(kind: u32) !std.posix.fd_t {
        const rc = std.os.linux.socket(
            std.os.linux.AF.INET,
            kind | std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC,
            0,
        );
        if (std.posix.errno(rc) != .SUCCESS) return error.ZixSocketFailed;
        return @intCast(rc);
    }

    pub fn open_stream() !std.posix.fd_t {
        return open(std.os.linux.SOCK.STREAM);
    }

    pub fn open_dgram_ephemeral() !std.posix.fd_t {
        const fd = try open(std.os.linux.SOCK.DGRAM);
        var addr = sockaddr(0);
        const rc = std.os.linux.bind(
            fd,
            @ptrCast(&addr),
            @sizeOf(std.os.linux.sockaddr.in),
        );
        if (std.posix.errno(rc) != .SUCCESS) {
            close(fd);
            return error.ZixBindFailed;
        }
        return fd;
    }

    pub fn close(fd: std.posix.fd_t) void {
        _ = std.os.linux.close(fd);
    }

    pub fn connect_loopback(
        fd: std.posix.fd_t,
        port: u16,
        failed: *const std.atomic.Value(bool),
        deadline_start_ns: u64,
        io: std.Io,
    ) !void {
        var addr = sockaddr(port);
        const rc = std.os.linux.connect(
            fd,
            @ptrCast(&addr),
            @sizeOf(std.os.linux.sockaddr.in),
        );
        const code = std.posix.errno(rc);
        if (code == .SUCCESS) return;
        if (code != .INPROGRESS and code != .AGAIN) return error.ZixConnectFailed;
        while (true) {
            try check_server(failed, deadline_start_ns, io);
            var pfds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            _ = std.posix.poll(&pfds, 20) catch return error.ZixPollFailed;
            if (pfds[0].revents != 0) {
                var err: c_int = 0;
                var len: std.os.linux.socklen_t = @sizeOf(c_int);
                const grc = std.os.linux.getsockopt(
                    fd,
                    std.os.linux.SOL.SOCKET,
                    std.os.linux.SO.ERROR,
                    @ptrCast(&err),
                    &len,
                );
                if (std.posix.errno(grc) != .SUCCESS or err != 0) {
                    return error.ZixConnectFailed;
                }
                return;
            }
        }
    }

    pub fn send(
        fd: std.posix.fd_t,
        bytes: []const u8,
        dest: ?*const std.os.linux.sockaddr.in,
    ) !usize {
        const addr_ptr: ?*const std.os.linux.sockaddr = if (dest) |d| @ptrCast(d) else null;
        const addr_len: std.os.linux.socklen_t = if (dest != null)
            @sizeOf(std.os.linux.sockaddr.in)
        else
            0;
        const rc = std.os.linux.sendto(
            @intCast(fd),
            bytes.ptr,
            bytes.len,
            std.os.linux.MSG.NOSIGNAL,
            addr_ptr,
            addr_len,
        );
        const code = std.posix.errno(rc);
        if (code == .SUCCESS) return rc;
        if (code == .AGAIN) return error.WouldBlock;
        if (code == .INTR) return error.Interrupted;
        return error.ZixSendFailed;
    }

    pub fn recv(fd: std.posix.fd_t, buffer: []u8) !usize {
        const rc = std.os.linux.recvfrom(fd, buffer.ptr, buffer.len, 0, null, null);
        const code = std.posix.errno(rc);
        if (code == .SUCCESS) return rc;
        if (code == .AGAIN) return error.WouldBlock;
        if (code == .INTR) return error.Interrupted;
        return error.ZixRecvFailed;
    }

    pub fn loopback(port: u16) std.os.linux.sockaddr.in {
        return sockaddr(port);
    }
} else struct {};
