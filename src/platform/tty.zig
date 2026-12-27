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
    window_size: bool = false,
    shutdown: bool = false,
};

pub const Pty = struct {
    master: pipe_mod.Handle,
    slave: pipe_mod.Handle,

    pub fn close(self: *Pty) void {
        self.master.close();
        self.slave.close();
    }
};

const enable_processed_input: u32 = 0x0001;
const enable_line_input: u32 = 0x0002;
const enable_echo_input: u32 = 0x0004;
const enable_processed_output: u32 = 0x0001;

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

fn ioctl_pointer(fd: posix.Fd, request: usize, ptr: *anyopaque) errors.Error!void {
    if (comptime is_windows) unreachable;
    if (comptime builtin.target.os.tag == .linux) {
        const request_value: u32 = @intCast(request);
        const rc = std.os.linux.ioctl(fd.value, request_value, @intFromPtr(ptr));
        const errno = std.os.linux.errno(rc);
        if (errno != .SUCCESS) return posix.map_errno(errno);
    } else {
        const rc = std.c.ioctl(fd.value, @intCast(request), ptr);
        if (rc < 0) return posix.map_errno(std.posix.errno(rc));
    }
}

fn console_is_output(handle: anytype) bool {
    if (comptime !is_windows) unreachable;
    if (windows_pipe.get_console_screen_buffer_info(handle)) |_| return true else |_| return false;
}

fn console_mode_to_mode(native_mode: u32, is_output: bool) Mode {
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

fn apply_console_mode(native_mode: u32, is_output: bool, mode: Mode) u32 {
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

pub fn capabilities(handle: pipe_mod.Handle) errors.Error!Capabilities {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (comptime !is_windows) unreachable;
        if (handle.kind != .console) return .{};
        const raw_handle = handle.bound.handle;
        if (!windows_pipe.is_console(raw_handle)) return .{};
        const mode_ok = if (windows_pipe.get_console_mode(raw_handle)) |_| true else |_| false;
        const window_ok = console_is_output(raw_handle);
        return .{
            .terminal = true,
            .async_stream = false,
            .mode_control = mode_ok,
            .window_size = window_ok,
            .shutdown = false,
        };
    } else {
        if (comptime is_windows) unreachable;
        const terminal = try is_terminal_fd(handle.posix_fd());
        if (!terminal) return .{};
        return .{
            .terminal = true,
            .async_stream = true,
            .mode_control = true,
            .window_size = true,
            .shutdown = false,
        };
    }
}

pub fn query_mode(handle: pipe_mod.Handle) errors.Error!Mode {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (comptime !is_windows) unreachable;
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        if (!windows_pipe.is_console(raw_handle)) return error.NotSupported;
        const native_mode = windows_pipe.get_console_mode(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        return console_mode_to_mode(native_mode, console_is_output(raw_handle));
    } else {
        if (comptime is_windows) unreachable;
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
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

pub fn set_mode(handle: pipe_mod.Handle, mode: Mode) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (comptime !is_windows) unreachable;
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        if (!windows_pipe.is_console(raw_handle)) return error.NotSupported;
        const current = windows_pipe.get_console_mode(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        const updated = apply_console_mode(current, console_is_output(raw_handle), mode);
        try windows_pipe.set_console_mode(raw_handle, updated);
    } else {
        if (comptime is_windows) unreachable;
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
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

pub fn query_window_size(handle: pipe_mod.Handle) errors.Error!WindowSize {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (comptime !is_windows) unreachable;
        if (handle.kind != .console) return error.NotSupported;
        const raw_handle = handle.bound.handle;
        const info = windows_pipe.get_console_screen_buffer_info(raw_handle) catch |err| switch (err) {
            error.InvalidArgument => return error.NotSupported,
            else => return err,
        };
        const rows: i16 = info.window.bottom - info.window.top + 1;
        const cols: i16 = info.window.right - info.window.left + 1;
        if (rows <= 0 or cols <= 0) return error.NotSupported;
        return .{ .rows = @intCast(rows), .cols = @intCast(cols) };
    } else {
        if (comptime is_windows) unreachable;
        const fd = handle.posix_fd();
        if (!fd.is_valid()) return error.InvalidArgument;
        var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        try ioctl_pointer(fd, @intCast(std.c.T.IOCGWINSZ), @ptrCast(&size));
        return .{ .rows = size.row, .cols = size.col };
    }
}

pub fn set_window_size(handle: pipe_mod.Handle, size: WindowSize) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (comptime is_windows) {
        if (comptime !is_windows) unreachable;
        return error.NotSupported;
    } else {
        if (comptime is_windows) unreachable;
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
    errdefer posix.Runtime.close_fd(master_fd) catch {};
    var unlock: c_int = 0;
    try ioctl_pointer(master_fd, @intCast(std.os.linux.T.IOCSPTLCK), @ptrCast(&unlock));
    var number: c_uint = 0;
    try ioctl_pointer(master_fd, @intCast(std.os.linux.T.IOCGPTN), @ptrCast(&number));
    var path_buffer: [32]u8 = undefined;
    const slave_path = std.mem.printSentinel(&path_buffer, "/dev/pts/{d}", .{number}, 0) catch return error.Os;
    const slave_fd = try open_pty_path(slave_path.ptr);
    errdefer posix.Runtime.close_fd(slave_fd) catch {};
    const master = try pipe_mod.Handle.from_fd(master_fd, .terminal);
    const slave = try pipe_mod.Handle.from_fd(slave_fd, .terminal);
    return .{ .master = master, .slave = slave };
}

pub fn open_pty() errors.Error!Pty {
    if (comptime builtin.target.os.tag == .linux) {
        return open_pty_linux();
    } else {
        return error.NotSupported;
    }
}
