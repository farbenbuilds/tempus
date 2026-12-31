//! io_uring submit and cancel helpers extracted to keep io_uring.zig bounded.

const std = @import("std");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");
const contract = @import("../contract.zig");
const io_uring_state = @import("state.zig");
const sys = @import("sys.zig");

const linux = std.os.linux;
const Err = errors.Error;
const OpId = io_uring_state.OpId;
const OneshotState = io_uring_state.OneshotState;

fn rollback_sqe(comptime Self: type, self: *Self, id: OpId) Err {
    self.state.rollback_oneshot(id);
    return error.QueueFull;
}

pub fn submit_nop(comptime Self: type, self: *Self, token: u64) Err!OpId {
    const staged = try self.state.stage_oneshot(-1, .nop, token, false);
    _ = self.ring.nop(staged.user_data) catch {
        return rollback_sqe(Self, self, staged.id);
    };
    return staged.id;
}

pub fn submit_poll_add(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    interest: contract.Interest,
    token: u64,
) Err!OpId {
    if (!fd.is_valid()) return error.InvalidArgument;
    const mask = try sys.poll_mask(interest);
    const staged = try self.state.stage_oneshot(fd.raw(), .poll_add, token, false);
    _ = self.ring.poll_add(staged.user_data, fd.raw(), mask) catch {
        return rollback_sqe(Self, self, staged.id);
    };
    return staged.id;
}

pub fn submit_read(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    buf: []u8,
    offset: u64,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .read, token, true);
    _ = self.ring.read(st.user_data, fd.raw(), .{ .buffer = buf }, offset) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_write(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    buf: []const u8,
    offset: u64,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .write, token, true);
    _ = self.ring.write(st.user_data, fd.raw(), buf, offset) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_accept(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    addr: ?*std.posix.sockaddr,
    addrlen: ?*std.posix.socklen_t,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or (addr == null) != (addrlen == null)) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .accept, token, false);
    _ = self.ring.accept(st.user_data, fd.raw(), addr, addrlen, flags) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_connect(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    addr: *const std.posix.sockaddr,
    addrlen: std.posix.socklen_t,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or addrlen == 0) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .connect, token, false);
    _ = self.ring.connect(st.user_data, fd.raw(), addr, addrlen) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_send(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    buf: []const u8,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .send, token, true);
    const send_flags: u32 = flags | @as(u32, linux.MSG.NOSIGNAL);
    _ = self.ring.send(st.user_data, fd.raw(), buf, send_flags) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_recv(
    comptime Self: type,
    self: *Self,
    fd: posix.Fd,
    buf: []u8,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const st = try self.state.stage_oneshot(fd.raw(), .recv, token, true);
    _ = self.ring.recv(st.user_data, fd.raw(), .{ .buffer = buf }, flags) catch {
        return rollback_sqe(Self, self, st.id);
    };
    return st.id;
}

pub fn submit_close(comptime Self: type, self: *Self, fd: posix.Fd, token: u64) Err!OpId {
    if (!fd.is_valid()) return error.InvalidArgument;
    const staged = try self.state.stage_oneshot(fd.raw(), .close, token, false);
    _ = self.ring.close(staged.user_data, fd.raw()) catch {
        return rollback_sqe(Self, self, staged.id);
    };
    return staged.id;
}

pub fn cancel_oneshot(comptime Self: type, self: *Self, id: OpId) Err!void {
    self.counters.cancel_calls += 1;
    var rollback_state: OneshotState = .submitted;
    if (id.is_valid() and @as(usize, id.index) < self.state.oneshots.len) {
        const slot = self.state.oneshots[@intCast(id.index)];
        if (slot.generation == id.generation and slot.get_state() == .staged) {
            rollback_state = .staged;
        }
    }

    const cancel = try self.state.begin_cancel_oneshot(id);
    _ = self.ring.cancel(cancel.cancel_user_data, cancel.target_user_data, 0) catch {
        self.state.rollback_cancel_oneshot(id, rollback_state);
        return error.QueueFull;
    };
}

pub fn cancel_multishot(comptime Self: type, self: *Self, id: OpId) Err!void {
    self.counters.cancel_calls += 1;
    const cancel = try self.state.begin_cancel_multishot(id);
    _ = self.ring.cancel(cancel.cancel_user_data, cancel.target_user_data, 0) catch {
        self.state.rollback_cancel_multishot(id);
        return error.QueueFull;
    };
}

pub fn stage_cleanup_cancels(
    comptime Self: type,
    self: *Self,
    cancel_wake: *bool,
    cancel_timeouts: *bool,
) bool {
    var staged = false;
    if (self.state.wake_armed and !cancel_wake.*) {
        if (self.state.begin_cancel_wake()) |req| {
            if (self.ring.cancel(req.cancel_user_data, req.target_user_data, 0)) |_| {
                cancel_wake.* = true;
                staged = true;
            } else |_| {
                self.state.rollback_cancel_control();
                return staged;
            }
        } else |_| return staged;
    }

    if (self.state.in_flight_timeouts > 0 and !cancel_timeouts.*) {
        if (self.state.begin_cancel_timeouts()) |req| {
            const flags: u32 = linux.IORING_ASYNC_CANCEL_ALL;
            if (self.ring.cancel(req.cancel_user_data, req.target_user_data, flags)) |_| {
                cancel_timeouts.* = true;
                staged = true;
            } else |_| {
                self.state.rollback_cancel_control();
                return staged;
            }
        } else |_| return staged;
    }

    for (self.state.oneshots, 0..) |slot, index| {
        if (slot.get_state() == .unused or slot.get_state() == .cancel_requested) continue;
        const id: OpId = .{ .index = @intCast(index), .generation = slot.generation };
        cancel_oneshot(Self, self, id) catch |err| switch (err) {
            error.QueueFull => return staged,
            else => continue,
        };
        staged = true;
    }

    for (self.state.multishots, 0..) |slot, index| {
        if (slot.get_state() == .unused or slot.get_state() == .cancel_requested) continue;
        const id: OpId = .{ .index = @intCast(index), .generation = slot.generation };
        cancel_multishot(Self, self, id) catch |err| switch (err) {
            error.QueueFull => return staged,
            else => continue,
        };
        staged = true;
    }

    return staged;
}
