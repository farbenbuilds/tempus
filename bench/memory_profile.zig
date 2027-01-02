//! Init-time allocation attribution and RSS snapshots for benchmark records.
//!
//! Every table is sized from the initialized loop slices so attribution stays
//! exact without instrumenting library code or adding allocations to the run.

const std = @import("std");
const harness = @import("harness.zig");

pub const Category = enum {
    loop,
    driver,
    backend,
    other,
};

pub const Entry = struct {
    name: []const u8 = "",
    bytes: usize = 0,
};

pub const max_entries: usize = 32;

pub const CategoryBytes = struct {
    loop_bytes: usize = 0,
    driver_bytes: usize = 0,
    backend_bytes: usize = 0,
    other_bytes: usize = 0,
};

pub const Profile = struct {
    entries: [max_entries]Entry = @splat(.{}),
    len: usize = 0,
    total_bytes: usize = 0,
    categories: CategoryBytes = .{},

    pub fn add(self: *Profile, category: Category, name: []const u8, bytes: usize) void {
        std.debug.assert(self.len < max_entries);
        self.entries[self.len] = .{ .name = name, .bytes = bytes };
        self.len += 1;
        self.total_bytes += bytes;
        switch (category) {
            .loop => self.categories.loop_bytes += bytes,
            .driver => self.categories.driver_bytes += bytes,
            .backend => self.categories.backend_bytes += bytes,
            .other => self.categories.other_bytes += bytes,
        }
    }

    fn add_slice(self: *Profile, category: Category, name: []const u8, slice: anytype) void {
        const Child = @typeInfo(@TypeOf(slice)).pointer.child;
        self.add(category, name, slice.len * @sizeOf(Child));
    }
};

pub const Rss = struct {
    peak_bytes: u64 = 0,
    current_bytes: u64 = 0,
};

pub const RssScope = enum {
    isolated_linux_process,
    non_isolated_run,
    unsupported_platform,
};

pub const CaptureError = error{
    ProfileOvercount,
};

pub const InitMemory = struct {
    rss_scope: RssScope = .unsupported_platform,
    rss_before: Rss = .{},
    rss_after_init: Rss = .{},
    allocated_bytes: usize = 0,
    live_bytes: usize = 0,
    alloc_calls: usize = 0,
    profile: Profile = .{},
};

/// Per-init RSS snapshots are only meaningful for a single loop init in a
/// fresh Linux process; multi-workload, multi-backend, and other-platform
/// runs mark a non-isolated scope without attributing process RSS.
pub fn rss_scope_for(isolated_run: bool, linux: bool) RssScope {
    if (!linux) return .unsupported_platform;
    if (!isolated_run) return .non_isolated_run;
    return .isolated_linux_process;
}

/// Reads Linux `VmHWM` and `VmRSS` only for isolated Linux runs; every other
/// scope reports zero so per-init attribution cannot claim process-lifetime RSS.
pub fn sample_rss(io: std.Io, scope: RssScope) Rss {
    if (scope != .isolated_linux_process) return .{};
    return .{
        .peak_bytes = harness.process_peak_rss_bytes(io),
        .current_bytes = harness.current_rss_bytes(io),
    };
}

/// Attributes every loop, driver, and backend slice allocation against the
/// live bytes reported by the counting allocator. Missing bytes are recorded
/// as `other.unattributed`; over-counting is a hard error in every build mode.
pub fn capture(comptime Loop: type, loop: *Loop, live_bytes: usize) CaptureError!Profile {
    var profile: Profile = .{};
    capture_loop(&profile, loop);
    capture_driver(&profile, loop);
    capture_backend(&profile, &loop.backend);
    const accounted = profile.total_bytes;
    if (accounted < live_bytes) {
        profile.add(.other, "other.unattributed", live_bytes - accounted);
    } else if (accounted > live_bytes) {
        return error.ProfileOvercount;
    }
    return profile;
}

fn capture_loop(profile: *Profile, loop: anytype) void {
    profile.add_slice(.loop, "loop.handle_hot", loop.handle_hot);
    profile.add_slice(.loop, "loop.handle_ptrs", loop.handle_ptrs);
    profile.add_slice(.loop, "loop.handle_free", loop.handle_free);
    profile.add_slice(.loop, "loop.active_bits", loop.active_bits);
    profile.add_slice(.loop, "loop.closing_bits", loop.closing_bits);
    profile.add_slice(.loop, "loop.poll_registry", loop.poll_registry.slots);
    profile.add_slice(.loop, "loop.observer_batch", loop.observer_batch);
    profile.add_slice(.loop, "loop.timer_entries", loop.timer_heap.entries);
    profile.add_slice(.loop, "loop.timer_pointers", loop.timer_heap.timers);
    profile.add_slice(.loop, "loop.retained_completions", loop.retained_completions);
    profile.add_slice(.loop, "loop.timer_batch", loop.timer_batch);
    profile.add_slice(.loop, "loop.close_batch", loop.close_batch);
    profile.add_slice(.loop, "loop.deferred_events", loop.deferred_events);
}

fn capture_driver(profile: *Profile, loop: anytype) void {
    profile.add_slice(.driver, "driver.ops_slots", loop.ops.table.slots);
    profile.add_slice(.driver, "driver.stream_slots", loop.stream_ops.slots);
    profile.add_slice(.driver, "driver.stream_waits", loop.stream_ops.waits);
}

fn capture_backend(profile: *Profile, backend: anytype) void {
    const Backend = @typeInfo(@TypeOf(backend)).pointer.child;
    if (comptime @hasDecl(Backend, "as_epoll")) {
        capture_linux_backend(profile, backend);
    } else if (comptime @hasField(Backend, "flushed_events")) {
        profile.add_slice(.backend, "backend.kqueue.slots", backend.slots);
        profile.add_slice(.backend, "backend.kqueue.raw_events", backend.raw_events);
        profile.add_slice(.backend, "backend.kqueue.ready_events", backend.ready_events);
        profile.add_slice(.backend, "backend.kqueue.cancel_queue", backend.cancel_queue);
        profile.add_slice(.backend, "backend.kqueue.flushed_events", backend.flushed_events);
    } else if (comptime @hasField(Backend, "raw_entries")) {
        profile.add_slice(.backend, "backend.iocp.slots", backend.slots);
        profile.add_slice(.backend, "backend.iocp.raw_entries", backend.raw_entries);
        profile.add_slice(.backend, "backend.iocp.ready_events", backend.ready_events);
    }
}

fn capture_linux_backend(profile: *Profile, backend: anytype) void {
    if (backend.as_epoll()) |epoll| {
        profile.add_slice(.backend, "backend.epoll.slots", epoll.slots);
        profile.add_slice(.backend, "backend.epoll.raw_events", epoll.raw_events);
        profile.add_slice(.backend, "backend.epoll.ready_events", epoll.ready_events);
        profile.add_slice(.backend, "backend.epoll.cancel_queue", epoll.cancel_queue);
    }
    if (backend.as_io_uring()) |ring| {
        profile.add_slice(.backend, "backend.io_uring.raw_cqes", ring.raw_cqes);
        profile.add_slice(.backend, "backend.io_uring.ready_events", ring.ready_events);
        profile.add(.backend, "backend.io_uring.wake_buf", @sizeOf(@TypeOf(ring.wake_buf.*)));
        profile.add_slice(.backend, "backend.io_uring.oneshot_slots", ring.state.oneshots);
        profile.add_slice(.backend, "backend.io_uring.multishot_slots", ring.state.multishots);
        profile.add_slice(
            .backend,
            "backend.io_uring.provided_buffers",
            ring.state.provided_buffers.slots,
        );
        profile.add_slice(.backend, "backend.io_uring.staged_order", ring.state.staged_order);
    }
    profile.add_slice(.backend, "backend.stream_waits", backend.stream_waits);
}

pub fn append_json(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    record: InitMemory,
) !void {
    try out.appendSlice(gpa, "{\"rss_scope\":\"");
    try out.appendSlice(gpa, @tagName(record.rss_scope));
    try out.appendSlice(gpa, "\",\"rss_before\":");
    try append_rss_json(out, gpa, record.rss_before);
    try out.appendSlice(gpa, ",\"rss_after_init\":");
    try append_rss_json(out, gpa, record.rss_after_init);
    try harness.append_fmt(
        out,
        gpa,
        ",\"allocated_bytes\":{d},\"live_bytes\":{d},\"alloc_calls\":{d}," ++
            "\"loop_bytes\":{d},\"driver_bytes\":{d},\"backend_bytes\":{d},\"other_bytes\":{d}," ++
            "\"tables\":[",
        .{
            record.allocated_bytes,
            record.live_bytes,
            record.alloc_calls,
            record.profile.categories.loop_bytes,
            record.profile.categories.driver_bytes,
            record.profile.categories.backend_bytes,
            record.profile.categories.other_bytes,
        },
    );
    for (record.profile.entries[0..record.profile.len], 0..) |entry, index| {
        if (index != 0) try out.append(gpa, ',');
        try harness.append_fmt(out, gpa, "{{\"name\":\"{s}\",\"bytes\":{d}}}", .{
            entry.name,
            entry.bytes,
        });
    }
    try out.appendSlice(gpa, "]}");
}

fn append_rss_json(out: *std.ArrayList(u8), gpa: std.mem.Allocator, rss: Rss) !void {
    try harness.append_fmt(
        out,
        gpa,
        "{{\"peak_bytes\":{d},\"current_bytes\":{d}}}",
        .{ rss.peak_bytes, rss.current_bytes },
    );
}
