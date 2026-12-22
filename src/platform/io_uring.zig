//! Linux io_uring backend over std.os.linux.IoUring.
//! Setup and the opcode probe run once at init. All storage is allocated up front,
//! per-operation submission never allocates, and completions flow through RingState.
const std = @import("std");
const errors = @import("../error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const io_uring_state = @import("io_uring_state.zig");
const sys = @import("io_uring_sys.zig");
const linux = std.os.linux;
const Err = errors.Error;
const OpId = io_uring_state.OpId;
const OneshotState = io_uring_state.OneshotState;
const wake_retry_max: usize = 8;
const wake_drain_max: usize = 4;
const cleanup_attempts_max: usize = 512;
const max_sq_entries: u16 = sys.max_sq_entries;
const ecanceled_neg: i32 = -@as(i32, @intCast(@backingInt(linux.E.CANCELED)));
comptime {
    std.debug.assert(io_uring_state.cqe_flag_buffer == linux.IORING_CQE_F_BUFFER);
    std.debug.assert(io_uring_state.cqe_flag_more == linux.IORING_CQE_F_MORE);
    std.debug.assert(io_uring_state.cqe_buffer_shift == linux.IORING_CQE_BUFFER_SHIFT);
}
/// Fixed capacities for the ring backend; per-operation work never allocates.
pub const Config = struct {
    sq_entries: u16 = 64,
    cq_entries: u32 = 128,
    cq_cancel_reserve: u32 = 16,
    cq_batch_max: u32 = 64,
    max_oneshot: u32 = 64,
    max_multishot: u32 = 16,
    max_provided_buffers: u16 = 32,
    enable_registered_files: bool = false,
    enable_registered_buffers: bool = false,
    enable_multishot: bool = false,
    pub fn validate(self: Config) Err!void {
        if (self.sq_entries == 0 or self.sq_entries > max_sq_entries or
            !std.math.isPowerOfTwo(self.sq_entries))
        {
            return error.InvalidArgument;
        }
        if (self.cq_entries < self.sq_entries or self.cq_batch_max == 0 or
            self.cq_batch_max > self.cq_entries)
        {
            return error.InvalidArgument;
        }
        const budget: io_uring_state.BudgetConfig = .{
            .sq_entries = @as(u32, self.sq_entries),
            .cq_entries = self.cq_entries,
            .cq_cancel_reserve = self.cq_cancel_reserve,
            .max_oneshot = self.max_oneshot,
            .max_multishot = self.max_multishot,
            .max_provided_buffers = self.max_provided_buffers,
        };
        try budget.validate();
    }
};
pub const ProbeOutcome = struct {
    status: contract.RingSetupStatus = .unexpected,
    capabilities: contract.RingCapabilities = .{},
};
pub const InitResult = union(enum) { ready: IoUringBackend, probe: ProbeOutcome };
/// Per-loop ring setup, opcode probe, and wake eventfd initialization.
pub fn try_init_with_config(gpa: std.mem.Allocator, config: Config) Err!InitResult {
    try config.validate();
    var ring = switch (sys.init_ring(config.sq_entries, config.cq_entries)) {
        .ring => |value| value,
        .failed => |status| return .{ .probe = .{ .status = status, .capabilities = .{} } },
    };
    errdefer ring.deinit();
    const probe = ring.get_probe() catch |err| {
        ring.deinit();
        const status: contract.RingSetupStatus = if (err == error.ArgumentsInvalid)
            .missing_baseline
        else
            sys.setup_error_status(err);
        return .{ .probe = .{ .status = status, .capabilities = .{} } };
    };
    if (!sys.baseline_supported(probe) or !probe.is_supported(.NOP) or !probe.is_supported(.CLOSE)) {
        const caps = sys.probe_opcode_capabilities(probe);
        ring.deinit();
        return .{ .probe = .{ .status = .missing_baseline, .capabilities = caps } };
    }
    const caps = sys.probe_capabilities(&ring, probe);
    const wake_raw = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    const wake_errno = linux.errno(wake_raw);
    if (wake_errno != .SUCCESS) {
        ring.deinit();
        const status: contract.RingSetupStatus = if (wake_errno == .MFILE or wake_errno == .NFILE or
            wake_errno == .NOMEM) .resource_exhausted else .unexpected;
        return .{ .probe = .{ .status = status, .capabilities = caps } };
    }
    const wake_fd: linux.fd_t = @intCast(wake_raw);
    errdefer sys.close_internal(wake_fd);
    const batch_cap: usize = @intCast(config.cq_batch_max);
    const raw_cqes = try gpa.alloc(linux.io_uring_cqe, batch_cap);
    errdefer gpa.free(raw_cqes);
    const ready_events = try gpa.alloc(contract.ReadyEvent, batch_cap);
    errdefer gpa.free(ready_events);
    const budget: io_uring_state.BudgetConfig = .{
        .sq_entries = @intCast(ring.sq.sqes.len),
        .cq_entries = @intCast(ring.cq.cqes.len),
        .cq_cancel_reserve = config.cq_cancel_reserve,
        .max_oneshot = config.max_oneshot,
        .max_multishot = config.max_multishot,
        .max_provided_buffers = config.max_provided_buffers,
    };
    var state: io_uring_state.RingState = undefined;
    try state.init_in_place(gpa, budget);
    errdefer state.deinit(gpa);
    const wake_user_data = try state.arm_wake();
    _ = ring.poll_add(wake_user_data, wake_fd, linux.POLL.IN) catch |err| {
        state.rollback_wake();
        return sys.map_ring_error(err);
    };
    return .{ .ready = .{
        .gpa = gpa,
        .ring = ring,
        .wake_fd = wake_fd,
        .config = config,
        .caps = caps,
        .raw_cqes = raw_cqes,
        .ready_events = ready_events,
        .state = state,
        .timeout_spec = .{ .sec = 0, .nsec = 0 },
        .timeout_spec_pinned = false,
    } };
}
/// Linux io_uring event-loop backend with bounded SQ/CQ batches and safe cancel.
pub const IoUringBackend = struct {
    pub const Event = contract.ReadyEvent;
    gpa: std.mem.Allocator,
    ring: linux.IoUring,
    wake_fd: linux.fd_t,
    config: Config,
    caps: contract.RingCapabilities,
    raw_cqes: []linux.io_uring_cqe,
    ready_events: []contract.ReadyEvent,
    state: io_uring_state.RingState,
    timeout_spec: linux.kernel_timespec,
    timeout_spec_pinned: bool,
    pub fn init(gpa: std.mem.Allocator) Err!IoUringBackend {
        return init_with_config(gpa, .{});
    }
    pub fn init_with_config(gpa: std.mem.Allocator, config: Config) Err!IoUringBackend {
        return switch (try try_init_with_config(gpa, config)) {
            .ready => |backend| backend,
            .probe => |outcome| switch (outcome.status) {
                .blocked => error.AccessDenied,
                .resource_exhausted => error.OutOfMemory,
                .unavailable, .missing_baseline, .ready => error.NotSupported,
                .unexpected => error.Os,
            },
        };
    }
    pub fn deinit(self: *IoUringBackend) void {
        self.cleanup_in_flight();
        sys.close_internal(self.wake_fd);
        self.ring.deinit();
        self.state.deinit(self.gpa);
        self.gpa.free(self.ready_events);
        self.gpa.free(self.raw_cqes);
    }
    fn submit_pending(self: *IoUringBackend, wait_nr: u32) Err!u32 {
        const staged_before = self.state.staged_sqes;
        if (self.ring.sq_ready() == 0 and wait_nr == 0) return 0;
        if (self.ring.submit_and_wait(wait_nr)) |submitted| {
            std.debug.assert(submitted <= staged_before);
            self.state.mark_submitted(submitted);
            if (self.ring.sq_ready() == 0) self.timeout_spec_pinned = false;
            return submitted;
        } else |err| {
            const pending = self.ring.sq_ready();
            std.debug.assert(pending <= staged_before);
            const consumed = staged_before - pending;
            if (consumed > 0) self.state.mark_submitted(consumed);
            if (pending == 0) self.timeout_spec_pinned = false;
            if (err == error.SignalInterrupt) return consumed;
            return sys.map_ring_error(err);
        }
    }
    fn stage_cleanup_cancels(self: *IoUringBackend, cancel_wake: *bool, cancel_timeouts: *bool) bool {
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
            self.cancel_oneshot(id) catch |err| switch (err) {
                error.QueueFull => return staged,
                else => continue,
            };
            staged = true;
        }
        for (self.state.multishots, 0..) |slot, index| {
            if (slot.get_state() == .unused or slot.get_state() == .cancel_requested) continue;
            const id: OpId = .{ .index = @intCast(index), .generation = slot.generation };
            self.cancel_multishot(id) catch |err| switch (err) {
                error.QueueFull => return staged,
                else => continue,
            };
            staged = true;
        }
        return staged;
    }
    fn cleanup_can_block(self: *const IoUringBackend, cancel_wake: bool, cancel_timeouts: bool) bool {
        if (self.state.staged_sqes > 0) return false;
        if (self.state.in_flight_cancels > 0) return true;
        if (self.state.in_flight_timeouts > 0) return cancel_timeouts;
        if (self.state.wake_armed) return cancel_wake;
        for (self.state.oneshots) |slot| {
            if (slot.get_state() == .submitted) return false;
        }
        for (self.state.multishots) |slot| {
            if (slot.get_state() == .active) return false;
        }
        return true;
    }
    fn cleanup_in_flight(self: *IoUringBackend) void {
        var cancel_wake = false;
        var cancel_timeouts = false;
        var attempts: usize = 0;
        self.state.cleanup_mode = true;
        defer self.state.cleanup_mode = false;
        while (self.state.has_in_flight_work() and attempts < cleanup_attempts_max) : (attempts += 1) {
            var progressed = false;
            // Best-effort cleanup: all ignored errors are retried across bounded iterations.
            if (self.submit_pending(0)) |submitted| {
                if (submitted > 0) progressed = true;
            } else |_| {}
            if ((self.reap_internal(0) catch 0) > 0) progressed = true;
            if (self.stage_cleanup_cancels(&cancel_wake, &cancel_timeouts)) progressed = true;
            if (self.state.staged_sqes > 0 or self.ring.sq_ready() > 0) {
                // Best-effort cleanup: retry after reaping any available completions.
                if (self.submit_pending(0)) |submitted| {
                    if (submitted > 0) progressed = true;
                } else |_| {}
            }
            if ((self.reap_internal(0) catch 0) > 0) progressed = true;
            if (!progressed and self.cleanup_can_block(cancel_wake, cancel_timeouts)) {
                if ((self.reap_internal(1) catch 0) > 0) progressed = true;
            }
        }
        _ = self.reap_internal(0) catch 0;
        std.debug.assert(!self.state.has_in_flight_work());
    }
    fn reap_internal(self: *IoUringBackend, wait_nr: u32) Err!u32 {
        const batch_max: usize = self.raw_cqes.len;
        const reaped = self.ring.copy_cqes(self.raw_cqes[0..batch_max], wait_nr) catch |err| {
            if (err == error.SignalInterrupt) return 0;
            return sys.map_ring_error(err);
        };
        for (self.raw_cqes[0..reaped]) |cqe| {
            switch (self.state.classify_cqe(cqe.user_data, cqe.res, cqe.flags, ecanceled_neg)) {
                .wake_rearm => self.drain_wake(),
                else => {},
            }
        }
        return reaped;
    }
    fn cqe_interest(self: *const IoUringBackend, user_data: u64, res: i32) contract.Interest {
        if (res < 0) return .{};
        const decoded = contract.UserData.decode(user_data) orelse return .{};
        if (decoded.tag != .oneshot) return .{};
        const index: usize = @intCast(decoded.index);
        if (index >= self.state.oneshots.len) return .{};
        const slot = self.state.oneshots[index];
        if (slot.generation != decoded.generation) return .{};
        const kind: io_uring_state.OpKind = @fromBackingInt(slot.op_kind);
        if (kind != .poll_add) return .{};
        return sys.translate_poll_events(@intCast(res));
    }
    pub fn wake(self: *IoUringBackend) void {
        const value: u64 = 1;
        const bytes: [*]const u8 = @ptrCast(&value);
        var attempt: usize = 0;
        while (attempt < wake_retry_max) : (attempt += 1) {
            const errno = linux.errno(linux.write(self.wake_fd, bytes, @sizeOf(u64)));
            if (errno == .SUCCESS or errno == .AGAIN) return;
            if (errno == .INTR) continue;
            std.debug.assert(false);
            return;
        }
    }
    fn drain_wake(self: *IoUringBackend) void {
        var value: u64 = 0;
        const bytes: [*]u8 = @ptrCast(&value);
        var attempt: usize = 0;
        while (attempt < wake_drain_max) : (attempt += 1) {
            const rc = linux.read(self.wake_fd, bytes, @sizeOf(u64));
            const errno = linux.errno(rc);
            if (errno == .SUCCESS) {
                std.debug.assert(rc == @sizeOf(u64));
                return;
            }
            if (errno == .AGAIN) return;
            if (errno == .INTR) continue;
            std.debug.assert(false);
            return;
        }
    }
    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *IoUringBackend, timeout_ns: ?u64) Err![]const contract.ReadyEvent {
        const batch_max: usize = self.raw_cqes.len;
        std.debug.assert(batch_max > 0 and batch_max == self.ready_events.len);
        if (!self.state.wake_armed) {
            if (self.state.staged_sqes >= self.state.config.sq_entries) {
                _ = try self.submit_pending(0);
            }
            const wake_ud = try self.state.arm_wake();
            _ = self.ring.poll_add(wake_ud, self.wake_fd, linux.POLL.IN) catch |err| {
                self.state.rollback_wake();
                return sys.map_ring_error(err);
            };
        }
        var timeout_staged = false;
        if (timeout_ns) |requested| {
            if (requested > 0 and self.ring.cq_ready() == 0 and !self.timeout_spec_pinned and
                self.state.can_accept_control_sqe())
            {
                if (self.state.stage_timeout()) |timeout_ud| {
                    self.timeout_spec = sys.timespec_from_ns(requested);
                    if (self.ring.timeout(timeout_ud, &self.timeout_spec, 1, 0)) |_| {
                        self.timeout_spec_pinned = true;
                        timeout_staged = true;
                    } else |_| {
                        self.state.rollback_timeout();
                    }
                } else |_| {
                    // Control reserve is full; fall through to a non-blocking flush below.
                }
            }
        }
        const cq_waiting = self.ring.cq_ready() > 0;
        const zero_timeout = if (timeout_ns) |value| value == 0 else false;
        const can_block = blk: {
            if (!self.state.wake_armed) break :blk false;
            if (timeout_ns == null) break :blk true;
            if (zero_timeout) break :blk false;
            break :blk timeout_staged;
        };
        const wait_nr: u32 = if (cq_waiting or zero_timeout or !can_block) 0 else 1;
        _ = try self.submit_pending(wait_nr);
        var reaped: u32 = 0;
        if (self.ring.copy_cqes(self.raw_cqes[0..batch_max], 0)) |count| {
            reaped = count;
        } else |err| {
            if (err != error.SignalInterrupt) return sys.map_ring_error(err);
        }
        var out_len: usize = 0;
        for (self.raw_cqes[0..reaped]) |cqe| {
            const interest = self.cqe_interest(cqe.user_data, cqe.res);
            const action = self.state.classify_cqe(cqe.user_data, cqe.res, cqe.flags, ecanceled_neg);
            switch (action) {
                .ignore => {},
                .wake_rearm => self.drain_wake(),
                .cancel_reaped => {},
                .oneshot_complete => |raw_event| {
                    var event = raw_event;
                    event.set_interest(interest);
                    std.debug.assert(out_len < batch_max);
                    self.ready_events[out_len] = event;
                    out_len += 1;
                },
                .multishot_event => |ms_event| {
                    var event = ms_event.event;
                    if (ms_event.buffer_id) |buffer_id| event.reserved = buffer_id;
                    std.debug.assert(out_len < batch_max);
                    self.ready_events[out_len] = event;
                    out_len += 1;
                },
            }
        }
        return self.ready_events[0..out_len];
    }
    fn rollback_sqe(self: *IoUringBackend, id: OpId) Err {
        self.state.rollback_oneshot(id);
        return error.QueueFull;
    }
    pub fn submit_nop(self: *IoUringBackend, token: u64) Err!OpId {
        const staged = try self.state.stage_oneshot(-1, .nop, token, false);
        _ = self.ring.nop(staged.user_data) catch return self.rollback_sqe(staged.id);
        return staged.id;
    }
    pub fn submit_poll_add(self: *IoUringBackend, fd: posix.Fd, interest: contract.Interest, token: u64) Err!OpId {
        if (!fd.is_valid()) return error.InvalidArgument;
        const mask = try sys.poll_mask(interest);
        const staged = try self.state.stage_oneshot(fd.raw(), .poll_add, token, false);
        _ = self.ring.poll_add(staged.user_data, fd.raw(), mask) catch return self.rollback_sqe(staged.id);
        return staged.id;
    }
    pub fn submit_read(self: *IoUringBackend, fd: posix.Fd, buf: []u8, offset: u64, token: u64) Err!OpId {
        if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .read, token, true);
        _ = self.ring.read(st.user_data, fd.raw(), .{ .buffer = buf }, offset) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_write(self: *IoUringBackend, fd: posix.Fd, buf: []const u8, offset: u64, token: u64) Err!OpId {
        if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .write, token, true);
        _ = self.ring.write(st.user_data, fd.raw(), buf, offset) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_accept(
        self: *IoUringBackend,
        fd: posix.Fd,
        addr: ?*std.posix.sockaddr,
        addrlen: ?*std.posix.socklen_t,
        flags: u32,
        token: u64,
    ) Err!OpId {
        if (!fd.is_valid() or (addr == null) != (addrlen == null)) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .accept, token, false);
        _ = self.ring.accept(st.user_data, fd.raw(), addr, addrlen, flags) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_connect(
        self: *IoUringBackend,
        fd: posix.Fd,
        addr: *const std.posix.sockaddr,
        addrlen: std.posix.socklen_t,
        token: u64,
    ) Err!OpId {
        if (!fd.is_valid() or addrlen == 0) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .connect, token, false);
        _ = self.ring.connect(st.user_data, fd.raw(), addr, addrlen) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_send(self: *IoUringBackend, fd: posix.Fd, buf: []const u8, flags: u32, token: u64) Err!OpId {
        if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .send, token, true);
        const send_flags: u32 = flags | @as(u32, linux.MSG.NOSIGNAL);
        _ = self.ring.send(st.user_data, fd.raw(), buf, send_flags) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_recv(self: *IoUringBackend, fd: posix.Fd, buf: []u8, flags: u32, token: u64) Err!OpId {
        if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
        const st = try self.state.stage_oneshot(fd.raw(), .recv, token, true);
        _ = self.ring.recv(st.user_data, fd.raw(), .{ .buffer = buf }, flags) catch return self.rollback_sqe(st.id);
        return st.id;
    }
    pub fn submit_close(self: *IoUringBackend, fd: posix.Fd, token: u64) Err!OpId {
        if (!fd.is_valid()) return error.InvalidArgument;
        const staged = try self.state.stage_oneshot(fd.raw(), .close, token, false);
        _ = self.ring.close(staged.user_data, fd.raw()) catch return self.rollback_sqe(staged.id);
        return staged.id;
    }
    pub fn cancel_oneshot(self: *IoUringBackend, id: OpId) Err!void {
        var rollback_state: OneshotState = .submitted;
        if (id.is_valid() and @as(usize, id.index) < self.state.oneshots.len) {
            const slot = self.state.oneshots[@intCast(id.index)];
            if (slot.generation == id.generation and slot.get_state() == .staged) rollback_state = .staged;
        }
        const cancel = try self.state.begin_cancel_oneshot(id);
        _ = self.ring.cancel(cancel.cancel_user_data, cancel.target_user_data, 0) catch {
            self.state.rollback_cancel_oneshot(id, rollback_state);
            return error.QueueFull;
        };
    }
    pub fn cancel_multishot(self: *IoUringBackend, id: OpId) Err!void {
        const cancel = try self.state.begin_cancel_multishot(id);
        _ = self.ring.cancel(cancel.cancel_user_data, cancel.target_user_data, 0) catch {
            self.state.rollback_cancel_multishot(id);
            return error.QueueFull;
        };
    }
    pub fn capabilities(self: *const IoUringBackend) contract.RingCapabilities {
        return self.caps;
    }
    pub fn is_buffer_pinned(self: *const IoUringBackend, id: OpId) bool {
        return self.state.is_buffer_pinned(id);
    }
    pub fn has_user_work(self: *const IoUringBackend) bool {
        return self.state.has_user_work();
    }
};
comptime {
    contract.validate_backend(IoUringBackend);
}
