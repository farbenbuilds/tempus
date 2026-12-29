//! POSIX readlink and realpath helpers.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

const is_linux = builtin.os.tag == .linux;

fn finish_path(temp: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    const copy_len = @min(temp.len, buffer.len);
    if (copy_len > 0) @memcpy(buffer[0..copy_len], temp[0..copy_len]);
    transferred.* = copy_len;
    if (temp.len > buffer.len) return common.fail_error(error.BufferTooSmall);
    return common.ok(temp.len);
}

pub fn readlink(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = common.zpath(path, &path_buf) catch |err| return common.fail_error(err);
    var temp: [types.max_path_len + 1]u8 = undefined;
    const length: usize = if (comptime is_linux) blk: {
        const raw = std.os.linux.readlink(path_z, &temp, temp.len);
        const errno = common.linux_errno(raw);
        if (errno != .SUCCESS) return common.fail_errno(errno);
        break :blk raw;
    } else blk: {
        const raw = std.c.readlink(path_z, &temp, temp.len);
        if (raw < 0) return common.failure_from_libc_errno(std.c._errno().*);
        break :blk @intCast(raw);
    };
    return finish_path(temp[0..length], buffer, transferred);
}

fn realpath_libc(path_z: [*:0]const u8, resolved: []u8) errors.Result {
    std.debug.assert(resolved.len >= types.max_path_len + 1);
    const result = std.c.realpath(path_z, resolved.ptr);
    if (result == null) return common.failure_from_libc_errno(std.c._errno().*);
    const length = std.mem.indexOfScalar(u8, resolved, 0) orelse {
        return common.fail_error(error.Os);
    };
    return common.ok(length);
}

fn realpath_linux(path_z: [*:0]const u8, resolved: []u8) errors.Result {
    const flags: std.os.linux.O = .{ .PATH = true, .CLOEXEC = true };
    const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, path_z, flags, 0);
    const errno = common.linux_errno(rc);
    if (errno != .SUCCESS) return common.fail_errno(errno);
    const fd: std.os.linux.fd_t = @intCast(rc);
    defer _ = std.os.linux.close(fd);

    var proc_buf: [32]u8 = undefined;
    const proc = std.mem.printSentinel(&proc_buf, "/proc/self/fd/{d}", .{fd}, 0) catch {
        return common.fail_error(error.InvalidArgument);
    };
    const raw = std.os.linux.readlink(@ptrCast(proc.ptr), resolved.ptr, resolved.len);
    const read_errno = common.linux_errno(raw);
    if (read_errno != .SUCCESS) {
        if (comptime builtin.link_libc) return realpath_libc(path_z, resolved);
        // A mounted /proc is required for fd-path resolution; report the
        // missing capability instead of turning valid paths into NotFound.
        if (read_errno == .NOENT) return common.fail_error(error.NotSupported);
        return common.fail_errno(read_errno);
    }
    if (raw >= resolved.len) return common.fail_error(error.BufferTooSmall);
    return common.ok(raw);
}

pub fn realpath(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = common.zpath(path, &path_buf) catch |err| return common.fail_error(err);
    var temp: [types.max_path_len + 1]u8 = undefined;
    const resolved = if (comptime is_linux) blk: {
        const result = realpath_linux(path_z, &temp);
        switch (result) {
            .progress => |progress| break :blk temp[0..@intCast(progress.amount)],
            .failure => return result,
        }
    } else blk: {
        const result = realpath_libc(path_z, &temp);
        switch (result) {
            .progress => |progress| break :blk temp[0..@intCast(progress.amount)],
            .failure => return result,
        }
    };
    return finish_path(resolved, buffer, transferred);
}
