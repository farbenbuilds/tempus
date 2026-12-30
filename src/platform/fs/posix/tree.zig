//! POSIX bounded recursive directory walk with caller-owned path and entry storage.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

const is_linux = builtin.os.tag == .linux;
const walk_batch_bytes: usize = 1024;
const linux_dirent_record_align: usize = 8;

pub const LinuxEntry = struct {
    name: []const u8,
    kind: types.FileKind,
};

fn stat_kind_linux(path_z: [*:0]const u8) errors.Result {
    var info: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(
        std.os.linux.AT.FDCWD,
        path_z,
        std.os.linux.AT.SYMLINK_NOFOLLOW,
        std.os.linux.STATX.BASIC_STATS,
        &info,
    );
    const errno = common.linux_errno(rc);
    if (errno != .SUCCESS) return common.fail_errno(errno);
    return common.ok(@intCast(info.mode));
}

fn stat_kind_libc(path_z: [*:0]const u8) errors.Result {
    var info: std.c.Stat = undefined;
    const rc = std.c.fstatat(std.c.AT.FDCWD, path_z, &info, std.c.AT.SYMLINK_NOFOLLOW);
    if (rc < 0) return common.failure_from_libc_errno(std.c._errno().*);
    return common.ok(@intCast(info.mode));
}

fn resolve_unknown_kind(
    comptime linux: bool,
    dtype: u8,
    path_z: [*:0]const u8,
    kind_out: *types.FileKind,
) errors.Result {
    const mode_result = if (linux) stat_kind_linux(path_z) else stat_kind_libc(path_z);
    const mode: u32 = switch (mode_result) {
        .progress => |progress| @intCast(progress.amount),
        .failure => return mode_result,
    };
    kind_out.* = types.classify_dirent_kind(dtype, mode);
    return common.ok(0);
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
    if (entry_count.* >= entries.len) return common.fail_error(error.BufferTooSmall);
    if (path_used.* + path.len > path_buffer.len) return common.fail_error(error.BufferTooSmall);
    const start = path_used.*;
    @memcpy(path_buffer[start .. start + path.len], path);
    const stored = path_buffer[start .. start + path.len];
    entries[entry_count.*] = .{
        .path = stored,
        .name = std.fs.path.basename(stored),
        .kind = kind,
        .depth = depth,
    };
    path_used.* = start + path.len;
    entry_count.* += 1;
    return common.ok(0);
}

fn append_child_path(scratch: []u8, parent_len: usize, name: []const u8) errors.Error!usize {
    const needs_separator = parent_len > 0 and scratch[parent_len - 1] != '/';
    const extra: usize = @intFromBool(needs_separator);
    const child_len = parent_len + extra + name.len;
    if (child_len > types.max_path_len) return error.BufferTooSmall;
    if (child_len >= scratch.len) return error.BufferTooSmall;
    var offset = parent_len;
    if (needs_separator) {
        scratch[offset] = '/';
        offset += 1;
    }
    @memcpy(scratch[offset .. offset + name.len], name);
    scratch[child_len] = 0;
    return child_len;
}

pub fn next_linux_entry(batch: []const u8, pos: *usize) errors.Error!?LinuxEntry {
    const name_offset = @offsetOf(std.os.linux.dirent64, "name");
    while (pos.* < batch.len) {
        if (batch.len - pos.* < name_offset) return error.InvalidArgument;
        const dirent: *align(1) const std.os.linux.dirent64 = @ptrCast(batch.ptr + pos.*);
        const record_len: usize = dirent.reclen;
        if (record_len < name_offset + 1) return error.InvalidArgument;
        if (record_len % linux_dirent_record_align != 0) return error.InvalidArgument;
        if (record_len > batch.len - pos.*) return error.InvalidArgument;
        const name_region = batch[pos.* + name_offset .. pos.* + record_len];
        const name_len = std.mem.indexOfScalar(u8, name_region, 0) orelse return error.InvalidArgument;
        if (name_len == 0) return error.InvalidArgument;
        const name = name_region[0..name_len];
        pos.* += record_len;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        return .{ .name = name, .kind = types.kind_from_dirent_type(dirent.type) };
    }
    return null;
}

const LinuxFrame = struct {
    fd: i32,
    depth: u16,
    path_len: usize,
    buffer_len: usize = 0,
    buffer_pos: usize = 0,
};

fn walk_linux(
    root: []const u8,
    path_buffer: []u8,
    entries: []types.WalkEntry,
    scratch: []u8,
    options: types.WalkOptions,
    entry_count: *usize,
    path_bytes: *usize,
) errors.Result {
    var root_buf: [types.max_path_len + 1]u8 = undefined;
    const root_z = common.zpath(root, &root_buf) catch |err| return common.fail_error(err);
    var flags: std.os.linux.O = .{ .DIRECTORY = true, .CLOEXEC = true };
    const root_rc = std.os.linux.openat(std.os.linux.AT.FDCWD, root_z, flags, 0);
    const root_errno = common.linux_errno(root_rc);
    if (root_errno != .SUCCESS) return common.fail_errno(root_errno);

    var frames: [types.max_walk_depth + 1]LinuxFrame = undefined;
    var batches: [types.max_walk_depth + 1][walk_batch_bytes]u8 = undefined;
    var open_count: usize = 1;
    frames[0] = .{
        .fd = @intCast(root_rc),
        .depth = 0,
        .path_len = root.len,
    };
    defer {
        var close_index: usize = 0;
        while (close_index < open_count) : (close_index += 1) {
            _ = std.os.linux.close(frames[close_index].fd);
        }
    }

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

    var depth_index: usize = 0;
    // Bounded by finite directory descent and max_depth validation.
    while (true) {
        const frame = &frames[depth_index];
        if (frame.buffer_pos >= frame.buffer_len) {
            const rc = std.os.linux.getdents64(
                frame.fd,
                batches[depth_index][0..].ptr,
                @intCast(batches[depth_index].len),
            );
            const errno = common.linux_errno(rc);
            if (errno != .SUCCESS) return common.fail_errno(errno);
            if (rc == 0) {
                _ = std.os.linux.close(frame.fd);
                open_count -= 1;
                if (depth_index == 0) return common.ok(entry_count.*);
                depth_index -= 1;
                scratch[frames[depth_index].path_len] = 0;
                continue;
            }
            frame.buffer_len = @intCast(rc);
            frame.buffer_pos = 0;
        }

        const maybe_entry = next_linux_entry(
            batches[depth_index][0..frame.buffer_len],
            &frame.buffer_pos,
        ) catch |err| return common.fail_error(err);
        const dirent = maybe_entry orelse continue;
        const parent_len = frame.path_len;
        const child_depth: u16 = frame.depth + 1;
        if (child_depth > options.max_depth) continue;
        const child_len = append_child_path(scratch, parent_len, dirent.name) catch |err| {
            return common.fail_error(err);
        };
        var kind = dirent.kind;
        if (kind == .unknown) {
            const child_z: [*:0]const u8 = @ptrCast(scratch.ptr);
            const resolved_kind = resolve_unknown_kind(true, 0, child_z, &kind);
            switch (resolved_kind) {
                .failure => return resolved_kind,
                .progress => {},
            }
        }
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
        if (kind != .directory) continue;
        if (child_depth >= options.max_depth) continue;
        if (depth_index >= types.max_walk_depth) continue;
        flags = .{ .DIRECTORY = true, .CLOEXEC = true };
        const child_z: [*:0]const u8 = @ptrCast(scratch.ptr);
        const child_rc = std.os.linux.openat(std.os.linux.AT.FDCWD, child_z, flags, 0);
        const child_errno = common.linux_errno(child_rc);
        if (child_errno != .SUCCESS) return common.fail_errno(child_errno);
        depth_index += 1;
        frames[depth_index] = .{
            .fd = @intCast(child_rc),
            .depth = child_depth,
            .path_len = child_len,
        };
        open_count = depth_index + 1;
    }
}

const LibcFrame = struct {
    dir: *std.c.DIR,
    depth: u16,
    path_len: usize,
};

fn dirent_name(entry: *const std.c.dirent) []const u8 {
    const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
    return std.mem.span(name_ptr);
}

fn walk_non_linux(
    root: []const u8,
    path_buffer: []u8,
    entries: []types.WalkEntry,
    scratch: []u8,
    options: types.WalkOptions,
    entry_count: *usize,
    path_bytes: *usize,
) errors.Result {
    const root_z: [*:0]const u8 = @ptrCast(scratch.ptr);
    const root_dir = std.c.opendir(root_z) orelse return common.failure_from_libc_errno(std.c._errno().*);
    var frames: [types.max_walk_depth + 1]LibcFrame = undefined;
    var open_count: usize = 1;
    frames[0] = .{ .dir = root_dir, .depth = 0, .path_len = root.len };
    defer {
        var close_index: usize = 0;
        while (close_index < open_count) : (close_index += 1) {
            _ = std.c.closedir(frames[close_index].dir);
        }
    }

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

    var depth_index: usize = 0;
    // Bounded by finite directory descent and max_depth validation.
    while (true) {
        std.c._errno().* = 0;
        const maybe_entry = std.c.readdir(frames[depth_index].dir);
        if (maybe_entry == null) {
            if (std.c._errno().* != 0) return common.failure_from_libc_errno(std.c._errno().*);
            _ = std.c.closedir(frames[depth_index].dir);
            open_count -= 1;
            if (depth_index == 0) return common.ok(entry_count.*);
            depth_index -= 1;
            scratch[frames[depth_index].path_len] = 0;
            continue;
        }
        const dirent = maybe_entry.?;
        const name = dirent_name(dirent);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const parent_len = frames[depth_index].path_len;
        const child_depth: u16 = frames[depth_index].depth + 1;
        if (child_depth > options.max_depth) continue;
        const child_len = append_child_path(scratch, parent_len, name) catch |err| {
            return common.fail_error(err);
        };
        const child_z: [*:0]const u8 = @ptrCast(scratch.ptr);
        var kind = types.classify_dirent_kind(@intCast(dirent.type), null);
        if (kind == .unknown) {
            const resolved_kind = resolve_unknown_kind(false, @intCast(dirent.type), child_z, &kind);
            switch (resolved_kind) {
                .failure => return resolved_kind,
                .progress => {},
            }
        }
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
        if (kind != .directory) continue;
        if (child_depth >= options.max_depth) continue;
        if (depth_index >= types.max_walk_depth) continue;
        const child_dir = std.c.opendir(child_z) orelse return common.failure_from_libc_errno(std.c._errno().*);
        depth_index += 1;
        frames[depth_index] = .{
            .dir = child_dir,
            .depth = child_depth,
            .path_len = child_len,
        };
        open_count = depth_index + 1;
    }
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
    options.validate() catch |err| return common.fail_error(err);
    types.validate_path(root) catch |err| return common.fail_error(err);
    if (path_buffer.len == 0 or entries.len == 0) return common.fail_error(error.BufferTooSmall);
    if (scratch.len <= root.len) return common.fail_error(error.BufferTooSmall);
    entry_count.* = 0;
    path_bytes.* = 0;
    @memcpy(scratch[0..root.len], root);
    scratch[root.len] = 0;
    if (comptime is_linux) {
        return walk_linux(root, path_buffer, entries, scratch, options, entry_count, path_bytes);
    } else {
        return walk_non_linux(root, path_buffer, entries, scratch, options, entry_count, path_bytes);
    }
}
