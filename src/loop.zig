//! Eight-phase single-threaded event loop core.
//!
//! Compiled per backend and clock at comptime with no runtime vtable; callbacks never run inline.
const std = @import("std");
const errors = @import("error.zig");
const handle = @import("handle.zig");
const request = @import("request.zig");
const completion = @import("completion.zig");
const timer = @import("timer.zig");
/// Observable loop iteration categories in execution order.
pub const Phase = enum(u8) {
    update_time = 0,
    timers = 1,
    idle = 2,
    prepare = 3,
    poll = 4,
    completions = 5,
    check = 6,
    close = 7,
};
/// Cold observation hook for phase-order tests; not a platform dispatch table.
pub const PhaseHook = *const fn (?*anyopaque, Phase) void;
/// Loop capacities, per-phase batch bounds, and optional observation hook.
pub const Config = struct {
    handle_capacity_max: u32 = 64,
    timer_capacity_max: u32 = 64,
    completion_capacity_max: u32 = 64,
    timer_batch_max: u32 = 32,
    idle_batch_max: u32 = 32,
    prepare_batch_max: u32 = 32,
    poll_event_batch_max: u32 = 32,
    completion_batch_max: u32 = 32,
    check_batch_max: u32 = 32,
    close_batch_max: u32 = 32,
    phase_hook: ?PhaseHook = null,
    phase_hook_context: ?*anyopaque = null,
    /// Rejects zero capacities and zero batch budgets so every bound is explicit.
    pub fn validate(self: Config) errors.Error!void {
        const zero = self.handle_capacity_max == 0 or self.timer_capacity_max == 0 or
            self.completion_capacity_max == 0 or self.timer_batch_max == 0 or
            self.idle_batch_max == 0 or self.prepare_batch_max == 0 or
            self.poll_event_batch_max == 0 or self.completion_batch_max == 0 or
            self.check_batch_max == 0 or self.close_batch_max == 0;
        if (zero) return error.InvalidArgument;
    }
};
/// Poll wait derived from loop run mode, pending state, and the earliest timer.
pub fn derive_poll_timeout_ns(
    run_now: bool,
    stop_requested: bool,
    has_pending_completions: bool,
    has_closing_handles: bool,
    next_timer_timeout_ns: ?u64,
) ?u64 {
    if (run_now or stop_requested or has_pending_completions or has_closing_handles) return 0;
    return next_timer_timeout_ns;
}
/// The loop stays alive while referenced externally, handles are alive, or requests pend.
pub fn is_alive_state(loop_ref_count: u32, alive_handles: u32, pending_requests: u32) bool {
    return loop_ref_count > 0 or alive_handles > 0 or pending_requests > 0;
}
/// Snapshot-safe iterator over registered handles in the intrusive walk list.
pub const HandleWalk = struct {
    current: ?*handle.Handle = null,
    pub fn next(self: *HandleWalk) ?*handle.Handle {
        const current = self.current orelse return null;
        // Capture the successor before yielding so the caller may close it.
        self.current = current.walk_next;
        return current;
    }
};
comptime {
    std.debug.assert(@sizeOf(Phase) == 1);
    std.debug.assert(@backingInt(Phase.update_time) == 0 and @backingInt(Phase.close) == 7);
}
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
        backend: Backend,
        clock: Clock,
        config: Config,
        handle_hot: []handle.HotRecord = &.{},
        timer_heap: timer.TimerHeap = .{},
        completions: completion.CompletionQueue = .{},
        timer_batch: []*timer.Timer = &.{},
        close_batch: []*handle.Handle = &.{},
        now_ns: u64 = 0,
        request_sequence_next: u64 = 1,
        alive_handles: u32 = 0,
        pending_requests: u32 = 0,
        loop_ref_count: u32 = 0,
        walk_head: ?*handle.Handle = null,
        close_head: ?*handle.Handle = null,
        close_tail: ?*handle.Handle = null,
        close_count: u32 = 0,
        iterating: bool = false,
        stop_requested: bool = false,
        /// Allocates all loop storage once; per-request and per-timer work never allocates.
        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, clock: Clock, config: Config) errors.Error!void {
            try config.validate();
            self.* = .{ .backend = try Backend.init(gpa), .clock = clock, .config = config };
            errdefer self.backend.deinit();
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
            self.now_ns = self.clock.now();
            std.debug.assert(self.alive_handles == 0 and self.pending_requests == 0);
        }
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(!self.iterating and self.alive_handles == 0 and self.pending_requests == 0);
            std.debug.assert(self.close_count == 0 and self.walk_head == null and self.timer_heap.is_empty());
            std.debug.assert(self.loop_ref_count == 0 and self.close_head == null and self.close_tail == null);
            gpa.free(self.close_batch);
            gpa.free(self.timer_batch);
            self.timer_heap.deinit(gpa);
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
        fn validated_hot(self: *Self, h: *handle.Handle) errors.Error!*handle.HotRecord {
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
        fn apply_handle_transition(self: *Self, h: *handle.Handle, tr: handle.Transition) void {
            std.debug.assert(h.slot.is_valid());
            const index: usize = @intCast(h.slot.index);
            std.debug.assert(index < self.handle_hot.len);
            self.handle_hot[index] = tr.hot;
            self.apply_alive_delta(tr.alive_delta);
            if (tr.effects.has(.enqueue_close)) self.enqueue_close(h);
        }
        fn enqueue_close(self: *Self, h: *handle.Handle) void {
            std.debug.assert(h.close_next == null and self.close_count < self.config.handle_capacity_max);
            if (self.close_tail) |tail| {
                std.debug.assert(tail.close_next == null);
                tail.close_next = h;
            } else {
                std.debug.assert(self.close_head == null);
                self.close_head = h;
            }
            self.close_tail = h;
            self.close_count += 1;
        }
        fn walk_link(self: *Self, h: *handle.Handle) void {
            h.walk_prev = null;
            h.walk_next = self.walk_head;
            if (self.walk_head) |head| head.walk_prev = h;
            self.walk_head = h;
            std.debug.assert(self.walk_head == h);
        }
        fn walk_unlink(self: *Self, h: *handle.Handle) void {
            if (h.walk_prev) |prev| {
                prev.walk_next = h.walk_next;
            } else {
                std.debug.assert(self.walk_head == h);
                self.walk_head = h.walk_next;
            }
            if (h.walk_next) |next| next.walk_prev = h.walk_prev;
            h.walk_prev = null;
            h.walk_next = null;
        }
        /// Registers a caller-owned handle into a free generation-tagged hot slot.
        pub fn register_handle(self: *Self, h: *handle.Handle, adopted: bool) errors.Error!void {
            if (h.slot.is_valid()) return error.Busy;
            for (self.handle_hot, 0..) |*hot, index| {
                if (hot.get_state() != .unused) continue;
                const generation = handle.SlotId.next_generation(hot.generation);
                const slot: handle.SlotId = .{ .index = @intCast(index), .generation = generation };
                const tr = try handle.transition_register(hot.*, slot, h.kind, adopted);
                h.slot = slot;
                self.walk_link(h);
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
            self.apply_handle_transition(h, try handle.transition_adopt(hot.*));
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
            if (h.kind == .timer) _ = self.timer_heap.disarm_handle(h);
            const tr = try handle.transition_request_close(hot.*);
            self.apply_handle_transition(h, tr);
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
        /// Thread-safe cancellation; an accepted cancel defers its callback to a later turn.
        pub fn cancel_request(self: *Self, io: std.Io, req: *request.Request) errors.Error!request.CancelOutcome {
            const before = req.load_control_atomic();
            const tr = req.try_cancel_atomic();
            if (tr.outcome != .accepted) return tr.outcome;
            const previous_result = req.result;
            req.result = .{ .failure = .{ .kind = error.Canceled } };
            self.completions.push(io, req) catch |err| {
                req.result = previous_result;
                std.debug.assert(req.cmpxchg_control_atomic(tr.control, before) == null);
                return err;
            };
            self.backend.wake();
            return tr.outcome;
        }
        /// Posts a finished request and wakes the poller; never calls user code inline.
        pub fn post_completion(
            self: *Self,
            io: std.Io,
            req: *request.Request,
            result: errors.Result,
        ) errors.Error!void {
            const before = req.load_control_atomic();
            const next = try req.try_post_completion_atomic();
            const previous_result = req.result;
            req.result = result;
            self.completions.push(io, req) catch |err| {
                req.result = previous_result;
                std.debug.assert(req.cmpxchg_control_atomic(next, before) == null);
                return err;
            };
            self.backend.wake();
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
            const timeout_ns = derive_poll_timeout_ns(
                run_now_mode,
                self.stop_requested,
                !self.completions.is_empty(io),
                self.close_count > 0,
                self.timer_heap.next_timeout_ns(self.now_ns),
            );
            const event_slice: []const Backend.Event = try self.backend.poll(timeout_ns);
            const poll_budget: usize = @intCast(self.config.poll_event_batch_max);
            const ready_count = @min(event_slice.len, poll_budget);
            std.debug.assert(ready_count <= poll_budget);
            // M1 has no ready-event consumer; later backends translate this prefix.
            _ = event_slice[0..ready_count];
            self.observe_phase(.completions);
            try self.run_completions(io);
            self.observe_phase(.check);
            self.observe_phase(.close);
            try self.run_closes();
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
            const entered = try request.transition_enter_callback(snapshot_request(req));
            req.store_control_atomic(entered.hot.get_control());
            if (req.callback) |callback| callback(req);
            const finished = try request.transition_finish_callback(snapshot_request(req));
            req.hot.generation = finished.hot.generation;
            req.hot.sequence = 0;
            req.store_control_atomic(finished.hot.get_control());
            std.debug.assert(self.pending_requests > 0);
            self.pending_requests -= 1;
        }
        fn run_closes(self: *Self) errors.Error!void {
            const batch_max = self.config.close_batch_max;
            var count: u32 = 0;
            while (count < batch_max) : (count += 1) {
                const h = self.close_head orelse break;
                self.close_head = h.close_next;
                h.close_next = null;
                if (self.close_head == null) self.close_tail = null;
                std.debug.assert(self.close_count > 0);
                self.close_count -= 1;
                self.close_batch[count] = h;
            }
            // Snapshot first so close callbacks cannot mutate later entries.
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
            self.walk_unlink(h);
            const callback = h.close_callback;
            const tr = try handle.transition_complete_close(hot.*);
            std.debug.assert(tr.alive_delta == -1 and tr.effects.has(.invoke_close_callback));
            self.apply_alive_delta(tr.alive_delta);
            hot.* = .{ .index = slot.index, .generation = handle.SlotId.next_generation(slot.generation) };
            h.slot = .invalid;
            // The callback may free the handle: never dereference h afterward.
            if (callback) |close_callback| close_callback(h);
        }
    };
}
