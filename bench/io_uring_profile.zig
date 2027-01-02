//! Reproducible Linux io_uring workload profiler: fixed-seed workloads with
//! perf_event_open user-space IP sampling plus backend counters.
//!
//! Build with `zig build profile-install -Dbench-optimize=fast` and run:
//! zig-out/bin/tempus-io-uring-profile --workload=tcp_echo --iterations=20000
//! Symbolize emitted IP addresses with `addr2line -f -C -e <binary> <ip>`.

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const workloads = @import("perf_workloads");
const harness = @import("harness.zig");

const linux = if (builtin.os.tag == .linux) std.os.linux else struct {};
const platform = tempus.platform;

const perf_page_count: usize = 64;
const perf_sample_period: u64 = 100_000;
const sample_record_type: u32 = 9;
const lost_record_type: u32 = 2;

const native_endian = builtin.cpu.arch.endian();

fn read_data_head(page: *const linux.perf_event_mmap_page) !u64 {
    if (comptime @sizeOf(usize) >= @sizeOf(u64)) {
        return @atomicLoad(u64, &page.data_head, .acquire);
    }
    // 32-bit Linux targets do not support 64-bit atomics in Zig; snapshot the
    // native little- or big-endian halves while the kernel updates the monotonic head.
    const words: *const [2]u32 = @ptrCast(&page.data_head);
    const high_index: usize = if (native_endian == .little) 1 else 0;
    const low_index: usize = 1 - high_index;
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        const high_before = @atomicLoad(u32, &words[high_index], .monotonic);
        const low = @atomicLoad(u32, &words[low_index], .acquire);
        const high_after = @atomicLoad(u32, &words[high_index], .acquire);
        if (high_before == high_after) {
            return (@as(u64, high_after) << 32) | @as(u64, low);
        }
    }
    return error.PerfUnavailable;
}

const SampleEntry = struct {
    ip: u64,
    count: u64,
};

const Profile = struct {
    samples: []SampleEntry,
    total: u64,
    lost: u64,
};

fn read_ring(data: []const u8, offset: u64, dst: []u8) void {
    const start: usize = @intCast(offset % data.len);
    const first = @min(dst.len, data.len - start);
    @memcpy(dst[0..first], data[start .. start + first]);
    if (first < dst.len) @memcpy(dst[first..], data[0 .. dst.len - first]);
}

const Sampler = struct {
    fd: i32,
    mapping: []align(std.heap.page_size_min) u8,
    data_offset: usize,
    data_size: usize,

    fn start() !Sampler {
        if (comptime builtin.os.tag != .linux) return error.NotSupported;
        var attr: linux.perf_event_attr = .{};
        attr.type = .HARDWARE;
        attr.size = @sizeOf(linux.perf_event_attr);
        attr.config = @as(u64, @backingInt(linux.PERF.COUNT.HW.CPU_CYCLES));
        attr.sample_period_or_freq = perf_sample_period;
        attr.sample_type = linux.PERF.SAMPLE.IP;
        attr.flags.exclude_kernel = true;
        attr.flags.exclude_hv = true;
        attr.flags.disabled = true;
        const rc = linux.perf_event_open(&attr, 0, -1, -1, 0);
        if (linux.errno(rc) != .SUCCESS) return error.PerfUnavailable;
        const fd: i32 = @intCast(rc);
        const page_size = std.heap.page_size_min;
        const length = (1 + perf_page_count) * page_size;
        const mapping = std.posix.mmap(
            null,
            length,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch |err| {
            _ = linux.close(fd);
            return err;
        };
        errdefer {
            std.posix.munmap(mapping);
            _ = linux.close(fd);
        }
        const page: *const linux.perf_event_mmap_page = @ptrCast(@alignCast(mapping.ptr));
        if (page.data_offset == 0 or page.data_size == 0) return error.PerfUnavailable;
        const enabled = linux.ioctl(fd, linux.PERF.EVENT_IOC.ENABLE, 0);
        if (linux.errno(enabled) != .SUCCESS) return error.PerfUnavailable;
        return .{
            .fd = fd,
            .mapping = mapping,
            .data_offset = @intCast(page.data_offset),
            .data_size = @intCast(page.data_size),
        };
    }

    fn stop_and_collect(self: *Sampler, gpa: std.mem.Allocator) !Profile {
        if (comptime builtin.os.tag != .linux) return error.NotSupported;
        defer {
            std.posix.munmap(self.mapping);
            _ = linux.close(self.fd);
        }
        const disabled = linux.ioctl(self.fd, linux.PERF.EVENT_IOC.DISABLE, 0);
        if (linux.errno(disabled) != .SUCCESS) return error.PerfUnavailable;
        const page: *const linux.perf_event_mmap_page = @ptrCast(@alignCast(self.mapping.ptr));
        const head = try read_data_head(page);
        const tail = page.data_tail;
        const data = self.mapping.ptr[self.data_offset .. self.data_offset + self.data_size];
        var counts = std.AutoHashMap(u64, u64).init(gpa);
        defer counts.deinit();
        var total: u64 = 0;
        var lost: u64 = 0;
        var cursor: u64 = if (head - tail > self.data_size)
            head - self.data_size
        else
            tail;
        const end: u64 = head;
        while (cursor + 8 <= end) {
            var header: [8]u8 = undefined;
            read_ring(data, cursor, &header);
            const record_type = std.mem.readInt(u32, header[0..4], native_endian);
            const size = std.mem.readInt(u16, header[6..8], native_endian);
            cursor += 8;
            if (size < 8 or cursor + (size - 8) > end) break;
            if (record_type == sample_record_type and size >= 16) {
                var ip_bytes: [8]u8 = undefined;
                read_ring(data, cursor, &ip_bytes);
                const ip = std.mem.readInt(u64, &ip_bytes, native_endian);
                const entry = try counts.getOrPut(ip);
                if (entry.found_existing) {
                    entry.value_ptr.* += 1;
                } else {
                    entry.value_ptr.* = 1;
                }
                total += 1;
            } else if (record_type == lost_record_type and size >= 16) {
                var lost_bytes: [8]u8 = undefined;
                read_ring(data, cursor, &lost_bytes);
                lost += std.mem.readInt(u64, &lost_bytes, native_endian);
            }
            cursor += size - 8;
        }
        var list: std.ArrayList(SampleEntry) = .empty;
        defer list.deinit(gpa);
        var iterator = counts.iterator();
        while (iterator.next()) |entry| {
            try list.append(gpa, .{ .ip = entry.key_ptr.*, .count = entry.value_ptr.* });
        }
        std.mem.sort(SampleEntry, list.items, {}, sample_less);
        return .{ .samples = try list.toOwnedSlice(gpa), .total = total, .lost = lost };
    }
};

fn sample_less(_: void, a: SampleEntry, b: SampleEntry) bool {
    return a.count > b.count;
}

const BackendChoice = enum {
    auto,
    force_epoll,
    force_io_uring,
};

const Options = struct {
    workload: workloads.Workload = .tcp_echo,
    iterations: ?u32 = null,
    payload_len: ?usize = null,
    backend: BackendChoice = .force_io_uring,
};

fn parse_workload(value: []const u8) !workloads.Workload {
    inline for (workloads.all) |candidate| {
        if (std.mem.eql(u8, value, @tagName(candidate))) return candidate;
    }
    return error.InvalidArgument;
}

fn parse_backend(value: []const u8) !BackendChoice {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "force_epoll")) return .force_epoll;
    if (std.mem.eql(u8, value, "force_io_uring")) return .force_io_uring;
    return error.InvalidArgument;
}

fn parse_args(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--workload=")) {
            options.workload = try parse_workload(arg["--workload=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--backend=")) {
            options.backend = try parse_backend(arg["--backend=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            const value = try std.fmt.parseInt(u32, arg["--iterations=".len..], 10);
            if (value == 0) return error.InvalidArgument;
            options.iterations = value;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--payload-len=")) {
            const value = try std.fmt.parseInt(usize, arg["--payload-len=".len..], 10);
            if (value == 0) return error.InvalidArgument;
            options.payload_len = value;
            continue;
        }
        return error.InvalidArgument;
    }
    return options;
}

fn bench_loop_config() tempus.LoopConfig {
    return workloads.bench_config.capacity.loop;
}

fn backend_preference(choice: BackendChoice) tempus.LinuxBackendPreference {
    return switch (choice) {
        .auto => .auto,
        .force_epoll => .force_epoll,
        .force_io_uring => .force_io_uring,
    };
}

fn append_header(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const meta = harness.host_meta();
    try out.appendSlice(gpa, "{\"meta\":{\"os\":");
    try harness.append_json_string(out, gpa, meta.os);
    try out.appendSlice(gpa, ",\"arch\":");
    try harness.append_json_string(out, gpa, meta.arch);
    try out.appendSlice(gpa, ",\"zig_version\":");
    try harness.append_json_string(out, gpa, meta.zig_version);
    try out.appendSlice(gpa, ",\"optimize_mode\":");
    try harness.append_json_string(out, gpa, meta.optimize_mode);
    try out.appendSlice(gpa, "}");
}

fn append_profile(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    workload: workloads.Workload,
    spec: workloads.Spec,
    outcome: workloads.Outcome,
    elapsed_ns: u64,
    cpu_ns: u64,
    snapshot: tempus.metrics.Snapshot,
    profile: Profile,
) !void {
    try harness.append_fmt(
        out,
        gpa,
        ",\"workload\":\"{s}\",\"spec\":{{\"handles\":{d},\"iterations\":{d}," ++
            "\"payload_len\":{d},\"seed\":{d}}},\"outcome\":{{\"completed\":{d}," ++
            "\"bytes\":{d},\"failures\":{d},\"backend_kind\":\"{s}\"}}," ++
            "\"elapsed_ns\":{d},\"cpu_ns\":{d},\"metrics\":{{\"poll_syscalls\":{d}," ++
            "\"submit_syscalls\":{d},\"reap_syscalls\":{d},\"syscalls\":{d}," ++
            "\"sqes_submitted\":{d},\"ready_events\":{d},\"iterations\":{d}," ++
            "\"polls\":{d}}},\"perf\":{{\"sample_period\":{d},\"total\":{d}," ++
            "\"lost\":{d},\"unique\":[",
        .{
            @tagName(workload),
            spec.handles,
            spec.iterations,
            spec.payload_len,
            spec.seed,
            outcome.completed,
            outcome.bytes,
            outcome.failures,
            @tagName(outcome.backend_kind),
            elapsed_ns,
            cpu_ns,
            snapshot.backend.poll_syscalls,
            snapshot.backend.submit_syscalls,
            snapshot.backend.reap_syscalls,
            snapshot.backend.syscalls,
            snapshot.backend.sqes_submitted,
            snapshot.backend.ready_events,
            snapshot.loop.iterations,
            snapshot.loop.polls,
            perf_sample_period,
            profile.total,
            profile.lost,
        },
    );
    for (profile.samples, 0..) |sample, index| {
        if (index != 0) try out.appendSlice(gpa, ",");
        try harness.append_fmt(out, gpa, "{{\"ip\":{d},\"count\":{d}}}", .{ sample.ip, sample.count });
    }
    try out.appendSlice(gpa, "]}}\n");
}

fn write_unsupported(out: *std.ArrayList(u8), gpa: std.mem.Allocator, reason: []const u8) !void {
    try out.appendSlice(gpa, "{\"supported\":false,\"reason\":");
    try harness.append_json_string(out, gpa, reason);
    try out.appendSlice(gpa, "}\n");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (comptime builtin.os.tag != .linux) {
        try write_unsupported(&out, gpa, "requires_linux");
        try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
        return;
    }
    const options = try parse_args(args[1..]);
    var spec = workloads.bench_spec(options.workload);
    if (options.iterations) |iterations| spec.iterations = iterations;
    if (options.payload_len) |payload_len| spec.payload_len = payload_len;
    const capacity = workloads.bench_config.capacity;
    var loop: tempus.LinuxLoop = undefined;
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{
            .preference = backend_preference(options.backend),
            .epoll = .{
                .max_registrations = capacity.epoll_max_registrations,
                .event_batch_max = capacity.epoll_event_batch_max,
            },
            .io_uring = .{
                .sq_entries = capacity.io_uring_sq_entries,
                .cq_entries = capacity.io_uring_cq_entries,
                .cq_cancel_reserve = capacity.io_uring_cq_cancel_reserve,
                .cq_batch_max = capacity.io_uring_cq_batch_max,
                .max_oneshot = capacity.io_uring_max_oneshot,
            },
        },
        bench_loop_config(),
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => {
            try write_unsupported(&out, gpa, "io_uring_unavailable");
            try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
            return;
        },
        else => return err,
    };
    defer loop.deinit(gpa);
    var sampler = Sampler.start() catch |err| switch (err) {
        error.PerfUnavailable => {
            try write_unsupported(&out, gpa, "perf_unavailable");
            try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
            return;
        },
        else => return err,
    };
    var unused_samples: [0]u64 = .{};
    const start_ns = harness.now_ns(init.io);
    const cpu_start = harness.cpu_time_ns(init.io);
    const outcome = try workloads.run(
        tempus.LinuxLoop,
        &loop,
        init.io,
        options.workload,
        spec,
        unused_samples[0..],
    );
    const elapsed_ns = harness.elapsed_ns(start_ns, harness.now_ns(init.io));
    const cpu_ns = harness.elapsed_ns(cpu_start, harness.cpu_time_ns(init.io));
    const snapshot = loop.metrics();
    const profile = try sampler.stop_and_collect(gpa);
    defer gpa.free(profile.samples);
    try append_header(&out, gpa);
    try append_profile(
        &out,
        gpa,
        options.workload,
        spec,
        outcome,
        elapsed_ns,
        cpu_ns,
        snapshot,
        profile,
    );
    try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
}
