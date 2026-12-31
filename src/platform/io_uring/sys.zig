//! Low-level Linux io_uring setup, syscall error mapping, capability probing, and
//! kernel ABI helpers. All kernel support checks are feature probes, never version checks.

const std = @import("std");
const errors = @import("../../core/error.zig");
const io_uring_state = @import("state.zig");
const contract = @import("../contract.zig");

const linux = std.os.linux;

const Err = errors.Error;

pub const max_sq_entries: u16 = 32768;

const ebadf_neg: i32 = -@as(i32, @intCast(@backingInt(std.posix.E.BADF)));

const wake_retry_max: usize = 8;

const wake_drain_max: usize = 4;

pub const RingInit = union(enum) {
    ring: linux.IoUring,
    failed: contract.RingSetupStatus,
};

pub fn setup_error_status(err: anyerror) contract.RingSetupStatus {
    if (err == error.SystemOutdated) return .unavailable;
    if (err == error.PermissionDenied or err == error.AccessDenied) return .blocked;
    if (err == error.SystemResources or err == error.ProcessFdQuotaExceeded or
        err == error.SystemFdQuotaExceeded or err == error.OutOfMemory or
        err == error.LockedMemoryLimitExceeded) return .resource_exhausted;
    return .unexpected;
}

pub fn map_ring_error(err: anyerror) Err {
    if (err == error.SubmissionQueueFull) return error.QueueFull;
    if (err == error.SignalInterrupt) return error.Interrupted;
    if (err == error.SystemResources or err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.PermissionDenied) return error.AccessDenied;
    if (err == error.FileDescriptorInvalid or err == error.FileDescriptorInBadState or
        err == error.SubmissionQueueEntryInvalid or err == error.BufferInvalid)
    {
        return error.InvalidArgument;
    }
    return error.Os;
}

pub fn init_ring(sq_entries: u16, cq_entries: u32) RingInit {
    var params = std.mem.zeroInit(linux.io_uring_params, .{
        .flags = linux.IORING_SETUP_CQSIZE,
        .cq_entries = cq_entries,
    });
    if (linux.IoUring.init_params(sq_entries, &params)) |ring| {
        return .{ .ring = ring };
    } else |err| {
        if (err != error.ArgumentsInvalid) return .{ .failed = setup_error_status(err) };
    }
    params = std.mem.zeroInit(linux.io_uring_params, .{});
    if (linux.IoUring.init_params(sq_entries, &params)) |ring| {
        return .{ .ring = ring };
    } else |retry_err| {
        return .{ .failed = setup_error_status(retry_err) };
    }
}

pub fn close_internal(fd: linux.fd_t) void {
    std.debug.assert(fd >= 0);
    const rc = linux.close(fd);
    const errno = linux.errno(rc);
    std.debug.assert(errno == .SUCCESS or errno == .INTR);
}

/// Writes one wake byte to the eventfd with bounded EINTR retries and returns
/// the number of write syscalls attempted, including interrupted retries.
pub fn wake_eventfd(fd: linux.fd_t) usize {
    const value: u64 = 1;
    const bytes: [*]const u8 = @ptrCast(&value);
    var attempts: usize = 0;
    while (attempts < wake_retry_max) {
        attempts += 1;
        const errno = linux.errno(linux.write(fd, bytes, @sizeOf(u64)));
        if (errno == .SUCCESS or errno == .AGAIN) return attempts;
        if (errno == .INTR) continue;
        std.debug.assert(false);
        return attempts;
    }
    return attempts;
}

/// Drains one wake byte from the eventfd with bounded EINTR retries and returns
/// the number of read syscalls attempted, including interrupted retries.
pub fn drain_wake_eventfd(fd: linux.fd_t) usize {
    var value: u64 = 0;
    const bytes: [*]u8 = @ptrCast(&value);
    var attempts: usize = 0;
    while (attempts < wake_drain_max) {
        attempts += 1;
        const rc = linux.read(fd, bytes, @sizeOf(u64));
        const errno = linux.errno(rc);
        if (errno == .SUCCESS) {
            std.debug.assert(rc == @sizeOf(u64));
            return attempts;
        }
        if (errno == .AGAIN) return attempts;
        if (errno == .INTR) continue;
        std.debug.assert(false);
        return attempts;
    }
    return attempts;
}

pub fn cqe_interest(
    oneshots: []const io_uring_state.OneshotSlot,
    user_data: u64,
    res: i32,
) contract.Interest {
    if (res < 0) return .{};
    const decoded = contract.UserData.decode(user_data) orelse return .{};
    if (decoded.tag != .oneshot) return .{};

    const index: usize = @intCast(decoded.index);
    if (index >= oneshots.len) return .{};
    const slot = oneshots[index];
    if (slot.generation != decoded.generation) return .{};

    const kind: io_uring_state.OpKind = @fromBackingInt(slot.op_kind);
    if (kind != .poll_add) return .{};
    return translate_poll_events(@intCast(res));
}

pub fn cleanup_can_block(
    state: *const io_uring_state.RingState,
    cancel_wake: bool,
    cancel_timeouts: bool,
) bool {
    if (state.staged_sqes > 0) return false;
    if (state.in_flight_cancels > 0) return true;
    if (state.in_flight_timeouts > 0) return cancel_timeouts;
    if (state.wake_armed) return cancel_wake;

    for (state.oneshots) |slot| {
        if (slot.get_state() == .submitted) return false;
    }
    for (state.multishots) |slot| {
        if (slot.get_state() == .active) return false;
    }
    return true;
}

pub fn timespec_from_ns(timeout_ns: u64) linux.kernel_timespec {
    const seconds = timeout_ns / 1_000_000_000;
    const nanoseconds = timeout_ns % 1_000_000_000;
    const max_seconds: u64 = @intCast(std.math.maxInt(i64));
    if (seconds > max_seconds) return .{ .sec = std.math.maxInt(i64), .nsec = 999_999_999 };
    return .{ .sec = @intCast(seconds), .nsec = @intCast(nanoseconds) };
}

/// Stages one timeout SQE within the control reserve, rolling back on failure.
pub fn try_stage_timeout(
    state: *io_uring_state.RingState,
    ring: *linux.IoUring,
    timeout_spec: *linux.kernel_timespec,
    requested_ns: u64,
) bool {
    const timeout_ud = state.stage_timeout() catch {
        // Control reserve is full; caller falls through to a non-blocking flush.
        return false;
    };
    timeout_spec.* = timespec_from_ns(requested_ns);
    _ = ring.timeout(timeout_ud, timeout_spec, 1, 0) catch {
        state.rollback_timeout();
        return false;
    };
    return true;
}

pub fn poll_mask(interest: contract.Interest) Err!u32 {
    var mask: u32 = 0;
    if (interest.readable) mask |= linux.POLL.IN;
    if (interest.writable) mask |= linux.POLL.OUT;
    if (interest.rdhup) mask |= linux.EPOLL.RDHUP;
    if (interest.error_event) mask |= linux.POLL.ERR;
    if (interest.hangup) mask |= linux.POLL.HUP;
    if (mask == 0) return error.InvalidArgument;
    return mask;
}

pub fn translate_poll_events(mask: u32) contract.Interest {
    var interest: contract.Interest = .{};
    if ((mask & linux.POLL.IN) != 0) interest.readable = true;
    if ((mask & linux.POLL.OUT) != 0) interest.writable = true;
    if ((mask & linux.POLL.ERR) != 0) interest.error_event = true;
    if ((mask & linux.POLL.HUP) != 0) interest.hangup = true;
    if ((mask & linux.EPOLL.RDHUP) != 0) interest.rdhup = true;
    return interest;
}

fn probe_registered_files(ring: *linux.IoUring) bool {
    const fds = [_]linux.fd_t{ring.fd};
    ring.register_files(&fds) catch return false;
    ring.unregister_files() catch return false;
    return true;
}

fn probe_result(ring: *linux.IoUring, user_data: u64) ?i32 {
    var cqes: [4]linux.io_uring_cqe = undefined;
    var attempts: usize = 0;
    while (attempts < 4) : (attempts += 1) {
        _ = ring.submit_and_wait(1) catch |err| {
            if (err == error.SignalInterrupt) continue;
            return null;
        };

        const count = ring.copy_cqes(&cqes, 0) catch |err| {
            if (err == error.SignalInterrupt) continue;
            return null;
        };
        for (cqes[0..count]) |cqe| {
            if (cqe.user_data == user_data) return cqe.res;
        }
        if (count > 0) return null;
    }
    return null;
}

fn probe_multishot_accept(ring: *linux.IoUring) bool {
    const probe_ud: u64 = 0x6d73_6163_7072_6f62;
    _ = ring.accept_multishot(probe_ud, -1, null, null, 0) catch return false;
    const res = probe_result(ring, probe_ud) orelse return false;
    return res == ebadf_neg;
}

fn probe_ring_mapped_buffers(ring: *linux.IoUring) bool {
    const br = setup_buf_ring(ring.fd, 1, 0) catch return false;
    // Best-effort probe cleanup: the throwaway probe ring is never used for I/O.
    linux.IoUring.free_buf_ring(ring.fd, br, 1, 0);
    return true;
}

fn probe_multishot_recv(ring: *linux.IoUring) bool {
    const br = setup_buf_ring(ring.fd, 1, 0) catch return false;
    defer linux.IoUring.free_buf_ring(ring.fd, br, 1, 0);
    linux.IoUring.buf_ring_init(br);
    var dummy: [1]u8 = .{0};
    const mask = linux.IoUring.buf_ring_mask(1);
    linux.IoUring.buf_ring_add(br, &dummy, 0, mask, 0);
    linux.IoUring.buf_ring_advance(br, 1);
    const probe_ud: u64 = 0x6d73_7263_7072_6f62;
    const sqe = ring.recv(
        probe_ud,
        -1,
        .{ .buffer_selection = .{ .group_id = 0, .len = 1 } },
        0,
    ) catch return false;
    sqe.ioprio |= linux.IORING_RECV_MULTISHOT;
    const res = probe_result(ring, probe_ud) orelse return false;
    return res == ebadf_neg;
}

pub fn baseline_supported(probe: linux.io_uring_probe) bool {
    return probe.is_supported(.POLL_ADD) and probe.is_supported(.TIMEOUT) and
        probe.is_supported(.ASYNC_CANCEL) and probe.is_supported(.READ) and
        probe.is_supported(.WRITE);
}

pub fn probe_opcode_capabilities(probe: linux.io_uring_probe) contract.RingCapabilities {
    var caps: contract.RingCapabilities = .{};
    caps.poll_add = probe.is_supported(.POLL_ADD);
    caps.timeout = probe.is_supported(.TIMEOUT);
    caps.async_cancel = probe.is_supported(.ASYNC_CANCEL);
    caps.accept = probe.is_supported(.ACCEPT);
    caps.connect = probe.is_supported(.CONNECT);
    caps.send_recv = probe.is_supported(.SEND) and probe.is_supported(.RECV);
    caps.read_write = probe.is_supported(.READ) and probe.is_supported(.WRITE);
    caps.sendmsg = probe.is_supported(.SENDMSG);
    caps.recvmsg = probe.is_supported(.RECVMSG);
    caps.provided_buffers = probe.is_supported(.PROVIDE_BUFFERS);
    caps.registered_buffers = probe.is_supported(.READ_FIXED) and probe.is_supported(.WRITE_FIXED);
    return caps;
}

pub fn probe_capabilities(ring: *linux.IoUring, probe: linux.io_uring_probe) contract.RingCapabilities {
    var caps = probe_opcode_capabilities(probe);
    caps.registered_files = probe_registered_files(ring);
    caps.multishot_accept = caps.accept and probe_multishot_accept(ring);
    const ring_mapped = caps.provided_buffers and probe_ring_mapped_buffers(ring);
    caps.multishot_recv = caps.send_recv and ring_mapped and probe_multishot_recv(ring);
    return caps;
}

/// Registers a provided-buffer ring and maps raw kernel errors to typed errors.
pub fn setup_buf_ring(
    fd: linux.fd_t,
    entries: u16,
    group_id: u16,
) Err!*align(std.heap.page_size_min) linux.io_uring_buf_ring {
    if (entries == 0 or entries > 1 << 15) return error.InvalidArgument;
    if (!std.math.isPowerOfTwo(entries)) return error.InvalidArgument;
    const mmap_size = @as(usize, entries) * @sizeOf(linux.io_uring_buf);
    const mmap = std.posix.mmap(
        null,
        mmap_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return error.OutOfMemory;
    errdefer std.posix.munmap(mmap);
    const br: *align(std.heap.page_size_min) linux.io_uring_buf_ring = @ptrCast(mmap.ptr);
    var reg = std.mem.zeroInit(linux.io_uring_buf_reg, .{
        .ring_addr = @intFromPtr(br),
        .ring_entries = entries,
        .bgid = group_id,
        .flags = .{ .inc = false },
    });
    const res = linux.io_uring_register(
        fd,
        .REGISTER_PBUF_RING,
        @as(*const anyopaque, @ptrCast(&reg)),
        1,
    );
    return switch (linux.errno(res)) {
        .SUCCESS => br,
        .BUSY, .EXIST => error.Busy,
        .INVAL, .OPNOTSUPP, .NOSYS => error.NotSupported,
        .MFILE, .NFILE, .NOMEM => error.OutOfMemory,
        else => error.Os,
    };
}
