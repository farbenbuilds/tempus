//! libxev core workloads: timer churn, async wake, cancellation, close drain.

const std = @import("std");
const xev = @import("xev");
const common = @import("common.zig");

pub fn run_timer_churn(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = TimerChurn;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var state: State = .{ .loop = &loop, .io = io, .samples = samples, .active = active };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.timer = try xev.Timer.init();
        slot.armed_ns = common.now_ns(io);
        slot.timer.run(&loop, &slot.completion, 0, State.Slot, slot, State.on_timer);
    }
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (state.completed < @as(u64, spec.iterations) and state.failures == 0) {
        try loop.run(.no_wait);
        steps += 1;
        if (steps % 64 == 0) {
            if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
            common.yield_best_effort();
        }
    }
    return .{
        .outcome = .{ .completed = state.completed, .failures = state.failures },
        .sample_count = state.sample_count,
    };
}

const TimerChurn = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        timer: xev.Timer = undefined,
        completion: xev.Completion = .{},
        quota: u32 = 0,
        fired: u32 = 0,
        armed_ns: u64 = 0,
    };

    loop: *xev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    completed: u64 = 0,
    failures: u64 = 0,
    slots: [common.max_handles]Slot = undefined,

    fn on_timer(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        if (result) |_| {} else |_| {
            self.failures += 1;
            return .disarm;
        }
        const now = common.now_ns(self.io);
        self.completed += 1;
        slot.fired += 1;
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.armed_ns, now),
        );
        if (slot.fired < slot.quota) {
            slot.armed_ns = now;
            // .rearm reuses the old absolute deadline; arm a fresh 0ms timer.
            slot.timer.run(self.loop, &slot.completion, 0, Slot, slot, Self.on_timer);
        }
        return .disarm;
    }
};

pub fn run_async_wake(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = AsyncWake;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    var initialized: usize = 0;
    errdefer {
        state.abort_helper();
        for (state.slots[0..initialized]) |*slot| slot.async_handle.deinit();
    }
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.async_handle = try xev.Async.init();
        initialized = index + 1;
        slot.async_handle.wait(&loop, &slot.completion, State.Slot, slot, State.on_wait);
    }
    state.thread = std.Thread.spawn(.{}, State.helper_main, .{&state}) catch {
        return error.ConcurrencyUnavailable;
    };
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (state.completed < state.total and state.failures == 0) {
        try loop.run(.no_wait);
        if (state.helper_failed.load(.acquire)) break;
        steps += 1;
        if (steps % 64 == 0) {
            if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
            common.yield_best_effort();
        }
    }
    if (state.completed < state.total or state.failures != 0 or
        state.helper_failed.load(.acquire))
    {
        state.abort_helper();
    }
    if (state.thread) |thread| {
        thread.join();
        state.thread = null;
    }
    for (state.slots[0..initialized]) |*slot| slot.async_handle.deinit();
    return .{
        .outcome = .{ .completed = state.completed, .failures = state.failures },
        .sample_count = state.sample_count,
    };
}

const AsyncWake = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        async_handle: xev.Async = undefined,
        completion: xev.Completion = .{},
        quota: u32 = 0,
        received: u32 = 0,
    };

    loop: *xev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    total: u64,
    completed: u64 = 0,
    failures: u64 = 0,
    sent_ns: std.atomic.Value(u64) = .init(0),
    abort_flag: std.atomic.Value(bool) = .init(false),
    helper_failed: std.atomic.Value(bool) = .init(false),
    ack: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    slots: [common.max_handles]Slot = undefined,

    fn abort_helper(self: *Self) void {
        if (self.thread) |thread| {
            self.abort_flag.store(true, .release);
            self.ack.set(self.io);
            thread.join();
            self.thread = null;
        }
    }

    fn on_wait(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        if (self.helper_failed.load(.acquire)) {
            self.failures += 1;
            return .disarm;
        }
        if (result) |_| {} else |err| {
            if (err != error.Canceled) {
                self.failures += 1;
                self.abort_flag.store(true, .release);
            }
            self.ack.set(self.io);
            return .disarm;
        }
        const now = common.now_ns(self.io);
        const sent = self.sent_ns.load(.acquire);
        common.record_sample(self.samples, &self.sample_count, common.elapsed_ns(sent, now));
        self.completed += 1;
        slot.received += 1;
        const done = self.completed >= self.total;
        self.ack.set(self.io);
        if (done) return .disarm;
        if (slot.received >= slot.quota) return .disarm;
        return .rearm;
    }

    fn helper_main(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            var remaining = slot.quota;
            while (remaining > 0) : (remaining -= 1) {
                if (self.abort_flag.load(.acquire)) return;
                const now = common.now_ns(self.io);
                self.sent_ns.store(now, .release);
                slot.async_handle.notify() catch {
                    self.helper_failed.store(true, .release);
                    // Best-effort wake of slot 0; the loop also polls helper_failed.
                    self.slots[0].async_handle.notify() catch {};
                    return;
                };
                self.ack.waitUncancelable(self.io);
                self.ack.reset();
                if (self.abort_flag.load(.acquire)) return;
            }
        }
    }
};

pub fn run_cancellation(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = Cancellation;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .remaining = common.quota_for(index, active, spec.iterations),
        };
        slot.udp = try xev.UDP.init(addr);
        try slot.udp.bind(addr);
        State.start_next(slot);
    }
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (state.close_callbacks < state.active) {
        try loop.run(.no_wait);
        steps += 1;
        if (steps % 64 == 0) {
            if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
            common.yield_best_effort();
        }
    }
    return .{
        .outcome = .{ .completed = state.completed, .failures = state.failures },
        .sample_count = state.sample_count,
    };
}

const Cancellation = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        udp: xev.UDP = undefined,
        recv_state: xev.UDP.State = undefined,
        read_c: xev.Completion = .{},
        cancel_c: xev.Completion = .{},
        close_c: xev.Completion = .{},
        buf: [8]u8 = @splat(0),
        remaining: u32 = 0,
        started_ns: u64 = 0,
        target_done: bool = false,
        cancel_done: bool = false,
        closing: bool = false,
    };

    loop: *xev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    total: u64,
    completed: u64 = 0,
    failures: u64 = 0,
    close_callbacks: usize = 0,
    slots: [common.max_handles]Slot = undefined,

    fn start_next(slot: *Slot) void {
        const self = slot.state;
        if (slot.closing) return;
        if (slot.remaining == 0) {
            slot.closing = true;
            slot.udp.close(self.loop, &slot.close_c, Slot, slot, on_close);
            return;
        }
        slot.remaining -= 1;
        slot.started_ns = common.now_ns(self.io);
        slot.target_done = false;
        slot.cancel_done = false;
        slot.udp.read(
            self.loop,
            &slot.read_c,
            &slot.recv_state,
            .{ .slice = &slot.buf },
            Slot,
            slot,
            on_recv,
        );
        slot.cancel_c = .{
            .op = .{ .cancel = .{ .c = &slot.read_c } },
            .userdata = slot,
            .callback = on_cancel,
        };
        self.loop.add(&slot.cancel_c);
    }

    fn on_recv(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: *xev.UDP.State,
        _: std.Io.net.IpAddress,
        _: xev.UDP,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        if (slot.closing) return .disarm;
        if (result) |_| {
            self.failures += 1;
        } else |err| {
            if (err == error.Canceled) {
                const now = common.now_ns(self.io);
                self.completed += 1;
                common.record_sample(
                    self.samples,
                    &self.sample_count,
                    common.elapsed_ns(slot.started_ns, now),
                );
            } else {
                self.failures += 1;
            }
        }
        slot.target_done = true;
        if (slot.cancel_done) start_next(slot);
        return .disarm;
    }

    fn on_cancel(
        ud: ?*anyopaque,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Result,
    ) xev.CallbackAction {
        const slot: *Slot = @ptrCast(@alignCast(ud orelse return .disarm));
        if (result.cancel) |_| {} else |err| {
            // A cancel racing a completed read reports NotFound; anything
            // else is an unexpected loop error.
            if (err != error.NotFound) slot.state.failures += 1;
        }
        slot.cancel_done = true;
        if (slot.target_done) start_next(slot);
        return .disarm;
    }

    fn on_close(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.UDP,
        result: xev.CloseError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        if (result) |_| {} else |_| self.failures += 1;
        self.close_callbacks += 1;
        return .disarm;
    }
};

pub fn run_close_drain(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = CloseDrain;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    errdefer state.deinit_live_async();
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .remaining = common.quota_for(index, active, spec.iterations),
            .use_async = index % 2 == 1,
        };
    }
    State.start_ready_slots(&state);
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    var idle_steps: usize = 0;
    var last_progress = state.progress;
    while (state.completed < state.total) {
        try loop.run(.no_wait);
        State.start_ready_slots(&state);
        steps += 1;
        if (state.completed >= state.total) break;
        if (steps % 64 == 0 and common.deadline_exceeded(start_ns, io)) {
            return error.Timeout;
        }
        if (state.progress != last_progress) {
            last_progress = state.progress;
            idle_steps = 0;
            continue;
        }
        idle_steps += 1;
        if (idle_steps % 64 == 0) common.yield_best_effort();
    }
    return .{
        .outcome = .{ .completed = state.completed, .failures = state.failures },
        .sample_count = state.sample_count,
    };
}

const CloseDrain = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        remaining: u32 = 0,
        active: bool = false,
        use_async: bool = false,
        started_ns: u64 = 0,
        timer: xev.Timer = undefined,
        async_handle: xev.Async = undefined,
        timer_c: xev.Completion = .{},
        wait_c: xev.Completion = .{},
        cancel_c: xev.Completion = .{},
        callbacks_done: u8 = 0,
        async_live: bool = false,
    };

    loop: *xev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    total: u64,
    completed: u64 = 0,
    failures: u64 = 0,
    progress: u64 = 0,
    slots: [common.max_handles]Slot = undefined,

    fn start_ready_slots(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            if (slot.active or slot.remaining == 0) continue;
            start_slot(slot);
        }
    }

    fn deinit_live_async(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            if (!slot.async_live) continue;
            slot.async_handle.deinit();
            slot.async_live = false;
        }
    }

    fn start_slot(slot: *Slot) void {
        const self = slot.state;
        slot.remaining -= 1;
        slot.active = true;
        slot.callbacks_done = 0;
        slot.started_ns = common.now_ns(self.io);
        if (slot.use_async) {
            // Async owns an eventfd; re-init each round and deinit after both
            // cancellation callbacks (libxev has no separate close operation).
            slot.async_handle = xev.Async.init() catch {
                self.failures += 1;
                slot.active = false;
                return;
            };
            slot.async_live = true;
            slot.async_handle.wait(self.loop, &slot.wait_c, Slot, slot, on_async_wait);
            slot.cancel_c = .{
                .op = .{ .cancel = .{ .c = &slot.wait_c } },
                .userdata = slot,
                .callback = on_raw_cancel,
            };
            self.loop.add(&slot.cancel_c);
            return;
        }
        // Timer is a value type with no OS resource; re-init fresh each round.
        slot.timer = xev.Timer.init() catch {
            self.failures += 1;
            slot.active = false;
            return;
        };
        slot.timer.run(self.loop, &slot.timer_c, 86_400_000, Slot, slot, on_timer);
        slot.timer.cancel(self.loop, &slot.timer_c, &slot.cancel_c, Slot, slot, on_timer_cancel);
    }

    fn finish_callback(slot: *Slot) void {
        slot.callbacks_done += 1;
        if (slot.callbacks_done < 2) return;
        if (slot.async_live) {
            slot.async_handle.deinit();
            slot.async_live = false;
        }
        const self = slot.state;
        slot.active = false;
        self.completed += 1;
        self.progress += 1;
        const now = common.now_ns(self.io);
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.started_ns, now),
        );
    }

    fn on_timer(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        if (result) |_| {
            slot.state.failures += 1;
        } else |err| {
            if (err != error.Canceled) slot.state.failures += 1;
        }
        finish_callback(slot);
        return .disarm;
    }

    fn on_timer_cancel(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.CancelError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        if (result) |_| {} else |_| slot.state.failures += 1;
        finish_callback(slot);
        return .disarm;
    }

    fn on_async_wait(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        if (result) |_| {
            slot.state.failures += 1;
        } else |err| {
            if (err != error.Canceled) slot.state.failures += 1;
        }
        finish_callback(slot);
        return .disarm;
    }

    fn on_raw_cancel(
        ud: ?*anyopaque,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Result,
    ) xev.CallbackAction {
        const slot: *Slot = @ptrCast(@alignCast(ud orelse return .disarm));
        if (result.cancel) |_| {} else |err| {
            // A cancel that already completed reports NotFound; count the rest.
            if (err != error.NotFound) slot.state.failures += 1;
        }
        finish_callback(slot);
        return .disarm;
    }
};
