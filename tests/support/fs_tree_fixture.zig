//! Test fixtures for native Windows junctions and reparse record seams.

const std = @import("std");
const builtin = @import("builtin");

pub const reparse_tag_mount_point: u32 = 0xA000_0003;
pub const reparse_tag_symlink: u32 = 0xA000_000C;

pub fn ascii_units(comptime text: []const u8) [text.len]u16 {
    var units: [text.len]u16 = undefined;
    for (text, 0..) |byte, index| units[index] = byte;
    return units;
}

pub fn write_u16_le(bytes: []u8, offset: usize, value: u16) void {
    std.debug.assert(offset + 2 <= bytes.len);
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
}

pub fn write_u32_le(bytes: []u8, offset: usize, value: u32) void {
    std.debug.assert(offset + 4 <= bytes.len);
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
    bytes[offset + 2] = @truncate(value >> 16);
    bytes[offset + 3] = @truncate(value >> 24);
}

pub fn build_reparse_record(
    record: []u8,
    tag: u32,
    substitute_units: []const u16,
    print_units: []const u16,
) !usize {
    const path_base: usize = if (tag == reparse_tag_symlink) 20 else 16;
    const substitute_bytes = substitute_units.len * 2;
    const print_offset = substitute_bytes + 2;
    const print_bytes = print_units.len * 2;
    const path_bytes_len = print_offset + print_bytes + 2;
    const total_len = path_base + path_bytes_len;
    if (total_len > record.len or total_len - 8 > std.math.maxInt(u16)) return error.RecordTooLarge;
    @memset(record[0..total_len], 0);
    write_u32_le(record, 0, tag);
    write_u16_le(record, 4, @intCast(total_len - 8));
    write_u16_le(record, 8, 0);
    write_u16_le(record, 10, @intCast(substitute_bytes));
    write_u16_le(record, 12, @intCast(print_offset));
    write_u16_le(record, 14, @intCast(print_bytes));
    var offset = path_base;
    for (substitute_units) |unit| {
        write_u16_le(record, offset, unit);
        offset += 2;
    }
    offset = path_base + print_offset;
    for (print_units) |unit| {
        write_u16_le(record, offset, unit);
        offset += 2;
    }
    return total_len;
}

pub fn create_junction(link_path: []const u8, target_path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        return create_junction_windows(link_path, target_path);
    }
    return error.NotSupported;
}

pub fn remove_junction(link_path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) return remove_junction_windows(link_path);
    return error.NotSupported;
}

const Windows = if (builtin.os.tag == .windows) struct {
    const Handle = *anyopaque;
    const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

    extern "kernel32" fn CreateFileW(
        file_name: [*:0]const u16,
        desired_access: u32,
        share_mode: u32,
        security_attributes: ?*anyopaque,
        creation_disposition: u32,
        flags_and_attributes: u32,
        template_file: ?Handle,
    ) callconv(.winapi) Handle;
    extern "kernel32" fn DeviceIoControl(
        device: Handle,
        control_code: u32,
        in_buffer: ?*const anyopaque,
        in_size: u32,
        out_buffer: ?*anyopaque,
        out_size: u32,
        bytes_returned: ?*u32,
        overlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) c_int;
    extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    const generic_write: u32 = 0x4000_0000;
    const open_existing: u32 = 3;
    const share_all: u32 = 0x7;
    const directory_flags: u32 = 0x0220_0000;
    const fsctl_set_reparse_point: u32 = 0x0009_00A4;

    fn null_terminated(path: []const u8, buffer: []u16) ![*:0]const u16 {
        if (buffer.len < 2 or path.len == 0) return error.InvalidArgument;
        const units = std.unicode.utf8ToUtf16Le(buffer[0 .. buffer.len - 1], path) catch {
            return error.InvalidArgument;
        };
        buffer[units] = 0;
        return @ptrCast(buffer.ptr);
    }
} else struct {};

fn create_junction_windows(link_path: []const u8, target_path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        var link_buf: [4096]u16 = undefined;
        const link_z = try Windows.null_terminated(link_path, &link_buf);
        var target_buf: [4096]u16 = undefined;
        const target_units = std.unicode.utf8ToUtf16Le(target_buf[0..], target_path) catch {
            return error.InvalidArgument;
        };
        var substitute_buf: [4100]u16 = undefined;
        const substitute_prefix = [_]u16{ '\\', '?', '?', '\\' };
        @memcpy(substitute_buf[0..substitute_prefix.len], &substitute_prefix);
        const substitute_data = substitute_buf[substitute_prefix.len .. substitute_prefix.len + target_units];
        @memcpy(substitute_data, target_buf[0..target_units]);
        const substitute_units = substitute_buf[0 .. substitute_prefix.len + target_units];

        var record: [16 * 1024]u8 = undefined;
        const record_len = try build_reparse_record(
            &record,
            reparse_tag_mount_point,
            substitute_units,
            target_buf[0..target_units],
        );
        const handle = Windows.CreateFileW(
            link_z,
            Windows.generic_write,
            Windows.share_all,
            null,
            Windows.open_existing,
            Windows.directory_flags,
            null,
        );
        if (@intFromPtr(handle) == std.math.maxInt(usize)) return error.JunctionCreateFailed;
        defer _ = Windows.CloseHandle(handle);
        var returned: u32 = 0;
        const result = Windows.DeviceIoControl(
            handle,
            Windows.fsctl_set_reparse_point,
            &record,
            @intCast(record_len),
            null,
            0,
            &returned,
            null,
        );
        if (result == 0) return error.JunctionCreateFailed;
    }
}

fn remove_junction_windows(link_path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        var link_buf: [4096]u16 = undefined;
        const link_z = try Windows.null_terminated(link_path, &link_buf);
        if (Windows.RemoveDirectoryW(link_z) == 0) return error.JunctionRemoveFailed;
    }
}
