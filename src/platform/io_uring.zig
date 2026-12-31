//! Linux io_uring backend over std.os.linux.IoUring.
//! Setup and the opcode probe run once at init. All storage is allocated up front,
//! per-operation submission never allocates, and completions flow through RingState.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const io_uring_state = @import("io_uring/state.zig");
const sys = @import("io_uring/sys.zig");
const ops = @import("io_uring/ops.zig");
const metrics_mod = @import("../loop/metrics.zig");

const linux = std.os.linux;

const Err = errors.Error;

const OpId = io_uring_state.OpId;

const cleanup_attempts_max: usize = 512;

const max_sq_entries: u16 = sys.max_sq_entries;

const ecanceled_neg: i32 = -@as(i32, @intCast(@backingInt(linux.E.CANCELED)));

// 32-bit targets cannot perform 64-bit atomics without libatomic; wake
// counters remain diagnostic and widen to u64 when snapshots are read.
const AtomicCounter = if (@sizeOf(usize) >= 8) u64 else u32;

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

pub const InitResult = union(enum) {
    ready: IoUringBackend,
    probe: ProbeOutcome,
};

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
    if (!sys.baseline_supported(probe) or
        !probe.is_supported(.NOP) or
        !probe.is_supported(.CLOSE))
    {
        const caps = sys.probe_opcode_capabilities(probe);
        ring.deinit();
        return .{ .probe = .{ .status = .missing_baseline, .capabilities = caps } };
    }

    const caps = sys.probe_capabilities(&ring, probe);
    const wake_raw = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    const wake_errno = linux.errno(wake_raw);
    if (wake_errno != .SUCCESS) {
        ring.deinit();
        const status: contract.RingSetupStatus = if (wake_errno == .MFILE or
            wake_errno == .NFILE or
            wake_errno == .NOMEM)
            .resource_exhausted
        else
            .unexpected;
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
    counters: metrics_mod.BackendCounters = .{},
    wake_calls: std.atomic.Value(AtomicCounter) = .init(0),
    wake_syscalls: std.atomic.Value(AtomicCounter) = .init(0),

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

        self.counters.submit_syscalls += 1;
        self.counters.syscalls += 1;
        if (self.ring.submit_and_wait(wait_nr)) |submitted| {
            std.debug.assert(submitted <= staged_before);
            self.counters.sqes_submitted += @as(u64, submitted);
            self.state.mark_submitted(submitted);
            if (self.ring.sq_ready() == 0) self.timeout_spec_pinned = false;
            return submitted;
        } else |err| {
            const pending = self.ring.sq_ready();
            std.debug.assert(pending <= staged_before);
            const consumed = staged_before - pending;
            if (consumed > 0) {
                self.counters.sqes_submitted += @as(u64, consumed);
                self.state.mark_submitted(consumed);
            }
            if (pending == 0) self.timeout_spec_pinned = false;
            if (err == error.SignalInterrupt) return consumed;
            return sys.map_ring_error(err);
        }
    }

    fn stage_cleanup_cancels(
        self: *IoUringBackend,
        cancel_wake: *bool,
        cancel_timeouts: *bool,
    ) bool {
        return ops.stage_cleanup_cancels(IoUringBackend, self, cancel_wake, cancel_timeouts);
    }

    fn cleanup_can_block(
        self: *const IoUringBackend,
        cancel_wake: bool,
        cancel_timeouts: bool,
    ) bool {
        return sys.cleanup_can_block(&self.state, cancel_wake, cancel_timeouts);
    }

    fn cleanup_in_flight(self: *IoUringBackend) void {
        var cancel_wake = false;
        var cancel_timeouts = false;
        var attempts: usize = 0;
        self.state.cleanup_mode = true;
        defer self.state.cleanup_mode = false;

        while (self.state.has_in_flight_work() and
            attempts < cleanup_attempts_max) : (attempts += 1)
        {
            var progressed = false;

            // Best-effort cleanup: all ignored errors are retried across bounded iterations.
            if (self.submit_pending(0)) |submitted| {
                progressed = progressed or submitted > 0;
            } else |_| {}
            if ((self.reap_internal(0) catch 0) > 0) progressed = true;
            if (self.stage_cleanup_cancels(&cancel_wake, &cancel_timeouts)) progressed = true;

            if (self.state.staged_sqes > 0 or self.ring.sq_ready() > 0) {
                // Best-effort cleanup: retry after reaping any available completions.
                if (self.submit_pending(0)) |submitted| {
                    progressed = progressed or submitted > 0;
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

    fn drain_wake(self: *IoUringBackend) void {
        const attempts = sys.drain_wake_eventfd(self.wake_fd);
        self.counters.wake_syscalls += @as(u64, attempts);
        self.counters.syscalls += @as(u64, attempts);
    }

    /// Matches std IoUring.copy_cqes: ready CQEs are copied from userspace
    /// without entering the kernel, even when wait_nr is nonzero.
    fn copy_cqes_enters(self: *IoUringBackend, wait_nr: u32) bool {
        if (self.ring.cq_ready() > 0) return false;
        return self.ring.cq_ring_needs_flush() or wait_nr > 0;
    }

    fn reap_internal(self: *IoUringBackend, wait_nr: u32) Err!u32 {
        const batch_max: usize = self.raw_cqes.len;
        if (self.copy_cqes_enters(wait_nr)) {
            self.counters.reap_syscalls += 1;
            self.counters.syscalls += 1;
        }
        const reaped = self.ring.copy_cqes(self.raw_cqes[0..batch_max], wait_nr) catch |err| {
            if (err == error.SignalInterrupt) return 0;
            return sys.map_ring_error(err);
        };

        for (self.raw_cqes[0..reaped]) |cqe| {
            switch (self.state.classify_cqe(
                cqe.user_data,
                cqe.res,
                cqe.flags,
                ecanceled_neg,
            )) {
                .wake_rearm => self.drain_wake(),
                else => {},
            }
        }
        return reaped;
    }

    pub fn wake(self: *IoUringBackend) void {
        // Monotonic RMWs suffice for diagnostic wake totals: no payload memory
        // or wake-ordering state is published through these counters.
        _ = self.wake_calls.fetchAdd(1, .monotonic);
        const attempts = sys.wake_eventfd(self.wake_fd);
        if (attempts > 0) _ = self.wake_syscalls.fetchAdd(@intCast(attempts), .monotonic);
    }

    /// Ready events borrow internal backend storage and stay valid only until the next poll() or deinit().
    pub fn poll(self: *IoUringBackend, timeout_ns: ?u64) Err![]const contract.ReadyEvent {
        const batch_max: usize = self.raw_cqes.len;
        std.debug.assert(batch_max > 0 and batch_max == self.ready_events.len);
        self.counters.poll_calls += 1;
        const syscalls_before = self.counters.submit_syscalls + self.counters.reap_syscalls;
        defer {
            const syscalls_after = self.counters.submit_syscalls + self.counters.reap_syscalls;
            self.counters.poll_syscalls += syscalls_after - syscalls_before;
        }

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
            if (requested > 0 and
                self.ring.cq_ready() == 0 and
                !self.timeout_spec_pinned and
                self.state.can_accept_control_sqe())
            {
                if (sys.try_stage_timeout(&self.state, &self.ring, &self.timeout_spec, requested)) {
                    self.timeout_spec_pinned = true;
                    timeout_staged = true;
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
        if (self.copy_cqes_enters(0)) {
            self.counters.reap_syscalls += 1;
            self.counters.syscalls += 1;
        }
        if (self.ring.copy_cqes(self.raw_cqes[0..batch_max], 0)) |count| {
            reaped = count;
        } else |err| {
            if (err != error.SignalInterrupt) return sys.map_ring_error(err);
        }

        var out_len: usize = 0;
        for (self.raw_cqes[0..reaped]) |cqe| {
            const interest = sys.cqe_interest(self.state.oneshots, cqe.user_data, cqe.res);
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
                    event.reserved = ms_event.buffer_id orelse event.reserved;
                    std.debug.assert(out_len < batch_max);
                    self.ready_events[out_len] = event;
                    out_len += 1;
                },
            }
        }
        self.counters.ready_events += @as(u64, @intCast(out_len));
        return self.ready_events[0..out_len];
    }

    pub fn submit_nop(self: *IoUringBackend, token: u64) Err!OpId {
        return ops.submit_nop(IoUringBackend, self, token);
    }

    pub fn submit_poll_add(
        self: *IoUringBackend,
        fd: posix.Fd,
        interest: contract.Interest,
        token: u64,
    ) Err!OpId {
        return ops.submit_poll_add(IoUringBackend, self, fd, interest, token);
    }

    pub fn submit_read(
        self: *IoUringBackend,
        fd: posix.Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) Err!OpId {
        return ops.submit_read(IoUringBackend, self, fd, buf, offset, token);
    }

    pub fn submit_write(
        self: *IoUringBackend,
        fd: posix.Fd,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) Err!OpId {
        return ops.submit_write(IoUringBackend, self, fd, buf, offset, token);
    }

    pub fn submit_accept(
        self: *IoUringBackend,
        fd: posix.Fd,
        addr: ?*std.posix.sockaddr,
        addrlen: ?*std.posix.socklen_t,
        flags: u32,
        token: u64,
    ) Err!OpId {
        return ops.submit_accept(IoUringBackend, self, fd, addr, addrlen, flags, token);
    }

    pub fn submit_connect(
        self: *IoUringBackend,
        fd: posix.Fd,
        addr: *const std.posix.sockaddr,
        addrlen: std.posix.socklen_t,
        token: u64,
    ) Err!OpId {
        return ops.submit_connect(IoUringBackend, self, fd, addr, addrlen, token);
    }

    pub fn submit_send(
        self: *IoUringBackend,
        fd: posix.Fd,
        buf: []const u8,
        flags: u32,
        token: u64,
    ) Err!OpId {
        return ops.submit_send(IoUringBackend, self, fd, buf, flags, token);
    }

    pub fn submit_recv(
        self: *IoUringBackend,
        fd: posix.Fd,
        buf: []u8,
        flags: u32,
        token: u64,
    ) Err!OpId {
        return ops.submit_recv(IoUringBackend, self, fd, buf, flags, token);
    }

    pub fn submit_close(self: *IoUringBackend, fd: posix.Fd, token: u64) Err!OpId {
        return ops.submit_close(IoUringBackend, self, fd, token);
    }

    pub fn cancel_oneshot(self: *IoUringBackend, id: OpId) Err!void {
        return ops.cancel_oneshot(IoUringBackend, self, id);
    }

    pub fn cancel_multishot(self: *IoUringBackend, id: OpId) Err!void {
        return ops.cancel_multishot(IoUringBackend, self, id);
    }

    /// Returns loop-thread counters merged with cross-thread wake atomics.
    pub fn metrics(self: *const IoUringBackend) metrics_mod.BackendCounters {
        var result = self.counters;
        // Monotonic loads suffice for diagnostic wake totals; no payload or
        // ordering state is synchronized through them.
        const wake_writes = @as(u64, self.wake_syscalls.load(.monotonic));
        result.wake_calls = @as(u64, self.wake_calls.load(.monotonic));
        // Loop-thread drain reads live in counters.wake_syscalls; wake writes
        // are cross-thread atomic attempts, and both count toward syscalls.
        result.wake_syscalls += wake_writes;
        result.syscalls += wake_writes;
        return result;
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
