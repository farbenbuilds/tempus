//! Native Windows filesystem facade over path, tree, and transfer helpers.

const types = @import("types.zig");
const base = @import("windows/common.zig");
const path_ops = @import("windows/path.zig");
const tree_ops = @import("windows/tree.zig");
const transfer_ops = @import("windows/transfer.zig");

pub const File = base.File;
pub const FileInfo = base.FileInfo;
pub const open = base.open;
pub const file_info = base.file_info;
pub const close = base.close;
pub const read = base.read;
pub const write = base.write;
pub const stat = base.stat;
pub const access = base.access;
pub const chmod = base.chmod;
pub const chown = base.chown;
pub const utime = base.utime;
pub const link = base.link;
pub const mkdir = base.mkdir;
pub const rename = base.rename;
pub const unlink = base.unlink;
pub const readlink = path_ops.readlink;
pub const realpath = path_ops.realpath;
pub const walk = tree_ops.walk;
pub const copyfile = transfer_ops.copyfile;
pub const sendfile = transfer_ops.sendfile;
pub const copyfile_cancellable = transfer_ops.copyfile_cancellable;
pub const sendfile_cancellable = transfer_ops.sendfile_cancellable;

pub fn supports_operation(op: types.Op) bool {
    return op != .chown;
}
