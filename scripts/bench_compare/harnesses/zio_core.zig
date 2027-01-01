//! zio.ev core workloads: timer churn, async wake, cancellation, close drain.

const std = @import("std");
const zio = @import("zio");
const common = @import("common.zig");

const ev = zio.ev;
const os = zio.os;
const net = os.net;

pub fn run_timer_churn(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = TimerChurn;
    var loop: ev.Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();
    var state: State = .{ .loop = &loop, .io = io, .samples = samples, .active = active };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.timer = ev.Timer.init(.{ .duration = .fromMilliseconds(0) });
        slot.timer.c.callback = State.on_timer;
        slot.timer.c.userdata = slot;
        slot.armed_ns = common.now_ns(io);
        loop.add(&slot.timer.c);
    }
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (state.completed < @as(u64, spec.iterations) and state.failures == 0) {
        try loop.poll(.zero);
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
        index: usize,
        timer: ev.Timer = undefined,
        quota: u32 = 0,
        fired: u32 = 0,
        armed_ns: u64 = 0,
    };

    loop: *ev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    completed: u64 = 0,
    failures: u64 = 0,
    slots: [common.max_handles]Slot = undefined,

    fn on_timer(loop: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const timer: *ev.Timer = c.cast(ev.Timer);
        if (timer.getResult()) |_| {} else |_| {
            self.failures += 1;
            return;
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
            loop.add(&slot.timer.c);
        }
    }
};

pub fn run_async_wake(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = AsyncWake;
    var loop: ev.Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.async_handle = ev.Async.init();
        slot.async_handle.c.callback = State.on_async;
        slot.async_handle.c.userdata = slot;
        slot.armed = true;
        loop.add(&slot.async_handle.c);
    }
    state.thread = std.Thread.spawn(.{}, State.helper_main, .{&state}) catch {
        return error.ConcurrencyUnavailable;
    };
    errdefer state.abort_helper();
    const start_ns = common.now_ns(io);
    const poll_cap = zio.Duration.fromMilliseconds(10);
    while (state.completed < state.total and state.failures == 0 and
        !state.helper_failed.load(.acquire))
    {
        try loop.poll(poll_cap);
        State.rearm_ready(&state);
        if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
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
    return .{
        .outcome = .{ .completed = state.completed, .failures = state.failures },
        .sample_count = state.sample_count,
    };
}

const AsyncWake = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        async_handle: ev.Async = undefined,
        quota: u32 = 0,
        received: u32 = 0,
        armed: bool = false,
    };

    loop: *ev.Loop,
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

    fn rearm_ready(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            if (slot.armed or slot.received >= slot.quota) continue;
            slot.armed = true;
            self.loop.add(&slot.async_handle.c);
        }
    }

    fn on_async(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        slot.armed = false;
        if (slot.async_handle.getResult()) |_| {} else |err| {
            if (err != error.Canceled) self.failures += 1;
            return;
        }
        if (self.helper_failed.load(.acquire)) {
            self.failures += 1;
            return;
        }
        const now = common.now_ns(self.io);
        const sent = self.sent_ns.load(.acquire);
        common.record_sample(self.samples, &self.sample_count, common.elapsed_ns(sent, now));
        self.completed += 1;
        slot.received += 1;
        self.ack.set(self.io);
    }

    fn helper_main(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            var remaining = slot.quota;
            while (remaining > 0) : (remaining -= 1) {
                if (self.abort_flag.load(.acquire)) return;
                const now = common.now_ns(self.io);
                self.sent_ns.store(now, .release);
                slot.async_handle.notify();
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
    var loop: ev.Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    for (0..active) |index| {
        const slot = &state.slots[index];
        const quota = common.quota_for(index, active, spec.iterations);
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = quota,
            .remaining = quota,
        };
        slot.sock = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = true });
        var addr = net.sockaddr.in{
            .family = net.AF.INET,
            .port = 0,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = @splat(0),
        };
        try net.bind(slot.sock, @ptrCast(&addr), @sizeOf(net.sockaddr.in));
    }
    State.pump_all(&state);
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    var idle_steps: usize = 0;
    var last_progress = state.progress;
    while (state.completed < state.total or state.closes < state.active) {
        try loop.poll(.zero);
        State.pump_all(&state);
        steps += 1;
        if (state.completed >= state.total and state.closes >= state.active) break;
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

const Cancellation = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        sock: net.fd_t = undefined,
        recv: ev.NetRecvFrom = undefined,
        close: ev.NetClose = undefined,
        buf: [8]u8 = @splat(0),
        iov: [1]os.iovec = undefined,
        peer: net.sockaddr.in = undefined,
        peer_len: net.socklen_t = @sizeOf(net.sockaddr.in),
        quota: u32 = 0,
        remaining: u32 = 0,
        started_ns: u64 = 0,
        in_flight: bool = false,
        close_submitted: bool = false,
        closed: bool = false,
    };

    loop: *ev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    total: u64,
    completed: u64 = 0,
    failures: u64 = 0,
    progress: u64 = 0,
    closes: usize = 0,
    slots: [common.max_handles]Slot = undefined,

    fn pump_all(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| pump_slot(slot);
    }

    fn pump_slot(slot: *Slot) void {
        const self = slot.state;
        if (slot.closed or slot.in_flight) return;
        if (slot.remaining > 0) {
            slot.remaining -= 1;
            slot.started_ns = common.now_ns(self.io);
            slot.in_flight = true;
            slot.recv = ev.NetRecvFrom.init(
                slot.sock,
                .fromSlice(&slot.buf, &slot.iov),
                .{},
                @ptrCast(&slot.peer),
                &slot.peer_len,
            );
            slot.recv.c.callback = on_recv;
            slot.recv.c.userdata = slot;
            self.loop.add(&slot.recv.c);
            self.loop.cancel(&slot.recv.c);
            return;
        }
        if (!slot.close_submitted) {
            slot.close_submitted = true;
            slot.close = ev.NetClose.init(slot.sock);
            slot.close.c.callback = on_close;
            slot.close.c.userdata = slot;
            self.loop.add(&slot.close.c);
        }
    }

    fn on_recv(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        slot.in_flight = false;
        self.progress += 1;
        if (slot.recv.getResult()) |_| {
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
    }

    fn on_close(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        if (slot.close.getResult()) |_| {} else |_| self.failures += 1;
        slot.closed = true;
        self.closes += 1;
        self.progress += 1;
    }
};

pub fn run_close_drain(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_handles);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = CloseDrain;
    var loop: ev.Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
    };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
            .remaining = common.quota_for(index, active, spec.iterations),
            .use_async = index % 2 == 1,
        };
    }
    State.pump_ready(&state);
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    var idle_steps: usize = 0;
    var last_progress = state.progress;
    while (state.completed < state.total) {
        try loop.poll(.zero);
        State.pump_ready(&state);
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
        index: usize,
        quota: u32 = 0,
        remaining: u32 = 0,
        active: bool = false,
        use_async: bool = false,
        started_ns: u64 = 0,
        timer: ev.Timer = undefined,
        async_handle: ev.Async = undefined,
    };

    loop: *ev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    total: u64,
    completed: u64 = 0,
    failures: u64 = 0,
    progress: u64 = 0,
    slots: [common.max_handles]Slot = undefined,

    fn pump_ready(self: *Self) void {
        for (self.slots[0..self.active]) |*slot| {
            if (slot.active or slot.remaining == 0) continue;
            start_slot(slot);
        }
    }

    fn start_slot(slot: *Slot) void {
        const self = slot.state;
        slot.remaining -= 1;
        slot.active = true;
        slot.started_ns = common.now_ns(self.io);
        if (slot.use_async) {
            // zio Async is a value completion with no OS close API; re-init
            // each round and cancel so its callback runs once per handle.
            slot.async_handle = ev.Async.init();
            slot.async_handle.c.callback = on_async;
            slot.async_handle.c.userdata = slot;
            self.loop.add(&slot.async_handle.c);
            self.loop.cancel(&slot.async_handle.c);
            return;
        }
        // zio Timer has no close/deinit: re-init a fresh armed timer and
        // cancel it, matching tempus handle init/arm/close per round.
        slot.timer = ev.Timer.init(.{ .duration = .fromSeconds(86_400) });
        slot.timer.c.callback = on_timer;
        slot.timer.c.userdata = slot;
        self.loop.add(&slot.timer.c);
        self.loop.cancel(&slot.timer.c);
    }

    fn finish_close(slot: *Slot) void {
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

    fn on_timer(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const timer: *ev.Timer = c.cast(ev.Timer);
        if (timer.getResult()) |_| {
            slot.state.failures += 1;
        } else |err| {
            if (err != error.Canceled) slot.state.failures += 1;
        }
        finish_close(slot);
    }

    fn on_async(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.async_handle.getResult()) |_| {
            slot.state.failures += 1;
        } else |err| {
            if (err != error.Canceled) slot.state.failures += 1;
        }
        finish_close(slot);
    }
};
