//! Caller-supplied std.Io executor with bounded concurrency for blocking work.
//!
//! The executor owns only its slot array and task group; io, loop, and Work
//! storage stay caller-owned. Workers execute blocking work without loop locks,
//! post completion to the loop queue, and never invoke user callbacks.

const std = @import("std");
const errors = @import("../core/error.zig");
const work_mod = @import("work.zig");
const loop_ops = @import("../loop/ops.zig");
const state = @import("state.zig");

pub const Lifecycle = state.Lifecycle;
pub const SlotState = state.SlotState;
pub const state_ops = state;

/// Explicit executor bounds; a zero concurrency limit is rejected.
pub const Config = struct {
    concurrent_limit_max: u32,

    pub fn validate(self: Config) errors.Error!void {
        return state.validate_config(self.concurrent_limit_max);
    }
};

/// Loop-owned slot storage with a worker-visible free/dispatched state.
pub const Slot = struct {
    /// Release publishes generation and work before a worker's acquire load;
    /// worker release publishes .free before the loop reserves it again.
    state: std.atomic.Value(u8) = .init(@backingInt(SlotState.free)),
    generation: u32 = 0,
    work: ?*work_mod.Work = null,
};

/// Comptime-specialized executor over one loop type.
///
/// The caller supplies and owns io, loop, and Work storage; the executor owns
/// only its bounded slot table, which must drain before deinit.
pub fn ExecutorType(comptime Loop: type) type {
    comptime {
        if (!@hasDecl(Loop, "submit_request")) @compileError("executor Loop must declare submit_request");
        if (!@hasDecl(Loop, "enqueue_request")) @compileError("executor Loop must declare enqueue_request");
        if (!@hasDecl(Loop, "post_completion")) @compileError("executor Loop must declare post_completion");
        if (!@hasDecl(Loop, "handle_finish_op")) @compileError("executor Loop must declare handle_finish_op");
        if (!@hasField(Loop, "pending_requests")) @compileError("executor Loop must have pending_requests");
        if (!@hasField(Loop, "completions")) @compileError("executor Loop must have completions");
        if (!@hasField(Loop, "backend")) @compileError("executor Loop must have backend");
    }
    return struct {
        const Self = @This();

        slots: []Slot = &.{},
        loop: *Loop = undefined,
        io: std.Io = undefined,
        group: std.Io.Group = .init,
        lifecycle_state: std.atomic.Value(u8) = .init(@backingInt(Lifecycle.running)),
        active: std.atomic.Value(u32) = .init(0),

        /// Allocates the slot table once; io and loop remain caller-owned.
        pub fn init_in_place(
            self: *Self,
            gpa: std.mem.Allocator,
            loop: *Loop,
            io: std.Io,
            config: Config,
        ) errors.Error!void {
            try config.validate();
            const slots = try gpa.alloc(Slot, @intCast(config.concurrent_limit_max));
            for (slots) |*slot| slot.* = .{};
            self.* = .{
                .slots = slots,
                .loop = loop,
                .io = io,
                .group = .init,
                .lifecycle_state = .init(@backingInt(Lifecycle.running)),
                .active = .init(0),
            };
        }

        /// Frees only the slot table; requires a drained, stopped executor.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(self.lifecycle() == .stopped);
            std.debug.assert(self.active_count() == 0);
            for (self.slots) |slot| {
                std.debug.assert(slot.state.load(.acquire) == @backingInt(SlotState.free));
            }
            if (self.slots.len > 0) gpa.free(self.slots);
            self.slots = &.{};
        }

        pub fn capacity(self: *const Self) u32 {
            return @intCast(self.slots.len);
        }

        pub fn active_count(self: *const Self) u32 {
            return self.active.load(.acquire);
        }

        /// Acquire load pairs with the release stores of lifecycle transitions.
        pub fn lifecycle(self: *const Self) Lifecycle {
            return @fromBackingInt(self.lifecycle_state.load(.acquire));
        }

        /// Loop-thread-only slot generation accessor for diagnostics and tests.
        pub fn slot_generation(self: *const Self, index: usize) u32 {
            std.debug.assert(index < self.slots.len);
            return self.slots[index].generation;
        }

        /// Runs blocking work through std.Io.concurrent with backpressure.
        /// Loop-thread-only; never called from a worker or user callback.
        pub fn submit(self: *Self, w: *work_mod.Work) errors.Error!void {
            return self.submit_impl(w, false);
        }

        /// Queues work through std.Io.async; inline completion still defers
        /// the user callback to a later loop turn.
        ///
        /// Loop-thread-only. `work_fn` must be nonblocking because std.Io.async
        /// may execute it inline on the calling loop thread.
        pub fn submit_async(self: *Self, w: *work_mod.Work) errors.Error!void {
            return self.submit_impl(w, true);
        }

        fn submit_impl(self: *Self, w: *work_mod.Work, comptime asynchronous: bool) errors.Error!void {
            try state_ops.evaluate_admission(self.lifecycle(), 0, self.capacity());
            try w.validate_submission();
            const slot = try self.reserve_slot(w);

            self.loop.submit_request(&w.request) catch |err| {
                self.abort_reserved_slot(slot);
                return err;
            };
            self.loop.enqueue_request(&w.request) catch |err| {
                return self.handle_dispatch_failure(slot, w, err);
            };
            const dispatched = state_ops.dispatch_slot(.reserved) catch |err| {
                return self.handle_dispatch_failure(slot, w, err);
            };
            std.debug.assert(dispatched == .dispatched);
            // Release publishes slot.generation and slot.work before the
            // worker's acquire load observes .dispatched.
            slot.state.store(@backingInt(dispatched), .release);
            if (comptime asynchronous) {
                self.group.async(self.io, worker_entry, .{ self, slot });
            } else {
                self.group.concurrent(self.io, worker_entry, .{ self, slot }) catch |err| {
                    return self.handle_dispatch_failure(slot, w, err);
                };
            }
            // Inline async execution may already have published and freed the slot.
            return;
        }

        /// Thread-safe nonblocking cancel; completion is never posted here.
        pub fn cancel_work(self: *const Self, w: *work_mod.Work) work_mod.CancelOutcome {
            _ = self;
            return w.try_cancel_atomic().outcome;
        }

        /// Loop-thread-only drain: cancels pending work and waits for tasks to settle.
        ///
        /// Never dereferences slot.work because a completion callback may have
        /// freed the Work while its worker is still unwinding; workers cancel
        /// themselves when they observe the shutting_down lifecycle.
        pub fn shutdown(self: *Self) void {
            const current = self.lifecycle();
            if (current == .stopped) return;
            const next = state_ops.begin_shutdown(current) catch {
                // Invariant: a stopped executor returns above; only a reentrant
                // shutdown from .shutting_down can reject, which is loop misuse.
                std.debug.assert(false);
                return;
            };
            // Release publishes .shutting_down before group.cancel so workers
            // that load lifecycle with acquire observe cancellation.
            self.lifecycle_state.store(@backingInt(next), .release);
            self.group.cancel(self.io);
            std.debug.assert(self.active.load(.acquire) == 0);
            for (self.slots) |*slot| {
                std.debug.assert(slot.state.load(.acquire) == @backingInt(SlotState.free));
                slot.work = null;
            }
            const stopped = state_ops.finish_shutdown(next, self.active.load(.acquire)) catch {
                // Invariant: group.cancel drained every worker, so active is zero.
                std.debug.assert(false);
                return;
            };
            self.lifecycle_state.store(@backingInt(stopped), .release);
        }

        fn reserve_slot(self: *Self, w: *work_mod.Work) errors.Error!*Slot {
            const free = @backingInt(SlotState.free);
            const reserved = state_ops.reserve_slot(.free) catch |err| return err;
            std.debug.assert(reserved == .reserved);
            for (self.slots) |*slot| {
                // Acquire observes the worker's release of .free before reuse;
                // the later release store of .dispatched publishes generation
                // and work to the worker's acquire load.
                if (slot.state.cmpxchgStrong(free, @backingInt(reserved), .acq_rel, .acquire) != null) continue;
                slot.generation = state_ops.next_generation(slot.generation);
                slot.work = w;
                // acq_rel pairs with release_slot's decrement so shutdown's
                // acquire load never misses an admitted slot.
                _ = self.active.fetchAdd(1, .acq_rel);
                return slot;
            }
            return error.ConcurrencyUnavailable;
        }

        fn abort_reserved_slot(self: *Self, slot: *Slot) void {
            const current: SlotState = @fromBackingInt(slot.state.load(.acquire));
            const next = state_ops.abort_slot(current) catch {
                // Invariant: only a reserved or dispatched slot rolls back.
                std.debug.assert(false);
                return;
            };
            std.debug.assert(next == .free);
            // acq_rel balances reserve_slot; release store publishes cleared
            // work before the slot is reserved again.
            _ = self.active.fetchSub(1, .acq_rel);
            slot.work = null;
            slot.state.store(@backingInt(next), .release);
        }

        fn handle_dispatch_failure(
            self: *Self,
            slot: *Slot,
            w: *work_mod.Work,
            err: errors.Error,
        ) errors.Error!void {
            if (loop_ops.rollback_submitted_request(Loop, self.loop, &w.request)) {
                self.abort_reserved_slot(slot);
                return err;
            }
            loop_ops.publish_canceled_request(
                Loop,
                self.loop,
                self.io,
                &w.request,
                work_mod.canceled_result(),
            ) catch {
                // Invariant: an accepted cancel already reserved completion
                // capacity, so its terminal post cannot be rejected.
                std.debug.assert(false);
            };
            self.abort_reserved_slot(slot);
            return;
        }

        fn worker_entry(self: *Self, slot: *Slot) void {
            // Acquire pairs with the loop's release store so slot.work and
            // generation are visible before the worker executes the request.
            std.debug.assert(slot.state.load(.acquire) == @backingInt(SlotState.dispatched));
            defer self.release_slot(slot);
            const w = slot.work orelse {
                std.debug.assert(false);
                return;
            };
            if (self.lifecycle() != .running) {
                _ = w.try_cancel_atomic();
            }
            const activated = w.try_activate_atomic() catch |err| switch (err) {
                error.Canceled => {
                    loop_ops.publish_canceled_request(
                        Loop,
                        self.loop,
                        self.io,
                        &w.request,
                        work_mod.canceled_result(),
                    ) catch {
                        // Invariant: accepted cancel completion capacity was
                        // reserved before the cancel became visible.
                        std.debug.assert(false);
                    };
                    return;
                },
                else => {
                    // Invariant: dispatched work is submitted or queued and
                    // only cancellation wins before activation.
                    std.debug.assert(false);
                    return;
                },
            };
            _ = activated;
            const result = w.execute();
            self.loop.post_completion(self.io, &w.request, result) catch {
                // Admission keeps pending requests below completion capacity.
                std.debug.assert(false);
            };
        }

        fn release_slot(self: *Self, slot: *Slot) void {
            const current: SlotState = @fromBackingInt(slot.state.load(.acquire));
            const next = state_ops.release_slot(current) catch {
                // Invariant: a worker releases only a dispatched slot.
                std.debug.assert(false);
                return;
            };
            std.debug.assert(next == .free);
            // Decrement before freeing so active never exceeds the slot bound;
            // acq_rel publishes the worker's last use and release store
            // publishes .free after the decrement.
            _ = self.active.fetchSub(1, .acq_rel);
            slot.state.store(@backingInt(next), .release);
        }
    };
}
