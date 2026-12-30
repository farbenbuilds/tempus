//! Terminal and console capability queries and controls behind platform modules.
//!
//! POSIX terminals use termios and window-size ioctls. Windows consoles map
//! mode bits and screen-buffer window queries; console handles do not support
//! overlapped stream I/O, so async terminal streams return NotSupported there.
//! Unavailable controls return NotSupported instead of emulating behavior.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");
const pipe_mod = @import("pipe.zig");
const posix = @import("posix.zig");

pub const is_windows: bool = builtin.target.os.tag == .windows;
const windows_pipe = if (is_windows) @import("windows/pipe.zig") else struct {};

pub const Mode = struct {
    echo: bool = true,
    canonical: bool = true,
    signal_chars: bool = true,
    output_processing: bool = true,

    pub const raw: Mode = .{
        .echo = false,
        .canonical = false,
        .signal_chars = false,
        .output_processing = false,
    };
};

pub const WindowSize = struct {
    rows: u16 = 0,
    cols: u16 = 0,
};

pub const Capabilities = struct {
    terminal: bool = false,
    async_stream: bool = false,
    mode_control: bool = false,
    window_size_query: bool = false,
    window_size_resize: bool = false,
    shutdown: bool = false,
};

pub const ConsoleBounds = struct {
    top: i16 = 0,
    bottom: i16 = 0,
    left: i16 = 0,
    right: i16 = 0,
};

pub const Pty = struct {
    master: pipe_mod.Handle,
    slave: pipe_mod.Handle,

    pub fn close(self: *Pty) void {
        self.master.close();
        self.slave.close();
    }
};

pub const enable_processed_input: u32 = 0x0001;
pub const enable_line_input: u32 = 0x0002;
pub const enable_echo_input: u32 = 0x0004;
pub const enable_processed_output: u32 = 0x0001;

const native_pty_supported = switch (builtin.target.os.tag) {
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
    => true,
    else => false,
};

const NativePty = if (native_pty_supported) struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, buflen: usize) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
} else struct {};

const max_termios_attempts: usize = 64;

/// Linux libc termios uses a larger userspace layout than the kernel ioctl ABI.
/// Keep libc linkage from making glibc/musl write past the kernel struct by
/// issuing the native ioctl directly with the kernel layout.
fn linux_tcgetattr(fd: posix.Fd) errors.Error!std.os.linux.termios {
    if (comptime builtin.target.os.tag != .linux) unreachable;
    var term: std.os.linux.termios = undefined;
    var attempts: usize = 0;
    while (attempts < max_termios_attempts) : (attempts += 1) {
        const rc = std.os.linux.tcgetattr(fd.value, &term);
        const errno = std.os.linux.errno(rc);
        if (errno == .SUCCESS) return term;
        if (errno == .INTR) continue;
        if (errno == .NOTTY) return error.NotSupported;
        return error.Os;
    }
    return error.Os;
}

fn linux_tcsetattr(fd: posix.Fd, term: std.os.linux.termios) errors.Error!void {
    if (comptime builtin.target.os.tag != .linux) unreachable;
    var attempts: usize = 0;
    while (attempts < max_termios_attempts) : (attempts += 1) {
        const rc = std.os.linux.tcsetattr(fd.value, .NOW, &term);
        const errno = std.os.linux.errno(rc);
        if (errno == .SUCCESS) return;
        if (errno == .INTR) continue;
        if (errno == .NOTTY) return error.NotSupported;
        return error.Os;
    }
    return error.Os;
}

fn is_terminal_fd(fd: posix.Fd) errors.Error!bool {
    if (!fd.is_valid()) return error.InvalidArgument;
    if (comptime builtin.target.os.tag == .linux) {
        var term: std.os.linux.termios = undefined;
        const rc = std.os.linux.ioctl(fd.value, std.os.linux.T.CGETS, @intFromPtr(&term));
        const errno = std.os.linux.errno(rc);
        if (errno == .SUCCESS) return true;
        if (errno == .NOTTY or errno == .INVAL or errno == .BADF) return false;
        return posix.map_errno(errno);
    } else {
        return std.c.isatty(fd.value) == 1;
    }
}

/// Preserves the 32-bit ioctl request bit pattern when std.c.ioctl declares
/// `c_int`, including BSD commands whose high bit would trap an integer cast.
pub fn libc_ioctl_request(request: usize) c_int {
    std.debug.assert(request <= std.math.maxInt(u32));
    const bits: u32 = if (comptime @bitSizeOf(usize) == 32) request else @truncate(request);
    return @bitCast(bits);
}

fn ioctl_pointer(fd: posix.Fd, request: usize, ptr: *anyopaque) errors.Error!void {
    if (comptime is_windows) unreachable;
    if (comptime builtin.target.os.tag == .linux) {
        const request_value: u32 = @intCast(request);
        const rc = std.os.linux.ioctl(fd.value, request_value, @intFromPtr(ptr));
        const errno = std.os.linux.errno(rc);
        if (errno == .NOTTY) return error.NotSupported;
        if (errno != .SUCCESS) return posix.map_errno(errno);
    } else {
        const rc = std.c.ioctl(fd.value, libc_ioctl_request(request), ptr);
        if (rc < 0) {
            const errno = std.posix.errno(rc);
            if (errno == .NOTTY) return error.NotSupported;
            return posix.map_errno(errno);
        }
    }
}

fn console_is_output(comptime console: type, handle: anytype) bool {
    if (comptime !is_windows) unreachable;
    if (console.get_console_screen_buffer_info(handle)) |_| return true else |_| return false;
}

pub fn console_mode_to_mode(native_mode: u32, is_output: bool) Mode {
    if (is_output) {
        return .{
            .echo = false,
            .canonical = false,
            .signal_chars = false,
            .output_processing = (native_mode & enable_processed_output) != 0,
        };
    }
    return .{
        .echo = (native_mode & enable_echo_input) != 0,
        .canonical = (native_mode & enable_line_input) != 0,
        .signal_chars = (native_mode & enable_processed_input) != 0,
        .output_processing = false,
    };
}

pub fn apply_console_mode(native_mode: u32, is_output: bool, mode: Mode) u32 {
    if (is_output) {
        const cleared = native_mode & ~enable_processed_output;
        return if (mode.output_processing) cleared | enable_processed_output else cleared;
    }
    var updated = native_mode;
    updated &= ~(enable_processed_input | enable_line_input | enable_echo_input);
    if (mode.signal_chars) updated |= enable_processed_input;
    if (mode.canonical) updated |= enable_line_input;
    if (mode.echo) updated |= enable_echo_input;
    return updated;
}

/// Converts a Windows console window rectangle with widened signed arithmetic
/// so extreme coordinates cannot overflow before range validation.
pub fn window_size_from_console_bounds(bounds: ConsoleBounds) errors.Error!WindowSize {
    const rows: i32 = @as(i32, bounds.bottom) - @as(i32, bounds.top) + 1;
    const cols: i32 = @as(i32, bounds.right) - @as(i32, bounds.left) + 1;
    if (rows <= 0 or cols <= 0) return error.NotSupported;
    if (rows > std.math.maxInt(u16) or cols > std.math.maxInt(u16)) return error.NotSupported;
    return .{ .rows = @intCast(rows), .cols = @intCast(cols) };
}

pub fn configure(handle: pipe_mod.Handle) errors.Error!void {
    return handle.configure();
}

pub fn capabilities_with(comptime console: type, handle: pipe_mod.Handle) errors.Error!Capabilities {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (handle.kind != .console) return .{};
        const raw_handle = handle.bound.handle;
        if (!console.is_console(raw_handle)) return .{};
        const mode_ok = if (console.get_console_mode(raw_handle)) |_| true else |_| false;
        const window_ok = console_is_output(console, raw_handle);
        return .{
            .terminal = true,
            .async_stream = false,
            .mode_control = mode_ok,
            .window_size_query = window_ok,
            .window_size_resize = false,
            .shutdown = false,
        };
    } else {
        const terminal = try is_terminal_fd(handle.posix_fd());
        if (!terminal) return .{};
        return .{
            .terminal = true,
            .async_stream = true,
            .mode_control = true,
            .window_size_query = @hasDecl(std.c.T, "IOCGWINSZ"),
            .window_size_resize = @hasDecl(std.c.T, "IOCSWINSZ"),
            .shutdown = false,
        };
    }
}

pub fn capabilities(handle: pipe_mod.Handle) errors.Error!Capabilities {
    return capabilities_with(if (is_windows) windows_pipe else struct {}, handle);
}

pub fn query_mode_with(comptime console: type, handle: pipe_mod.Handle) errors.Error!Mode {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        if (!console.is_console(raw_handle)) return error.NotSupported;
        const native_mode = console.get_console_mode(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        return console_mode_to_mode(native_mode, console_is_output(console, raw_handle));
    } else {
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
        if (comptime builtin.target.os.tag == .linux) {
            const term = try linux_tcgetattr(fd);
            return .{
                .echo = term.lflag.ECHO,
                .canonical = term.lflag.ICANON,
                .signal_chars = term.lflag.ISIG,
                .output_processing = term.oflag.OPOST,
            };
        } else {
            const term = std.posix.tcgetattr(fd.value) catch |err| switch (err) {
                error.NotATerminal => return error.NotSupported,
                error.Unexpected => return error.Os,
            };
            return .{
                .echo = term.lflag.ECHO,
                .canonical = term.lflag.ICANON,
                .signal_chars = term.lflag.ISIG,
                .output_processing = term.oflag.OPOST,
            };
        }
    }
}

pub fn query_mode(handle: pipe_mod.Handle) errors.Error!Mode {
    return query_mode_with(if (is_windows) windows_pipe else struct {}, handle);
}

pub fn set_mode_with(comptime console: type, handle: pipe_mod.Handle, mode: Mode) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        if (!console.is_console(raw_handle)) return error.NotSupported;
        const current = console.get_console_mode(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        const updated = apply_console_mode(current, console_is_output(console, raw_handle), mode);
        try console.set_console_mode(raw_handle, updated);
    } else {
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
        if (comptime builtin.target.os.tag == .linux) {
            var term = try linux_tcgetattr(fd);
            term.lflag.ECHO = mode.echo;
            term.lflag.ICANON = mode.canonical;
            term.lflag.ISIG = mode.signal_chars;
            term.oflag.OPOST = mode.output_processing;
            try linux_tcsetattr(fd, term);
        } else {
            var term = std.posix.tcgetattr(fd.value) catch |err| switch (err) {
                error.NotATerminal => return error.NotSupported,
                error.Unexpected => return error.Os,
            };
            term.lflag.ECHO = mode.echo;
            term.lflag.ICANON = mode.canonical;
            term.lflag.ISIG = mode.signal_chars;
            term.oflag.OPOST = mode.output_processing;
            std.posix.tcsetattr(fd.value, .NOW, term) catch |err| switch (err) {
                error.NotATerminal => return error.NotSupported,
                error.Unexpected => return error.Os,
                error.ProcessOrphaned => return error.Os,
            };
        }
    }
}

pub fn set_mode(handle: pipe_mod.Handle, mode: Mode) errors.Error!void {
    return set_mode_with(if (is_windows) windows_pipe else struct {}, handle, mode);
}

pub fn query_window_size_with(comptime console: type, handle: pipe_mod.Handle) errors.Error!WindowSize {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        const info = console.get_console_screen_buffer_info(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        return window_size_from_console_bounds(.{
            .top = info.window.top,
            .bottom = info.window.bottom,
            .left = info.window.left,
            .right = info.window.right,
        });
    } else {
        if (comptime !@hasDecl(std.c.T, "IOCGWINSZ")) return error.NotSupported;
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
        var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        try ioctl_pointer(fd, @intCast(std.c.T.IOCGWINSZ), @ptrCast(&size));
        return .{ .rows = size.row, .cols = size.col };
    }
}

pub fn query_window_size(handle: pipe_mod.Handle) errors.Error!WindowSize {
    return query_window_size_with(if (is_windows) windows_pipe else struct {}, handle);
}

pub fn set_window_size(handle: pipe_mod.Handle, size: WindowSize) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        return error.NotSupported;
    } else {
        if (comptime !@hasDecl(std.c.T, "IOCSWINSZ")) return error.NotSupported;
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
        var native_size: std.posix.winsize = .{
            .row = size.rows,
            .col = size.cols,
            .xpixel = 0,
            .ypixel = 0,
        };
        try ioctl_pointer(fd, @intCast(std.c.T.IOCSWINSZ), @ptrCast(&native_size));
    }
}

fn open_pty_path(path: [*:0]const u8) errors.Error!posix.Fd {
    const flags: std.posix.O = .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    const raw_fd = std.posix.openatZ(std.posix.AT.FDCWD, path, flags, 0) catch |err| switch (err) {
        error.AccessDenied => return error.AccessDenied,
        error.FileNotFound => return error.NotFound,
        else => return error.Os,
    };
    return .{ .value = @intCast(raw_fd) };
}

fn open_pty_linux() errors.Error!Pty {
    if (comptime builtin.target.os.tag != .linux) unreachable;
    const master_fd = try open_pty_path("/dev/ptmx");
    // Best-effort cleanup of a partially opened PTY; the original error wins.
    errdefer posix.Runtime.close_fd(master_fd) catch {};
    var unlock: c_int = 0;
    try ioctl_pointer(master_fd, @intCast(std.os.linux.T.IOCSPTLCK), @ptrCast(&unlock));
    var number: c_uint = 0;
    try ioctl_pointer(master_fd, @intCast(std.os.linux.T.IOCGPTN), @ptrCast(&number));
    var path_buffer: [32]u8 = undefined;
    const slave_path = std.mem.printSentinel(&path_buffer, "/dev/pts/{d}", .{number}, 0) catch return error.Os;
    const slave_fd = try open_pty_path(slave_path.ptr);
    // Best-effort cleanup of the slave descriptor if handle setup fails.
    errdefer posix.Runtime.close_fd(slave_fd) catch {};
    const master = try pipe_mod.Handle.from_fd(master_fd, .terminal);
    const slave = try pipe_mod.Handle.from_fd(slave_fd, .terminal);
    return .{ .master = master, .slave = slave };
}

fn open_pty_posix_native() errors.Error!Pty {
    if (comptime !native_pty_supported) return error.NotSupported;
    const open_flags: c_int = @intCast(@backingInt(std.posix.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
    }));
    const raw_master = NativePty.posix_openpt(open_flags);
    if (raw_master < 0) return posix.map_errno(std.posix.errno(raw_master));
    const master_fd: posix.Fd = .{ .value = @intCast(raw_master) };
    var raw_master_open = true;
    // Best-effort cleanup of master if grant/unlock/name or handle setup fails.
    errdefer if (raw_master_open) posix.Runtime.close_fd(master_fd) catch {};

    if (NativePty.grantpt(raw_master) != 0) return posix.map_errno(std.posix.errno(@as(isize, -1)));
    if (NativePty.unlockpt(raw_master) != 0) {
        return posix.map_errno(std.posix.errno(@as(isize, -1)));
    }
    var name_buffer: [256]u8 = @splat(0);
    if (comptime builtin.target.os.tag == .openbsd) {
        const raw_name = NativePty.ptsname(raw_master);
        if (raw_name == null) return posix.map_errno(std.posix.errno(@as(isize, -1)));
        const name = std.mem.span(raw_name.?);
        if (name.len + 1 > name_buffer.len) return error.Os;
        @memcpy(name_buffer[0..name.len], name);
        name_buffer[name.len] = 0;
    } else {
        const name_rc = NativePty.ptsname_r(raw_master, &name_buffer, name_buffer.len);
        if (name_rc != 0) {
            if (name_rc == -1) return posix.map_errno(std.posix.errno(@as(isize, -1)));
            const errno = std.enums.fromInt(std.posix.E, @as(u32, @intCast(name_rc))) orelse
                return error.Os;
            return posix.map_errno(errno);
        }
    }
    const slave_fd = try open_pty_path(@ptrCast(&name_buffer));
    var raw_slave_open = true;
    // Best-effort cleanup of slave if handle setup fails; original error wins.
    errdefer if (raw_slave_open) posix.Runtime.close_fd(slave_fd) catch {};

    var master = try pipe_mod.Handle.from_fd(master_fd, .terminal);
    raw_master_open = false;
    errdefer master.close();
    const slave = try pipe_mod.Handle.from_fd(slave_fd, .terminal);
    raw_slave_open = false;
    return .{ .master = master, .slave = slave };
}

pub fn open_pty() errors.Error!Pty {
    if (comptime builtin.target.os.tag == .linux) {
        return open_pty_linux();
    } else if (comptime native_pty_supported) {
        return open_pty_posix_native();
    } else {
        return error.NotSupported;
    }
}
