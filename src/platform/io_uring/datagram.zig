//! Datagram sendmsg/recvmsg SQEs over the shared ring oneshot slots.

const std = @import("std");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");
const io_uring_state = @import("state.zig");

const IoUringBackend = @import("../io_uring.zig").IoUringBackend;

const Err = errors.Error;
const OpId = io_uring_state.OpId;
const linux = std.os.linux;

pub fn submit_sendmsg(
    self: *IoUringBackend,
    fd: posix.Fd,
    msg: *const std.posix.msghdr_const,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!fd.is_valid()) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .sendmsg, token, true);
    const linux_msg: *const linux.msghdr_const = @ptrCast(@alignCast(msg));
    const send_flags: u32 = flags | @as(u32, linux.MSG.NOSIGNAL);
    _ = self.ring.sendmsg(st.user_data, fd.raw(), linux_msg, send_flags) catch {
        self.state.rollback_oneshot(st.id);
        return error.QueueFull;
    };
    return st.id;
}

pub fn submit_recvmsg(
    self: *IoUringBackend,
    fd: posix.Fd,
    msg: *std.posix.msghdr,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!fd.is_valid()) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .recvmsg, token, true);
    const linux_msg: *linux.msghdr = @ptrCast(@alignCast(msg));
    _ = self.ring.recvmsg(st.user_data, fd.raw(), linux_msg, flags) catch {
        self.state.rollback_oneshot(st.id);
        return error.QueueFull;
    };
    return st.id;
}
