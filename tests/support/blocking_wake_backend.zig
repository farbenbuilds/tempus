const std = @import("std");
const tempus = @import("tempus");

/// Deterministic backend whose null/slow poll actually blocks on a futex.
/// Tests pin io so wake and poll cooperate across threads.
pub const BlockingWakeBackend = struct {
    pub const Event = tempus.ReadyEvent;

    io: std.Io = undefined,
    wait_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    wake_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    polls: u32 = 0,
    last_timeout_ns: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!BlockingWakeBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *BlockingWakeBackend) void {
        self.* = .{};
    }

    pub fn wake(self: *BlockingWakeBackend) void {
        self.wake_pending.store(true, .release);
        _ = self.wait_word.fetchAdd(1, .acq_rel);
        self.io.futexWake(u32, &self.wait_word.raw, 1);
    }

    pub fn poll(self: *BlockingWakeBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        if (self.wake_pending.swap(false, .acquire)) return &.{};
        if (timeout_ns) |requested| {
            if (requested == 0) return &.{};
            return self.wait_for_wake(requested);
        }
        // Poll with a null timeout blocks until wake, matching the backend contract.
        while (true) {
            if (self.wake_pending.swap(false, .acquire)) return &.{};
            const observed = self.wait_word.load(.acquire);
            self.io.futexWaitUncancelable(u32, &self.wait_word.raw, observed);
            if (self.wait_word.load(.acquire) != observed) {
                _ = self.wake_pending.swap(false, .acquire);
                return &.{};
            }
        }
    }

    fn wait_for_wake(self: *BlockingWakeBackend, timeout_ns: u64) tempus.Error![]const Event {
        const deadline_ns = std.Io.Clock.awake.now(self.io).nanoseconds +
            @as(i96, @intCast(timeout_ns));
        // Bounded by the monotonic deadline check below.
        while (true) {
            if (self.wake_pending.swap(false, .acquire)) return &.{};
            const observed = self.wait_word.load(.acquire);
            const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            if (now_ns >= deadline_ns) return &.{};
            const remaining_ns: u64 = @intCast(deadline_ns - now_ns);
            const slice_ns: u64 = @min(remaining_ns, 100 * std.time.ns_per_ms);
            self.io.futexWaitTimeout(u32, &self.wait_word.raw, observed, .{
                .duration = .{ .raw = .fromNanoseconds(@intCast(slice_ns)), .clock = .awake },
            }) catch |err| switch (err) {
                error.Canceled => return &.{},
            };
            if (self.wait_word.load(.acquire) != observed) {
                _ = self.wake_pending.swap(false, .acquire);
                return &.{};
            }
        }
    }
};
