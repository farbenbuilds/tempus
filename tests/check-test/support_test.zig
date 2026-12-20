const std = @import("std");
const support = @import("support");

test "Support: injected clock advances deterministically" {
    var clock: support.Clock = .{};
    try std.testing.expectEqual(@as(u64, 0), clock.now());
    clock.advance(25);
    try std.testing.expectEqual(@as(u64, 25), clock.now());
    try clock.set(100);
    try std.testing.expectEqual(@as(u64, 100), clock.now());
    try std.testing.expectError(error.NonMonotonic, clock.set(99));
    try std.testing.expectEqual(@as(u64, 100), clock.now());
    try clock.set(100);
    clock.advance(7);
    try std.testing.expectEqual(@as(u64, 107), clock.now());
}

test "Support: manual gate opens, closes, and honors bounded waits" {
    var gate: support.ManualGate = .{};
    try std.testing.expect(!gate.is_open());
    var closed_budget = support.WaitBudget.init(3);
    try std.testing.expect(!closed_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 0), closed_budget.remaining);

    gate.open();
    try std.testing.expect(gate.is_open());
    var open_budget = support.WaitBudget.init(3);
    try std.testing.expect(open_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 2), open_budget.remaining);

    gate.close();
    try std.testing.expect(!gate.is_open());
    var reopen_budget = support.WaitBudget.init(2);
    try std.testing.expect(!reopen_budget.poll(&gate));
    try std.testing.expectEqual(@as(usize, 0), reopen_budget.remaining);
}

test "Support: fake backend records bounded deterministic events and timeouts" {
    var backend = try support.FakeBackend.init(std.testing.allocator);
    defer backend.deinit();
    try std.testing.expect(!backend.has_last_timeout);
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(null)).len);
    try std.testing.expect(backend.has_last_timeout);
    try std.testing.expect(backend.last_timeout_ns == null);
    try std.testing.expectEqual(@as(usize, 1), backend.polls);

    var index: usize = 0;
    while (index < support.FakeBackend.capacity) : (index += 1) {
        try backend.push(.{
            .token = index,
            .readable = index % 2 == 0,
            .writable = index % 3 == 0,
        });
    }
    try std.testing.expectError(error.QueueFull, backend.push(.{ .token = 999 }));

    const events = try backend.poll(250);
    try std.testing.expectEqual(@as(usize, support.FakeBackend.capacity), events.len);
    for (events, 0..) |event, i| {
        try std.testing.expectEqual(@as(u64, i), event.token);
        try std.testing.expectEqual(i % 2 == 0, event.readable);
        try std.testing.expectEqual(i % 3 == 0, event.writable);
    }
    try std.testing.expectEqual(@as(?u64, 250), backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 2), backend.polls);

    backend.clear();
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    try std.testing.expectEqual(@as(?u64, 0), backend.last_timeout_ns);
    try std.testing.expectEqual(@as(usize, 3), backend.polls);
    try std.testing.expectEqual(@as(usize, 0), backend.wake_count);
    backend.wake();
    backend.wake();
    try std.testing.expectEqual(@as(usize, 2), backend.wake_count);
}

test "Support: phase recorder captures a bounded backing-byte sequence" {
    const TestPhase = enum(u8) { first = 0, second = 1 };
    const Hook = support.phase_recorder_hook(TestPhase);
    var recorder: support.PhaseRecorder = .{};
    Hook.hook(&recorder, .first);
    Hook.hook(&recorder, .second);
    try std.testing.expectEqual(@as(usize, 2), recorder.len);
    try std.testing.expectEqual(@as(u8, 0), recorder.recorded[0]);
    try std.testing.expectEqual(@as(u8, 1), recorder.recorded[1]);
    recorder.clear();
    try std.testing.expectEqual(@as(usize, 0), recorder.len);
}
