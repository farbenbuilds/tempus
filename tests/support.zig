const std = @import("std");

/// Deterministic monotonic clock seam in nanoseconds.
pub const Clock = struct {
    now_ns: u64 = 0,

    pub fn now(self: *const Clock) u64 {
        return self.now_ns;
    }

    pub fn set(self: *Clock, value: u64) error{NonMonotonic}!void {
        if (value < self.now_ns) return error.NonMonotonic;
        self.now_ns = value;
    }

    pub fn advance(self: *Clock, delta_ns: u64) void {
        std.debug.assert(delta_ns <= std.math.maxInt(u64) - self.now_ns);
        self.now_ns += delta_ns;
    }
};

/// Manual gate tests open and close explicitly.
pub const ManualGate = struct {
    opened: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Release stores and acquire loads publish gate changes across test threads.
    pub fn open(self: *ManualGate) void {
        self.opened.store(true, .release);
    }

    pub fn close(self: *ManualGate) void {
        self.opened.store(false, .release);
    }

    pub fn is_open(self: *const ManualGate) bool {
        return self.opened.load(.acquire);
    }
};

/// Bounded recheck budget so a blocked test fails instead of hanging.
pub const WaitBudget = struct {
    remaining: usize,

    pub fn init(max_attempts: usize) WaitBudget {
        return .{ .remaining = max_attempts };
    }

    pub fn poll(self: *WaitBudget, gate: *const ManualGate) bool {
        while (self.remaining > 0) {
            self.remaining -= 1;
            if (gate.is_open()) return true;
        }
        return false;
    }
};

pub const FakeEvent = struct {
    token: u64,
    readable: bool = false,
    writable: bool = false,
};

/// Deterministic poll backend stub with a fixed event capacity.
pub const FakeBackend = struct {
    pub const capacity = 16;

    events: [capacity]FakeEvent = undefined,
    len: usize = 0,
    polls: usize = 0,

    pub fn push(self: *FakeBackend, event: FakeEvent) error{QueueFull}!void {
        if (self.len == capacity) return error.QueueFull;
        self.events[self.len] = event;
        self.len += 1;
    }

    pub fn poll(self: *FakeBackend) []const FakeEvent {
        self.polls += 1;
        return self.events[0..self.len];
    }

    pub fn clear(self: *FakeBackend) void {
        self.len = 0;
    }
};
