//! Linux io_uring backend over std.os.linux.IoUring.
//! Setup and the opcode probe run once at init. All storage is allocated up front,
//! per-operation submission never allocates, and completions flow through RingState.

const std = @import("std");
const errors = @import("../core/error.zig");
const contract = @import("contract.zig");
const posix = @import("posix.zig");
const io_uring_state = @import("io_uring/state.zig");
const ring_types = @import("io_uring/types.zig");
const sys = @import("io_uring/sys.zig");
const ops = @import("io_uring/ops.zig");
const wake_gate_mod = @import("wake_gate.zig");
const metrics_mod = @import("../loop/metrics.zig");

const linux = std.os.linux;

const Err = errors.Error;

const OpId = io_uring_state.OpId;

const cleanup_attempts_max: usize = 512;

const max_sq_entries: u16 = sys.max_sq_entries;

const ecanceled_neg: i32 = -@as(i32, @intCast(@backingInt(linux.E.CANCELED)));

const ebadf_neg: i32 = -@as(i32, @intCast(@backingInt(linux.E.BADF)));

comptime {
    std.debug.assert(io_uring_state.cqe_flag_buffer == linux.IORING_CQE_F_BUFFER);
    std.debug.assert(io_uring_state.cqe_flag_more == linux.IORING_CQE_F_MORE);
    std.debug.assert(io_uring_state.cqe_buffer_shift == linux.IORING_CQE_BUFFER_SHIFT);
    std.debug.assert(ring_types.wake_read_bytes == @sizeOf(u64));
    std.debug.assert(ring_types.neg_eintr == -@as(i32, @intCast(@backingInt(linux.E.INTR))));
    std.debug.assert(ring_types.neg_eagain == -@as(i32, @intCast(@backingInt(linux.E.AGAIN))));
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
    var ring_deinited = false;
    errdefer if (!ring_deinited) ring.deinit();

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
    const wake_buf = try gpa.create([8]u8);
    errdefer gpa.destroy(wake_buf);
    wake_buf.* = @splat(0);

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

    const wake_mode = sys.probe_wake_mode(&ring, &state, wake_fd, wake_buf) catch |err| {
        // Unmap the ring before errdefers free the borrowed wake buffer and state.
        ring.deinit();
        ring_deinited = true;
        return err;
    };

    return .{ .ready = .{
        .gpa = gpa,
        .ring = ring,
        .wake_fd = wake_fd,
        .wake_buf = wake_buf,
        .wake_mode = wake_mode,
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
    wake_buf: *[8]u8,
    wake_mode: io_uring_state.WakeMode,
    config: Config,
    caps: contract.RingCapabilities,
    raw_cqes: []linux.io_uring_cqe,
    ready_events: []contract.ReadyEvent,
    state: io_uring_state.RingState,
    timeout_spec: linux.kernel_timespec,
    timeout_spec_pinned: bool,
    counters: metrics_mod.BackendCounters = .{},
    wake_gate: wake_gate_mod.WakeGate = .{},
    wake_metrics: wake_gate_mod.WakeMetrics = .{},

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
        std.debug.assert(self.wake_gate.current_state() != .sleeping);
        self.cleanup_in_flight();
        sys.close_internal(self.wake_fd);
        self.ring.deinit();
        self.gpa.destroy(self.wake_buf);
        self.state.deinit(self.gpa);
        self.gpa.free(self.ready_events);
        self.gpa.free(self.raw_cqes);
    }

    fn arm_wake(self: *IoUringBackend) Err!void {
        if (self.wake_mode == .read_in_ring) {
            return sys.arm_wake_read(&self.ring, &self.state, self.wake_fd, self.wake_buf);
        }
        return sys.arm_wake_poll(&self.ring, &self.state, self.wake_fd);
    }

    fn drain_wake(self: *IoUringBackend) void {
        const attempts = sys.drain_wake_eventfd(self.wake_fd);
        self.counters.wake_syscalls += @intCast(attempts);
        self.counters.syscalls += @intCast(attempts);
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
            const action = self.state.classify_cqe_mode(
                cqe.user_data,
                cqe.res,
                cqe.flags,
                ecanceled_neg,
                self.wake_mode,
            );
            switch (action) {
                .wake_rearm => if (self.wake_mode == .poll_add_drain) self.drain_wake(),
                else => {},
            }
        }
        return reaped;
    }

    pub fn wake(self: *IoUringBackend) void {
        self.wake_metrics.record_call();
        if (!self.wake_gate.notify()) return;
        const attempts = sys.wake_eventfd(self.wake_fd);
        self.wake_metrics.record_syscalls(@intCast(attempts));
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
            try self.arm_wake();
        }

        const cq_waiting = self.ring.cq_ready() > 0;
        const zero_timeout = if (timeout_ns) |value| value == 0 else false;
        const finite_timeout = if (timeout_ns) |value| value > 0 else false;
        const wants_block = !cq_waiting and !zero_timeout and self.state.wake_armed;
        const can_block = wants_block and (!finite_timeout or
            (!self.timeout_spec_pinned and self.state.can_accept_control_sqe()));

        if (can_block) {
            if (self.wake_gate.enter_sleep()) {
                // Preserve a pending notification only on a submit error.
                errdefer self.wake_gate.exit_sleep();
                var wait_nr: u32 = 1;
                if (finite_timeout) {
                    const requested = timeout_ns.?;
                    if (sys.try_stage_timeout(&self.state, &self.ring, &self.timeout_spec, requested)) {
                        self.timeout_spec_pinned = true;
                    } else {
                        wait_nr = 0;
                    }
                }
                _ = try self.submit_pending(wait_nr);
                self.wake_gate.exit_sleep();
                _ = self.wake_gate.consume_awake();
            } else {
                // A pending gate notification downgrades the blocking wait.
                _ = try self.submit_pending(0);
            }
        } else {
            _ = try self.submit_pending(0);
            _ = self.wake_gate.consume_awake();
        }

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
        var wake_error: ?errors.Error = null;
        for (self.raw_cqes[0..reaped]) |cqe| {
            const action = self.state.classify_cqe_mode(
                cqe.user_data,
                cqe.res,
                cqe.flags,
                ecanceled_neg,
                self.wake_mode,
            );
            switch (action) {
                .ignore, .wake_interrupted, .wake_canceled, .cancel_reaped => {},
                .wake_rearm => {
                    if (self.wake_mode == .poll_add_drain) self.drain_wake();
                },
                .wake_would_block => {
                    // A read-mode EAGAIN completion stays rearmable and never fails poll().
                    if (self.wake_mode == .poll_add_drain) {
                        wake_error = wake_error orelse error.WouldBlock;
                    }
                },
                .wake_protocol_error => |raw| {
                    const mapped: errors.Error = if (raw == ebadf_neg) error.InvalidArgument else error.Os;
                    wake_error = wake_error orelse mapped;
                },
                .oneshot_complete => |raw_event| {
                    std.debug.assert(out_len < batch_max);
                    self.ready_events[out_len] = raw_event;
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
        if (out_len > 0) return self.ready_events[0..out_len];
        if (wake_error) |err| return err;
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

    pub fn cancel_stream_token(self: *IoUringBackend, token: u64) Err!void {
        // Stale cancel-requested or discarded matches are skipped so a live
        // same-token operation is still canceled; a second call stays a no-op.
        const id = self.state.find_oneshot_by_token(token) orelse return;
        try self.cancel_oneshot(id);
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
        const wake_writes = self.wake_metrics.load_syscalls();
        result.wake_calls += self.wake_metrics.load_calls();
        // Gate-admitted writes count via wake metrics; loop-thread poll-add
        // fallback drains are already in counters.wake_syscalls.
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

    pub fn wake_mode_for_test(self: *const IoUringBackend) io_uring_state.WakeMode {
        return self.wake_mode;
    }
};

comptime {
    contract.validate_backend(IoUringBackend);
}
