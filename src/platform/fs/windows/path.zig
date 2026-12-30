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

const file_flag_backup_semantics: u32 = 0x0200_0000;
const file_flag_open_reparse_point: u32 = 0x0020_0000;
const open_existing: u32 = 3;
const share_all: u32 = 0x7;
const fsctl_get_reparse_point: u32 = 0x0009_00A8;
const reparse_tag_symlink: u32 = 0xA000_000C;
const reparse_tag_mount_point: u32 = 0xA000_0003;

const reparse_header_len: usize = 8;
const mount_point_path_offset: usize = 16;
const symlink_path_offset: usize = 20;
const max_reparse_buffer_len: usize = 16 * 1024;
// Windows extended-length paths top out at 32767 UTF-16 units; the longer
// stack buffer lets a truncated prefix still be decoded for the caller.
const max_final_path_units: usize = 32768;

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

pub const ReparseTarget = struct {
    units_len: usize,
    truncated: bool,
};

pub const WideConversion = struct {
    utf8_len: usize,
    truncated: bool,
};

fn fail_error(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

fn fail_code(code: u32) errors.Result {
    return .{ .failure = win_sys.failure_from_code(code) };
}

/// Copies the available prefix into the caller buffer. A complete path still
/// reports BufferTooSmall when it does not fit, and an incomplete internal
/// result never becomes a silent success.
pub fn finish_native_path(
    temp: []const u8,
    complete: bool,
    buffer: []u8,
    transferred: *u64,
) errors.Result {
    const copy_len = @min(temp.len, buffer.len);
    if (copy_len > 0) @memcpy(buffer[0..copy_len], temp[0..copy_len]);
    transferred.* = @intCast(copy_len);
    if (!complete or temp.len > buffer.len) return fail_error(error.BufferTooSmall);
    return common.ok(temp.len);
}

fn read_u16(bytes: []const u8, offset: usize) errors.Error!u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return error.InvalidArgument;
    return @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8);
}

fn read_u32(bytes: []const u8, offset: usize) errors.Error!u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.InvalidArgument;
    return @as(u32, bytes[offset]) |
        (@as(u32, bytes[offset + 1]) << 8) |
        (@as(u32, bytes[offset + 2]) << 16) |
        (@as(u32, bytes[offset + 3]) << 24);
}

fn valid_reparse_field(offset: usize, len: usize, path_bytes_len: usize) bool {
    if ((offset & 1) != 0 or (len & 1) != 0) return false;
    if (offset > path_bytes_len) return false;
    return len <= path_bytes_len - offset;
}

fn has_nt_prefix(record: []const u8, start: usize) errors.Error!bool {
    const prefix = [_]u16{ '\\', '?', '?', '\\' };
    for (prefix, 0..) |expected, index| {
        if (try read_u16(record, start + index * 2) != expected) return false;
    }
    return true;
}

/// Parses and validates a symlink or mount-point reparse record. The target is
/// copied up to the caller's unit capacity and marked truncated when the full
/// target cannot fit.
pub fn parse_reparse_target(record: []const u8, units_out: []u16) errors.Error!ReparseTarget {
    if (record.len < reparse_header_len) return error.InvalidArgument;
    const tag = try read_u32(record, 0);
    const path_offset: usize = switch (tag) {
        reparse_tag_symlink => symlink_path_offset,
        reparse_tag_mount_point => mount_point_path_offset,
        else => return error.NotSupported,
    };
    const data_len: usize = try read_u16(record, 4);
    if (data_len != record.len - reparse_header_len) return error.InvalidArgument;
    const min_data_len = path_offset - reparse_header_len;
    if (data_len < min_data_len) return error.InvalidArgument;

    const substitute_offset: usize = try read_u16(record, 8);
    const substitute_len: usize = try read_u16(record, 10);
    const print_offset: usize = try read_u16(record, 12);
    const print_len: usize = try read_u16(record, 14);
    const path_bytes_len = data_len - min_data_len;
    if (!valid_reparse_field(substitute_offset, substitute_len, path_bytes_len)) {
        return error.InvalidArgument;
    }
    if (!valid_reparse_field(print_offset, print_len, path_bytes_len)) {
        return error.InvalidArgument;
    }

    const use_print = print_len > 0;
    const target_offset = if (use_print) print_offset else substitute_offset;
    const target_len = if (use_print) print_len else substitute_len;
    if (target_len == 0) return error.InvalidArgument;
    const start = path_offset + target_offset;
    if (start > record.len or target_len > record.len - start) return error.InvalidArgument;

    var source_start = start;
    var source_units = target_len / 2;
    if (!use_print and source_units >= 4 and try has_nt_prefix(record, source_start)) {
        source_start += 8;
        source_units -= 4;
    }
    if (source_units == 0) return error.InvalidArgument;
    const copy_units = @min(source_units, units_out.len);
    var index: usize = 0;
    while (index < copy_units) : (index += 1) {
        units_out[index] = try read_u16(record, source_start + index * 2);
    }
    return .{ .units_len = copy_units, .truncated = source_units > units_out.len };
}

fn is_high_surrogate(unit: u16) bool {
    return unit >= 0xD800 and unit <= 0xDBFF;
}

/// Encodes a native UTF-16 prefix whose trailing unit may have been cut off by
/// an internal buffer. A high surrogate split at the cut is dropped so the
/// prefix stays valid UTF-8 while still reporting truncation to the caller.
pub fn convert_wide_prefix(
    units: []const u16,
    truncated: bool,
    utf8_out: []u8,
) errors.Error!usize {
    if (units.len > utf8_out.len / 3) return error.BufferTooSmall;
    var usable = units.len;
    if (truncated and usable > 0 and is_high_surrogate(units[usable - 1])) usable -= 1;
    return std.unicode.utf16LeToUtf8(utf8_out, units[0..usable]) catch return error.InvalidArgument;
}

/// Converts up to `max_units` native UTF-16 units, reporting truncation when
/// the native path exceeds the internal capacity instead of succeeding with a
/// silently shortened path.
pub fn convert_wide_path(
    units: []const u16,
    max_units: usize,
    utf8_out: []u8,
) errors.Error!WideConversion {
    const prefix_units = @min(units.len, max_units);
    const truncated = units.len > max_units;
    const utf8_len = try convert_wide_prefix(units[0..prefix_units], truncated, utf8_out);
    return .{ .utf8_len = utf8_len, .truncated = truncated };
}

pub fn readlink(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    transferred.* = 0;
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

    var reparse_buf: [max_reparse_buffer_len]u8 = undefined;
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
    const returned_len: usize = @intCast(returned);
    if (returned_len == 0 or returned_len > reparse_buf.len) return fail_error(error.InvalidArgument);

    var units_buf: [types.max_path_len]u16 = undefined;
    const target = parse_reparse_target(reparse_buf[0..returned_len], &units_buf) catch |err| {
        return fail_error(err);
    };
    var utf8_buf: [types.max_path_len * 3 + 1]u8 = undefined;
    const utf8_len = convert_wide_prefix(
        units_buf[0..target.units_len],
        target.truncated,
        &utf8_buf,
    ) catch |err| return fail_error(err);
    return finish_native_path(utf8_buf[0..utf8_len], !target.truncated, buffer, transferred);
}

fn finish_wide_path(units: []const u16, buffer: []u8, transferred: *u64) errors.Result {
    var utf8_buf: [types.max_path_len * 3 + 1]u8 = undefined;
    const conversion = convert_wide_path(units, types.max_path_len, &utf8_buf) catch |err| {
        return fail_error(err);
    };
    const normalized = nt_path.normalize_in_place(utf8_buf[0..conversion.utf8_len]);
    return finish_native_path(normalized, !conversion.truncated, buffer, transferred);
}

fn realpath_long(handle: Handle, buffer: []u8, transferred: *u64) errors.Result {
    var wide_buf: [max_final_path_units]Wchar = undefined;
    const length = GetFinalPathNameByHandleW(handle, &wide_buf, @intCast(wide_buf.len), 0);
    if (length == 0) return fail_code(win_sys.get_last_error());
    if (length >= wide_buf.len) return fail_error(error.BufferTooSmall);
    return finish_wide_path(wide_buf[0..@intCast(length)], buffer, transferred);
}

pub fn realpath(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    transferred.* = 0;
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
    if (length >= wide_buf.len) return realpath_long(handle, buffer, transferred);
    return finish_wide_path(wide_buf[0..@intCast(length)], buffer, transferred);
}
