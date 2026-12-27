const std = @import("std");
const tempus = @import("tempus");

const Error = tempus.Error;
const Failure = tempus.Failure;
const OsDomain = tempus.OsDomain;
const Progress = tempus.Progress;
const RawOsCode = tempus.RawOsCode;
const Result = tempus.Result;
const map_os = tempus.map_os;

fn test_map(raw: RawOsCode) Error {
    return switch (raw.domain) {
        .posix => switch (raw.value) {
            1 => error.AccessDenied,
            11 => error.WouldBlock,
            104 => error.ConnectionReset,
            else => error.Os,
        },
        .windows => switch (raw.value) {
            5 => error.AccessDenied,
            else => error.Os,
        },
        .none => error.InvalidArgument,
    };
}

fn has_error_name(name: []const u8) bool {
    const names = @typeInfo(Error).error_set.error_names.?;
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

test "Error: taxonomy keeps cancellation, EOF, timeout, and transport failures distinct" {
    const required = [_][]const u8{
        "Canceled",
        "EndOfStream",
        "Timeout",
        "Busy",
        "QueueFull",
        "BufferTooSmall",
        "NotSupported",
        "InvalidArgument",
        "Closing",
        "ConcurrencyUnavailable",
        "WouldBlock",
        "ConnectionRefused",
        "ConnectionReset",
        "BrokenPipe",
        "Os",
    };
    for (required) |name| {
        try std.testing.expect(has_error_name(name));
    }
    try std.testing.expect(@as(anyerror, error.Canceled) != @as(anyerror, error.EndOfStream));
    try std.testing.expect(@as(anyerror, error.Timeout) != @as(anyerror, error.EndOfStream));
    try std.testing.expect(@as(anyerror, error.Busy) != @as(anyerror, error.Canceled));
}

test "Error: RawOsCode preserves domain and exact code" {
    const posix: RawOsCode = .{ .domain = .posix, .value = 13 };
    try std.testing.expectEqual(OsDomain.posix, posix.domain);
    try std.testing.expectEqual(@as(u32, 13), posix.value);
    try std.testing.expectEqualDeep(RawOsCode{ .domain = .posix, .value = 13 }, posix);
    try std.testing.expect(posix.domain != OsDomain.windows);
    try std.testing.expect(posix.value != 14);
}

test "Error: Result distinguishes progress from failure and retains OS code" {
    const ok: Result = .{ .progress = .{ .amount = 4096 } };
    const progress = switch (ok) {
        .progress => |value| value,
        .failure => return error.ExpectedProgress,
    };
    try std.testing.expectEqual(@as(u64, 4096), progress.amount);
    try std.testing.expectEqual(Progress{ .amount = 4096 }, progress);

    const raw: RawOsCode = .{ .domain = .windows, .value = 87 };
    const failed: Result = .{ .failure = .{ .kind = error.Os, .os = raw } };
    const failure = switch (failed) {
        .failure => |value| value,
        .progress => return error.ExpectedFailure,
    };
    try std.testing.expect(failure.kind == error.Os);
    try std.testing.expectEqualDeep(raw, failure.os);
}

test "Error: mapping hook is nonallocating and preserves raw OS code" {
    const raw: RawOsCode = .{ .domain = .posix, .value = 11 };
    const mapped: Failure = map_os(raw, test_map);
    try std.testing.expect(mapped.kind == error.WouldBlock);
    try std.testing.expectEqualDeep(raw, mapped.os);

    const unmapped_raw: RawOsCode = .{ .domain = .posix, .value = 999 };
    const unmapped = map_os(unmapped_raw, test_map);
    try std.testing.expect(unmapped.kind == error.Os);
    try std.testing.expectEqual(@as(u32, 999), unmapped.os.value);

    const invalid = map_os(.{}, test_map);
    try std.testing.expect(invalid.kind == error.InvalidArgument);
    try std.testing.expectEqual(OsDomain.none, invalid.os.domain);
}
