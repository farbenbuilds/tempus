//! Native POSIX filesystem helpers for the filesystem worker path.
//!
//! Linux uses direct syscalls for raw errno preservation. Other POSIX targets
//! call libc entry points and keep the same typed plus raw failure mapping.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../../core/error.zig");
const posix = @import("../../posix.zig");
const types = @import("../types.zig");

const is_linux = builtin.os.tag == .linux;

pub const File = struct {
    value: i32 = -1,

    pub const invalid: File = .{};

    pub fn is_valid(self: File) bool {
        return self.value >= 0;
    }

    pub fn raw(self: File) i32 {
        return self.value;
    }

    pub fn posix_fd(self: File) ?posix.Fd {
        if (!self.is_valid()) return null;
        return .{ .value = self.value };
    }

    pub fn from_posix(fd: posix.Fd) File {
        if (!fd.is_valid()) return .invalid;
        return .{ .value = fd.raw() };
    }
};

pub fn supports_operation(_: types.Op) bool {
    return true;
}

pub fn ok(amount: u64) errors.Result {
    return .{ .progress = .{ .amount = amount } };
}

pub fn fail_error(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

pub fn fail_errno(errno: std.posix.E) errors.Result {
    return .{ .failure = posix.failure_from_errno(errno) };
}

/// Converts a libc errno captured after a failed call without trapping on
/// unassigned values or fabricating an errno for non-positive codes.
pub fn failure_from_libc_errno(raw: c_int) errors.Result {
    if (raw <= 0) return fail_error(error.Os);
    const code: u32 = @intCast(raw);
    const errno = std.enums.fromInt(std.posix.E, code) orelse return .{
        .failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = code } },
    };
    return fail_errno(errno);
}

pub fn zpath(path: []const u8, buf: *[types.max_path_len + 1]u8) errors.Error![*:0]const u8 {
    try types.validate_path(path);
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(&buf[0]);
}

pub fn linux_errno(rc: usize) std.posix.E {
    return std.os.linux.errno(rc);
}

pub fn libc_errno(rc: anytype) std.posix.E {
    return std.posix.errno(rc);
}

pub fn offset_ok(offset: u64) bool {
    return offset <= @as(u64, @intCast(std.math.maxInt(i64)));
}

/// Widens an OS stat field to u64 without trapping on signed values. Signed
/// dev_t (macOS, OpenBSD) and off_t values preserve their bit patterns.
fn unsigned_stat_bits(value: anytype) u64 {
    const info = switch (@typeInfo(@TypeOf(value))) {
        .int => |int_info| int_info,
        else => @compileError("expected integer stat field"),
    };
    return switch (info.signedness) {
        .signed => @as(u64, @intCast(@as(@Int(.unsigned, info.bits), @bitCast(value)))),
        .unsigned => @as(u64, @intCast(value)),
    };
}

pub const FileInfo = struct {
    kind: types.FileKind = .unknown,
    size: u64 = 0,
    dev: u64 = 0,
    ino: u64 = 0,
};

/// Reads metadata and stable identity for an open descriptor.
pub fn file_info(file: File, info: *FileInfo) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (comptime is_linux) {
        var statx_buf: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            file.value,
            "",
            std.os.linux.AT.EMPTY_PATH,
            std.os.linux.STATX.BASIC_STATS,
            &statx_buf,
        );
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        const mode: u32 = statx_buf.mode;
        info.* = .{
            .kind = types.file_kind_from_mode(mode),
            .size = statx_buf.size,
            .dev = (@as(u64, statx_buf.dev_major) << 32) | statx_buf.dev_minor,
            .ino = statx_buf.ino,
        };
        return ok(0);
    } else {
        var c_info: std.c.Stat = undefined;
        const rc = std.c.fstat(file.value, &c_info);
        if (rc < 0) return failure_from_libc_errno(std.c._errno().*);
        const mode: u32 = @intCast(c_info.mode);
        info.* = .{
            .kind = types.file_kind_from_mode(mode),
            .size = unsigned_stat_bits(c_info.size),
            .dev = unsigned_stat_bits(c_info.dev),
            .ino = unsigned_stat_bits(c_info.ino),
        };
        return ok(0);
    }
}

pub fn ftruncate(file: File, length: u64) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (!offset_ok(length)) return fail_error(error.InvalidArgument);
    if (comptime is_linux) {
        const rc = std.os.linux.ftruncate(file.value, @intCast(length));
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.ftruncate(file.value, @intCast(length));
        if (rc < 0) return failure_from_libc_errno(std.c._errno().*);
        return ok(0);
    }
}

pub fn open(path: []const u8, options: types.OpenOptions, file_out: *File) errors.Result {
    options.validate() catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        var flags: std.os.linux.O = .{ .CLOEXEC = true };
        flags.ACCMODE = if (options.write)
            (if (options.read) .RDWR else .WRONLY)
        else
            .RDONLY;
        flags.CREAT = options.create;
        flags.EXCL = options.exclusive;
        flags.TRUNC = options.truncate;
        const rc = std.os.linux.openat(
            std.os.linux.AT.FDCWD,
            path_z,
            flags,
            @intCast(options.mode),
        );
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        file_out.* = .{ .value = @intCast(rc) };
        return ok(0);
    } else {
        var flags: std.c.O = .{ .CLOEXEC = true };
        flags.ACCMODE = if (options.write)
            (if (options.read) .RDWR else .WRONLY)
        else
            .RDONLY;
        flags.CREAT = options.create;
        flags.EXCL = options.exclusive;
        flags.TRUNC = options.truncate;
        const rc = std.c.openat(
            std.c.AT.FDCWD,
            path_z,
            flags,
            @as(std.c.mode_t, @intCast(options.mode)),
        );
        if (rc < 0) return fail_errno(libc_errno(rc));
        file_out.* = .{ .value = @intCast(rc) };
        return ok(0);
    }
}

pub fn close(file: File) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (comptime is_linux) {
        const rc = std.os.linux.close(file.value);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS and errno != .INTR) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.close(file.value);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn read(file: File, buffer: []u8, offset: u64) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (buffer.len == 0) return fail_error(error.BufferTooSmall);
    if (!offset_ok(offset)) return fail_error(error.InvalidArgument);
    if (comptime is_linux) {
        const rc = std.os.linux.pread(file.value, buffer.ptr, buffer.len, @intCast(offset));
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(@intCast(rc));
    } else {
        const rc = std.c.pread(file.value, buffer.ptr, buffer.len, @intCast(offset));
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(@intCast(rc));
    }
}

pub fn write(file: File, buffer: []const u8, offset: u64) errors.Result {
    if (!file.is_valid()) return fail_error(error.InvalidArgument);
    if (buffer.len == 0) return fail_error(error.InvalidArgument);
    if (!offset_ok(offset)) return fail_error(error.InvalidArgument);
    if (comptime is_linux) {
        const rc = std.os.linux.pwrite(file.value, buffer.ptr, buffer.len, @intCast(offset));
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(@intCast(rc));
    } else {
        const rc = std.c.pwrite(file.value, buffer.ptr, buffer.len, @intCast(offset));
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(@intCast(rc));
    }
}

pub fn stat(path: []const u8, stat_out: *types.Stat) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        var info: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            std.os.linux.AT.FDCWD,
            path_z,
            0,
            std.os.linux.STATX.BASIC_STATS,
            &info,
        );
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        const mode: u32 = info.mode;
        stat_out.* = .{
            .size = info.size,
            .mode = mode,
            .uid = info.uid,
            .gid = info.gid,
            .nlink = info.nlink,
            .ino = info.ino,
            .kind = types.file_kind_from_mode(mode),
            .atime_ns = types.timestamp_ns(info.atime.sec, info.atime.nsec),
            .mtime_ns = types.timestamp_ns(info.mtime.sec, info.mtime.nsec),
            .ctime_ns = types.timestamp_ns(info.ctime.sec, info.ctime.nsec),
        };
        return ok(0);
    } else {
        var info: std.c.Stat = undefined;
        const rc = std.c.fstatat(std.c.AT.FDCWD, path_z, &info, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        const mode: u32 = @intCast(info.mode);
        const atime = info.atime();
        const mtime = info.mtime();
        const ctime = info.ctime();
        stat_out.* = .{
            .size = unsigned_stat_bits(info.size),
            .mode = mode,
            .uid = @intCast(info.uid),
            .gid = @intCast(info.gid),
            .nlink = std.math.cast(u32, info.nlink) orelse std.math.maxInt(u32),
            .ino = unsigned_stat_bits(info.ino),
            .kind = types.file_kind_from_mode(mode),
            .atime_ns = types.timestamp_ns(@intCast(atime.sec), @intCast(atime.nsec)),
            .mtime_ns = types.timestamp_ns(@intCast(mtime.sec), @intCast(mtime.nsec)),
            .ctime_ns = types.timestamp_ns(@intCast(ctime.sec), @intCast(ctime.nsec)),
        };
        return ok(0);
    }
}

pub fn access(path: []const u8, options: types.AccessOptions) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    var mask: u32 = 0;
    if (options.read) mask |= 4;
    if (options.write) mask |= 2;
    if (options.execute) mask |= 1;
    if (comptime is_linux) {
        const rc = std.os.linux.faccessat(std.os.linux.AT.FDCWD, path_z, mask, 0);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.faccessat(std.c.AT.FDCWD, path_z, mask, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn chmod(path: []const u8, mode: u32) errors.Result {
    types.validate_mode(mode) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.chmod(path_z, @intCast(mode));
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.chmod(path_z, @intCast(mode));
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn chown(path: []const u8, uid: u32, gid: u32) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.fchownat(std.os.linux.AT.FDCWD, path_z, uid, gid, 0);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.fchownat(std.c.AT.FDCWD, path_z, uid, gid, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn utime(path: []const u8, timestamps: types.Timestamps) errors.Result {
    types.validate_timestamps(timestamps) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        var times = [2]std.os.linux.timespec{ std.os.linux.UTIME.OMIT, std.os.linux.UTIME.OMIT };
        if (timestamps.atime) |value| {
            times[0] = .{ .sec = @intCast(value.sec), .nsec = @intCast(value.nsec) };
        }
        if (timestamps.mtime) |value| {
            times[1] = .{ .sec = @intCast(value.sec), .nsec = @intCast(value.nsec) };
        }
        const rc = std.os.linux.utimensat(std.os.linux.AT.FDCWD, path_z, &times, 0);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        var times = [2]std.c.timespec{ std.c.UTIME.OMIT, std.c.UTIME.OMIT };
        if (timestamps.atime) |value| {
            times[0] = .{ .sec = value.sec, .nsec = value.nsec };
        }
        if (timestamps.mtime) |value| {
            times[1] = .{ .sec = value.sec, .nsec = value.nsec };
        }
        const rc = std.c.utimensat(std.c.AT.FDCWD, path_z, &times, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn link(existing_path: []const u8, new_path: []const u8) errors.Result {
    var existing_buf: [types.max_path_len + 1]u8 = undefined;
    var new_buf: [types.max_path_len + 1]u8 = undefined;
    const existing_z = zpath(existing_path, &existing_buf) catch |err| return fail_error(err);
    const new_z = zpath(new_path, &new_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.linkat(std.os.linux.AT.FDCWD, existing_z, std.os.linux.AT.FDCWD, new_z, 0);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.linkat(std.c.AT.FDCWD, existing_z, std.c.AT.FDCWD, new_z, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn mkdir(path: []const u8, mode: u32) errors.Result {
    types.validate_mode(mode) catch |err| return fail_error(err);
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.mkdirat(std.os.linux.AT.FDCWD, path_z, @intCast(mode));
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.mkdirat(std.c.AT.FDCWD, path_z, @intCast(mode));
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn rename(old_path: []const u8, new_path: []const u8) errors.Result {
    var old_buf: [types.max_path_len + 1]u8 = undefined;
    var new_buf: [types.max_path_len + 1]u8 = undefined;
    const old_z = zpath(old_path, &old_buf) catch |err| return fail_error(err);
    const new_z = zpath(new_path, &new_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.renameat(std.os.linux.AT.FDCWD, old_z, std.os.linux.AT.FDCWD, new_z);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.renameat(std.c.AT.FDCWD, old_z, std.c.AT.FDCWD, new_z);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}

pub fn unlink(path: []const u8) errors.Result {
    var path_buf: [types.max_path_len + 1]u8 = undefined;
    const path_z = zpath(path, &path_buf) catch |err| return fail_error(err);
    if (comptime is_linux) {
        const rc = std.os.linux.unlinkat(std.os.linux.AT.FDCWD, path_z, 0);
        const errno = linux_errno(rc);
        if (errno != .SUCCESS) return fail_errno(errno);
        return ok(0);
    } else {
        const rc = std.c.unlinkat(std.c.AT.FDCWD, path_z, 0);
        if (rc < 0) return fail_errno(libc_errno(rc));
        return ok(0);
    }
}
