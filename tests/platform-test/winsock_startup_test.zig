//! Deterministic Winsock startup state tests.
//!
//! The state machine is exercised with injected pure startup callbacks, so
//! contention, failure, retry, and raw-code preservation are tested without
//! calling WSAStartup, mutating process-wide OS state, or sharing test state.

const std = @import("std");
const tempus = @import("tempus");

const startup = tempus.platform.winsock_startup;

const fake_code: u32 = 10091;

fn sentinel_failure() tempus.Failure {
    return .{
        .kind = error.Os,
        .os = .{ .domain = tempus.OsDomain.none, .value = 7 },
    };
}

// If invoked, the unexpected callback changes the failure output and error so
// the caller's expectation of no start attempt fails as evidence.
fn unexpected_start(failure: *?tempus.Failure) tempus.Error!void {
    failure.* = sentinel_failure();
    return error.Os;
}

fn fail_start_with_fake_code(failure: *?tempus.Failure) tempus.Error!void {
    const value: tempus.Failure = .{
        .kind = error.Os,
        .os = .{ .domain = tempus.OsDomain.windows, .value = fake_code },
    };
    failure.* = value;
    return value.kind;
}

fn succeed_start(_: *?tempus.Failure) tempus.Error!void {}

test "Winsock startup: contention exhausts the single bound without starting" {
    var state = std.atomic.Value(u32).init(startup.starting);
    var failure: ?tempus.Failure = sentinel_failure();

    try std.testing.expectError(
        error.Busy,
        startup.ensure_with_budget(&state, &failure, unexpected_start, 8),
    );
    try std.testing.expect(failure == null);
    try std.testing.expectEqual(startup.starting, state.load(.acquire));
}

test "Winsock startup: signed raw code magnitude never overflows" {
    try std.testing.expectEqual(@as(u32, 0), startup.magnitude(0));
    try std.testing.expectEqual(@as(u32, 10091), startup.magnitude(-10091));
    try std.testing.expectEqual(@as(u32, 2147483648), startup.magnitude(std.math.minInt(i32)));
}

test "Winsock startup: failure preserves raw code and retry succeeds once" {
    var state = std.atomic.Value(u32).init(startup.uninitialized);
    var failure: ?tempus.Failure = sentinel_failure();

    try std.testing.expectError(
        error.Os,
        startup.ensure_with_budget(&state, &failure, fail_start_with_fake_code, 8),
    );
    try std.testing.expectEqual(startup.uninitialized, state.load(.acquire));
    const captured = failure orelse return error.ExpectedFailure;
    try std.testing.expectEqual(error.Os, captured.kind);
    try std.testing.expectEqual(tempus.OsDomain.windows, captured.os.domain);
    try std.testing.expectEqual(fake_code, captured.os.value);

    failure = sentinel_failure();
    try startup.ensure_with_budget(&state, &failure, succeed_start, 8);
    try std.testing.expectEqual(startup.ready, state.load(.acquire));
    try std.testing.expect(failure == null);

    failure = sentinel_failure();
    try startup.ensure_with_budget(&state, &failure, unexpected_start, 8);
    try std.testing.expectEqual(startup.ready, state.load(.acquire));
    try std.testing.expect(failure == null);
}
