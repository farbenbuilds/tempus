//! Windows bounded recursive directory walk with caller-owned path and entry storage.

const std = @import("std");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");
const win_sys = @import("../../windows/sys.zig");

const Handle = *anyopaque;
const Dword = u32;
const Bool = c_int;
const Wchar = u16;

const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));
const unpacked_invalid_attributes: u32 = 0xffff_ffff;
const file_attribute_directory: u32 = 0x10;
const file_attribute_reparse: u32 = 0x400;
const error_file_not_found: u32 = 2;
const error_no_more_files: u32 = 18;

const FindDataW = extern struct {
    attributes: u32,
    creation_time: common.FileTime,
    access_time: common.FileTime,
    write_time: common.FileTime,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    file_name: [260]u16,
    alternate_name: [14]u16,
};

comptime {
    std.debug.assert(@offsetOf(FindDataW, "file_name") == 44);
    std.debug.assert(@offsetOf(FindDataW, "alternate_name") == 564);
    std.debug.assert(@sizeOf(FindDataW) == 592);
}

extern "kernel32" fn FindFirstFileW(pattern: [*:0]const Wchar, data: *FindDataW) callconv(.winapi) Handle;
extern "kernel32" fn FindNextFileW(handle: Handle, data: *FindDataW) callconv(.winapi) Bool;
extern "kernel32" fn FindClose(handle: Handle) callconv(.winapi) Bool;
extern "kernel32" fn GetFileAttributesW(file_name: [*:0]const Wchar) callconv(.winapi) Dword;

const Frame = struct {
    handle: Handle,
    depth: u16,
    path_len: usize,
    wide_len: usize,
    pending: bool,
    find_data: FindDataW,
};

fn fail_error(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

fn fail_code(code: u32) errors.Result {
    return .{ .failure = win_sys.failure_from_code(code) };
}

fn ok(amount: u64) errors.Result {
    return .{ .progress = .{ .amount = amount } };
}

fn path_basename(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) : (end -= 1) {}
    var index = end;
    while (index > 0) : (index -= 1) {
        if (path[index - 1] == '/' or path[index - 1] == '\\') return path[index..end];
    }
    return path[0..end];
}

fn append_entry(
    path: []const u8,
    kind: types.FileKind,
    depth: u16,
    path_buffer: []u8,
    path_used: *usize,
    entries: []types.WalkEntry,
    entry_count: *usize,
) errors.Result {
    if (entry_count.* >= entries.len) return fail_error(error.BufferTooSmall);
    if (path_used.* + path.len > path_buffer.len) return fail_error(error.BufferTooSmall);
    const start = path_used.*;
    @memcpy(path_buffer[start .. start + path.len], path);
    const stored = path_buffer[start .. start + path.len];
    entries[entry_count.*] = .{
        .path = stored,
        .name = path_basename(stored),
        .kind = kind,
        .depth = depth,
    };
    path_used.* = start + path.len;
    entry_count.* += 1;
    return ok(0);
}

fn append_child_utf8(scratch: []u8, parent_len: usize, name: []const u8) errors.Error!usize {
    const needs_separator = parent_len > 0 and scratch[parent_len - 1] != '\\' and
        scratch[parent_len - 1] != '/';
    const extra: usize = @intFromBool(needs_separator);
    const child_len = parent_len + extra + name.len;
    if (child_len > types.max_path_len or child_len >= scratch.len) return error.BufferTooSmall;
    var offset = parent_len;
    if (needs_separator) {
        scratch[offset] = '\\';
        offset += 1;
    }
    @memcpy(scratch[offset .. offset + name.len], name);
    scratch[child_len] = 0;
    return child_len;
}

fn append_child_wide(
    wide_path: []u16,
    parent_len: usize,
    name: []const u16,
) errors.Error!usize {
    const needs_separator = parent_len > 0 and wide_path[parent_len - 1] != '\\' and
        wide_path[parent_len - 1] != '/';
    const extra: usize = @intFromBool(needs_separator);
    const child_len = parent_len + extra + name.len;
    if (child_len > types.max_path_len or child_len + 1 > wide_path.len) {
        return error.BufferTooSmall;
    }
    var offset = parent_len;
    if (needs_separator) {
        wide_path[offset] = '\\';
        offset += 1;
    }
    @memcpy(wide_path[offset .. offset + name.len], name);
    wide_path[child_len] = 0;
    return child_len;
}

fn build_pattern(
    wide_path: []const u16,
    path_len: usize,
    pattern: *[types.max_path_len + 3]u16,
) errors.Error![*:0]const Wchar {
    if (path_len + 3 > pattern.len) return error.BufferTooSmall;
    @memcpy(pattern[0..path_len], wide_path[0..path_len]);
    var offset = path_len;
    if (offset == 0 or (pattern[offset - 1] != '\\' and pattern[offset - 1] != '/')) {
        pattern[offset] = '\\';
        offset += 1;
    }
    pattern[offset] = '*';
    offset += 1;
    pattern[offset] = 0;
    return @ptrCast(&pattern[0]);
}

pub fn bounded_name_units(units: []const u16) errors.Error![]const u16 {
    const end = std.mem.indexOfScalar(u16, units, 0) orelse return error.InvalidArgument;
    if (end == 0) return error.InvalidArgument;
    return units[0..end];
}

fn find_name_units(data: *const FindDataW) errors.Error![]const u16 {
    return bounded_name_units(data.file_name[0..]);
}

fn is_dot_entry(name: []const u16) bool {
    if (name.len == 1 and name[0] == '.') return true;
    return name.len == 2 and name[0] == '.' and name[1] == '.';
}

pub fn walk(
    root: []const u8,
    path_buffer: []u8,
    entries: []types.WalkEntry,
    scratch: []u8,
    options: types.WalkOptions,
    entry_count: *usize,
    path_bytes: *usize,
) errors.Result {
    options.validate() catch |err| return fail_error(err);
    types.validate_path(root) catch |err| return fail_error(err);
    if (path_buffer.len == 0 or entries.len == 0) return fail_error(error.BufferTooSmall);
    if (scratch.len <= root.len) return fail_error(error.BufferTooSmall);
    entry_count.* = 0;
    path_bytes.* = 0;
    @memcpy(scratch[0..root.len], root);
    scratch[root.len] = 0;

    var root_buf: [types.max_path_len + 1]Wchar = undefined;
    const root_z = common.wpath(root, &root_buf) catch |err| return fail_error(err);
    const attributes = GetFileAttributesW(root_z);
    if (attributes == unpacked_invalid_attributes) return fail_code(win_sys.get_last_error());
    if ((attributes & file_attribute_directory) == 0) return fail_error(error.InvalidArgument);

    if (options.include_root) {
        const root_result = append_entry(
            scratch[0..root.len],
            .directory,
            0,
            path_buffer,
            path_bytes,
            entries,
            entry_count,
        );
        switch (root_result) {
            .failure => return root_result,
            .progress => {},
        }
    }

    var wide_path: [types.max_path_len + 1]u16 = undefined;
    const wide_len = std.unicode.utf8ToUtf16Le(&wide_path, root) catch {
        return fail_error(error.InvalidArgument);
    };
    wide_path[wide_len] = 0;
    var pattern_buf: [types.max_path_len + 3]u16 = undefined;
    const root_pattern = build_pattern(&wide_path, wide_len, &pattern_buf) catch |err| {
        return fail_error(err);
    };

    var frames: [types.max_walk_depth + 1]Frame = undefined;
    var root_data: FindDataW = undefined;
    const root_handle = FindFirstFileW(root_pattern, &root_data);
    var open_count: usize = 0;
    if (@intFromPtr(root_handle) != std.math.maxInt(usize)) {
        frames[0] = .{
            .handle = root_handle,
            .depth = 0,
            .path_len = root.len,
            .wide_len = wide_len,
            .pending = true,
            .find_data = root_data,
        };
        open_count = 1;
    } else {
        const code = win_sys.get_last_error();
        if (code != error_file_not_found and code != error_no_more_files) return fail_code(code);
    }
    defer {
        var close_index: usize = 0;
        while (close_index < open_count) : (close_index += 1) {
            _ = FindClose(frames[close_index].handle);
        }
    }
    if (open_count == 0) return ok(entry_count.*);

    var depth_index: usize = 0;
    // Bounded by finite directory descent and max_depth validation.
    while (true) {
        if (!frames[depth_index].pending) {
            if (FindNextFileW(frames[depth_index].handle, &frames[depth_index].find_data) == 0) {
                const code = win_sys.get_last_error();
                if (code != error_no_more_files) return fail_code(code);
                _ = FindClose(frames[depth_index].handle);
                open_count -= 1;
                if (depth_index == 0) return ok(entry_count.*);
                depth_index -= 1;
                scratch[frames[depth_index].path_len] = 0;
                wide_path[frames[depth_index].wide_len] = 0;
                continue;
            }
            frames[depth_index].pending = true;
        }
        frames[depth_index].pending = false;
        const name_units = find_name_units(&frames[depth_index].find_data) catch |err| {
            return fail_error(err);
        };
        if (is_dot_entry(name_units)) continue;

        const parent_len = frames[depth_index].path_len;
        const parent_wide_len = frames[depth_index].wide_len;
        const child_depth: u16 = frames[depth_index].depth + 1;
        if (child_depth > options.max_depth) continue;
        var name_utf8: [1024]u8 = undefined;
        const name_len = std.unicode.utf16LeToUtf8(&name_utf8, name_units) catch {
            return fail_error(error.InvalidArgument);
        };
        const child_len = append_child_utf8(scratch, parent_len, name_utf8[0..name_len]) catch |err| {
            return fail_error(err);
        };
        const child_wide_len = append_child_wide(&wide_path, parent_wide_len, name_units) catch |err| {
            return fail_error(err);
        };
        const attributes_now = frames[depth_index].find_data.attributes;
        const kind: types.FileKind = if ((attributes_now & file_attribute_reparse) != 0)
            .symlink
        else if ((attributes_now & file_attribute_directory) != 0)
            .directory
        else
            .file;
        const append_result = append_entry(
            scratch[0..child_len],
            kind,
            child_depth,
            path_buffer,
            path_bytes,
            entries,
            entry_count,
        );
        switch (append_result) {
            .failure => return append_result,
            .progress => {},
        }
        if (kind != .directory or child_depth >= options.max_depth) {
            scratch[parent_len] = 0;
            wide_path[parent_wide_len] = 0;
            continue;
        }
        if (depth_index >= types.max_walk_depth) {
            scratch[parent_len] = 0;
            wide_path[parent_wide_len] = 0;
            continue;
        }
        const child_pattern = build_pattern(&wide_path, child_wide_len, &pattern_buf) catch |err| {
            return fail_error(err);
        };
        const child_index = depth_index + 1;
        var child_data: FindDataW = undefined;
        const child_handle = FindFirstFileW(child_pattern, &child_data);
        if (@intFromPtr(child_handle) == std.math.maxInt(usize)) {
            const code = win_sys.get_last_error();
            if (code != error_file_not_found and code != error_no_more_files) return fail_code(code);
            scratch[parent_len] = 0;
            wide_path[parent_wide_len] = 0;
            continue;
        }
        frames[child_index] = .{
            .handle = child_handle,
            .depth = child_depth,
            .path_len = child_len,
            .wide_len = child_wide_len,
            .pending = true,
            .find_data = child_data,
        };
        depth_index = child_index;
        open_count = depth_index + 1;
    }
}
