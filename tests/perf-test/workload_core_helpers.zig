//! Core zero-allocation workloads: timer churn and async wake.

const std = @import("std");
const tempus = @import("tempus");
const common = @import("workload_helpers.zig");

const max_handles = common.max_handles;
const Outcome = common.Outcome;
const Spec = common.Spec;

pub fn run_timer_churn(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    if (spec.handles == 0 or spec.handles > max_handles) return error.InvalidArgument;
    const active = common.active_count(spec.handles, spec.iterations, max_handles);
    if (active == 0) return common.outcome_for(Loop, loop, 0, 0, 0);
    const State = TimerChurn(Loop);
    var state: State = .{
        .loop = loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    errdefer {
        state.close_all();
        common.drain_quiet(Loop, loop, io);
    }
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .owner = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.timer.init_in_place(State.on_timer, State.on_close, slot);
        state.attempted = index + 1;
        try loop.register_handle(&slot.timer.handle, false);
        state.registered += 1;
        if (state.samples.len > 0) slot.armed_ns = common.now_ns(io);
        try loop.timer_arm(&slot.timer, 0, 0);
    }
    try common.drive_bounded(Loop, State, loop, io, &state, common.timeout_ns);
    return common.outcome_for(
        Loop,
        loop,
        state.completed,
        0,
        state.failures,
    );
}

fn TimerChurn(comptime Loop: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            timer: tempus.Timer = .{},
            quota: u32 = 0,
            fired: u32 = 0,
            armed_ns: u64 = 0,
        };

        loop: *Loop,
        io: std.Io,
        samples: []u64,
        sample_index: usize = 0,
        active: usize,
        total: u64,
        completed: u64 = 0,
        failures: u64 = 0,
        progress: u64 = 0,
        close_callbacks: usize = 0,
        attempted: usize = 0,
        registered: usize = 0,
        slots: [max_handles]Slot = undefined,

        pub fn progress_count(self: *const Self) u64 {
            return self.progress;
        }

        pub fn done(self: *const Self) bool {
            return self.registered > 0 and self.close_callbacks >= self.registered;
        }

        fn close_all(self: *Self) void {
            for (self.slots[0..self.attempted]) |*slot| {
                common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
            }
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            const self = slot.owner;
            self.close_callbacks += 1;
            self.progress += 1;
        }

        fn on_timer(t: *tempus.Timer) void {
            const slot: *Slot = @ptrCast(@alignCast(t.userdata.?));
            const self = slot.owner;
            self.completed += 1;
            slot.fired += 1;
            self.progress += 1;
            if (self.samples.len > 0) {
                const now = common.now_ns(self.io);
                common.record_sample(
                    self.samples,
                    &self.sample_index,
                    common.elapsed_ns(slot.armed_ns, now),
                );
                slot.armed_ns = now;
            }
            if (slot.fired < slot.quota) {
                self.loop.timer_arm(t, 0, 0) catch {
                    self.failures += 1;
                    self.progress += 1;
                    common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
                };
                return;
            }
            common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
        }
    };
}

pub const AsyncWakeDrive = enum {
    blocking,
    bounded,
};

/// Controlled benchmark variants; defaults preserve production timeout
/// fairness, watchdog/abort handles, and blocking `loop.run` semantics.
/// Blocking drive without the watchdog is rejected because a stalled helper
/// would otherwise block `loop.run` forever. Bounded drive with the watchdog
/// off is the safe profiling equivalent for watchdog-free measurements.
pub const AsyncWakeControls = struct {
    drive: AsyncWakeDrive = .blocking,
    watchdog: bool = true,
    abort_check: bool = true,
    timeout_ns: u64 = common.timeout_ns,
    // Test-only fault injection: return before sending so timeout paths are exercised.
    stall_helper: bool = false,

    pub fn validate(self: AsyncWakeControls) tempus.Error!void {
        if (self.drive == .blocking and !self.watchdog) return error.InvalidArgument;
        if (self.timeout_ns == 0) return error.InvalidArgument;
    }
};

pub fn run_async_wake(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    return run_async_wake_with_controls(Loop, loop, io, spec, samples, .{});
}

pub fn run_async_wake_with_controls(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
    controls: AsyncWakeControls,
) tempus.Error!Outcome {
    if (spec.handles == 0 or spec.handles > max_handles) return error.InvalidArgument;
    try controls.validate();
    const active = common.active_count(spec.handles, spec.iterations, max_handles);
    if (active == 0) return common.outcome_for(Loop, loop, 0, 0, 0);
    const State = AsyncWake(Loop);
    var state: State = .{
        .loop = loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
        .controls = controls,
    };
    errdefer {
        state.abort_helper();
        state.close_all();
        common.drain_quiet(Loop, loop, io);
    }
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .owner = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.async_handle.init_in_place(State.on_async, State.on_close, slot);
        state.attempted = index + 1;
        try loop.register_handle(&slot.async_handle.handle, false);
        state.registered += 1;
        try loop.async_start(&slot.async_handle);
    }
    try state.drive();
    return common.outcome_for(
        Loop,
        loop,
        state.completed,
        0,
        state.failures,
    );
}

fn AsyncWake(comptime Loop: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            async_handle: tempus.Async = .{},
            quota: u32 = 0,
        };

        loop: *Loop,
        io: std.Io,
        samples: []u64,
        sample_index: usize = 0,
        active: usize,
        total: u64,
        completed: u64 = 0,
        failures: u64 = 0,
        progress: u64 = 0,
        close_callbacks: usize = 0,
        attempted: usize = 0,
        registered: usize = 0,
        slots: [max_handles]Slot = undefined,
        ack: std.Io.Event = .unset,
        // The helper stores sent_ns before Async.send releases the pending
        // flag; the loop callback loads it after acquiring that flag.
        sent_ns: u64 = 0,
        helper_failed: std.atomic.Value(bool) = .init(false),
        abort_flag: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        watchdog_timer: tempus.Timer = .{},
        watchdog_registered: bool = false,
        abort_check: tempus.Check = .{},
        abort_check_registered: bool = false,
        timed_out: bool = false,
        controls: AsyncWakeControls = .{},

        pub fn progress_count(self: *const Self) u64 {
            return self.progress;
        }

        pub fn done(self: *const Self) bool {
            return self.registered > 0 and self.close_callbacks >= self.registered;
        }

        fn completed_all(self: *const Self) bool {
            return self.completed >= self.total;
        }

        fn close_all(self: *Self) void {
            for (self.slots[0..self.attempted]) |*slot| {
                common.close_quiet(Loop, self.loop, &slot.async_handle.handle, &self.failures);
            }
            if (self.watchdog_registered) {
                common.close_quiet(Loop, self.loop, &self.watchdog_timer.handle, &self.failures);
            }
            if (self.abort_check_registered) {
                common.close_quiet(Loop, self.loop, &self.abort_check.handle, &self.failures);
            }
        }

        fn abort_helper(self: *Self) void {
            if (self.thread) |thread| {
                self.abort_flag.store(true, .release);
                self.ack.set(self.io);
                thread.join();
                self.thread = null;
            }
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            const self = slot.owner;
            self.close_callbacks += 1;
            self.progress += 1;
        }

        fn on_watchdog(t: *tempus.Timer) void {
            const self: *Self = @ptrCast(@alignCast(t.userdata.?));
            self.timed_out = true;
            self.loop.stop();
        }

        fn on_aux_close(h: *tempus.Handle) void {
            const self: *Self = @ptrCast(@alignCast(h.userdata.?));
            self.close_callbacks += 1;
            self.progress += 1;
        }

        fn on_abort_check(c: *tempus.Check) void {
            const self: *Self = @ptrCast(@alignCast(c.userdata.?));
            if (self.helper_failed.load(.acquire)) self.loop.stop();
        }

        fn on_async(a: *tempus.Async) void {
            const slot: *Slot = @ptrCast(@alignCast(a.userdata.?));
            const self = slot.owner;
            if (self.helper_failed.load(.acquire)) {
                self.loop.stop();
                return;
            }
            self.completed += 1;
            self.progress += 1;
            if (self.samples.len > 0) {
                const now = common.now_ns(self.io);
                common.record_sample(
                    self.samples,
                    &self.sample_index,
                    common.elapsed_ns(self.sent_ns, now),
                );
            }
            self.ack.set(self.io);
            if (self.completed_all()) self.loop.stop();
        }

        fn wake_abort(self: *Self) void {
            // Active handles accept sends; a failed send wakes the poll so the
            // abort check observes helper_failed on that turn instead of the watchdog.
            self.slots[0].async_handle.send() catch {
                self.loop.wake();
            };
        }

        fn helper_main(self: *Self) void {
            if (self.controls.stall_helper) return;
            for (self.slots[0..self.active]) |*slot| {
                var remaining = slot.quota;
                while (remaining > 0) : (remaining -= 1) {
                    if (self.abort_flag.load(.acquire)) return;
                    if (self.samples.len > 0) {
                        self.sent_ns = common.now_ns(self.io);
                    }
                    slot.async_handle.send() catch {
                        self.helper_failed.store(true, .release);
                        self.wake_abort();
                        return;
                    };
                    self.ack.waitUncancelable(self.io);
                    self.ack.reset();
                    if (self.abort_flag.load(.acquire)) return;
                }
            }
        }

        fn drive_bounded(self: *Self) tempus.Error!void {
            const start_ns = common.now_ns(self.io);
            var steps: usize = 0;
            while (!self.completed_all()) {
                try self.loop.run_now(self.io);
                steps += 1;
                if (self.completed_all()) break;
                if (self.helper_failed.load(.acquire)) break;
                if (!self.loop.alive()) break;
                if (steps % 64 == 0 and
                    common.elapsed_ns(start_ns, common.now_ns(self.io)) >= self.controls.timeout_ns)
                {
                    self.timed_out = true;
                    break;
                }
            }
        }

        fn drive(self: *Self) tempus.Error!void {
            self.thread = std.Thread.spawn(.{}, helper_main, .{self}) catch {
                return error.ConcurrencyUnavailable;
            };
            errdefer self.abort_helper();
            if (self.controls.watchdog) {
                self.watchdog_timer.init_in_place(Self.on_watchdog, Self.on_aux_close, self);
                try self.loop.register_handle(&self.watchdog_timer.handle, false);
                self.watchdog_registered = true;
                self.registered += 1;
            }
            if (self.controls.abort_check) {
                self.abort_check.init_in_place(Self.on_abort_check, Self.on_aux_close, self);
                try self.loop.register_handle(&self.abort_check.handle, false);
                self.abort_check_registered = true;
                self.registered += 1;
            }
            if (self.controls.abort_check) try self.loop.check_start(&self.abort_check);
            if (self.controls.watchdog) {
                try self.loop.timer_arm(&self.watchdog_timer, self.controls.timeout_ns, 0);
            }
            switch (self.controls.drive) {
                .blocking => try self.loop.run(self.io),
                .bounded => try self.drive_bounded(),
            }
            if (self.timed_out and !self.completed_all()) {
                self.abort_helper();
                return error.Timeout;
            }
            if (!self.completed_all()) {
                self.abort_helper();
                self.failures += self.total - self.completed;
                self.progress += 1;
            } else if (self.thread) |thread| {
                thread.join();
                self.thread = null;
            }
            self.close_all();
            try common.drive_bounded(Loop, Self, self.loop, self.io, self, self.controls.timeout_ns);
        }
    };
}
