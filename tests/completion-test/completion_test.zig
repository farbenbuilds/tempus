const std = @import("std");
const tempus = @import("tempus");

const Batch = tempus.CompletionBatch;
const CompletionQueue = tempus.CompletionQueue;
const Request = tempus.Request;
const RequestState = tempus.RequestState;
const request = tempus.request;

const CallbackProbe = struct {
    calls: usize = 0,

    fn callback(request_ptr: *Request) void {
        const raw = request_ptr.userdata orelse return;
        const probe: *CallbackProbe = @ptrCast(@alignCast(raw));
        probe.calls += 1;
    }
};

fn init_requests(requests: []Request, probe: *CallbackProbe) void {
    var index: usize = 0;
    while (index < requests.len) : (index += 1) {
        requests[index].init_in_place(CallbackProbe.callback, probe);
    }
}

fn fill_queue(queue: *CompletionQueue, io: std.Io, requests: []Request) !void {
    var index: usize = 0;
    while (index < requests.len) : (index += 1) {
        try queue.push(io, &requests[index]);
    }
}

fn expect_next(req: *const Request, expected: ?*Request) !void {
    try std.testing.expectEqual(expected, req.next);
}

fn expect_completion_flag(req: *const Request, expected: bool) !void {
    try std.testing.expectEqual(expected, req.load_control_atomic().flags.in_completion_queue);
}

test "Completion: init_in_place rejects zero capacity and initializes bounds" {
    const io = std.testing.io;
    var queue: CompletionQueue = undefined;
    try std.testing.expectError(error.InvalidArgument, queue.init_in_place(0));

    try queue.init_in_place(3);
    try std.testing.expectEqual(@as(u32, 3), queue.capacity());
    try std.testing.expectEqual(@as(u32, 0), queue.pending_count(io));
    try std.testing.expect(queue.is_empty(io));
    try std.testing.expectEqual(@as(u64, 0), queue.drained_total);
}

test "Completion: push and full splice preserve FIFO order" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var requests: [4]Request = undefined;
    init_requests(requests[0..], &probe);
    var queue: CompletionQueue = undefined;
    try queue.init_in_place(4);

    var index: usize = 0;
    while (index < requests.len) : (index += 1) {
        try expect_next(&requests[index], null);
        try expect_completion_flag(&requests[index], false);
        try queue.push(io, &requests[index]);
        try std.testing.expectEqual(@as(u32, @intCast(index + 1)), queue.pending_count(io));
        try std.testing.expect(!queue.is_empty(io));
        try expect_completion_flag(&requests[index], true);
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    var batch = queue.splice_batch(io, 10);
    try std.testing.expectEqual(@as(u32, 4), batch.count());
    try std.testing.expect(!batch.is_empty());
    try std.testing.expectEqual(@as(?*Request, &requests[0]), batch.head);
    try std.testing.expectEqual(@as(?*Request, &requests[3]), batch.tail);
    try expect_next(&requests[0], &requests[1]);
    try expect_next(&requests[1], &requests[2]);
    try expect_next(&requests[2], &requests[3]);
    try expect_next(&requests[3], null);
    try std.testing.expect(queue.is_empty(io));
    try std.testing.expectEqual(@as(u32, 0), queue.pending_count(io));
    try std.testing.expectEqual(@as(u64, 4), queue.drained_total);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    index = 0;
    while (index < requests.len) : (index += 1) {
        const popped = batch.pop() orelse return error.MissingBatchRequest;
        try std.testing.expectEqual(&requests[index], popped);
        try expect_next(popped, null);
        try expect_completion_flag(popped, false);
        try std.testing.expectEqual(@as(u32, @intCast(requests.len - index - 1)), batch.count());
    }
    try std.testing.expect(batch.pop() == null);
    try std.testing.expect(batch.is_empty());
    try std.testing.expect(batch.head == null and batch.tail == null);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    index = 0;
    while (index < requests.len) : (index += 1) {
        const callback = requests[index].callback orelse return error.MissingCallback;
        callback(&requests[index]);
        try std.testing.expectEqual(@as(usize, index + 1), probe.calls);
    }
}

test "Completion: partial splice respects batch_max and preserves remainder" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var requests: [5]Request = undefined;
    init_requests(requests[0..], &probe);
    var queue: CompletionQueue = undefined;
    try queue.init_in_place(5);
    try fill_queue(&queue, io, requests[0..]);

    var first = queue.splice_batch(io, 2);
    try std.testing.expectEqual(@as(u32, 2), first.count());
    try std.testing.expectEqual(@as(?*Request, &requests[0]), first.head);
    try std.testing.expectEqual(@as(?*Request, &requests[1]), first.tail);
    try expect_next(&requests[0], &requests[1]);
    try expect_next(&requests[1], null);
    try std.testing.expectEqual(@as(u32, 3), queue.pending_count(io));
    try std.testing.expectEqual(@as(u64, 2), queue.drained_total);
    try expect_completion_flag(&requests[2], true);
    try expect_completion_flag(&requests[4], true);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try std.testing.expectEqual(@as(?*Request, &requests[0]), first.pop());
    try std.testing.expectEqual(@as(?*Request, &requests[1]), first.pop());
    try std.testing.expect(first.pop() == null);
    try std.testing.expect(first.is_empty());

    var second = queue.splice_batch(io, 2);
    try std.testing.expectEqual(@as(u32, 2), second.count());
    try std.testing.expectEqual(@as(?*Request, &requests[2]), second.head);
    try std.testing.expectEqual(@as(?*Request, &requests[3]), second.tail);
    try expect_next(&requests[2], &requests[3]);
    try expect_next(&requests[3], null);
    try std.testing.expectEqual(@as(u32, 1), queue.pending_count(io));
    try std.testing.expectEqual(@as(u64, 4), queue.drained_total);
    try expect_completion_flag(&requests[4], true);

    var third = queue.splice_batch(io, 2);
    try std.testing.expectEqual(@as(u32, 1), third.count());
    try std.testing.expectEqual(@as(?*Request, &requests[4]), third.head);
    try std.testing.expectEqual(@as(?*Request, &requests[4]), third.tail);
    try expect_next(&requests[4], null);
    try std.testing.expect(queue.is_empty(io));
    try std.testing.expectEqual(@as(u64, 5), queue.drained_total);

    var empty = queue.splice_batch(io, 2);
    try std.testing.expect(empty.is_empty());
    try std.testing.expectEqual(@as(u64, 5), queue.drained_total);

    try std.testing.expectEqual(@as(?*Request, &requests[2]), second.pop());
    try std.testing.expectEqual(@as(?*Request, &requests[3]), second.pop());
    try std.testing.expect(second.pop() == null);
    try std.testing.expectEqual(@as(?*Request, &requests[4]), third.pop());
    try std.testing.expect(third.pop() == null);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Completion: empty splice returns an empty batch without callbacks" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var requests: [1]Request = undefined;
    init_requests(requests[0..], &probe);
    var queue: CompletionQueue = undefined;
    try queue.init_in_place(2);

    var manual: Batch = .empty;
    try std.testing.expect(manual.is_empty());
    try std.testing.expectEqual(@as(u32, 0), manual.count());
    try std.testing.expect(manual.pop() == null);

    var batch = queue.splice_batch(io, 1);
    try std.testing.expect(batch.is_empty());
    try std.testing.expectEqual(@as(u32, 0), batch.count());
    try std.testing.expect(batch.head == null and batch.tail == null);
    try std.testing.expect(batch.pop() == null);
    try std.testing.expectEqual(@as(u32, 0), queue.pending_count(io));
    try std.testing.expect(queue.is_empty(io));
    try std.testing.expectEqual(@as(u64, 0), queue.drained_total);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try queue.push(io, &requests[0]);
    var drained = queue.splice_batch(io, 1);
    try std.testing.expectEqual(@as(u32, 1), drained.count());
    try std.testing.expectEqual(@as(u64, 1), queue.drained_total);
    try std.testing.expect(queue.is_empty(io));

    var after = queue.splice_batch(io, 1);
    try std.testing.expect(after.is_empty());
    try std.testing.expectEqual(@as(u64, 1), queue.drained_total);
    try std.testing.expectEqual(@as(?*Request, &requests[0]), drained.pop());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Completion: capacity bound rejects QueueFull without touching queue or request" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};

    var single: [2]Request = undefined;
    init_requests(single[0..], &probe);
    var one: CompletionQueue = undefined;
    try one.init_in_place(1);
    try one.push(io, &single[0]);
    try expect_next(&single[1], null);
    try expect_completion_flag(&single[1], false);
    try std.testing.expectError(error.QueueFull, one.push(io, &single[1]));
    try expect_next(&single[1], null);
    try expect_completion_flag(&single[1], false);
    try expect_next(&single[0], null);
    try expect_completion_flag(&single[0], true);
    try std.testing.expectEqual(@as(u32, 1), one.pending_count(io));
    var single_batch = one.splice_batch(io, 1);
    try std.testing.expectEqual(@as(?*Request, &single[0]), single_batch.pop());
    try std.testing.expectEqual(@as(u64, 1), one.drained_total);
    try one.push(io, &single[1]);
    try std.testing.expectEqual(@as(u32, 1), one.pending_count(io));
    var single_next = one.splice_batch(io, 1);
    try std.testing.expectEqual(@as(?*Request, &single[1]), single_next.pop());
    try std.testing.expect(one.is_empty(io));

    var many: [4]Request = undefined;
    init_requests(many[0..], &probe);
    var bounded: CompletionQueue = undefined;
    try bounded.init_in_place(3);
    try fill_queue(&bounded, io, many[0..3]);
    try expect_next(&many[3], null);
    try expect_completion_flag(&many[3], false);
    try std.testing.expectError(error.QueueFull, bounded.push(io, &many[3]));
    try expect_next(&many[3], null);
    try expect_completion_flag(&many[3], false);
    try std.testing.expectEqual(@as(u32, 3), bounded.pending_count(io));
    var full_batch = bounded.splice_batch(io, 10);
    try std.testing.expectEqual(@as(u32, 3), full_batch.count());
    var index: usize = 0;
    while (index < 3) : (index += 1) {
        try std.testing.expectEqual(@as(?*Request, &many[index]), full_batch.pop());
    }
    try std.testing.expect(full_batch.pop() == null);
    try std.testing.expect(bounded.is_empty(io));
    try bounded.push(io, &many[3]);
    var last_batch = bounded.splice_batch(io, 1);
    try std.testing.expectEqual(@as(?*Request, &many[3]), last_batch.pop());
    try std.testing.expect(bounded.is_empty(io));
    try expect_next(&many[3], null);
    try expect_completion_flag(&many[3], false);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Completion: splice releases lock before callback-time pushes" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var requests: [4]Request = undefined;
    init_requests(requests[0..], &probe);
    var queue: CompletionQueue = undefined;
    try queue.init_in_place(4);
    try queue.push(io, &requests[0]);
    try queue.push(io, &requests[1]);

    var batch = queue.splice_batch(io, 2);
    try std.testing.expectEqual(@as(u32, 2), batch.count());

    try std.testing.expectEqual(@as(?*Request, &requests[0]), batch.pop());
    try queue.push(io, &requests[2]);
    try std.testing.expectEqual(@as(u32, 1), queue.pending_count(io));
    try std.testing.expectEqual(@as(u32, 1), batch.count());

    try std.testing.expectEqual(@as(?*Request, &requests[1]), batch.pop());
    try queue.push(io, &requests[3]);
    try std.testing.expectEqual(@as(u32, 2), queue.pending_count(io));

    try std.testing.expect(batch.pop() == null);
    try std.testing.expect(batch.is_empty());
    try expect_completion_flag(&requests[2], true);
    try expect_completion_flag(&requests[3], true);
    try std.testing.expectEqual(@as(u64, 2), queue.drained_total);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    var next_batch = queue.splice_batch(io, 4);
    try std.testing.expectEqual(@as(u32, 2), next_batch.count());
    try std.testing.expectEqual(@as(?*Request, &requests[2]), next_batch.head);
    try std.testing.expectEqual(@as(?*Request, &requests[3]), next_batch.tail);
    try expect_next(&requests[2], &requests[3]);
    try expect_next(&requests[3], null);
    try std.testing.expectEqual(@as(?*Request, &requests[2]), next_batch.pop());
    try std.testing.expectEqual(@as(?*Request, &requests[3]), next_batch.pop());
    try std.testing.expect(next_batch.pop() == null);
    try std.testing.expect(queue.is_empty(io));
    try std.testing.expectEqual(@as(u64, 4), queue.drained_total);
    try expect_completion_flag(&requests[0], false);
    try expect_completion_flag(&requests[1], false);
    try expect_completion_flag(&requests[2], false);
    try expect_completion_flag(&requests[3], false);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Completion: popping a batch clears request state for finish callback" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var req: Request = undefined;
    req.init_in_place(CallbackProbe.callback, &probe);

    const submitted = try request.transition_submit(req.hot, 9);
    const active = try request.transition_activate(submitted.hot);
    const completing = try request.transition_post_completion(active.hot);
    req.hot = completing.hot;
    try std.testing.expect(req.hot.get_flags().result_ready);

    var queue: CompletionQueue = undefined;
    try queue.init_in_place(2);
    try queue.push(io, &req);
    const flagged = req.load_control_atomic();
    try std.testing.expect(flagged.flags.in_completion_queue);
    try std.testing.expectEqual(RequestState.completing, flagged.state);

    var batch = queue.splice_batch(io, 1);
    const popped = batch.pop() orelse return error.MissingBatchRequest;
    try std.testing.expectEqual(&req, popped);
    try expect_next(&req, null);
    const cleared = req.load_control_atomic();
    try std.testing.expect(!cleared.flags.in_completion_queue);
    try std.testing.expect(cleared.flags.result_ready);
    try std.testing.expectEqual(RequestState.completing, cleared.state);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    const callback = try request.transition_enter_callback(req.hot);
    req.hot = callback.hot;
    try std.testing.expectEqual(RequestState.callback, req.hot.get_state());
    const finished = try request.transition_finish_callback(callback.hot);
    req.hot = finished.hot;
    try std.testing.expectEqual(RequestState.idle, req.hot.get_state());
    try std.testing.expectEqual(@as(u32, 2), req.hot.generation);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

test "Completion: pending hint tracks queued state across splice and drain" {
    const io = std.testing.io;
    var probe: CallbackProbe = .{};
    var requests: [2]Request = undefined;
    init_requests(requests[0..], &probe);
    var queue: CompletionQueue = undefined;
    try queue.init_in_place(2);
    try std.testing.expect(!queue.has_pending());

    try queue.push(io, &requests[0]);
    try std.testing.expect(queue.has_pending());
    try queue.push(io, &requests[1]);
    try std.testing.expect(queue.has_pending());
    try std.testing.expectError(error.QueueFull, queue.push(io, &requests[1]));
    try std.testing.expect(queue.has_pending());

    var first = queue.splice_batch(io, 1);
    try std.testing.expect(queue.has_pending());
    _ = first.pop() orelse return error.MissingBatchRequest;
    var second = queue.splice_batch(io, 1);
    try std.testing.expect(!queue.has_pending());
    _ = second.pop() orelse return error.MissingBatchRequest;
    var empty = queue.splice_batch(io, 1);
    try std.testing.expect(empty.is_empty());
    try std.testing.expect(!queue.has_pending());
}

test "Completion: layout proof models pending hint in the queue-state cache line" {
    const cache_line = tempus.layout.cache_line;
    const layout = tempus.layout.completion_layout;
    const queue_name = "completion.CompletionQueue";
    try std.testing.expectEqual(@offsetOf(CompletionQueue, "pending"), layout.pending_offset);
    try std.testing.expectEqual(cache_line, layout.queue_align);
    try std.testing.expectEqual(cache_line * 3, layout.queue_size);
    try std.testing.expect(layout.pending_offset > layout.head_offset);
    try std.testing.expectEqual(
        layout.pending_offset / cache_line,
        layout.drained_total_offset / cache_line,
    );
    var found = false;
    for (tempus.layout.offsets) |entry| {
        if (!std.mem.eql(u8, entry.type_name, queue_name)) continue;
        if (!std.mem.eql(u8, entry.field, "pending")) continue;
        found = true;
        try std.testing.expectEqual(layout.pending_offset, entry.offset);
    }
    try std.testing.expect(found);
}

test "Completion: queue separates lock, head, and drained counter cache lines" {
    const cache_line = std.atomic.cache_line;
    try std.testing.expect(@alignOf(CompletionQueue) >= cache_line);
    const lock_offset = @offsetOf(CompletionQueue, "lock");
    const head_offset = @offsetOf(CompletionQueue, "head");
    const drained_offset = @offsetOf(CompletionQueue, "drained_total");
    try std.testing.expectEqual(@as(usize, 0), lock_offset % cache_line);
    try std.testing.expectEqual(@as(usize, 0), head_offset % cache_line);
    try std.testing.expect(lock_offset != head_offset);
    try std.testing.expectEqual(@as(usize, 0), drained_offset % cache_line);
    try std.testing.expect(drained_offset != head_offset);
    try std.testing.expect(drained_offset != lock_offset);

    var queue: CompletionQueue = undefined;
    try queue.init_in_place(1);
    const base = @intFromPtr(&queue);
    try std.testing.expectEqual(@as(usize, 0), base % cache_line);
    try std.testing.expectEqual(@as(usize, 0), (base + lock_offset) % cache_line);
    try std.testing.expectEqual(@as(usize, 0), (base + head_offset) % cache_line);
    try std.testing.expectEqual(@as(usize, 0), (base + drained_offset) % cache_line);
}
