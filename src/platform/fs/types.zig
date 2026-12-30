//! Shared platform-neutral filesystem types and validation helpers.

const std = @import("std");
const errors = @import("../../core/error.zig");

pub const FileKind = enum {
    file,
    directory,
    symlink,
    character_device,
    block_device,
    fifo,
    socket,
    unknown,
};

pub const Stat = struct {
    size: u64 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u32 = 0,
    ino: u64 = 0,
    kind: FileKind = .unknown,
    atime_ns: i64 = 0,
    mtime_ns: i64 = 0,
    ctime_ns: i64 = 0,
};

pub const Timespec = struct {
    sec: i64 = 0,
    nsec: u32 = 0,
};

pub const Timestamps = struct {
    atime: ?Timespec = null,
    mtime: ?Timespec = null,
};

pub const OpenOptions = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false,
    exclusive: bool = false,
    truncate: bool = false,
    /// Creation permission bits; only POSIX permission bits through 0o7777 are accepted.
    mode: u32 = 0o666,

    pub fn validate(self: OpenOptions) errors.Error!void {
        if (!self.read and !self.write) return error.InvalidArgument;
        if (self.exclusive and !self.create) return error.InvalidArgument;
        if (self.truncate and !self.write) return error.InvalidArgument;
        try validate_mode(self.mode);
    }
};

/// POSIX faccessat probes on POSIX targets; Windows probes ACL access with
/// CreateFileW FILE_READ_DATA, FILE_WRITE_DATA, and FILE_EXECUTE. No flags
/// requests only an existence check on both families.
pub const AccessOptions = packed struct {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
};

pub const max_mode: u32 = 0o7777;

pub fn validate_mode(mode: u32) errors.Error!void {
    if ((mode & ~max_mode) != 0) return error.InvalidArgument;
}

pub const max_walk_depth: u16 = 32;

pub const WalkEntry = struct {
    path: []const u8 = &.{},
    name: []const u8 = &.{},
    kind: FileKind = .unknown,
    depth: u16 = 0,
};

pub const WalkOptions = struct {
    max_depth: u16 = 16,
    include_root: bool = false,

    pub fn validate(self: WalkOptions) errors.Error!void {
        if (self.max_depth == 0 or self.max_depth > max_walk_depth) return error.InvalidArgument;
    }
};

/// Copyfile transfers a regular source file bounded by the source size observed
/// at open and by `max_bytes` when set. Overwrite rejects destination aliases
/// of the source before truncating.
pub const CopyOptions = struct {
    overwrite: bool = true,
    max_bytes: ?u64 = null,
    mode: u32 = 0o666,

    pub fn validate(self: CopyOptions) errors.Error!void {
        try validate_mode(self.mode);
    }
};

/// Cooperative cancellation probe polled by bounded worker transfers between
/// syscalls; a true result stops before touching more borrowed scratch.
pub const CancelCheck = struct {
    context: ?*anyopaque = null,
    is_canceled: *const fn (?*anyopaque) bool,

    pub fn requested(self: CancelCheck) bool {
        return self.is_canceled(self.context);
    }
};

/// Test-only deterministic synchronization seam invoked at worker transfer
/// boundaries after publishing progress and before checking cancellation.
pub const TransferSeam = struct {
    context: ?*anyopaque = null,
    on_boundary: *const fn (?*anyopaque) void,

    pub fn notify(self: TransferSeam) void {
        self.on_boundary(self.context);
    }
};

pub const Op = enum {
    open,
    close,
    read,
    write,
    stat,
    access,
    chmod,
    chown,
    utime,
    link,
    mkdir,
    rename,
    unlink,
    readlink,
    realpath,
    walk,
    copyfile,
    sendfile,
};

pub const max_path_len: usize = 4096;

pub fn validate_path(path: []const u8) errors.Error!void {
    if (path.len == 0 or path.len > max_path_len) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
}

pub fn validate_timestamps(timestamps: Timestamps) errors.Error!void {
    if (timestamps.atime == null and timestamps.mtime == null) return error.InvalidArgument;
    if (timestamps.atime) |value| {
        if (value.nsec >= 1_000_000_000) return error.InvalidArgument;
    }
    if (timestamps.mtime) |value| {
        if (value.nsec >= 1_000_000_000) return error.InvalidArgument;
    }
}

pub fn file_kind_from_mode(mode: u32) FileKind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .directory,
        0o120000 => .symlink,
        0o020000 => .character_device,
        0o060000 => .block_device,
        0o010000 => .fifo,
        0o140000 => .socket,
        else => .unknown,
    };
}

/// Maps POSIX dirent d_type values to file kinds.
pub fn kind_from_dirent_type(dtype: u8) FileKind {
    return switch (dtype) {
        1 => .fifo,
        2 => .character_device,
        4 => .directory,
        6 => .block_device,
        8 => .file,
        10 => .symlink,
        12 => .socket,
        else => .unknown,
    };
}

/// Resolves a dirent kind, falling back to a stat mode when d_type is unknown.
pub fn classify_dirent_kind(dtype: u8, stat_mode: ?u32) FileKind {
    const kind = kind_from_dirent_type(dtype);
    if (kind != .unknown) return kind;
    const mode = stat_mode orelse return .unknown;
    return file_kind_from_mode(mode);
}

pub fn timestamp_ns(sec: i64, nsec: u32) i64 {
    const scaled = std.math.mul(i64, sec, 1_000_000_000) catch {
        return if (sec < 0) std.math.minInt(i64) else std.math.maxInt(i64);
    };
    return scaled +| @as(i64, @intCast(nsec));
}
