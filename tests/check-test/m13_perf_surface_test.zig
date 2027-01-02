const std = @import("std");
const tempus = @import("tempus");

test "Root surface: re-exports M13 layout proofs and hot-path metrics modules" {
    try std.testing.expect(@hasDecl(tempus, "layout"));
    try std.testing.expect(@hasDecl(tempus, "metrics"));
    try std.testing.expect(@hasDecl(tempus.layout, "Proof"));
    try std.testing.expect(@hasDecl(tempus.layout, "Offset"));
    try std.testing.expect(@hasDecl(tempus.layout, "proofs"));
    try std.testing.expect(@hasDecl(tempus.layout, "offsets"));
    try std.testing.expect(@hasField(tempus.layout.Proof, "name"));
    try std.testing.expect(@hasField(tempus.layout.Proof, "size"));
    try std.testing.expect(@hasField(tempus.layout.Proof, "alignment"));
    try std.testing.expect(@hasField(tempus.layout.Offset, "type_name"));
    try std.testing.expect(@hasField(tempus.layout.Offset, "field"));
    try std.testing.expect(@hasField(tempus.layout.Offset, "offset"));
    try std.testing.expectEqual(@as(usize, std.atomic.cache_line), tempus.layout.cache_line);
    try std.testing.expect(tempus.layout.proofs.len > 0);
    try std.testing.expect(tempus.layout.offsets.len > 0);

    try std.testing.expect(@hasDecl(tempus.metrics, "BackendCounters"));
    try std.testing.expect(@hasDecl(tempus.metrics, "TimerCounters"));
    try std.testing.expect(@hasDecl(tempus.metrics, "LoopCounters"));
    try std.testing.expect(@hasDecl(tempus.metrics, "Snapshot"));
    try std.testing.expect(@hasField(tempus.metrics.BackendCounters, "poll_calls"));
    try std.testing.expect(@hasField(tempus.metrics.BackendCounters, "wake_calls"));
    try std.testing.expect(@hasField(tempus.metrics.BackendCounters, "cancel_calls"));
    try std.testing.expect(@hasField(tempus.metrics.BackendCounters, "syscalls"));
    try std.testing.expect(@hasField(tempus.metrics.BackendCounters, "sqes_submitted"));
    try std.testing.expect(@hasField(tempus.metrics.TimerCounters, "max_sift_up"));
    try std.testing.expect(@hasField(tempus.metrics.LoopCounters, "max_timer_batch"));
    try std.testing.expect(@hasField(tempus.metrics.LoopCounters, "retained_events_peak"));
    try std.testing.expect(@hasField(tempus.metrics.Snapshot, "loop"));
    try std.testing.expect(@hasField(tempus.metrics.Snapshot, "timer"));
    try std.testing.expect(@hasField(tempus.metrics.Snapshot, "backend"));
}

test "Metrics: snapshot and component deltas subtract cumulative counters exactly" {
    const empty: tempus.metrics.Snapshot = .{};
    try std.testing.expectEqual(@as(u64, 0), empty.loop.iterations);
    try std.testing.expectEqual(@as(u64, 0), empty.timer.arms);
    try std.testing.expectEqual(@as(u64, 0), empty.backend.poll_calls);

    var backend: tempus.metrics.BackendCounters = .{};
    backend.poll_calls = 7;
    backend.poll_syscalls = 7;
    backend.ready_events = 11;
    backend.wake_calls = 3;
    backend.wake_syscalls = 3;
    backend.submit_syscalls = 5;
    backend.reap_syscalls = 2;
    backend.register_calls = 4;
    backend.update_calls = 1;
    backend.unregister_calls = 2;
    backend.cancel_calls = 6;
    backend.finish_calls = 4;
    backend.deferred_cancels = 2;
    backend.sqes_submitted = 9;
    backend.syscalls = 29;
    const backend_delta = backend.delta(.{});
    try std.testing.expect(std.meta.eql(backend, backend_delta));
    try std.testing.expectEqual(@as(u64, 7), backend_delta.poll_calls);

    var timer: tempus.metrics.TimerCounters = .{};
    timer.arms = 10;
    timer.rearms = 4;
    timer.disarms = 2;
    timer.pops = 8;
    timer.sift_up_steps = 21;
    timer.sift_down_steps = 17;
    timer.max_sift_up = 5;
    timer.max_sift_down = 6;
    const timer_delta = timer.delta(.{});
    try std.testing.expect(std.meta.eql(timer, timer_delta));

    var loop: tempus.metrics.LoopCounters = .{};
    loop.iterations = 9;
    loop.polls = 8;
    loop.ready_events = 12;
    loop.timer_batches = 3;
    loop.timers_fired = 8;
    loop.completion_batches = 4;
    loop.completions_delivered = 10;
    loop.close_batches = 2;
    loop.close_callbacks = 6;
    loop.retained_events_peak = 3;
    loop.retained_completions_peak = 2;
    loop.max_timer_batch = 4;
    loop.max_completion_batch = 4;
    loop.max_ready_batch = 16;
    loop.max_close_batch = 4;
    const snapshot: tempus.metrics.Snapshot = .{
        .loop = loop,
        .timer = timer,
        .backend = backend,
    };
    const snapshot_delta = snapshot.delta(.{});
    try std.testing.expect(std.meta.eql(loop, snapshot_delta.loop));
    try std.testing.expect(std.meta.eql(timer, snapshot_delta.timer));
    try std.testing.expect(std.meta.eql(backend, snapshot_delta.backend));
    try std.testing.expectEqual(@as(u64, 9), snapshot_delta.loop.iterations);
}

const DiagnosticProfileStub = struct {
    pub const tempus_diagnostic_profile_abi: u32 = tempus.async.diagnostic_profile_abi;

    pub fn init(_: std.Io) void {}
    pub fn reset() void {}
    pub fn begin_send() void {}
    pub fn mark_send(_: u32) void {}
    pub fn end_send() void {}
    pub fn begin_phase_scan() void {}
    pub fn mark_phase(_: u32) void {}
};

test "Metrics surface: diagnostic profile hooks compile out in normal builds" {
    try std.testing.expect(!tempus.async.profiling_enabled);
    try std.testing.expect(!@hasDecl(@import("root"), "tempus_profile"));
}

test "Metrics surface: diagnostic profile requires guarded root opt-in" {
    try std.testing.expect(!tempus.async.diagnostic_profile_enabled(struct {}));
    try std.testing.expect(!tempus.async.diagnostic_profile_enabled(struct {
        pub const tempus_profile = struct {
            pub const send_count: u32 = 0;
        };
    }));
    try std.testing.expect(!tempus.async.diagnostic_profile_enabled(struct {
        pub const tempus_profile = 42;
    }));
    try std.testing.expect(!tempus.async.diagnostic_profile_enabled(struct {
        pub const tempus_profile = struct {
            pub const tempus_diagnostic_profile_abi: u32 = 7;
        };
    }));
    try std.testing.expect(tempus.async.diagnostic_profile_enabled(struct {
        pub const tempus_profile = DiagnosticProfileStub;
    }));
}
