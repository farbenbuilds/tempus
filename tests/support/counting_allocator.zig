const std = @import("std");

/// Thread-safe allocator wrapper that counts every vtable call, byte, and peak
/// live usage. Counters are atomic so worker threads and diagnostics can query
/// the same wrapper safely; atomic ordering is monotonic because the counters
/// protect no payload and only publish diagnostic totals.
pub const CountingAllocator = struct {
    const Self = @This();

    pub const Snapshot = struct {
        alloc_calls: usize,
        resize_calls: usize,
        remap_calls: usize,
        free_calls: usize,
        bytes_allocated: usize,
        bytes_freed: usize,
        live_bytes: usize,
        peak_bytes: usize,
    };

    inner: std.mem.Allocator,
    alloc_calls: std.atomic.Value(usize) = .init(0),
    resize_calls: std.atomic.Value(usize) = .init(0),
    remap_calls: std.atomic.Value(usize) = .init(0),
    free_calls: std.atomic.Value(usize) = .init(0),
    bytes_allocated: std.atomic.Value(usize) = .init(0),
    bytes_freed: std.atomic.Value(usize) = .init(0),
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),

    pub fn init(inner: std.mem.Allocator) Self {
        return .{ .inner = inner };
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn snapshot(self: *const Self) Snapshot {
        // Monotonic loads suffice: each field is an independent diagnostic
        // total and no payload or pointer is published through these counters.
        return .{
            .alloc_calls = self.alloc_calls.load(.monotonic),
            .resize_calls = self.resize_calls.load(.monotonic),
            .remap_calls = self.remap_calls.load(.monotonic),
            .free_calls = self.free_calls.load(.monotonic),
            .bytes_allocated = self.bytes_allocated.load(.monotonic),
            .bytes_freed = self.bytes_freed.load(.monotonic),
            .live_bytes = self.live_bytes.load(.monotonic),
            .peak_bytes = self.peak_bytes.load(.monotonic),
        };
    }

    pub fn allocations_since(self: *const Self, earlier: Snapshot) usize {
        const current = self.snapshot();
        std.debug.assert(current.alloc_calls >= earlier.alloc_calls);
        return current.alloc_calls - earlier.alloc_calls;
    }

    pub fn frees_since(self: *const Self, earlier: Snapshot) usize {
        const current = self.snapshot();
        std.debug.assert(current.free_calls >= earlier.free_calls);
        return current.free_calls - earlier.free_calls;
    }

    /// True when no allocator call of any kind reached the wrapped allocator.
    pub fn is_zero_since(self: *const Self, earlier: Snapshot) bool {
        const current = self.snapshot();
        return current.alloc_calls == earlier.alloc_calls and
            current.resize_calls == earlier.resize_calls and
            current.remap_calls == earlier.remap_calls and
            current.free_calls == earlier.free_calls;
    }

    fn note_growth(self: *Self, added_bytes: usize) void {
        // Monotonic RMWs keep byte totals coherent; the peak CAS is only a
        // best-effort maximum over concurrent operations and orderings do not
        // need to synchronize any other memory.
        _ = self.bytes_allocated.fetchAdd(added_bytes, .monotonic);
        const previous_live = self.live_bytes.fetchAdd(added_bytes, .monotonic);
        const next_live = previous_live +| added_bytes;
        var peak = self.peak_bytes.load(.monotonic);
        while (next_live > peak) {
            if (self.peak_bytes.cmpxchgStrong(peak, next_live, .monotonic, .monotonic)) |observed| {
                peak = observed;
            } else {
                break;
            }
        }
    }

    fn note_shrink(self: *Self, removed_bytes: usize) void {
        // Monotonic RMWs keep byte totals coherent; no other memory depends on
        // observing these diagnostic counters in a particular order.
        _ = self.bytes_freed.fetchAdd(removed_bytes, .monotonic);
        _ = self.live_bytes.fetchSub(removed_bytes, .monotonic);
    }
};

fn as_self(ctx: *anyopaque) *CountingAllocator {
    return @ptrCast(@alignCast(ctx));
}

fn alloc_fn(
    ctx: *anyopaque,
    len: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) ?[*]u8 {
    const self = as_self(ctx);
    // Monotonic RMWs count attempts even when the wrapped allocator fails;
    // the count is diagnostic and does not publish the returned pointer.
    _ = self.alloc_calls.fetchAdd(1, .monotonic);
    const ptr = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
    self.note_growth(len);
    return ptr;
}

fn resize_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    const self = as_self(ctx);
    // Monotonic RMWs keep attempt totals coherent without synchronizing data.
    _ = self.resize_calls.fetchAdd(1, .monotonic);
    if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
    if (new_len > memory.len) {
        self.note_growth(new_len - memory.len);
    } else if (new_len < memory.len) {
        self.note_shrink(memory.len - new_len);
    }
    return true;
}

fn remap_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    const self = as_self(ctx);
    // Monotonic RMWs keep attempt totals coherent without synchronizing data.
    _ = self.remap_calls.fetchAdd(1, .monotonic);
    const ptr = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    if (new_len > memory.len) {
        self.note_growth(new_len - memory.len);
    } else if (new_len < memory.len) {
        self.note_shrink(memory.len - new_len);
    }
    return ptr;
}

fn free_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) void {
    const self = as_self(ctx);
    // Monotonic RMWs keep the free and byte totals coherent; no payload is
    // synchronized through the diagnostic counters.
    _ = self.free_calls.fetchAdd(1, .monotonic);
    self.note_shrink(memory.len);
    self.inner.rawFree(memory, alignment, ret_addr);
}

const vtable: std.mem.Allocator.VTable = .{
    .alloc = alloc_fn,
    .resize = resize_fn,
    .remap = remap_fn,
    .free = free_fn,
};

/// Deterministic backing allocator for CountingAllocator tests. It accepts
/// in-place resize and remap so byte accounting is pinned exactly without
/// depending on platform allocation size classes or capacity growth behavior.
pub const CountingBacking = struct {
    var storage: [256]u8 align(64) = undefined;
    var occupied: bool = false;
    var context: u8 = 0;

    fn alloc(_: *anyopaque, len: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        if (occupied or len > storage.len) return null;
        occupied = true;
        return storage[0..].ptr;
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        return new_len <= storage.len;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
        return if (new_len <= storage.len) storage[0..].ptr else null;
    }

    fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {
        occupied = false;
    }

    const backing_vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn allocator() std.mem.Allocator {
        return .{ .ptr = &context, .vtable = &backing_vtable };
    }

    pub fn reset() void {
        occupied = false;
    }
};
