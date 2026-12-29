//! Native Windows filesystem helpers for the filesystem worker path.
//!
//! Kernel32 calls run on the caller-supplied executor worker. Handles and
//! paths stay caller-owned or stack-bounded; no temporary heap allocation is
//! used.

const std = @import("std");
const errors = @import("../../../core/error.zig");
const posix = @import("../../posix.zig");
const types = @import("../types.zig");
const win_sys = @import("../../windows/sys.zig");

pub const Handle = *anyopaque;
pub const Dword = u32;
pub const Bool = c_int;
pub const Wchar = u16;
const invalid_attributes: u32 = 0xffff_ffff;

const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

const error_io_pending: u32 = 997;
const error_invalid_parameter: u32 = 87;

const file_attribute_readonly: u32 = 0x1;
const file_attribute_directory: u32 = 0x10;
const file_attribute_normal: u32 = 0x80;
const file_attribute_reparse_point: u32 = 0x400;
const file_flag_backup_semantics: u32 = 0x0200_0000;
const file_flag_overlapped: u32 = 0x4000_0000;

const generic_read: u32 = 0x8000_0000;
const generic_write: u32 = 0x4000_0000;
const file_read_data: u32 = 0x1;
const file_write_data: u32 = 0x2;
const file_execute: u32 = 0x20;
const file_write_attributes: u32 = 0x100;
const share_all: u32 = 0x7;

const create_new: u32 = 1;
const create_always: u32 = 2;
const open_existing: u32 = 3;
const open_always: u32 = 4;
const truncate_existing: u32 = 5;

const movefile_replace_existing: u32 = 0x1;
const file_type_unknown: u32 = 0;
const file_type_disk: u32 = 1;
const file_type_char: u32 = 2;
const file_type_pipe: u32 = 3;
const file_info_class_end_of_file: u32 = 6;

pub const FileTime = extern struct {
    low: u32 = 0,
    high: u32 = 0,
};

const Win32FileAttributeData = extern struct {
    file_attributes: u32 = 0,
    creation_time: FileTime = .{},
    last_access_time: FileTime = .{},
    last_write_time: FileTime = .{},
    file_size_high: u32 = 0,
    file_size_low: u32 = 0,
};

const ByHandleFileInformation = extern struct {
    file_attributes: u32,
    creation_time: FileTime,
    last_access_time: FileTime,
    last_write_time: FileTime,
    volume_serial_number: u32,
    file_size_high: u32,
    file_size_low: u32,
    number_of_links: u32,
    file_index_high: u32,
    file_index_low: u32,
};

comptime {
    std.debug.assert(@sizeOf(ByHandleFileInformation) == 52);
    std.debug.assert(@offsetOf(ByHandleFileInformation, "volume_serial_number") == 28);
    std.debug.assert(@offsetOf(ByHandleFileInformation, "file_index_low") == 48);
}

extern "kernel32" fn CreateFileW(
    file_name: [*:0]const Wchar,
    desired_access: Dword,
    share_mode: Dword,
    security_attributes: ?*anyopaque,
    creation_disposition: Dword,
    flags_and_attributes: Dword,
    template_file: ?Handle,
) callconv(.winapi) Handle;

extern "kernel32" fn ReadFile(
    handle: Handle,
    buffer: [*]u8,
    bytes_to_read: Dword,
    bytes_read: ?*Dword,
    overlapped: ?*win_sys.Overlapped,
) callconv(.winapi) Bool;

extern "kernel32" fn WriteFile(
    handle: Handle,
    buffer: [*]const u8,
    bytes_to_write: Dword,
    bytes_written: ?*Dword,
    overlapped: ?*win_sys.Overlapped,
) callconv(.winapi) Bool;

extern "kernel32" fn GetOverlappedResult(
    handle: Handle,
    overlapped: *win_sys.Overlapped,
    bytes_transferred: *Dword,
    wait: Bool,
) callconv(.winapi) Bool;

extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) Bool;

extern "kernel32" fn GetFileAttributesW(file_name: [*:0]const Wchar) callconv(.winapi) Dword;

extern "kernel32" fn SetFileAttributesW(file_name: [*:0]const Wchar, attributes: Dword) callconv(.winapi) Bool;

extern "kernel32" fn GetFileAttributesExW(
    file_name: [*:0]const Wchar,
    info_level: u32,
    info: *Win32FileAttributeData,
) callconv(.winapi) Bool;

extern "kernel32" fn GetFileInformationByHandle(
    file: Handle,
    info: *ByHandleFileInformation,
) callconv(.winapi) Bool;

extern "kernel32" fn GetFileType(file: Handle) callconv(.winapi) Dword;
extern "kernel32" fn SetLastError(code: Dword) callconv(.winapi) void;

extern "kernel32" fn SetFileInformationByHandle(
    file: Handle,
    info_class: Dword,
    info: *const anyopaque,
    info_size: Dword,
) callconv(.winapi) Bool;

extern "kernel32" fn SetFileTime(
    handle: Handle,
    creation_time: ?*const FileTime,
    access_time: ?*const FileTime,
    write_time: ?*const FileTime,
) callconv(.winapi) Bool;

extern "kernel32" fn CreateHardLinkW(
    file_name: [*:0]const Wchar,
    existing_file_name: [*:0]const Wchar,
    security_attributes: ?*anyopaque,
) callconv(.winapi) Bool;

extern "kernel32" fn CreateDirectoryW(
    path_name: [*:0]const Wchar,
    security_attributes: ?*anyopaque,
) callconv(.winapi) Bool;

extern "kernel32" fn MoveFileExW(
    existing_file_name: [*:0]const Wchar,
    new_file_name: [*:0]const Wchar,
    flags: Dword,
) callconv(.winapi) Bool;

extern "kernel32" fn DeleteFileW(file_name: [*:0]const Wchar) callconv(.winapi) Bool;

pub const File = struct {
    raw_value: ?Handle = invalid_handle,

    pub const invalid: File = .{};

    pub fn is_valid(self: File) bool {
        const raw_ptr = self.raw_value orelse return false;
        const value = @intFromPtr(raw_ptr);
        return value != 0 and value != std.math.maxInt(usize);
    }

    pub fn raw(self: File) ?Handle {
        return self.raw_value;
    }

    pub fn posix_fd(self: File) ?posix.Fd {
        _ = self;
        return null;
    }

    pub fn from_posix(fd: posix.Fd) File {
        _ = fd;
        return .invalid;
    }
};

pub fn supports_operation(op: types.Op) bool {
    return op != .chown;
}

pub fn ok(amount: u64) errors.Result {
    return .{ .progress = .{ .amount = amount } };
}

pub fn fail_error(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

pub fn fail_code(code: u32) errors.Result {
    return .{ .failure = win_sys.failure_from_code(code) };
}

pub fn wpath(path: []const u8, buf: *[types.max_path_len + 1]Wchar) errors.Error![*:0]const Wchar {
    try types.validate_path(path);
    const len = std.unicode.utf8ToUtf16Le(buf[0..types.max_path_len], path) catch return error.InvalidArgument;
    buf[len] = 0;
    return @ptrCast(&buf[0]);
}

pub fn close_handle(handle: Handle) void {
    _ = CloseHandle(handle);
}

fn filetime_from_ns(ns: i64) ?FileTime {
    const unix_epoch_ticks: i128 = 116_444_736_000_000_000;
    const ticks = @divFloor(@as(i128, ns), 100) + unix_epoch_ticks;
    if (ticks < 0 or ticks > std.math.maxInt(u64)) return null;
    const value: u64 = @intCast(ticks);
    return .{ .low = @truncate(value), .high = @truncate(value >> 32) };
}

fn filetime_to_ns(value: FileTime) i64 {
    const ticks: i128 = @intCast((@as(u64, value.high) << 32) | value.low);
    const ns = ticks * 100 - 11_644_473_600_000_000_000;
    if (ns < std.math.minInt(i64)) return std.math.minInt(i64);
    if (ns > std.math.maxInt(i64)) return std.math.maxInt(i64);
    return @intCast(ns);
}

pub fn open_handle(
    path_z: [*:0]const Wchar,
    desired_access: u32,
    disposition: u32,
    flags: u32,
) errors.Result {
    const handle = CreateFileW(path_z, desired_access, share_all, null, disposition, flags, null);
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return fail_code(win_sys.get_last_error());
    return .{ .progress = .{ .amount = @intFromPtr(handle) } };
}

pub fn open(path: []const u8, options: types.OpenOptions, file_out: *File) errors.Result {
    options.validate() catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    const desired_access = (if (options.read) generic_read else 0) |
        (if (options.write) generic_write else 0);
    const disposition = if (options.exclusive)
        create_new
    else if (options.create and options.truncate)
        create_always
    else if (options.create)
        open_always
    else if (options.truncate)
        truncate_existing
    else
        open_existing;
    const result = open_handle(
        path_z,
        desired_access,
        disposition,
        file_attribute_normal | file_flag_overlapped,
    );
    switch (result) {
        .progress => |progress| {
            file_out.* = .{ .raw_value = @ptrFromInt(@as(usize, @intCast(progress.amount))) };
            return ok(0);
        },
        .failure => return result,
    }
}

pub fn close(file: File) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    const handle = file.raw_value.?;
    if (CloseHandle(handle) == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}

pub fn overlapped_offset(offset: u64) win_sys.Overlapped {
    return .{
        .Offset = @truncate(offset),
        .OffsetHigh = @truncate(offset >> 32),
    };
}

pub fn decode_overlapped_io(
    handle: Handle,
    overlapped: *win_sys.Overlapped,
    immediate: Bool,
) errors.Result {
    if (immediate == 0) {
        const code = win_sys.get_last_error();
        if (code != error_io_pending) return fail_code(code);
    }
    var transferred: Dword = 0;
    if (GetOverlappedResult(handle, overlapped, &transferred, 1) == 0) {
        return fail_code(win_sys.get_last_error());
    }
    return ok(transferred);
}

pub fn read(file: File, buffer: []u8, offset: u64) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (buffer.len == 0) return fail_error(error.BufferTooSmall);
    if (buffer.len > std.math.maxInt(Dword)) return fail_error(error.InvalidArgument);
    const handle = file.raw_value.?;
    var overlapped = overlapped_offset(offset);
    const immediate = ReadFile(handle, buffer.ptr, @intCast(buffer.len), null, &overlapped);
    return decode_overlapped_io(handle, &overlapped, immediate);
}

pub fn write(file: File, buffer: []const u8, offset: u64) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (buffer.len == 0) return fail_error(error.InvalidArgument);
    if (buffer.len > std.math.maxInt(Dword)) return fail_error(error.InvalidArgument);
    const handle = file.raw_value.?;
    var overlapped = overlapped_offset(offset);
    const immediate = WriteFile(handle, buffer.ptr, @intCast(buffer.len), null, &overlapped);
    return decode_overlapped_io(handle, &overlapped, immediate);
}

pub fn stat(path: []const u8, stat_out: *types.Stat) errors.Result {
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    var info: Win32FileAttributeData = .{};
    if (GetFileAttributesExW(path_z, 0, &info) == 0) return fail_code(win_sys.get_last_error());
    const size = (@as(u64, info.file_size_high) << 32) | info.file_size_low;
    const kind: types.FileKind = if ((info.file_attributes & file_attribute_directory) != 0)
        .directory
    else if ((info.file_attributes & file_attribute_reparse_point) != 0)
        .symlink
    else
        .file;
    const mode: u32 = if ((info.file_attributes & file_attribute_readonly) != 0) 0o444 else 0o644;
    stat_out.* = .{
        .size = size,
        .mode = mode,
        .kind = kind,
        .atime_ns = filetime_to_ns(info.last_access_time),
        .mtime_ns = filetime_to_ns(info.last_write_time),
        .ctime_ns = filetime_to_ns(info.creation_time),
    };
    return ok(0);
}

pub const FileInfo = struct {
    kind: types.FileKind = .unknown,
    size: u64 = 0,
    volume: u32 = 0,
    index: u64 = 0,
};

/// Reads metadata and stable identity for an open handle.
pub fn file_info(file: File, info: *FileInfo) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    const handle = file.raw_value.?;
    // GetFileType returns FILE_TYPE_UNKNOWN for both failure and unknown types;
    // clear the last error first so only a fresh error is treated as failure.
    SetLastError(0);
    const file_type = GetFileType(handle);
    if (file_type == file_type_unknown) {
        const code = win_sys.get_last_error();
        if (code != 0) return fail_code(code);
    }
    if (file_type != file_type_disk) {
        const kind: types.FileKind = if (file_type == file_type_char)
            .character_device
        else if (file_type == file_type_pipe)
            .fifo
        else
            .unknown;
        info.* = .{ .kind = kind };
        return ok(0);
    }
    var raw: ByHandleFileInformation = undefined;
    if (GetFileInformationByHandle(handle, &raw) == 0) {
        return fail_code(win_sys.get_last_error());
    }
    const attributes = raw.file_attributes;
    const kind: types.FileKind = if ((attributes & file_attribute_reparse_point) != 0)
        .symlink
    else if ((attributes & file_attribute_directory) != 0)
        .directory
    else
        .file;
    info.* = .{
        .kind = kind,
        .size = (@as(u64, raw.file_size_high) << 32) | raw.file_size_low,
        .volume = raw.volume_serial_number,
        .index = (@as(u64, raw.file_index_high) << 32) | raw.file_index_low,
    };
    return ok(0);
}

pub fn truncate_zero(file: File) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    const handle = file.raw_value.?;
    var end_of_file: i64 = 0;
    const result = SetFileInformationByHandle(
        handle,
        file_info_class_end_of_file,
        @ptrCast(&end_of_file),
        @sizeOf(i64),
    );
    if (result == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}

pub fn access(path: []const u8, options: types.AccessOptions) errors.Result {
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    var desired_access: u32 = 0;
    if (options.read) desired_access |= file_read_data;
    if (options.write) desired_access |= file_write_data;
    if (options.execute) desired_access |= file_execute;
    if (desired_access == 0) {
        const attributes = GetFileAttributesW(path_z);
        if (attributes == invalid_attributes) return fail_code(win_sys.get_last_error());
        return ok(0);
    }
    // Opening with the requested data rights lets Windows evaluate the file's
    // ACL and read-only attribute for read, write, and execute probes.
    const result = open_handle(
        path_z,
        desired_access,
        open_existing,
        file_flag_backup_semantics,
    );
    switch (result) {
        .progress => |progress| {
            const handle: Handle = @ptrFromInt(@as(usize, @intCast(progress.amount)));
            close_handle(handle);
            return ok(0);
        },
        .failure => return result,
    }
}

pub fn chmod(path: []const u8, mode: u32) errors.Result {
    types.validate_mode(mode) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    var attributes = GetFileAttributesW(path_z);
    if (attributes == invalid_attributes) return fail_code(win_sys.get_last_error());
    const owner_write = (mode & 0o200) != 0;
    if (owner_write) {
        attributes &= ~file_attribute_readonly;
    } else {
        attributes |= file_attribute_readonly;
    }
    if (SetFileAttributesW(path_z, attributes) == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}

pub fn chown(path: []const u8, uid: u32, gid: u32) errors.Result {
    _ = path;
    _ = uid;
    _ = gid;
    return fail_error(error.NotSupported);
}

pub fn utime(path: []const u8, timestamps: types.Timestamps) errors.Result {
    types.validate_timestamps(timestamps) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    const result = open_handle(
        path_z,
        file_write_attributes,
        open_existing,
        file_flag_backup_semantics,
    );
    const raw = switch (result) {
        .progress => |progress| @as(Handle, @ptrFromInt(@as(usize, @intCast(progress.amount)))),
        .failure => return result,
    };
    defer close_handle(raw);
    var atime_time: FileTime = .{};
    var mtime_time: FileTime = .{};
    var atime_ptr: ?*const FileTime = null;
    var mtime_ptr: ?*const FileTime = null;
    if (timestamps.atime) |value| {
        const ns = types.timestamp_ns(value.sec, value.nsec);
        atime_time = filetime_from_ns(ns) orelse return fail_code(error_invalid_parameter);
        atime_ptr = &atime_time;
    }
    if (timestamps.mtime) |value| {
        const ns = types.timestamp_ns(value.sec, value.nsec);
        mtime_time = filetime_from_ns(ns) orelse return fail_code(error_invalid_parameter);
        mtime_ptr = &mtime_time;
    }
    if (SetFileTime(raw, null, atime_ptr, mtime_ptr) == 0) {
        return fail_code(win_sys.get_last_error());
    }
    return ok(0);
}

pub fn link(existing_path: []const u8, new_path: []const u8) errors.Result {
    var existing_buf: [types.max_path_len + 1]Wchar = undefined;
    var new_buf: [types.max_path_len + 1]Wchar = undefined;
    const existing_z = wpath(existing_path, &existing_buf) catch |err| return fail_error(err);
    const new_z = wpath(new_path, &new_buf) catch |err| return fail_error(err);
    if (CreateHardLinkW(new_z, existing_z, null) == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}

pub fn mkdir(path: []const u8, mode: u32) errors.Result {
    types.validate_mode(mode) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    if (CreateDirectoryW(path_z, null) == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}

pub fn rename(old_path: []const u8, new_path: []const u8) errors.Result {
    var old_buf: [types.max_path_len + 1]Wchar = undefined;
    var new_buf: [types.max_path_len + 1]Wchar = undefined;
    const old_z = wpath(old_path, &old_buf) catch |err| return fail_error(err);
    const new_z = wpath(new_path, &new_buf) catch |err| return fail_error(err);
    if (MoveFileExW(old_z, new_z, movefile_replace_existing) == 0) {
        return fail_code(win_sys.get_last_error());
    }
    return ok(0);
}

pub fn unlink(path: []const u8) errors.Result {
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = wpath(path, &path_buf) catch |err| return fail_error(err);
    if (DeleteFileW(path_z) == 0) return fail_code(win_sys.get_last_error());
    return ok(0);
}
