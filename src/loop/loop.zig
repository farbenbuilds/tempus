//! Eight-phase single-threaded event loop core.
//!
//! Compiled per backend and clock at comptime with no runtime vtable; callbacks never run inline.
const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const completion = @import("../core/completion.zig");
const timer = @import("timer.zig");
const loop_config = @import("config.zig");
const loop_handles = @import("handles.zig");
const loop_close = @import("close.zig");
const loop_drive = @import("drive.zig");
const snapshot = @import("snapshot.zig");
const observers_driver = @import("observers_driver.zig");
const async_driver = @import("async_driver.zig");
const fs_event_driver = @import("fs_event_driver.zig");
const process_driver = @import("process_driver.zig");
const observers = @import("observers.zig");
const async_mod = @import("async.zig");
const lifecycle = @import("lifecycle.zig");
const metrics_mod = @import("metrics.zig");
const contract = @import("../platform/contract.zig");
const wake_gate = @import("../platform/wake_gate.zig");
pub const ops = @import("ops.zig");
pub const stream_driver = @import("stream_driver.zig");
pub const Phase = loop_config.Phase;
pub const PhaseHook = loop_config.PhaseHook;
pub const Config = loop_config.Config;
pub const derive_poll_timeout_ns = loop_config.derive_poll_timeout_ns;
pub const is_alive_state = loop_config.is_alive_state;
/// Snapshot-safe iterator over registered handles in the intrusive walk list.
pub const HandleWalk = loop_handles.Walk;
/// Comptime-dispatched loop type for a backend and monotonic clock.
///
/// The thread that calls run or run_now is the loop thread. Only wake,
/// async_send, cancel_request, and post_completion may be called from other
/// threads; all other public methods are loop-thread-only. Handles and requests
/// are caller-owned and must stay at stable addresses until their deferred
/// callbacks return; callbacks never run inline from loop methods.
pub fn LoopType(comptime Backend: type, comptime Clock: type) type {
    comptime {
        if (!@hasDecl(Backend, "Event")) @compileError("loop Backend must declare Event");
        if (!@hasDecl(Backend, "init")) @compileError("loop Backend must declare init");
        if (!@hasDecl(Backend, "deinit")) @compileError("loop Backend must declare deinit");
        if (!@hasDecl(Backend, "poll")) @compileError("loop Backend must declare poll");
        if (!@hasDecl(Backend, "wake")) @compileError("loop Backend must declare wake");
        const clock_impl = switch (@typeInfo(Clock)) {
            .pointer => |pointer| pointer.child,
            else => Clock,
        };
        if (!@hasDecl(clock_impl, "now")) @compileError("loop Clock must declare now");
        const now_info = @typeInfo(@TypeOf(clock_impl.now)).@"fn";
        if (now_info.return_type != u64) @compileError("loop Clock.now must return u64");
    }
    return struct {
        const Self = @This();
        pub const Executor = @import("../executor/executor.zig").ExecutorType(Self);
        const OpDriver = ops.Driver(Backend);
        const BackendConfig = if (@hasDecl(Backend, "Config") and @hasDecl(Backend, "init_with_config"))
            Backend.Config
        else
            void;

        backend: Backend,
        clock: Clock,
        config: Config,
        handle_hot: []handle.HotRecord = &.{},
        handle_ptrs: []?*handle.Handle = &.{},
        handle_free: []u32 = &.{},
        handle_free_len: u32 = 0,
        poll_registry: observers.PollRegistry(OpDriver.Fd) = .{},
        observer_batch: []snapshot.Entry = &.{},
        timer_heap: timer.TimerHeap = .{},
        completions: completion.CompletionQueue = .{},
        retained_completions: []*request.Request = &.{},
        retained_completion_len: u32 = 0,
        ops: OpDriver = .{},
        stream_ops: stream_driver.Driver(Backend) = .{},
        timer_batch: []*timer.Timer = &.{},
        close_batch: []*handle.Handle = &.{},
        deferred_events: []Backend.Event = &.{},
        deferred_len: u32 = 0,
        close: loop_close.Queue = .{},
        now_ns: u64 = 0,
        iteration_id: u64 = 0,
        idle_cursor: u32 = 0,
        prepare_cursor: u32 = 0,
        check_cursor: u32 = 0,
        async_cursor: u32 = 0,
        request_sequence_next: u64 = 1,
        alive_handles: u32 = 0,
        active_kind_counts: [handle.kind_count]u32 = @splat(0),
        closing_kind_counts: [handle.kind_count]u32 = @splat(0),
        active_bits: []u64 = &.{},
        closing_bits: []u64 = &.{},
        async_wake_hint: wake_gate.WakeHint = .{},
        pending_requests: u32 = 0,
        loop_ref_count: u32 = 0,
        walk_head: ?*handle.Handle = null,
        iterating: bool = false,
        stop_requested: bool = false,
        counters: metrics_mod.LoopCounters = .{},

        /// Allocates all loop storage once; per-request and per-timer work never allocates.
        pub fn init_in_place(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            config: Config,
        ) errors.Error!void {
            try config.validate();
            const backend = try Backend.init(gpa);
            return lifecycle.init_storage_owned(Self, Backend, Clock, Config, self, gpa, clock, backend, config);
        }

        /// Takes ownership of backend; any failure deinitializes it before returning.
        pub fn init_in_place_with_backend(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            backend: Backend,
            config: Config,
        ) errors.Error!void {
            return lifecycle.init_storage_owned(Self, Backend, Clock, Config, self, gpa, clock, backend, config);
        }

        /// Initializes a backend selected from its own configuration type.
        pub fn init_in_place_with_backend_config(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            backend_config: BackendConfig,
            config: Config,
        ) errors.Error!void {
            if (comptime !(@hasDecl(Backend, "Config") and @hasDecl(Backend, "init_with_config"))) {
                @compileError("loop Backend does not support init_in_place_with_backend_config");
            } else {
                try config.validate();
                const backend = try Backend.init_with_config(gpa, backend_config);
                return lifecycle.init_storage_owned(Self, Backend, Clock, Config, self, gpa, clock, backend, config);
            }
        }

        /// Frees loop-owned storage and backend state; the caller must have
        /// closed every handle and settled every request first.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            lifecycle.deinit(Self, self, gpa);
        }

        /// Returns a loop, timer, and backend metrics snapshot.
        pub fn metrics(self: *const Self) metrics_mod.Snapshot {
            const backend_counters: metrics_mod.BackendCounters =
                if (comptime @hasDecl(Backend, "metrics")) self.backend.metrics() else .{};
            return .{
                .loop = self.counters,
                .timer = self.timer_heap.counters,
                .backend = backend_counters,
            };
        }

        /// Active handles of one kind, maintained in O(1) on every transition.
        pub fn active_kind_count(self: *const Self, kind: handle.HandleKind) u32 {
            return self.active_kind_counts[@intCast(@backingInt(kind))];
        }

        /// Closing handles of one kind, maintained in O(1) on every transition.
        pub fn closing_kind_count(self: *const Self, kind: handle.HandleKind) u32 {
            return self.closing_kind_counts[@intCast(@backingInt(kind))];
        }

        pub fn now(self: *const Self) u64 {
            return self.now_ns;
        }

        pub fn update_time(self: *Self) void {
            const sample = self.clock.now();
            std.debug.assert(sample >= self.now_ns);
            self.now_ns = sample;
        }

        pub fn alive(self: *const Self) bool {
            return is_alive_state(self.loop_ref_count, self.alive_handles, self.pending_requests);
        }

        pub fn ref(self: *Self) void {
            std.debug.assert(self.loop_ref_count < std.math.maxInt(u32));
            self.loop_ref_count += 1;
        }

        pub fn unref(self: *Self) void {
            std.debug.assert(self.loop_ref_count > 0);
            self.loop_ref_count -= 1;
        }

        pub fn stop(self: *Self) void {
            self.stop_requested = true;
        }

        pub fn handle_walk(self: *const Self) HandleWalk {
            return .{ .current = self.walk_head };
        }

        /// Resolves a registered handle's hot record. Once close completes the slot
        /// is released, so loop entry points reject closed handles with
        /// error.InvalidArgument; pure transitions on a closed HotRecord still
        /// report error.Closing.
        pub fn validated_hot(self: *Self, h: *handle.Handle) errors.Error!*handle.HotRecord {
            const slot = h.slot;
            if (!slot.is_valid()) return error.InvalidArgument;
            const index: usize = @intCast(slot.index);
            if (index >= self.handle_hot.len) return error.InvalidArgument;
            const hot = &self.handle_hot[index];
            if (hot.generation != slot.generation or !hot.is_registered()) return error.InvalidArgument;
            return hot;
        }

        pub fn apply_handle_transition(self: *Self, h: *handle.Handle, tr: handle.Transition) void {
            loop_handles.apply_transition(Self, self, h, tr);
        }

        /// Registers a caller-owned handle into a free generation-tagged hot slot.
        pub fn register_handle(self: *Self, h: *handle.Handle, adopted: bool) errors.Error!void {
            if (h.slot.is_valid()) return error.Busy;
            if (self.handle_free_len == 0) return error.QueueFull;
            const free_len = self.handle_free_len - 1;
            const index: usize = self.handle_free[free_len];
            std.debug.assert(index < self.handle_hot.len);
            const hot = &self.handle_hot[index];
            std.debug.assert(hot.get_state() == .unused);
            const generation = handle.SlotId.next_generation(hot.generation);
            const slot: handle.SlotId = .{ .index = @intCast(index), .generation = generation };
            const tr = try handle.transition_register(hot.*, slot, h.kind, adopted);
            if (adopted and h.release_callback == null) return error.InvalidArgument;
            self.handle_free_len = free_len;
            h.slot = slot;
            loop_handles.link(&self.walk_head, h);
            self.handle_ptrs[index] = h;
            self.apply_handle_transition(h, tr);
            std.debug.assert(h.slot.is_valid() and self.handle_hot[index].slot_id().eql(slot));
        }

        pub fn handle_activate(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_activate(hot.*));
        }

        pub fn handle_deactivate(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_deactivate(hot.*));
        }

        pub fn handle_ref(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_ref(hot.*));
        }

        pub fn handle_unref(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_unref(hot.*));
        }

        /// Marks a registered handle adopted; requires a release callback for
        /// its once-only descriptor ownership handoff.
        pub fn handle_adopt(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            const tr = try handle.transition_adopt(hot.*);
            if (h.release_callback == null) return error.InvalidArgument;
            self.apply_handle_transition(h, tr);
        }

        /// Tracks one pending operation so close waits for it to settle.
        pub fn handle_begin_op(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_begin_op(hot.*));
        }

        /// Completes one pending operation and queues close when the last settles.
        pub fn handle_finish_op(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_finish_op(hot.*));
        }

        /// Requests asynchronous close; the close callback runs only in phase eight.
        pub fn close_handle(self: *Self, h: *handle.Handle) errors.Error!void {
            var hot = try self.validated_hot(h);
            switch (hot.get_state()) {
                .closing, .closed => return error.Closing,
                .unused => return error.InvalidArgument,
                .idle, .active => {},
            }
            if (observers.is_poll_kind(h.kind)) {
                try observers_driver.prepare_close(Self, self, h);
                hot = try self.validated_hot(h);
            }
            if (h.kind == .async) {
                const a: *async_mod.Async = @fieldParentPtr("handle", h);
                try async_driver.prepare_close(Self, self, a);
                hot = try self.validated_hot(h);
            }
            if (h.kind == .fs_event) {
                try fs_event_driver.prepare_close(Self, self, h);
                hot = try self.validated_hot(h);
            }
            if (h.kind == .process) {
                try process_driver.prepare_close(Self, self, h);
                hot = try self.validated_hot(h);
            }
            if (h.prepare_close) |prepare| {
                try prepare(h);
                hot = try self.validated_hot(h);
            }
            const tr = try handle.transition_request_close(hot.*);
            self.apply_handle_transition(h, tr);
            if (h.kind == .timer) _ = self.timer_heap.disarm_handle(h);
            self.ops.cancel_for_handle(Self, self, h);
            self.stream_ops.cancel_for_handle(Self, self, h);
        }

        /// Thread-safe wake delegation to the backend poller.
        pub fn wake(self: *Self) void {
            self.backend.wake();
        }

        /// Registers backend readiness for a bound request through optional ops.
        pub fn watch_fd(
            self: *Self,
            req: *request.Request,
            fd: OpDriver.Fd,
            interest: OpDriver.Interest,
        ) errors.Error!void {
            return self.ops.watch_fd(Self, self, req, fd, interest);
        }

        /// Submits a backend read for a bound or standalone file request through optional ops.
        pub fn submit_read(
            self: *Self,
            req: *request.Request,
            fd: OpDriver.Fd,
            buf: []u8,
            offset: u64,
        ) errors.Error!void {
            return self.ops.submit_read(Self, self, req, fd, buf, offset);
        }

        /// Submits a backend write for a bound or standalone file request through optional ops.
        pub fn submit_write(
            self: *Self,
            req: *request.Request,
            fd: OpDriver.Fd,
            buf: []const u8,
            offset: u64,
        ) errors.Error!void {
            return self.ops.submit_write(Self, self, req, fd, buf, offset);
        }

        /// Arms or rearms a registered timer from the loop's cached monotonic time.
        pub fn timer_arm(self: *Self, t: *timer.Timer, timeout_ns: u64, repeat_ns: u64) errors.Error!void {
            const hot = try self.validated_hot(&t.handle);
            const sequence = self.timer_heap.sequence_next;
            const tr = try timer.transition_arm(hot.*, self.now_ns, timeout_ns, repeat_ns, sequence);
            try self.timer_heap.arm_at_now(t, tr.deadline_ns, repeat_ns, self.now_ns);
            std.debug.assert(t.is_armed() and t.sequence == sequence);
            self.apply_handle_transition(&t.handle, tr.handle_transition);
            std.debug.assert(t.repeat_ns == repeat_ns);
        }

        fn observer_start(self: *Self, h: *handle.Handle, kind: handle.HandleKind) errors.Error!void {
            const hot = try self.validated_hot(h);
            if (hot.get_kind() != kind) return error.InvalidArgument;
            self.apply_handle_transition(h, try handle.transition_activate(hot.*));
        }

        fn observer_stop(self: *Self, h: *handle.Handle, kind: handle.HandleKind) errors.Error!void {
            const hot = try self.validated_hot(h);
            if (hot.get_kind() != kind) return error.InvalidArgument;
            self.apply_handle_transition(h, try handle.transition_deactivate(hot.*));
        }

        pub fn idle_start(self: *Self, w: *observers.Idle) errors.Error!void {
            return self.observer_start(&w.handle, .idle);
        }

        pub fn idle_stop(self: *Self, w: *observers.Idle) errors.Error!void {
            return self.observer_stop(&w.handle, .idle);
        }

        pub fn prepare_start(self: *Self, w: *observers.Prepare) errors.Error!void {
            return self.observer_start(&w.handle, .prepare);
        }

        pub fn prepare_stop(self: *Self, w: *observers.Prepare) errors.Error!void {
            return self.observer_stop(&w.handle, .prepare);
        }

        pub fn check_start(self: *Self, w: *observers.Check) errors.Error!void {
            return self.observer_start(&w.handle, .check);
        }

        pub fn check_stop(self: *Self, w: *observers.Check) errors.Error!void {
            return self.observer_stop(&w.handle, .check);
        }

        /// Loop-thread poll registration/start; the caller keeps the poll handle
        /// stable until its close callback, and callbacks repeat on readiness.
        pub fn poll_start(
            self: *Self,
            p: *observers.Poll,
            fd: OpDriver.Fd,
            interest: contract.Interest,
        ) errors.Error!void {
            return observers_driver.poll_start(Self, .poll, self, p, fd, interest);
        }

        /// Loop-thread interest update on an already started poll handle.
        pub fn poll_update(self: *Self, p: *observers.Poll, interest: contract.Interest) errors.Error!void {
            return observers_driver.poll_update(Self, .poll, self, p, interest);
        }

        pub fn poll_stop(self: *Self, p: *observers.Poll) errors.Error!void {
            return observers_driver.poll_stop(Self, .poll, self, p);
        }

        /// Loop-thread filesystem descriptor readiness start; the borrowed
        /// descriptor stays caller-owned and callbacks repeat on readiness.
        pub fn fs_poll_start(
            self: *Self,
            p: *observers.FsPoll,
            fd: OpDriver.Fd,
            interest: contract.Interest,
        ) errors.Error!void {
            return observers_driver.poll_start(Self, .fs_poll, self, p, fd, interest);
        }

        /// Loop-thread interest update on an already started filesystem poll.
        pub fn fs_poll_update(self: *Self, p: *observers.FsPoll, interest: contract.Interest) errors.Error!void {
            return observers_driver.poll_update(Self, .fs_poll, self, p, interest);
        }

        pub fn fs_poll_stop(self: *Self, p: *observers.FsPoll) errors.Error!void {
            return observers_driver.poll_stop(Self, .fs_poll, self, p);
        }
        /// Loop-thread filesystem watcher start; path preparation runs on executor.
        pub fn fs_event_start(
            self: *Self,
            e: *@import("../filesystem/fs_event.zig").FsEvent,
            executor: *Executor,
            path: []const u8,
            buffer: []u8,
            options: @import("../filesystem/fs_event.zig").Options,
        ) errors.Error!void {
            return fs_event_driver.start(Self, self, e, executor, path, buffer, options);
        }
        pub fn fs_event_stop(self: *Self, e: *@import("../filesystem/fs_event.zig").FsEvent) errors.Error!void {
            return fs_event_driver.stop(Self, self, e);
        }
        /// Initializes, registers, and activates an async handle in one step.
        pub fn async_init(
            self: *Self,
            a: *async_mod.Async,
            callback: async_mod.Callback,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            a.init_in_place(callback, close_callback, userdata);
            try self.register_handle(&a.handle, false);
            try async_driver.start(Self, self, a);
        }
        pub fn async_start(self: *Self, a: *async_mod.Async) errors.Error!void {
            return async_driver.start(Self, self, a);
        }
        pub fn async_stop(self: *Self, a: *async_mod.Async) errors.Error!void {
            return async_driver.stop(Self, self, a);
        }
        /// Thread-safe async send delegated to the handle's published wake hook.
        pub fn async_send(self: *Self, a: *async_mod.Async) errors.Error!void {
            _ = self;
            return a.send();
        }
        /// Stops a timer and deactivates its handle, including timers popped into the batch.
        pub fn timer_stop(self: *Self, t: *timer.Timer) errors.Error!void {
            const hot = try self.validated_hot(&t.handle);
            const tr = try timer.transition_disarm(hot.*, t.is_armed());
            _ = self.timer_heap.disarm(t);
            if (tr.handle_transition) |ht| {
                self.apply_handle_transition(&t.handle, ht);
                return;
            }
            // A due timer popped into this batch is unarmed; deactivate it so the snapshot skips it.
            if (hot.get_state() == .active and !t.is_armed())
                self.apply_handle_transition(&t.handle, try handle.transition_deactivate(hot.*));
        }
        /// Accepts one active request on the loop thread; its callback runs later.
        pub fn submit_request(self: *Self, req: *request.Request) errors.Error!void {
            return loop_drive.submit_request(Self, self, req);
        }
        pub fn enqueue_request(self: *Self, req: *request.Request) errors.Error!void {
            _ = self;
            _ = try req.try_enqueue_atomic();
        }
        pub fn activate_request(self: *Self, req: *request.Request) errors.Error!void {
            _ = self;
            _ = try req.try_activate_atomic();
        }
        /// Requests explicit cancellation of an active backend operation through a
        /// distinct caller-owned cancel request; both callbacks run on the loop.
        pub fn cancel_operation(
            self: *Self,
            io: std.Io,
            target: *request.Request,
            cancel: *request.Request,
        ) errors.Error!request.CancelOutcome {
            _ = io;
            return self.ops.cancel_operation(Self, self, target, cancel);
        }
        /// Thread-safe cancellation; an accepted cancel defers its callback to a later turn.
        pub fn cancel_request(self: *Self, io: std.Io, req: *request.Request) errors.Error!request.CancelOutcome {
            return ops.cancel_submitted_request(Self, self, io, req);
        }
        /// Thread-safe completion post for finished requests, including executor
        /// workers; wakes the poller and never calls user code inline.
        pub fn post_completion(
            self: *Self,
            io: std.Io,
            req: *request.Request,
            result: errors.Result,
        ) errors.Error!void {
            return ops.post_completion(Self, self, io, req, result);
        }
        /// Posts a loop-thread completion, retaining it in bounded loop storage
        /// when the completion queue is full; inherited by the next completion phase.
        pub fn post_completion_or_retain(
            self: *Self,
            io: std.Io,
            req: *request.Request,
            result: errors.Result,
        ) errors.Error!void {
            return loop_drive.post_completion_or_retain(Self, self, io, req, result);
        }
        /// Performs one nonblocking eight-phase iteration with a zero poll timeout.
        pub fn run_now(self: *Self, io: std.Io) errors.Error!void {
            if (self.iterating) return error.Busy;
            self.iterating = true;
            defer {
                self.iterating = false;
                self.stop_requested = false;
            }
            try self.iterate(io, true);
        }
        /// Runs eight-phase iterations until stopped or no live work remains.
        pub fn run(self: *Self, io: std.Io) errors.Error!void {
            if (self.iterating) return error.Busy;
            self.iterating = true;
            defer {
                self.iterating = false;
                self.stop_requested = false;
            }
            // Caller-driven termination: run loops while any ref, handle, or request is alive.
            while (self.alive() and !self.stop_requested) {
                try self.iterate(io, false);
            }
        }
        fn iterate(self: *Self, io: std.Io, run_now_mode: bool) errors.Error!void {
            return loop_drive.iterate(Self, self, io, run_now_mode);
        }
    };
}
