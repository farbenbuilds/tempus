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
const contract = @import("../platform/contract.zig");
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
        pending_requests: u32 = 0,
        loop_ref_count: u32 = 0,
        walk_head: ?*handle.Handle = null,
        iterating: bool = false,
        stop_requested: bool = false,

        /// Allocates all loop storage once; per-request and per-timer work never allocates.
        pub fn init_in_place(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            config: Config,
        ) errors.Error!void {
            try config.validate();
            const backend = try Backend.init(gpa);
            return self.init_storage_owned(gpa, clock, backend, config);
        }

        /// Takes ownership of backend; any failure deinitializes it before returning.
        pub fn init_in_place_with_backend(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            backend: Backend,
            config: Config,
        ) errors.Error!void {
            return self.init_storage_owned(gpa, clock, backend, config);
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
                return self.init_storage_owned(gpa, clock, backend, config);
            }
        }

        fn init_storage_owned(
            self: *Self,
            gpa: std.mem.Allocator,
            clock: Clock,
            backend: Backend,
            config: Config,
        ) errors.Error!void {
            self.* = .{ .backend = backend, .clock = clock, .config = config };
            errdefer self.backend.deinit();
            try config.validate();
            const hot_capacity: usize = @intCast(config.handle_capacity_max);
            self.handle_hot = try gpa.alloc(handle.HotRecord, hot_capacity);
            errdefer gpa.free(self.handle_hot);
            for (self.handle_hot, 0..) |*hot, index| {
                hot.* = .{ .index = @intCast(index), .generation = handle.SlotId.invalid_generation };
            }
            self.handle_ptrs = try gpa.alloc(?*handle.Handle, hot_capacity);
            errdefer gpa.free(self.handle_ptrs);
            @memset(self.handle_ptrs, null);
            try self.poll_registry.init_in_place(gpa, config.handle_capacity_max);
            errdefer self.poll_registry.deinit(gpa);
            const observer_batch_len = @max(
                @max(config.idle_batch_max, config.prepare_batch_max),
                @max(config.check_batch_max, config.async_batch_max),
            );
            self.observer_batch = try gpa.alloc(snapshot.Entry, @intCast(observer_batch_len));
            errdefer gpa.free(self.observer_batch);
            try self.timer_heap.init_in_place(gpa, config.timer_capacity_max);
            errdefer self.timer_heap.deinit(gpa);
            try self.completions.init_in_place(config.completion_capacity_max);
            self.retained_completions = try gpa.alloc(*request.Request, @intCast(config.completion_capacity_max));
            errdefer gpa.free(self.retained_completions);
            self.timer_batch = try gpa.alloc(*timer.Timer, config.timer_batch_max);
            errdefer gpa.free(self.timer_batch);
            self.close_batch = try gpa.alloc(*handle.Handle, config.close_batch_max);
            errdefer gpa.free(self.close_batch);
            self.deferred_events = try gpa.alloc(Backend.Event, @intCast(config.poll_event_batch_max));
            errdefer gpa.free(self.deferred_events);
            try self.ops.init_in_place(gpa, config.op_capacity_max);
            errdefer self.ops.deinit(gpa);
            try self.stream_ops.init_in_place(gpa, config.stream_op_capacity_max);
            errdefer self.stream_ops.deinit(gpa);
            if (comptime @hasDecl(Backend, "poll_event_limit")) {
                const limit: u32 = Backend.poll_event_limit(&self.backend);
                if (config.poll_event_batch_max < limit) return error.InvalidArgument;
            }
            self.now_ns = self.clock.now();
            std.debug.assert(self.alive_handles == 0 and self.pending_requests == 0);
        }

        /// Frees loop-owned storage and backend state; the caller must have
        /// closed every handle and settled every request first.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(!self.iterating and self.alive_handles == 0 and self.pending_requests == 0);
            std.debug.assert(self.close.is_empty() and self.walk_head == null and self.timer_heap.is_empty());
            std.debug.assert(self.loop_ref_count == 0 and self.ops.active_count() == 0 and self.deferred_len == 0);
            std.debug.assert(self.stream_ops.active_count() == 0);
            std.debug.assert(self.retained_completion_len == 0);
            for (self.handle_ptrs) |pointer| std.debug.assert(pointer == null);
            gpa.free(self.retained_completions);
            gpa.free(self.deferred_events);
            gpa.free(self.close_batch);
            gpa.free(self.timer_batch);
            self.timer_heap.deinit(gpa);
            self.stream_ops.deinit(gpa);
            self.ops.deinit(gpa);
            gpa.free(self.observer_batch);
            self.poll_registry.deinit(gpa);
            gpa.free(self.handle_ptrs);
            gpa.free(self.handle_hot);
            self.backend.deinit();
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
            for (self.handle_hot, 0..) |*hot, index| {
                if (hot.get_state() != .unused) continue;
                const generation = handle.SlotId.next_generation(hot.generation);
                const slot: handle.SlotId = .{ .index = @intCast(index), .generation = generation };
                const tr = try handle.transition_register(hot.*, slot, h.kind, adopted);
                if (adopted and h.release_callback == null) return error.InvalidArgument;
                h.slot = slot;
                loop_handles.link(&self.walk_head, h);
                self.handle_ptrs[index] = h;
                self.apply_handle_transition(h, tr);
                std.debug.assert(h.slot.is_valid() and self.handle_hot[index].slot_id().eql(slot));
                return;
            }
            return error.QueueFull;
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
            try self.timer_heap.arm(t, tr.deadline_ns, repeat_ns);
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
