const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const fixtures = @import("perf_fixtures.zig");
const gate = @import("perf_gate_helpers.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;
const backend_mod = if (tempus.platform.is_linux) tempus.platform.linux else struct {};
const wake_gate_mod = tempus.platform.wake_gate;

const SleepingWakeWorker = struct {
    backend: *backend_mod.Backend,
    gate: *wake_gate_mod.WakeGate,
    gate_seen: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn run(self: *SleepingWakeWorker) void {
        const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
            @as(i96, @intCast(5 * std.time.ns_per_s));
        // Bounded by the sleeping-gate deadline below.
        while (!self.gate.is_sleeping_for_test()) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
                self.timed_out.store(true, .release);
                return;
            }
            support.yield_quiet();
        }
        self.gate_seen.store(true, .release);
        self.backend.wake();
    }
};

test "Perf: CountingAllocator tracks alloc, resize, remap, free, live bytes, and peak" {
    support.CountingBacking.reset();
    var counting = support.CountingAllocator.init(support.CountingBacking.allocator());
    const allocator = counting.allocator();
    const empty = counting.snapshot();
    try gate.expect_counts(empty, 0, 0, 0, 0, 0, 0, 0, 0);
    try std.testing.expect(counting.is_zero_since(empty));

    var buffer = try allocator.alloc(u8, 16);
    try gate.expect_counts(counting.snapshot(), 1, 0, 0, 0, 16, 0, 16, 16);
    try std.testing.expectEqual(@as(usize, 1), counting.allocations_since(empty));
    try std.testing.expect(!counting.is_zero_since(empty));

    try std.testing.expect(allocator.resize(buffer, 48));
    buffer = buffer.ptr[0..48];
    try gate.expect_counts(counting.snapshot(), 1, 1, 0, 0, 48, 0, 48, 48);

    try std.testing.expect(allocator.resize(buffer, 32));
    buffer = buffer.ptr[0..32];
    try gate.expect_counts(counting.snapshot(), 1, 2, 0, 0, 48, 16, 32, 48);

    const grown = allocator.remap(buffer, 64) orelse return error.ExpectedRemap;
    buffer = grown[0..64];
    try gate.expect_counts(counting.snapshot(), 1, 2, 1, 0, 80, 16, 64, 64);

    const shrunk = allocator.remap(buffer, 20) orelse return error.ExpectedRemap;
    buffer = shrunk[0..20];
    const before_free = counting.snapshot();
    try gate.expect_counts(before_free, 1, 2, 2, 0, 80, 60, 20, 64);

    allocator.free(buffer);
    try gate.expect_counts(counting.snapshot(), 1, 2, 2, 1, 80, 80, 0, 64);
    try std.testing.expectEqual(@as(usize, 1), counting.frees_since(before_free));
}

test "Perf: layout proofs pin sizes, alignments, offsets, and cache-line separation" {
    try std.testing.expectEqual(@as(usize, 15), tempus.layout.proofs.len);
    try std.testing.expectEqual(@as(usize, 56), tempus.layout.offsets.len);
    const cache_line = tempus.layout.cache_line;
    try std.testing.expect(cache_line >= 64);
    try std.testing.expect(std.math.isPowerOfTwo(cache_line));
    const pointer_size = @sizeOf(usize);
    const pointer_align = @alignOf(usize);
    const u64_align = @alignOf(u64);

    const handle_l = tempus.layout.handle_layout;
    try gate.expect_record(tempus.HandleSlotId, "handle.SlotId", handle_l.slot_id_size, handle_l.slot_id_align);
    try std.testing.expectEqual(@as(usize, 8), handle_l.slot_id_size);
    try std.testing.expectEqual(@as(usize, 4), handle_l.slot_id_align);
    try gate.expect_field(tempus.HandleSlotId, "handle.SlotId", "index", handle_l.slot_id_index_offset);
    try gate.expect_field(tempus.HandleSlotId, "handle.SlotId", "generation", handle_l.slot_id_generation_offset);
    try gate.expect_record(tempus.HandleHotRecord, "handle.HotRecord", handle_l.hot_size, handle_l.hot_align);
    try std.testing.expectEqual(@as(usize, 16), handle_l.hot_size);
    try std.testing.expectEqual(@as(usize, 4), handle_l.hot_align);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "index", handle_l.hot_index_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "generation", handle_l.hot_generation_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "state", handle_l.hot_state_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "kind", handle_l.hot_kind_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "flags", handle_l.hot_flags_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "reserved", handle_l.hot_reserved_offset);
    try gate.expect_field(tempus.HandleHotRecord, "handle.HotRecord", "pending_ops", handle_l.hot_pending_ops_offset);

    const request_l = tempus.layout.request_layout;
    try gate.expect_record(tempus.RequestControl, "request.Control", request_l.control_size, request_l.control_align);
    try std.testing.expectEqual(@as(usize, 4), request_l.control_size);
    try std.testing.expectEqual(@as(usize, 32), request_l.control_bits);
    try std.testing.expectEqual(@as(usize, 32), @as(usize, @bitSizeOf(tempus.RequestControl)));
    try gate.expect_record(tempus.RequestHotRecord, "request.HotRecord", request_l.hot_size, request_l.hot_align);
    try std.testing.expectEqual(@as(usize, 16), request_l.hot_size);
    try std.testing.expectEqual(@max(@alignOf(u32), u64_align), request_l.hot_align);
    try gate.expect_field(tempus.RequestHotRecord, "request.HotRecord", "control", request_l.hot_control_offset);
    try gate.expect_field(tempus.RequestHotRecord, "request.HotRecord", "generation", request_l.hot_generation_offset);
    try gate.expect_field(tempus.RequestHotRecord, "request.HotRecord", "sequence", request_l.hot_sequence_offset);

    const timer_l = tempus.layout.timer_layout;
    try gate.expect_record(tempus.TimerHotEntry, "timer.HotEntry", timer_l.hot_entry_size, timer_l.hot_entry_align);
    try std.testing.expectEqual(@as(usize, 24), timer_l.hot_entry_size);
    try std.testing.expectEqual(@max(@alignOf(u64), @alignOf(u32)), timer_l.hot_entry_align);
    try gate.expect_field(tempus.TimerHotEntry, "timer.HotEntry", "deadline_ns", timer_l.deadline_offset);
    try gate.expect_field(tempus.TimerHotEntry, "timer.HotEntry", "sequence", timer_l.sequence_offset);
    try gate.expect_field(tempus.TimerHotEntry, "timer.HotEntry", "slot_index", timer_l.slot_index_offset);
    try gate.expect_field(tempus.TimerHotEntry, "timer.HotEntry", "generation", timer_l.generation_offset);

    const contract_l = tempus.layout.contract_layout;
    const flags_name = "contract.ReadyFlags";
    const ready_name = "contract.ReadyEvent";
    try gate.expect_record(tempus.Interest, "contract.Interest", contract_l.interest_size, contract_l.interest_align);
    try gate.expect_record(tempus.ReadyFlags, flags_name, contract_l.ready_flags_size, contract_l.ready_flags_align);
    try gate.expect_record(tempus.ReadyEvent, ready_name, contract_l.ready_event_size, contract_l.ready_event_align);
    try std.testing.expectEqual(@as(usize, 1), contract_l.interest_size);
    try std.testing.expectEqual(@as(usize, 1), contract_l.ready_flags_size);
    try std.testing.expectEqual(@as(usize, 16), contract_l.ready_event_size);
    try std.testing.expectEqual(@as(usize, 8), contract_l.ready_event_align);
    try gate.expect_field(tempus.ReadyEvent, ready_name, "token", contract_l.ready_event_token_offset);
    try gate.expect_field(tempus.ReadyEvent, ready_name, "interest", contract_l.ready_event_interest_offset);
    try gate.expect_field(tempus.ReadyEvent, ready_name, "flags", contract_l.ready_event_flags_offset);
    try gate.expect_field(tempus.ReadyEvent, ready_name, "reserved", contract_l.ready_event_reserved_offset);
    try gate.expect_field(tempus.ReadyEvent, ready_name, "result_code", contract_l.ready_event_result_code_offset);

    const completion_l = tempus.layout.completion_layout;
    const queue_name = "completion.CompletionQueue";
    try std.testing.expectEqual(cache_line, completion_l.queue_align);
    try std.testing.expectEqual(cache_line * 3, completion_l.queue_size);
    try gate.expect_record(tempus.CompletionQueue, queue_name, completion_l.queue_size, completion_l.queue_align);
    try std.testing.expectEqual(@as(usize, 0), completion_l.lock_offset);
    try std.testing.expectEqual(cache_line, completion_l.head_offset);
    try std.testing.expectEqual(cache_line * 2, completion_l.drained_total_offset);
    try gate.expect_field(tempus.CompletionQueue, queue_name, "lock", completion_l.lock_offset);
    try gate.expect_field(tempus.CompletionQueue, queue_name, "head", completion_l.head_offset);
    try gate.expect_field(tempus.CompletionQueue, queue_name, "drained_total", completion_l.drained_total_offset);

    const executor_l = tempus.layout.executor_layout;
    try gate.expect_record(tempus.executor.Slot, "executor.Slot", executor_l.slot_size, executor_l.slot_align);
    try std.testing.expectEqual(pointer_size + 2 * @sizeOf(u32), executor_l.slot_size);
    try std.testing.expectEqual(pointer_align, executor_l.slot_align);
    try std.testing.expectEqual(pointer_size + @sizeOf(u32), executor_l.state_offset);
    const pointer_first = pointer_align > @alignOf(u32);
    try std.testing.expectEqual(if (pointer_first) @as(usize, 0) else pointer_size, executor_l.work_offset);
    try std.testing.expectEqual(if (pointer_first) pointer_size else @as(usize, 0), executor_l.generation_offset);
    try gate.expect_field(tempus.executor.Slot, "executor.Slot", "state", executor_l.state_offset);
    try gate.expect_field(tempus.executor.Slot, "executor.Slot", "generation", executor_l.generation_offset);
    try gate.expect_field(tempus.executor.Slot, "executor.Slot", "work", executor_l.work_offset);

    const PollSlot = tempus.observers.PollRegistry(u32).Slot;
    const observers_l = tempus.layout.observers_layout;
    const poll_name = "observers.PollRegistry(u32).Slot";
    const observers_align = @max(pointer_align, u64_align);
    try std.testing.expectEqual(observers_align, observers_l.poll_slot_align);
    try std.testing.expectEqual(if (observers_align >= 8) @as(usize, 64) else 60, observers_l.poll_slot_size);
    try gate.expect_record(PollSlot, poll_name, observers_l.poll_slot_size, observers_l.poll_slot_align);
    try std.testing.expect(observers_l.token_offset % u64_align == 0);
    try std.testing.expect(observers_l.cancel_token_offset % u64_align == 0);
    try std.testing.expect(observers_l.last_iteration_offset % u64_align == 0);
    try std.testing.expect(observers_l.token_offset != observers_l.generation_offset);
    try gate.expect_field(PollSlot, poll_name, "handle", observers_l.handle_offset);
    try gate.expect_field(PollSlot, poll_name, "fd", observers_l.fd_offset);
    try gate.expect_field(PollSlot, poll_name, "generation", observers_l.generation_offset);
    try gate.expect_field(PollSlot, poll_name, "token", observers_l.token_offset);
    try gate.expect_field(PollSlot, poll_name, "registration", observers_l.registration_offset);
    try gate.expect_field(PollSlot, poll_name, "interest", observers_l.interest_offset);
    try gate.expect_field(PollSlot, poll_name, "state", observers_l.state_offset);
    try gate.expect_field(PollSlot, poll_name, "cancel_token", observers_l.cancel_token_offset);
    try gate.expect_field(PollSlot, poll_name, "pending_cancel", observers_l.pending_cancel_offset);
    try gate.expect_field(PollSlot, poll_name, "cancel_retry", observers_l.cancel_retry_offset);
    try gate.expect_field(PollSlot, poll_name, "close_op_held", observers_l.close_op_held_offset);
    try gate.expect_field(PollSlot, poll_name, "last_iteration", observers_l.last_iteration_offset);
    try gate.expect_field(PollSlot, poll_name, "rearm_attempts", observers_l.rearm_attempts_offset);

    const async_l = tempus.layout.async_layout;
    try gate.expect_record(tempus.Async, "async.Async", async_l.size, async_l.align_value);
    try std.testing.expectEqual(pointer_align, async_l.align_value);
    try std.testing.expectEqual(if (pointer_align >= 8) @as(usize, 112) else 64, async_l.size);
    try std.testing.expectEqual(@as(usize, 0), async_l.handle_offset);
    try gate.expect_field(tempus.Async, "async.Async", "handle", async_l.handle_offset);
    try gate.expect_field(tempus.Async, "async.Async", "callback", async_l.callback_offset);
    try gate.expect_field(tempus.Async, "async.Async", "userdata", async_l.userdata_offset);
    try gate.expect_field(tempus.Async, "async.Async", "pending", async_l.pending_offset);
    try gate.expect_field(tempus.Async, "async.Async", "state_word", async_l.state_word_offset);
    try gate.expect_field(tempus.Async, "async.Async", "wake_context", async_l.wake_context_offset);
    try gate.expect_field(tempus.Async, "async.Async", "wake_fn", async_l.wake_fn_offset);
    try gate.expect_field(tempus.Async, "async.Async", "close_op_held", async_l.close_op_held_offset);

    const wake = tempus.platform.wake_gate;
    const wake_gate_l = tempus.layout.wake_gate_layout;
    try gate.expect_record(wake.WakeGate, "wake_gate.WakeGate", wake_gate_l.size, wake_gate_l.align_value);
    try gate.expect_field(wake.WakeGate, "wake_gate.WakeGate", "state", wake_gate_l.state_offset);
    const wake_metrics_l = tempus.layout.wake_metrics_layout;
    try gate.expect_record(wake.WakeMetrics, "wake_gate.WakeMetrics", wake_metrics_l.size, wake_metrics_l.align_value);
    try gate.expect_field(wake.WakeMetrics, "wake_gate.WakeMetrics", "wake_calls", wake_metrics_l.wake_calls_offset);
    const wake_hint_l = tempus.layout.wake_hint_layout;
    try gate.expect_record(wake.WakeHint, "wake_gate.WakeHint", wake_hint_l.size, wake_hint_l.align_value);
    try gate.expect_field(wake.WakeHint, "wake_gate.WakeHint", "pending", wake_hint_l.pending_offset);
}

test "Perf: timers, async, standalone requests, and fake streams allocate zero after init" {
    var counting = support.CountingAllocator.init(gpa);
    try fixtures.run_zero_alloc_core(&counting);
    try fixtures.run_zero_alloc_fake_stream(&counting);
}

test "Perf: live loopback TCP allocates zero after init and frees all on deinit" {
    if (comptime fixtures.NativeLoop == void) return error.SkipZigTest;
    var counting = support.CountingAllocator.init(gpa);
    try fixtures.run_zero_alloc_tcp(&counting);
}

test "Perf: live loopback UDP allocates zero after init and frees all on deinit" {
    if (comptime fixtures.NativeLoop == void) return error.SkipZigTest;
    var counting = support.CountingAllocator.init(gpa);
    try fixtures.run_zero_alloc_udp(&counting);
}

const Flood = struct {
    timer_fired: usize = 0,
    completion_calls: usize = 0,
    close_calls: usize = 0,

    fn on_timer(t: *tempus.Timer) void {
        const self: *Flood = @ptrCast(@alignCast(t.userdata.?));
        self.timer_fired += 1;
    }

    fn on_check(_: *tempus.Check) void {}

    fn on_completion(req: *tempus.Request) void {
        const self: *Flood = @ptrCast(@alignCast(req.userdata.?));
        self.completion_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *Flood = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

test "Perf: batch budgets bound timers, completions, events, and closes" {
    const Loop = tempus.LoopType(support.FakeOpsBackend, *support.Clock);
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place_with_backend(gpa, &clock, .{ .consume_on_poll = true }, .{
        .handle_capacity_max = 32,
        .timer_capacity_max = 32,
        .completion_capacity_max = 32,
        .timer_batch_max = 4,
        .completion_batch_max = 4,
        .poll_event_batch_max = 16,
        .close_batch_max = 4,
        .idle_batch_max = 4,
        .prepare_batch_max = 4,
        .check_batch_max = 4,
        .async_batch_max = 4,
    });
    defer loop.deinit(gpa);
    var flood: Flood = .{};

    var timers: [10]tempus.Timer = undefined;
    for (&timers) |*timer| {
        timer.init_in_place(Flood.on_timer, Flood.on_close, &flood);
        try loop.register_handle(&timer.handle, false);
        try loop.timer_arm(timer, 10, 0);
    }
    clock.advance(10);
    var timer_ticks: usize = 0;
    while (flood.timer_fired < timers.len and timer_ticks < 16) : (timer_ticks += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, timers.len), flood.timer_fired);

    var event_index: u64 = 0;
    while (event_index < 16) : (event_index += 1) {
        try loop.backend.push(.{ .token = event_index + 1, .result_code = 0 });
    }
    try loop.run_now(io);

    var requests: [12]tempus.Request = undefined;
    for (&requests) |*req| {
        req.init_in_place(Flood.on_completion, &flood);
        try loop.submit_request(req);
        try loop.activate_request(req);
        try loop.post_completion(io, req, .{ .progress = .{ .amount = 1 } });
    }
    var completion_ticks: usize = 0;
    while (flood.completion_calls < requests.len and completion_ticks < 16) : (completion_ticks += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, requests.len), flood.completion_calls);

    var checks: [10]tempus.Check = undefined;
    for (&checks) |*check| check.init_in_place(Flood.on_check, Flood.on_close, &flood);
    for (&checks) |*check| try loop.register_handle(&check.handle, false);
    for (&checks) |*check| try loop.close_handle(&check.handle);
    for (&timers) |*timer| try loop.close_handle(&timer.handle);
    var close_ticks: usize = 0;
    while (flood.close_calls < checks.len + timers.len and close_ticks < 16) : (close_ticks += 1) {
        try loop.run_now(io);
    }
    try std.testing.expectEqual(@as(usize, checks.len + timers.len), flood.close_calls);

    const m = loop.metrics();
    try std.testing.expectEqual(@as(u64, 12), m.loop.iterations);
    try std.testing.expectEqual(@as(u64, 12), m.loop.polls);
    try std.testing.expectEqual(@as(u64, 16), m.loop.ready_events);
    try std.testing.expectEqual(@as(u64, timers.len), m.loop.timers_fired);
    try std.testing.expectEqual(@as(u32, 4), m.loop.max_timer_batch);
    try std.testing.expectEqual(@as(u32, 4), m.loop.max_completion_batch);
    try std.testing.expectEqual(@as(u32, 4), m.loop.max_close_batch);
    try std.testing.expectEqual(@as(u32, 16), m.loop.max_ready_batch);
    try std.testing.expect(m.loop.retained_events_peak <= 16);
    try std.testing.expect(m.loop.retained_completions_peak <= 32);
    try std.testing.expectEqual(@as(u64, requests.len), m.loop.completions_delivered);
    try std.testing.expectEqual(@as(u64, checks.len + timers.len), m.loop.close_callbacks);
    try std.testing.expectEqual(@as(u64, 3), m.loop.timer_batches);
    try std.testing.expectEqual(@as(u64, 3), m.loop.completion_batches);
    try std.testing.expectEqual(@as(u64, 5), m.loop.close_batches);
}

test "Perf: queue capacity bounds reject with QueueFull and zero allocations" {
    var counting = support.CountingAllocator.init(gpa);
    var clock: support.Clock = .{};
    var loop: fixtures.FakeLoop = undefined;
    try loop.init_in_place(counting.allocator(), &clock, .{
        .handle_capacity_max = 4,
        .timer_capacity_max = 4,
        .completion_capacity_max = 3,
        .completion_batch_max = 3,
        .poll_event_batch_max = 16,
        .op_capacity_max = 4,
        .stream_op_capacity_max = 4,
    });
    const after_init = counting.snapshot();
    errdefer loop.deinit(counting.allocator());
    var flood: Flood = .{};

    var checks: [5]tempus.Check = undefined;
    for (&checks) |*check| check.init_in_place(Flood.on_check, Flood.on_close, &flood);
    for (checks[0..4]) |*check| try loop.register_handle(&check.handle, false);
    try std.testing.expectError(error.QueueFull, loop.register_handle(&checks[4].handle, false));
    for (checks[0..4]) |*check| try loop.close_handle(&check.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), flood.close_calls);

    var completed: [4]tempus.Request = undefined;
    for (&completed) |*req| support.init_completing_request(req, Flood.on_completion, &flood);
    for (completed[0..3]) |*req| try loop.completions.push(io, req);
    try std.testing.expectError(error.QueueFull, loop.completions.push(io, &completed[3]));
    try std.testing.expect(!completed[3].load_control_atomic().flags.in_completion_queue);
    var batch = loop.completions.splice_batch(io, 3);
    try std.testing.expectEqual(@as(u32, 3), batch.count());
    while (batch.pop()) |req| {
        try std.testing.expect(req.load_control_atomic().state == .completing);
    }

    var transport_state: support.FakeStreamTransportState = .{};
    var stream_probe: fixtures.StreamProbe = .{};
    var stream: fixtures.FakeStream = undefined;
    try stream.init_in_place(
        &loop,
        io,
        .{ .state = &transport_state },
        .{ .write_queue_max = 2 },
        fixtures.StreamProbe.on_close,
        &stream_probe,
    );
    try stream.start(false);
    var w1: fixtures.FakeStream.WriteRequest = undefined;
    var w2: fixtures.FakeStream.WriteRequest = undefined;
    var w3: fixtures.FakeStream.WriteRequest = undefined;
    w1.init_in_place(fixtures.StreamProbe.on_write, &stream_probe);
    w2.init_in_place(fixtures.StreamProbe.on_write, &stream_probe);
    w3.init_in_place(fixtures.StreamProbe.on_write, &stream_probe);
    var b1: [1]u8 = .{'a'};
    var b2: [1]u8 = .{'b'};
    var b3: [1]u8 = .{'c'};
    try stream.write(&w1, &b1);
    try stream.write(&w2, &b2);
    try std.testing.expectError(error.QueueFull, stream.write(&w3, &b3));
    try stream.close();
    try loop.run_now(io);
    try stream.complete_write(&w1, .{ .progress = .{ .amount = 1 } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), stream_probe.close_calls);
    try std.testing.expectEqual(@as(usize, 2), stream_probe.write_calls);
    try std.testing.expect(!loop.alive());
    try std.testing.expect(counting.is_zero_since(after_init));
    loop.deinit(counting.allocator());
    try std.testing.expectEqual(@as(usize, 0), counting.snapshot().live_bytes);
}

test "Perf: timer heap bounds sift steps and preserves deadline ordering" {
    const timer_count = 260;
    const rearm_count = 64;
    const disarm_count = 32;
    var heap: tempus.TimerHeap = .{};
    try heap.init_in_place(gpa, timer_count);
    defer heap.deinit(gpa);
    var timers: [timer_count]tempus.Timer = undefined;
    var records: [timer_count]fixtures.TimerHeapRecord = undefined;
    var seed: u64 = 0x9e37_79b9_7f4a_7c15;
    for (&timers, &records) |*timer, *record| {
        timer.init_in_place(fixtures.noop_timer, fixtures.noop_close, null);
        const deadline = fixtures.next_deadline(&seed);
        try heap.arm(timer, deadline, 0);
        record.* = .{
            .timer = timer,
            .deadline_ns = deadline,
            .sequence = timer.sequence,
        };
    }
    const after_arm = heap.counters;

    var index: usize = 0;
    while (index < rearm_count) : (index += 1) {
        const deadline = fixtures.next_deadline(&seed);
        heap.rearm(&timers[index], deadline, 0);
        records[index].deadline_ns = deadline;
        records[index].sequence = timers[index].sequence;
    }
    index = 0;
    while (index < disarm_count) : (index += 1) {
        try std.testing.expect(heap.disarm(&timers[rearm_count + index]));
        records[rearm_count + index].armed = false;
    }
    const before_pop = heap.counters;

    var expected: [timer_count]fixtures.TimerHeapRecord = undefined;
    var expected_len: usize = 0;
    for (records) |record| {
        if (!record.armed) continue;
        expected[expected_len] = record;
        expected_len += 1;
    }
    fixtures.sort_timer_records(expected[0..expected_len]);
    try std.testing.expectEqual(@as(usize, timer_count - disarm_count), expected_len);

    var popped: usize = 0;
    while (popped < expected_len) : (popped += 1) {
        const timer = heap.pop_due(std.math.maxInt(u64)) orelse return error.MissingTimer;
        try std.testing.expect(timer == expected[popped].timer);
        try std.testing.expectEqual(expected[popped].deadline_ns, timer.deadline_ns);
        try std.testing.expectEqual(expected[popped].sequence, timer.sequence);
    }
    try std.testing.expect(heap.pop_due(std.math.maxInt(u64)) == null);
    try std.testing.expect(heap.is_empty());

    const after_pop = heap.counters;
    try std.testing.expect(after_pop.max_sift_up <= 8);
    try std.testing.expect(after_pop.max_sift_down <= 8);
    try std.testing.expect(after_pop.max_sift_up >= 1);
    try std.testing.expect(after_pop.max_sift_down >= 1);
    const total = after_pop.delta(.{});
    try std.testing.expectEqual(@as(u64, timer_count), total.arms);
    try std.testing.expectEqual(@as(u64, rearm_count), total.rearms);
    try std.testing.expectEqual(@as(u64, disarm_count), total.disarms);
    try std.testing.expectEqual(@as(u64, timer_count - disarm_count), total.pops);
    try std.testing.expect(total.sift_up_steps > 0);
    try std.testing.expect(total.sift_down_steps > 0);
    const after_arm_delta = after_pop.delta(after_arm);
    try std.testing.expectEqual(@as(u64, 0), after_arm_delta.arms);
    try std.testing.expectEqual(@as(u64, rearm_count), after_arm_delta.rearms);
    try std.testing.expectEqual(@as(u64, disarm_count), after_arm_delta.disarms);
    try std.testing.expectEqual(@as(u64, timer_count - disarm_count), after_arm_delta.pops);
    const pop_delta = after_pop.delta(before_pop);
    try std.testing.expectEqual(@as(u64, 0), pop_delta.arms);
    try std.testing.expectEqual(@as(u64, 0), pop_delta.rearms);
    try std.testing.expectEqual(@as(u64, 0), pop_delta.disarms);
    try std.testing.expectEqual(@as(u64, timer_count - disarm_count), pop_delta.pops);
    try std.testing.expect(pop_delta.sift_down_steps > 0);
    try std.testing.expect(pop_delta.sift_up_steps <= total.sift_up_steps);
    try std.testing.expect(pop_delta.sift_down_steps <= total.sift_down_steps);
    try std.testing.expect(pop_delta.max_sift_up <= after_pop.max_sift_up);
    try std.testing.expect(pop_delta.max_sift_down <= after_pop.max_sift_down);
}

test "Perf: backend metrics match poll, wake, cancel, and syscall counts" {
    const Loop = tempus.LoopType(support.FakeOpsBackend, *support.Clock);
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);
    const initial = loop.metrics();
    try std.testing.expectEqual(@as(u64, 0), initial.loop.iterations);
    try std.testing.expectEqual(@as(u64, 0), initial.backend.poll_calls);

    try loop.run_now(io);
    try loop.run_now(io);
    loop.wake();
    loop.wake();
    try loop.backend.watch_fd(1, tempus.Interest{ .readable = true }, 7);
    var buf: [1]u8 = @splat(0);
    try loop.backend.submit_read(2, &buf, 0, 8);
    try loop.backend.cancel_token(8);
    try loop.backend.finish_token(8);

    const snapshot = loop.metrics();
    const backend_metrics = snapshot.backend;
    const direct = loop.backend.metrics();
    try std.testing.expectEqual(@as(u64, 2), backend_metrics.poll_calls);
    try std.testing.expectEqual(direct.poll_calls, backend_metrics.poll_calls);
    try std.testing.expectEqual(@as(u64, 2), backend_metrics.poll_syscalls);
    try std.testing.expectEqual(@as(u64, 2), backend_metrics.wake_calls);
    try std.testing.expectEqual(@as(u64, 2), backend_metrics.wake_syscalls);
    try std.testing.expectEqual(@as(u64, 1), backend_metrics.register_calls);
    try std.testing.expectEqual(@as(u64, 0), backend_metrics.update_calls);
    try std.testing.expectEqual(@as(u64, 0), backend_metrics.unregister_calls);
    try std.testing.expectEqual(@as(u64, 1), backend_metrics.submit_syscalls);
    try std.testing.expectEqual(@as(u64, 1), backend_metrics.cancel_calls);
    try std.testing.expectEqual(@as(u64, 1), backend_metrics.finish_calls);
    try std.testing.expectEqual(@as(u64, 8), backend_metrics.syscalls);
    try std.testing.expectEqual(@as(u64, 2), snapshot.loop.polls);
    try std.testing.expectEqual(@as(u64, 2), snapshot.loop.iterations);
    const delta = snapshot.delta(initial);
    try std.testing.expectEqual(@as(u64, 2), delta.loop.iterations);
    try std.testing.expectEqual(@as(u64, 2), delta.loop.polls);
    try std.testing.expectEqual(@as(u64, 2), delta.backend.poll_calls);

    if (comptime tempus.platform.is_linux) {
        var linux_loop: tempus.LinuxLoop = undefined;
        try fixtures.init_native_loop(&linux_loop, gpa, .{});
        defer linux_loop.deinit(gpa);
        try linux_loop.run_now(io);
        try linux_loop.run_now(io);
        try linux_loop.run_now(io);
        linux_loop.wake();
        const lm = linux_loop.metrics();
        try std.testing.expectEqual(@as(u64, 3), lm.loop.iterations);
        try std.testing.expectEqual(@as(u64, 3), lm.loop.polls);
        try std.testing.expectEqual(@as(u64, 3), lm.backend.poll_calls);
        try std.testing.expectEqual(@as(u64, 1), lm.backend.wake_calls);
        try std.testing.expectEqual(@as(u64, 0), lm.backend.wake_syscalls);
        try gate.expect_linux_syscall_accounting(lm, linux_loop.backend.active_kind());
        try linux_loop.run_now(io);
        const drained = linux_loop.metrics();
        try std.testing.expectEqual(@as(u64, 4), drained.loop.iterations);
        try std.testing.expectEqual(@as(u64, 4), drained.backend.poll_calls);
        try std.testing.expectEqual(@as(u64, 1), drained.backend.wake_calls);
        try std.testing.expectEqual(@as(u64, 0), drained.backend.wake_syscalls);
        try gate.expect_linux_syscall_accounting(drained, linux_loop.backend.active_kind());
    }
}

test "Perf: linux sleeping cross-thread wake issues bounded wake syscalls" {
    if (comptime tempus.platform.is_linux) try linux_sleeping_wake_accounting_case();
}

fn linux_sleeping_wake_accounting_case() !void {
    var linux_loop: tempus.LinuxLoop = undefined;
    try fixtures.init_native_loop(&linux_loop, gpa, .{});
    defer linux_loop.deinit(gpa);
    var gate_ptr: *wake_gate_mod.WakeGate = undefined;
    if (linux_loop.backend.as_epoll()) |epoll_backend| {
        gate_ptr = &epoll_backend.wake_gate;
    } else if (linux_loop.backend.as_io_uring()) |ring_backend| {
        gate_ptr = &ring_backend.wake_gate;
    } else {
        return error.ExpectedLinuxBackend;
    }
    var worker: SleepingWakeWorker = .{ .backend = &linux_loop.backend, .gate = gate_ptr };
    const thread = try std.Thread.spawn(.{}, SleepingWakeWorker.run, .{&worker});
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    _ = linux_loop.backend.poll(5 * std.time.ns_per_s) catch |err| {
        thread.join();
        return err;
    };
    const elapsed_ns: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds - start_ns);
    thread.join();
    try std.testing.expect(!worker.timed_out.load(.acquire));
    try std.testing.expect(worker.gate_seen.load(.acquire));
    try std.testing.expect(elapsed_ns < std.time.ns_per_s);
    const snapshot = linux_loop.metrics();
    try std.testing.expectEqual(@as(u64, 1), snapshot.backend.wake_calls);
    try std.testing.expect(snapshot.backend.wake_syscalls >= 1);
    try gate.expect_wake_syscalls_bounded(snapshot, 2);
    try gate.expect_linux_syscall_accounting(snapshot, linux_loop.backend.active_kind());
    try std.testing.expect(!gate_ptr.is_sleeping_for_test());
}
