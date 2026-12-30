//! POSIX readlink and realpath helpers.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

const is_linux = builtin.os.tag == .linux;

/// Copies the available native path prefix into the caller buffer. A complete
/// path still reports BufferTooSmall when it does not fit, and an incomplete
/// internal result never becomes a silent success.
pub fn finish_native_path(
    temp: []const u8,
    complete: bool,
    buffer: []u8,
    transferred: *u64,
) errors.Result {
    const copy_len = @min(temp.len, buffer.len);
    if (copy_len > 0) @memcpy(buffer[0..copy_len], temp[0..copy_len]);
    transferred.* = @intCast(copy_len);
    if (!complete or temp.len > buffer.len) return common.fail_error(error.BufferTooSmall);
    return common.ok(temp.len);
}

/// Native readlink/proc results use the full internal storage size as the
/// truncation signal because the kernel does not add a terminator.
pub fn finish_native_result(
    temp_storage: []const u8,
    native_len: usize,
    buffer: []u8,
    transferred: *u64,
) errors.Result {
    if (native_len > temp_storage.len) return common.fail_error(error.InvalidArgument);
    return finish_native_path(
        temp_storage[0..native_len],
        native_len < temp_storage.len,
        buffer,
        transferred,
    );
}

pub fn readlink(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    transferred.* = 0;
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = common.zpath(path, &path_buf) catch |err| return common.fail_error(err);
    var temp: [types.max_path_len + 1]u8 = undefined;
    const length: usize = if (comptime is_linux) blk: {
        const raw = std.os.linux.readlink(path_z, temp[0..].ptr, temp.len);
        const errno = common.linux_errno(raw);
        if (errno != .SUCCESS) return common.fail_errno(errno);
        break :blk raw;
    } else blk: {
        const raw = std.c.readlink(path_z, &temp, temp.len);
        if (raw < 0) return common.failure_from_libc_errno(std.c._errno().*);
        break :blk @intCast(raw);
    };
    return finish_native_result(&temp, length, buffer, transferred);
}

fn libc_failure(raw: c_int) errors.Result {
    if (raw > 0) {
        const code: u32 = @intCast(raw);
        if (std.enums.fromInt(std.posix.E, code)) |errno| {
            if (errno == .RANGE) {
                return .{ .failure = .{
                    .kind = error.BufferTooSmall,
                    .os = .{ .domain = .posix, .value = code },
                } };
            }
        }
    }
    return common.failure_from_libc_errno(raw);
}

fn realpath_libc(path_z: [*:0]const u8, buffer: []u8, transferred: *u64) errors.Result {
    var temp: [types.max_path_len + 1]u8 = undefined;
    if (std.c.realpath(path_z, temp[0..].ptr) == null) return libc_failure(std.c._errno().*);
    const length = std.mem.indexOfScalar(u8, temp[0..], 0) orelse {
        return common.fail_error(error.Os);
    };
    return finish_native_path(temp[0..length], true, buffer, transferred);
}

fn realpath_linux(path_z: [*:0]const u8, buffer: []u8, transferred: *u64) errors.Result {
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
    var resolved: [types.max_path_len + 1]u8 = undefined;
    const raw = std.os.linux.readlink(@ptrCast(proc.ptr), resolved[0..].ptr, resolved.len);
    const read_errno = common.linux_errno(raw);
    if (read_errno != .SUCCESS) {
        if (comptime builtin.link_libc) return realpath_libc(path_z, buffer, transferred);
        // A mounted /proc is required for fd-path resolution; report the
        // missing capability instead of turning valid paths into NotFound.
        if (read_errno == .NOENT) return common.fail_error(error.NotSupported);
        return common.fail_errno(read_errno);
    }
    return finish_native_result(&resolved, raw, buffer, transferred);
}

pub fn realpath(path: []const u8, buffer: []u8, transferred: *u64) errors.Result {
    transferred.* = 0;
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = common.zpath(path, &path_buf) catch |err| return common.fail_error(err);
    if (comptime is_linux) return realpath_linux(path_z, buffer, transferred);
    return realpath_libc(path_z, buffer, transferred);
}
