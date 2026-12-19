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

test "Support: fake backend records bounded deterministic events" {
    var backend: support.FakeBackend = .{};
    try std.testing.expectEqual(@as(usize, 0), backend.poll().len);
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

    const events = backend.poll();
    try std.testing.expectEqual(@as(usize, support.FakeBackend.capacity), events.len);
    for (events, 0..) |event, i| {
        try std.testing.expectEqual(@as(u64, i), event.token);
        try std.testing.expectEqual(i % 2 == 0, event.readable);
        try std.testing.expectEqual(i % 3 == 0, event.writable);
    }
    try std.testing.expectEqual(@as(usize, 2), backend.polls);

    backend.clear();
    try std.testing.expectEqual(@as(usize, 0), backend.poll().len);
    try std.testing.expectEqual(@as(usize, 3), backend.polls);
}
