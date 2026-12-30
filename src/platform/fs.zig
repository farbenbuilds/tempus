//! Platform filesystem facade and native helper selection.

const builtin = @import("builtin");
const types = @import("fs/types.zig");
const nt_path = @import("fs/windows/nt_path.zig");
pub const transfer = @import("fs/transfer.zig");

pub const FileKind = types.FileKind;
pub const Stat = types.Stat;
pub const Timespec = types.Timespec;
pub const Timestamps = types.Timestamps;
pub const OpenOptions = types.OpenOptions;
pub const AccessOptions = types.AccessOptions;
pub const WalkEntry = types.WalkEntry;
pub const WalkOptions = types.WalkOptions;
pub const CopyOptions = types.CopyOptions;
pub const Op = types.Op;
pub const CancelCheck = types.CancelCheck;
pub const TransferSeam = types.TransferSeam;
pub const max_path_len = types.max_path_len;
pub const max_walk_depth = types.max_walk_depth;
pub const validate_path = types.validate_path;
pub const validate_mode = types.validate_mode;
pub const validate_timestamps = types.validate_timestamps;
pub const classify_dirent_kind = types.classify_dirent_kind;
pub const normalize_nt_path_in_place = nt_path.normalize_in_place;

pub const native_path = if (builtin.os.tag == .windows)
    @import("fs/windows/path.zig")
else
    @import("fs/posix/path.zig");
pub const native_tree = if (builtin.os.tag == .windows)
    @import("fs/windows/tree.zig")
else
    @import("fs/posix/tree.zig");

const Native = if (builtin.os.tag == .windows) @import("fs/windows.zig") else @import("fs/posix.zig");

pub const File = Native.File;
pub const FileInfo = Native.FileInfo;
pub const open = Native.open;
pub const file_info = Native.file_info;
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
pub const readlink = Native.readlink;
pub const realpath = Native.realpath;
pub const walk = Native.walk;
pub const copyfile = Native.copyfile;
pub const sendfile = Native.sendfile;
pub const copyfile_cancellable = Native.copyfile_cancellable;
pub const sendfile_cancellable = Native.sendfile_cancellable;
pub const supports_operation = Native.supports_operation;
