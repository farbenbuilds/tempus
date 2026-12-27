//! Windows named-pipe handle validation and console control wrappers.
//!
//! Only kernel32 and ntdll interfaces already present in the Zig standard
//! library are used. Synchronous handles, including CreatePipe handles, are
//! rejected before adoption because IOCP requires overlapped operations.

const std = @import("std");
const errors = @import("../../core/error.zig");
const sys = @import("sys.zig");

const win = std.os.windows;
const DWORD = win.DWORD;
const HANDLE = win.HANDLE;
const BOOL = win.BOOL;

const file_type_pipe: DWORD = 3;

extern "kernel32" fn GetFileType(handle: HANDLE) callconv(.winapi) DWORD;
extern "kernel32" fn GetConsoleMode(handle: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleMode(handle: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetConsoleScreenBufferInfo(
    handle: HANDLE,
    info: *ConsoleScreenBufferInfo,
) callconv(.winapi) BOOL;

pub const Coord = extern struct {
    x: i16 = 0,
    y: i16 = 0,
};

pub const SmallRect = extern struct {
    left: i16 = 0,
    top: i16 = 0,
    right: i16 = 0,
    bottom: i16 = 0,
};

pub const ConsoleScreenBufferInfo = extern struct {
    size: Coord = .{},
    cursor: Coord = .{},
    attributes: u16 = 0,
    window: SmallRect = .{},
    max_window: Coord = .{},
};

comptime {
    std.debug.assert(@sizeOf(Coord) == 4);
    std.debug.assert(@sizeOf(SmallRect) == 8);
    std.debug.assert(@sizeOf(ConsoleScreenBufferInfo) == 22);
    std.debug.assert(@offsetOf(ConsoleScreenBufferInfo, "size") == 0);
    std.debug.assert(@offsetOf(ConsoleScreenBufferInfo, "cursor") == 4);
    std.debug.assert(@offsetOf(ConsoleScreenBufferInfo, "attributes") == 8);
    std.debug.assert(@offsetOf(ConsoleScreenBufferInfo, "window") == 10);
    std.debug.assert(@offsetOf(ConsoleScreenBufferInfo, "max_window") == 18);
}

pub fn validate_overlapped_named_pipe(handle: sys.Handle) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (GetFileType(handle.raw()) != file_type_pipe) return error.NotSupported;
    var io_status: win.IO_STATUS_BLOCK = undefined;
    var mode: win.FILE.MODE.INFORMATION = undefined;
    const status = win.ntdll.NtQueryInformationFile(
        handle.raw(),
        &io_status,
        @ptrCast(&mode),
        @intCast(@sizeOf(win.FILE.MODE.INFORMATION)),
        .Mode,
    );
    if (status != .SUCCESS) return error.NotSupported;
    if (mode.Mode.IO != .ASYNCHRONOUS) return error.NotSupported;
}

pub fn validate_console(handle: sys.Handle) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    var mode: DWORD = 0;
    if (!GetConsoleMode(handle.raw(), &mode).toBool()) return error.NotSupported;
}

pub fn is_console(handle: sys.Handle) bool {
    if (!handle.is_valid()) return false;
    var mode: DWORD = 0;
    return GetConsoleMode(handle.raw(), &mode).toBool();
}

pub fn get_console_mode(handle: sys.Handle) errors.Error!u32 {
    if (!handle.is_valid()) return error.InvalidArgument;
    var mode: DWORD = 0;
    if (!GetConsoleMode(handle.raw(), &mode).toBool()) {
        return sys.map_error(sys.get_last_error());
    }
    return @intCast(mode);
}

pub fn set_console_mode(handle: sys.Handle, mode: u32) errors.Error!void {
    if (!handle.is_valid()) return error.InvalidArgument;
    if (!SetConsoleMode(handle.raw(), @intCast(mode)).toBool()) {
        return sys.map_error(sys.get_last_error());
    }
}

pub fn get_console_screen_buffer_info(handle: sys.Handle) errors.Error!ConsoleScreenBufferInfo {
    if (!handle.is_valid()) return error.InvalidArgument;
    var info: ConsoleScreenBufferInfo = .{};
    if (!GetConsoleScreenBufferInfo(handle.raw(), &info).toBool()) {
        return sys.map_error(sys.get_last_error());
    }
    return info;
}
