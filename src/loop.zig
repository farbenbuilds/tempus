//! Eight-phase single-threaded event loop core.
//!
//! Compiled per backend and clock at comptime with no runtime vtable; callbacks never run inline.
const std = @import("std");
const errors = @import("error.zig");
const handle = @import("handle.zig");
const request = @import("request.zig");
const completion = @import("completion.zig");
const timer = @import("timer.zig");
const loop_config = @import("loop/config.zig");
const loop_handles = @import("loop/handles.zig");
const loop_close = @import("loop/close.zig");
const loop_ops = @import("loop/ops.zig");
pub const Phase = loop_config.Phase;

pub const PhaseHook = loop_config.PhaseHook;

pub const Config = loop_config.Config;

pub const derive_poll_timeout_ns = loop_config.derive_poll_timeout_ns;

pub const is_alive_state = loop_config.is_alive_state;

/// Snapshot-safe iterator over registered handles in the intrusive walk list.
pub const HandleWalk = loop_handles.Walk;

/// Comptime-dispatched loop type for a backend and monotonic clock.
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
        const OpDriver = loop_ops.Driver(Backend);
        const BackendConfig = if (@hasDecl(Backend, "Config") and @hasDecl(Backend, "init_with_config"))
            Backend.Config
        else
            void;

        backend: Backend,
        clock: Clock,
        config: Config,
        handle_hot: []handle.HotRecord = &.{},
        timer_heap: timer.TimerHeap = .{},
        completions: completion.CompletionQueue = .{},
        ops: OpDriver = .{},
        timer_batch: []*timer.Timer = &.{},
        close_batch: []*handle.Handle = &.{},
        deferred_events: []Backend.Event = &.{},
        deferred_len: u32 = 0,
        close: loop_close.Queue = .{},
        now_ns: u64 = 0,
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
            try self.timer_heap.init_in_place(gpa, config.timer_capacity_max);
            errdefer self.timer_heap.deinit(gpa);
            try self.completions.init_in_place(config.completion_capacity_max);
            self.timer_batch = try gpa.alloc(*timer.Timer, config.timer_batch_max);
            errdefer gpa.free(self.timer_batch);
            self.close_batch = try gpa.alloc(*handle.Handle, config.close_batch_max);
            errdefer gpa.free(self.close_batch);
            self.deferred_events = try gpa.alloc(Backend.Event, @intCast(config.poll_event_batch_max));
            errdefer gpa.free(self.deferred_events);
            try self.ops.init_in_place(gpa, config.op_capacity_max);
            errdefer self.ops.deinit(gpa);
            if (comptime @hasDecl(Backend, "poll_event_limit")) {
                const limit: u32 = Backend.poll_event_limit(&self.backend);
                if (config.poll_event_batch_max < limit) return error.InvalidArgument;
            }
            self.now_ns = self.clock.now();
            std.debug.assert(self.alive_handles == 0 and self.pending_requests == 0);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(!self.iterating and self.alive_handles == 0 and self.pending_requests == 0);
            std.debug.assert(self.close.is_empty() and self.walk_head == null and self.timer_heap.is_empty());
            std.debug.assert(self.loop_ref_count == 0 and self.ops.active_count() == 0 and self.deferred_len == 0);
            gpa.free(self.deferred_events);
            gpa.free(self.close_batch);
            gpa.free(self.timer_batch);
            self.timer_heap.deinit(gpa);
            self.ops.deinit(gpa);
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

        fn apply_alive_delta(self: *Self, delta: i8) void {
            if (delta > 0) self.alive_handles += @intCast(delta);
            if (delta < 0) {
                const amount: u32 = @intCast(-@as(i16, delta));
                std.debug.assert(self.alive_handles >= amount);
                self.alive_handles -= amount;
            }
            std.debug.assert(self.alive_handles <= self.config.handle_capacity_max);
        }

        pub fn apply_handle_transition(self: *Self, h: *handle.Handle, tr: handle.Transition) void {
            std.debug.assert(h.slot.is_valid());
            const index: usize = @intCast(h.slot.index);
            std.debug.assert(index < self.handle_hot.len);
            if (tr.effects.has(.release_descriptor)) {
                std.debug.assert(tr.effects.has(.enqueue_close));
            }
            self.handle_hot[index] = tr.hot;
            self.apply_alive_delta(tr.alive_delta);
            if (tr.effects.has(.enqueue_close)) self.close.enqueue(h, self.config.handle_capacity_max);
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

        pub fn handle_adopt(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            const tr = try handle.transition_adopt(hot.*);
            if (h.release_callback == null) return error.InvalidArgument;
            self.apply_handle_transition(h, tr);
        }

        pub fn handle_begin_op(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_begin_op(hot.*));
        }

        pub fn handle_finish_op(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            self.apply_handle_transition(h, try handle.transition_finish_op(hot.*));
        }

        /// Requests asynchronous close; the close callback runs only in phase eight.
        pub fn close_handle(self: *Self, h: *handle.Handle) errors.Error!void {
            const hot = try self.validated_hot(h);
            const tr = try handle.transition_request_close(hot.*);
            self.apply_handle_transition(h, tr);
            if (h.kind == .timer) _ = self.timer_heap.disarm_handle(h);
            self.ops.cancel_for_handle(Self, self, h);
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

        /// Submits a backend read for a bound request through optional ops.
        pub fn submit_read(
            self: *Self,
            req: *request.Request,
            fd: OpDriver.Fd,
            buf: []u8,
            offset: u64,
        ) errors.Error!void {
            return self.ops.submit_read(Self, self, req, fd, buf, offset);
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

        fn snapshot_request(req: *request.Request) request.HotRecord {
            const ctrl = req.load_control_atomic();
            return .{ .control = @backingInt(ctrl), .generation = req.hot.generation, .sequence = req.hot.sequence };
        }

        /// Accepts one active request on the loop thread; its callback runs later.
        pub fn submit_request(self: *Self, req: *request.Request) errors.Error!void {
            if (self.pending_requests >= self.config.completion_capacity_max) return error.QueueFull;
            if (req.handle) |h| {
                const hot = try self.validated_hot(h);
                switch (hot.get_state()) {
                    .closing, .closed => return error.Closing,
                    .active => {},
                    .idle, .unused => return error.InvalidArgument,
                }

                const sequence = self.request_sequence_next;
                const req_tr = try request.transition_submit(snapshot_request(req), sequence);
                const handle_tr = try handle.transition_begin_op(hot.*);
                self.request_sequence_next +%= 1;
                req.hot.sequence = sequence;
                req.store_control_atomic(req_tr.hot.get_control());
                self.pending_requests += 1;
                self.apply_handle_transition(h, handle_tr);
                return;
            }

            const sequence = self.request_sequence_next;
            const hot = snapshot_request(req);
            const tr = try request.transition_submit(hot, sequence);
            self.request_sequence_next +%= 1;
            req.hot.sequence = sequence;
            req.store_control_atomic(tr.hot.get_control());
            self.pending_requests += 1;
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
            return loop_ops.cancel_submitted_request(Self, self, io, req);
        }

        /// Posts a finished request and wakes the poller; never calls user code inline.
        pub fn post_completion(
            self: *Self,
            io: std.Io,
            req: *request.Request,
            result: errors.Result,
        ) errors.Error!void {
            return loop_ops.post_completion(Self, self, io, req, result);
        }

        fn observe_phase(self: *Self, phase: Phase) void {
            if (self.config.phase_hook) |hook| hook(self.config.phase_hook_context, phase);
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
            std.debug.assert(self.iterating);
            self.observe_phase(.update_time);
            self.update_time();
            self.observe_phase(.timers);
            try self.run_timers();
            self.observe_phase(.idle);
            self.observe_phase(.prepare);
            // M1 only observes idle, prepare, and check; M5 populates their handles.
            self.observe_phase(.poll);
            const had_pending_cancels = self.ops.has_pending_cancels();
            try self.ops.retry_cancels(Self, self);
            if (self.deferred_len == 0) {
                const has_in_flight_cancels = if (comptime @hasDecl(Backend, "pending_cancel_count"))
                    self.backend.pending_cancel_count() > 0
                else
                    false;
                const timeout_ns: ?u64 = if (had_pending_cancels or self.ops.has_pending_cancels())
                    0
                else
                    derive_poll_timeout_ns(
                        run_now_mode,
                        self.stop_requested,
                        !self.completions.is_empty(io),
                        !self.close.is_empty() and !has_in_flight_cancels,
                        self.timer_heap.next_timeout_ns(self.now_ns),
                    );
                const event_slice: []const Backend.Event = try self.backend.poll(timeout_ns);
                std.debug.assert(event_slice.len <= self.config.poll_event_batch_max);
                try self.process_events(io, event_slice);
            }
            self.observe_phase(.completions);
            try self.run_completions(io);
            // Retry retained events only after completions free capacity; never poll over them.
            if (self.deferred_len > 0) {
                const retained = self.deferred_events[0..self.deferred_len];
                try self.process_events(io, retained);
                try self.run_completions(io);
            }
            self.observe_phase(.check);
            self.observe_phase(.close);
            try self.run_closes();
        }

        fn process_events(self: *Self, io: std.Io, events: []const Backend.Event) errors.Error!void {
            return loop_ops.process_events(Self, Backend.Event, self, io, events);
        }

        fn run_timers(self: *Self) errors.Error!void {
            const batch_max = self.config.timer_batch_max;
            var count: u32 = 0;
            while (count < batch_max) : (count += 1) {
                const t = self.timer_heap.pop_due(self.now_ns) orelse break;
                self.timer_batch[count] = t;
            }
            // Snapshot first so a saturating rearm cannot refire in this phase.
            var index: u32 = 0;
            while (index < count) : (index += 1) {
                try self.fire_timer(self.timer_batch[index]);
            }
        }

        fn fire_timer(self: *Self, t: *timer.Timer) errors.Error!void {
            const hot = self.validated_hot(&t.handle) catch return;
            if (hot.get_state() != .active) return;
            // Re-armed by an earlier callback in this batch: fire at its new deadline.
            if (t.is_armed()) return;
            std.debug.assert(hot.get_kind() == .timer);
            const sequence = self.timer_heap.sequence_next;
            const fire = try timer.transition_fire(hot.*, t.deadline_ns, t.repeat_ns, sequence);
            if (fire.next_deadline_ns) |next_deadline_ns| {
                std.debug.assert(fire.effects.has(.heap_rearm));
                // The popped slot guarantees capacity, so this rearm cannot fail.
                try self.timer_heap.arm(t, next_deadline_ns, t.repeat_ns);
                std.debug.assert(t.sequence == sequence);
            } else {
                std.debug.assert(fire.handle_transition != null);
                self.apply_handle_transition(&t.handle, fire.handle_transition.?);
            }
            if (t.callback) |callback| callback(t);
        }

        fn run_completions(self: *Self, io: std.Io) errors.Error!void {
            var batch = self.completions.splice_batch(io, self.config.completion_batch_max);
            std.debug.assert(batch.count() <= self.config.completion_batch_max);
            while (batch.pop()) |req| {
                try self.deliver_completion(req);
            }
        }

        fn deliver_completion(self: *Self, req: *request.Request) errors.Error!void {
            const bound_handle = req.handle;
            const entered = try request.transition_enter_callback(snapshot_request(req));
            req.store_control_atomic(entered.hot.get_control());
            if (req.callback) |callback| callback(req);
            const finished = try request.transition_finish_callback(snapshot_request(req));
            req.hot.generation = finished.hot.generation;
            req.hot.sequence = 0;
            req.store_control_atomic(finished.hot.get_control());
            std.debug.assert(self.pending_requests > 0);
            self.pending_requests -= 1;
            if (bound_handle) |h| {
                const hot = try self.validated_hot(h);
                const tr = try handle.transition_finish_op(hot.*);
                self.apply_handle_transition(h, tr);
            }
        }

        fn run_closes(self: *Self) errors.Error!void {
            if (comptime @hasDecl(Backend, "pending_cancel_count")) {
                if (self.backend.pending_cancel_count() > 0) return;
            }

            const count = self.close.pop_batch(self.close_batch);
            std.debug.assert(count <= self.config.close_batch_max);
            var index: u32 = 0;
            while (index < count) : (index += 1) {
                try self.complete_close(self.close_batch[index]);
            }
        }

        fn complete_close(self: *Self, h: *handle.Handle) errors.Error!void {
            const slot = h.slot;
            std.debug.assert(slot.is_valid());
            const index: usize = @intCast(slot.index);
            std.debug.assert(index < self.handle_hot.len);
            const hot = &self.handle_hot[index];
            std.debug.assert(hot.generation == slot.generation);
            const flags = hot.get_flags();
            const release_callback = h.release_callback;
            const close_callback = h.close_callback;
            std.debug.assert(hot.get_state() == .closing and hot.pending_ops == 0);
            std.debug.assert(!flags.adopted or flags.descriptor_released);
            loop_handles.unlink(&self.walk_head, h);
            const tr = try handle.transition_complete_close(hot.*);
            std.debug.assert(tr.alive_delta == -1);
            std.debug.assert(tr.effects.has(.release_slot));
            std.debug.assert(tr.effects.has(.invoke_close_callback));
            std.debug.assert(!tr.effects.has(.release_descriptor));
            self.apply_alive_delta(tr.alive_delta);
            hot.* = .{
                .index = slot.index,
                .generation = handle.SlotId.next_generation(slot.generation),
            };
            h.slot = .invalid;
            // The release hook may only close the owned descriptor; the close callback may free h.
            if (flags.adopted) {
                if (release_callback) |callback| callback(h);
            }
            if (close_callback) |callback| callback(h);
        }
    };
}
