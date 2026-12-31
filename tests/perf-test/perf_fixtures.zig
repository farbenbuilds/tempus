const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const live = @import("perf_live_fixtures.zig");

const io = std.testing.io;

pub const NativeLoop = live.NativeLoop;

pub fn init_native_loop(
    loop: *NativeLoop,
    gpa: std.mem.Allocator,
    config: tempus.LoopConfig,
) !void {
    return live.init_native_loop(loop, gpa, config);
}

pub fn run_zero_alloc_tcp(counting: *support.CountingAllocator) !void {
    return live.run_zero_alloc_tcp(counting);
}

pub fn run_zero_alloc_udp(counting: *support.CountingAllocator) !void {
    return live.run_zero_alloc_udp(counting);
}

pub fn noop_timer(_: *tempus.Timer) void {}

pub fn noop_close(_: *tempus.Handle) void {}

const CoreProbe = struct {
    request_calls: usize = 0,
    request_progress: u64 = 0,
    request_canceled: bool = false,
    async_calls: usize = 0,
    async_close_calls: usize = 0,

    fn on_request(req: *tempus.Request) void {
        const self: *CoreProbe = @ptrCast(@alignCast(req.userdata.?));
        self.request_calls += 1;
        switch (req.result) {
            .progress => |progress| self.request_progress = progress.amount,
            .failure => |failure| self.request_canceled = failure.kind == error.Canceled,
        }
    }

    fn on_async_callback(a: *tempus.Async) void {
        const self: *CoreProbe = @ptrCast(@alignCast(a.userdata.?));
        self.async_calls += 1;
    }

    fn on_async_close(h: *tempus.Handle) void {
        const self: *CoreProbe = @ptrCast(@alignCast(h.userdata.?));
        self.async_close_calls += 1;
    }
};

/// Exercises timer, async, and standalone request hot paths on a fake loop
/// initialized with the counting allocator; every post-init operation must not
/// allocate, and deinit must return live bytes to zero.
pub fn run_zero_alloc_core(counting: *support.CountingAllocator) !void {
    const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(counting.allocator(), &clock, .{
        .handle_capacity_max = 8,
        .timer_capacity_max = 8,
        .completion_capacity_max = 8,
        .completion_batch_max = 8,
    });
    const after_init = counting.snapshot();
    errdefer loop.deinit(counting.allocator());

    var probe: CoreProbe = .{};
    var timer: tempus.Timer = undefined;
    timer.init_in_place(noop_timer, noop_close, null);
    try loop.register_handle(&timer.handle, false);
    try loop.timer_arm(&timer, 10, 5);
    clock.advance(10);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u64, 15), timer.deadline_ns);
    clock.advance(5);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u64, 20), timer.deadline_ns);
    try loop.timer_stop(&timer);
    try loop.close_handle(&timer.handle);
    try loop.run_now(io);

    var async_handle: tempus.Async = undefined;
    try loop.async_init(
        &async_handle,
        CoreProbe.on_async_callback,
        CoreProbe.on_async_close,
        &probe,
    );
    try async_handle.send();
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.async_calls);
    try loop.close_handle(&async_handle.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.async_close_calls);

    var req: tempus.Request = undefined;
    req.init_in_place(CoreProbe.on_request, &probe);
    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 7 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.request_calls);
    try std.testing.expectEqual(@as(u64, 7), probe.request_progress);

    try loop.submit_request(&req);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try loop.cancel_request(io, &req),
    );
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.request_calls);
    try std.testing.expect(probe.request_canceled);

    try loop.submit_request(&req);
    try loop.activate_request(&req);
    try loop.post_completion(io, &req, .{ .progress = .{ .amount = 3 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.request_calls);
    try std.testing.expectEqual(@as(u64, 3), probe.request_progress);

    try std.testing.expect(counting.is_zero_since(after_init));
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

pub const FakeLoop = tempus.LoopType(support.FakeBackend, *support.Clock);
const FakeTransport = support.stream_transport.Transport(FakeLoop);
pub const FakeStream = FakeTransport.Stream;

pub const StreamProbe = struct {
    read_calls: usize = 0,
    write_calls: usize = 0,
    close_calls: usize = 0,
    last_read: tempus.Result = .{ .progress = .{ .amount = 0 } },
    last_write: tempus.Result = .{ .progress = .{ .amount = 0 } },

    pub fn on_read(req: *FakeStream.ReadRequest) void {
        const self: *StreamProbe = @ptrCast(@alignCast(req.userdata.?));
        self.read_calls += 1;
        self.last_read = req.result();
    }

    pub fn on_write(req: *FakeStream.WriteRequest) void {
        const self: *StreamProbe = @ptrCast(@alignCast(req.userdata.?));
        self.write_calls += 1;
        self.last_write = req.result();
    }

    pub fn on_close(h: *tempus.Handle) void {
        const self: *StreamProbe = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

/// Exercises fake-transport stream read, partial write progress, cancellation,
/// and close drain with a counting allocator loop.
pub fn run_zero_alloc_fake_stream(counting: *support.CountingAllocator) !void {
    var clock: support.Clock = .{};
    var loop: FakeLoop = undefined;
    try loop.init_in_place(counting.allocator(), &clock, .{
        .handle_capacity_max = 8,
        .completion_capacity_max = 16,
        .completion_batch_max = 8,
        .poll_event_batch_max = 16,
    });
    const after_init = counting.snapshot();
    errdefer loop.deinit(counting.allocator());

    var transport_state: support.FakeStreamTransportState = .{};
    var probe: StreamProbe = .{};
    var stream: FakeStream = undefined;
    try stream.init_in_place(
        &loop,
        io,
        .{ .state = &transport_state },
        .{ .write_queue_max = 2 },
        StreamProbe.on_close,
        &probe,
    );
    try stream.start(false);

    var rbuf: [4]u8 = @splat(0);
    var read_req: FakeStream.ReadRequest = undefined;
    read_req.init_in_place(StreamProbe.on_read, &probe);
    try stream.read(&read_req, &rbuf);
    try stream.complete_read(&read_req, .{ .progress = .{ .amount = 2 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.read_calls);

    var write_req: FakeStream.WriteRequest = undefined;
    write_req.init_in_place(StreamProbe.on_write, &probe);
    try stream.write(&write_req, "abc");
    try stream.complete_write(&write_req, .{ .progress = .{ .amount = 1 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.write_calls);
    try stream.complete_write(&write_req, .{ .progress = .{ .amount = 2 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.write_calls);
    switch (probe.last_write) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, 3), progress.amount),
        .failure => return error.ExpectedProgress,
    }

    var rbuf2: [2]u8 = @splat(0);
    var b1: [1]u8 = .{'a'};
    var b2: [1]u8 = .{'b'};
    var drain_read: FakeStream.ReadRequest = undefined;
    var w1: FakeStream.WriteRequest = undefined;
    var w2: FakeStream.WriteRequest = undefined;
    drain_read.init_in_place(StreamProbe.on_read, &probe);
    w1.init_in_place(StreamProbe.on_write, &probe);
    w2.init_in_place(StreamProbe.on_write, &probe);
    try stream.read(&drain_read, &rbuf2);
    try stream.write(&w1, &b1);
    try stream.write(&w2, &b2);
    transport_state.cancel_read = .accepted;
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try stream.cancel(&drain_read.request),
    );
    try stream.close();
    try loop.run_now(io);
    try stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(usize, 2), probe.read_calls);
    try std.testing.expectEqual(@as(usize, 3), probe.write_calls);

    try std.testing.expect(counting.is_zero_since(after_init));
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

pub const TimerHeapRecord = struct {
    timer: *tempus.Timer,
    deadline_ns: u64,
    sequence: u64,
    armed: bool = true,
};

/// Fixed-seed xorshift generator for deterministic timer deadlines.
pub fn next_deadline(state: *u64) u64 {
    var value = state.*;
    value ^= value >> 12;
    value ^= value << 25;
    value ^= value >> 27;
    state.* = value;
    return (value *% 0x2545_f491_4f6c_dd1d) % 1_000_000 + 1;
}

pub fn sort_timer_records(records: []TimerHeapRecord) void {
    var index: usize = 1;
    while (index < records.len) : (index += 1) {
        const current = records[index];
        var cursor = index;
        while (cursor > 0 and record_less(current, records[cursor - 1])) : (cursor -= 1) {
            records[cursor] = records[cursor - 1];
        }
        records[cursor] = current;
    }
}

fn record_less(a: TimerHeapRecord, b: TimerHeapRecord) bool {
    if (a.deadline_ns != b.deadline_ns) return a.deadline_ns < b.deadline_ns;
    return a.sequence < b.sequence;
}
