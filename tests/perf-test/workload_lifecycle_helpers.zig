//! Cancellation and close-drain zero-allocation workloads.

const std = @import("std");
const tempus = @import("tempus");
const common = @import("workload_helpers.zig");

const max_handles = common.max_handles;
const Outcome = common.Outcome;
const Spec = common.Spec;

pub fn run_cancellation(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    if (spec.handles == 0 or spec.handles > max_handles) return error.InvalidArgument;
    const active = common.active_count(spec.handles, spec.iterations, max_handles);
    if (active == 0) return common.outcome_for(Loop, loop, 0, 0, 0);
    const State = Cancellation(Loop);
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
        const quota = common.quota_for(index, active, spec.iterations);
        slot.* = .{
            .owner = &state,
            .index = index,
            .quota = quota,
            .remaining = quota,
        };
        try slot.socket.init_in_place(loop, io, .{}, State.on_close, slot);
        for (0..2) |which| {
            slot.recv_reqs[which].init_in_place(State.on_recv, slot);
        }
        state.attempted = index + 1;
        try slot.socket.bind(tempus.UdpEndpoint.loopback(0));
        state.registered += 1;
        try state.start_slot(slot);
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

fn Cancellation(comptime Loop: type) type {
    const UdpSocket = tempus.UdpSocketType(Loop);
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            socket: UdpSocket = .{},
            recv_reqs: [2]tempus.UdpReceiveRequest = .{ .{}, .{} },
            recv_index: u1 = 0,
            buffer: [8]u8 = @splat(0),
            quota: u32 = 0,
            remaining: u32 = 0,
            closing: bool = false,
            started_ns: u64 = 0,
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
                common.close_quiet(Loop, self.loop, &slot.socket.handle, &self.failures);
            }
        }

        fn record_failure(self: *Self, slot: *Slot) void {
            slot.closing = true;
            self.failures += 1;
            self.progress += 1;
            common.close_quiet(Loop, self.loop, &slot.socket.handle, &self.failures);
        }

        fn start_slot(self: *Self, slot: *Slot) tempus.Error!void {
            if (slot.closing) return;
            if (slot.remaining == 0) {
                slot.closing = true;
                common.close_quiet(Loop, self.loop, &slot.socket.handle, &self.failures);
                return;
            }
            slot.remaining -= 1;
            if (self.samples.len > 0) slot.started_ns = common.now_ns(self.io);
            const which = slot.recv_index;
            slot.recv_index ^= 1;
            slot.socket.receive(&slot.recv_reqs[which], &slot.buffer) catch |err| {
                self.record_failure(slot);
                return err;
            };
            const cancel_outcome = slot.socket.cancel(&slot.recv_reqs[which].request) catch {
                self.record_failure(slot);
                return;
            };
            if (cancel_outcome != .accepted) self.record_failure(slot);
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            const self = slot.owner;
            self.close_callbacks += 1;
            self.progress += 1;
        }

        fn on_recv(req: *tempus.UdpReceiveRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            self.progress += 1;
            switch (req.result()) {
                .failure => |failure| switch (failure.kind) {
                    error.Canceled => {
                        self.completed += 1;
                        if (self.samples.len > 0) {
                            const now = common.now_ns(self.io);
                            common.record_sample(
                                self.samples,
                                &self.sample_index,
                                common.elapsed_ns(slot.started_ns, now),
                            );
                        }
                    },
                    else => self.failures += 1,
                },
                .progress => self.failures += 1,
            }
            if (slot.closing) return;
            // start_slot records its own failure and queues close.
            self.start_slot(slot) catch {};
        }
    };
}

pub fn run_close_drain(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    if (spec.handles == 0 or spec.handles > max_handles) return error.InvalidArgument;
    const active = common.active_count(spec.handles, spec.iterations, max_handles);
    if (active == 0) return common.outcome_for(Loop, loop, 0, 0, 0);
    const State = CloseDrain(Loop);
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
        const quota = common.quota_for(index, active, spec.iterations);
        state.slots[index] = .{
            .owner = &state,
            .index = index,
            .quota = quota,
            .remaining = quota,
            .use_async = index % 2 == 1,
        };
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

fn CloseDrain(comptime Loop: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            quota: u32 = 0,
            remaining: u32 = 0,
            active: bool = false,
            use_async: bool = false,
            started_ns: u64 = 0,
            timer: tempus.Timer = undefined,
            async_handle: tempus.Async = undefined,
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
        slots: [max_handles]Slot = undefined,

        pub fn progress_count(self: *const Self) u64 {
            return self.progress;
        }

        fn any_active(self: *const Self) bool {
            for (self.slots[0..self.active]) |slot| {
                if (slot.active) return true;
            }
            return false;
        }

        pub fn done(self: *const Self) bool {
            if (self.any_active()) return false;
            for (self.slots[0..self.active]) |slot| {
                if (slot.remaining > 0) return false;
            }
            return true;
        }

        fn close_all(self: *Self) void {
            for (self.slots[0..self.active]) |*slot| {
                if (!slot.active) continue;
                if (slot.use_async) {
                    common.close_quiet(Loop, self.loop, &slot.async_handle.handle, &self.failures);
                } else {
                    common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
                }
            }
        }

        fn on_timer(_: *tempus.Timer) void {}

        fn on_async(a: *tempus.Async) void {
            const slot: *Slot = @ptrCast(@alignCast(a.userdata.?));
            slot.owner.failures += 1;
            slot.owner.progress += 1;
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            const self = slot.owner;
            slot.active = false;
            self.completed += 1;
            self.progress += 1;
            if (self.samples.len > 0) {
                const now = common.now_ns(self.io);
                common.record_sample(
                    self.samples,
                    &self.sample_index,
                    common.elapsed_ns(slot.started_ns, now),
                );
            }
        }

        fn start_slot(self: *Self, slot: *Slot) void {
            slot.remaining -= 1;
            slot.active = true;
            if (self.samples.len > 0) slot.started_ns = common.now_ns(self.io);
            if (slot.use_async) {
                slot.async_handle.init_in_place(Self.on_async, Self.on_close, slot);
                self.loop.register_handle(&slot.async_handle.handle, false) catch {
                    slot.active = false;
                    self.failures += 1;
                    self.progress += 1;
                    return;
                };
                self.loop.async_start(&slot.async_handle) catch {
                    self.failures += 1;
                    self.progress += 1;
                    common.close_quiet(Loop, self.loop, &slot.async_handle.handle, &self.failures);
                    return;
                };
                common.close_quiet(Loop, self.loop, &slot.async_handle.handle, &self.failures);
                return;
            }
            slot.timer.init_in_place(Self.on_timer, Self.on_close, slot);
            self.loop.register_handle(&slot.timer.handle, false) catch {
                slot.active = false;
                self.failures += 1;
                self.progress += 1;
                return;
            };
            self.loop.timer_arm(&slot.timer, std.math.maxInt(u64), 0) catch {
                self.failures += 1;
                self.progress += 1;
                common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
                return;
            };
            common.close_quiet(Loop, self.loop, &slot.timer.handle, &self.failures);
        }

        fn start_ready_slots(self: *Self) void {
            for (self.slots[0..self.active]) |*slot| {
                if (slot.active or slot.remaining == 0) continue;
                self.start_slot(slot);
            }
        }

        fn drive(self: *Self) tempus.Error!void {
            self.start_ready_slots();
            const start_ns = common.now_ns(self.io);
            var last_progress = self.progress;
            var idle_steps: usize = 0;
            var steps: usize = 0;
            // Bounded by the deadline check and slot completion state.
            while (!self.done()) {
                try self.loop.run_now(self.io);
                steps += 1;
                self.start_ready_slots();
                if (self.done()) return;
                if (!self.loop.alive()) return error.Timeout;
                if (steps % 64 == 0 and common.elapsed_ns(start_ns, common.now_ns(self.io)) >= common.timeout_ns) {
                    return error.Timeout;
                }
                if (self.progress != last_progress) {
                    last_progress = self.progress;
                    idle_steps = 0;
                    continue;
                }
                idle_steps += 1;
                if (idle_steps % 64 == 0) {
                    // Yield is best-effort backoff; the deadline bounds the wait.
                    std.Thread.yield() catch {};
                }
            }
        }
    };
}
