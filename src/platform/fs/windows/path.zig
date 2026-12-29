//! Windows readlink and realpath helpers for reparse points and final paths.

const std = @import("std");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");
const nt_path = @import("nt_path.zig");
const win_sys = @import("../../windows/sys.zig");

const Handle = *anyopaque;
const Dword = u32;
const Bool = c_int;
const Wchar = u16;

const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));
const file_flag_backup_semantics: u32 = 0x0200_0000;
const file_flag_open_reparse_point: u32 = 0x0020_0000;
const open_existing: u32 = 3;
const share_all: u32 = 0x7;
const fsctl_get_reparse_point: u32 = 0x0009_00A8;
const reparse_tag_symlink: u32 = 0xA000_000C;
const reparse_tag_mount_point: u32 = 0xA000_0003;

extern "kernel32" fn CreateFileW(
    file_name: [*:0]const Wchar,
    desired_access: Dword,
    share_mode: Dword,
    security_attributes: ?*anyopaque,
    creation_disposition: Dword,
    flags_and_attributes: Dword,
    template_file: ?Handle,
) callconv(.winapi) Handle;
extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) Bool;
extern "kernel32" fn GetFinalPathNameByHandleW(
    handle: Handle,
    file_path: [*]Wchar,
    path_len: Dword,
    flags: Dword,
) callconv(.winapi) Dword;
extern "kernel32" fn DeviceIoControl(
    device: Handle,
    control_code: Dword,
    in_buffer: ?*anyopaque,
    in_size: Dword,
    out_buffer: [*]u8,
    out_size: Dword,
    bytes_returned: *Dword,
    overlapped: ?*anyopaque,
) callconv(.winapi) Bool;

fn fail_error(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

fn fail_code(code: u32) errors.Result {
    return .{ .failure = win_sys.failure_from_code(code) };
}

fn finish_path(temp: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    const copy_len = @min(temp.len, buffer.len);
    if (copy_len > 0) @memcpy(buffer[0..copy_len], temp[0..copy_len]);
    transferred.* = copy_len;
    if (temp.len > buffer.len) return fail_error(error.BufferTooSmall);
    return common.ok(temp.len);
}

fn read_u16(bytes: []const u8, offset: usize) errors.Error!u16 {
    if (offset + 2 > bytes.len) return error.InvalidArgument;
    return @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8);
}

fn read_u32(bytes: []const u8, offset: usize) errors.Error!u32 {
    if (offset + 4 > bytes.len) return error.InvalidArgument;
    return @as(u32, bytes[offset]) |
        (@as(u32, bytes[offset + 1]) << 8) |
        (@as(u32, bytes[offset + 2]) << 16) |
        (@as(u32, bytes[offset + 3]) << 24);
}

pub fn readlink(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = common.wpath(path, &path_buf) catch |err| return fail_error(err);
    const handle = CreateFileW(
        path_z,
        0,
        share_all,
        null,
        open_existing,
        file_flag_backup_semantics | file_flag_open_reparse_point,
        null,
    );
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return fail_code(win_sys.get_last_error());
    defer _ = CloseHandle(handle);

    var reparse_buf: [16 * 1024]u8 = undefined;
    var returned: Dword = 0;
    if (DeviceIoControl(
        handle,
        fsctl_get_reparse_point,
        null,
        0,
        &reparse_buf,
        @intCast(reparse_buf.len),
        &returned,
        null,
    ) == 0) {
        return fail_code(win_sys.get_last_error());
    }
    const bytes = reparse_buf[0..returned];
    const tag = read_u32(bytes, 0) catch |err| return fail_error(err);
    var path_offset: usize = 0;
    if (tag == reparse_tag_symlink) {
        path_offset = 20;
    } else if (tag == reparse_tag_mount_point) {
        path_offset = 16;
    } else {
        return fail_error(error.NotSupported);
    }
    const substitute_offset: usize = read_u16(bytes, 8) catch |err| return fail_error(err);
    const substitute_len: usize = read_u16(bytes, 10) catch |err| return fail_error(err);
    const print_offset: usize = read_u16(bytes, 12) catch |err| return fail_error(err);
    const print_len: usize = read_u16(bytes, 14) catch |err| return fail_error(err);
    var target_offset = substitute_offset;
    var target_len = substitute_len;
    if (print_len > 0) {
        target_offset = print_offset;
        target_len = print_len;
    }
    const start = path_offset + target_offset;
    if (start + target_len > bytes.len) return fail_error(error.InvalidArgument);
    if ((target_len & 1) != 0) return fail_error(error.InvalidArgument);
    const unit_count = target_len / 2;
    if (unit_count > types.max_path_len) return fail_error(error.BufferTooSmall);
    var units_buf: [types.max_path_len + 1]u16 = undefined;
    var unit_index: usize = 0;
    while (unit_index < unit_count) : (unit_index += 1) {
        units_buf[unit_index] = read_u16(bytes, start + unit_index * 2) catch |err| {
            return fail_error(err);
        };
    }
    var units: []const u16 = units_buf[0..unit_count];
    if (target_len == substitute_len and units.len >= 4 and
        units[0] == '\\' and units[1] == '?' and units[2] == '?' and units[3] == '\\')
    {
        units = units[4..];
    }
    var utf8_buf: [types.max_path_len * 3 + 1]u8 = undefined;
    const utf8_len = std.unicode.utf16LeToUtf8(&utf8_buf, units) catch {
        return fail_error(error.InvalidArgument);
    };
    return finish_path(utf8_buf[0..utf8_len], buffer, transferred);
}

pub fn realpath(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    var path_buf: [types.max_path_len + 1]Wchar = undefined;
    const path_z = common.wpath(path, &path_buf) catch |err| return fail_error(err);
    const handle = CreateFileW(
        path_z,
        0,
        share_all,
        null,
        open_existing,
        file_flag_backup_semantics,
        null,
    );
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return fail_code(win_sys.get_last_error());
    defer _ = CloseHandle(handle);

    var wide_buf: [types.max_path_len + 1]Wchar = undefined;
    const length = GetFinalPathNameByHandleW(handle, &wide_buf, @intCast(wide_buf.len), 0);
    if (length == 0) return fail_code(win_sys.get_last_error());
    if (length >= wide_buf.len) return fail_error(error.BufferTooSmall);
    var utf8_buf: [types.max_path_len * 3 + 1]u8 = undefined;
    const utf8_len = std.unicode.utf16LeToUtf8(&utf8_buf, wide_buf[0..length]) catch {
        return fail_error(error.InvalidArgument);
    };
    const normalized = nt_path.normalize_in_place(utf8_buf[0..utf8_len]);
    return finish_path(normalized, buffer, transferred);
}
