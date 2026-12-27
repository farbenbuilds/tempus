//! Platform filesystem facade and native helper selection.

const builtin = @import("builtin");
const types = @import("fs/types.zig");

pub const FileKind = types.FileKind;
pub const Stat = types.Stat;
pub const Timespec = types.Timespec;
pub const Timestamps = types.Timestamps;
pub const OpenOptions = types.OpenOptions;
pub const AccessOptions = types.AccessOptions;
pub const Op = types.Op;
pub const max_path_len = types.max_path_len;
pub const validate_path = types.validate_path;
pub const validate_mode = types.validate_mode;
pub const validate_timestamps = types.validate_timestamps;

const Native = if (builtin.os.tag == .windows) @import("fs/windows.zig") else @import("fs/posix.zig");

pub const File = Native.File;
pub const open = Native.open;
pub const close = Native.close;
pub const read = Native.read;
pub const write = Native.write;
pub const stat = Native.stat;
pub const access = Native.access;
pub const chmod = Native.chmod;
pub const chown = Native.chown;
pub const utime = Native.utime;
pub const link = Native.link;
pub const mkdir = Native.mkdir;
pub const rename = Native.rename;
pub const unlink = Native.unlink;
pub const supports_operation = Native.supports_operation;
