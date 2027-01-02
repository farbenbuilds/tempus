//! zix loopback UDP exchange workload using its raw batched server and a
//! single-thread nonblocking socket client loop.
//!
//! zix.Udp.Raw serves variable-length datagrams with recvmmsg/sendmmsg on one
//! io_uring worker. zix.Udp.Client requires a comptime-fixed packet size, so
//! the runtime-payload harness drives one bound datagram socket per pair like
//! zix's own raw runner.

const std = @import("std");
const builtin = @import("builtin");
const zix = @import("zix");
const common = @import("common.zig");
const zix_common = @import("zix_common.zig");

const ServerState = struct {
    io: std.Io = undefined,
    port: u16 = 0,
    failed: std.atomic.Value(bool) = .init(false),
};

var udp_server: ServerState = .{};

fn echo_handler(
    datagram: []const u8,
    peer: *const std.Io.net.IpAddress,
    sink: *zix.Udp.Sink,
) void {
    _ = peer;
    sink.reply(datagram);
}

const EchoServer = zix.Udp.Raw(echo_handler);

fn server_main(state: *ServerState) void {
    if (zix_common.test_force_server_failure) {
        state.failed.store(true, .release);
        return;
    }
    var server = EchoServer.init(.{
        .io = state.io,
        .allocator = std.heap.smp_allocator,
        .ip = "127.0.0.1",
        .port = state.port,
        .dispatch_model = .URING,
        .workers = 1,
        .max_recv_buf = common.max_payload,
    }, .{}) catch {
        state.failed.store(true, .release);
        return;
    };
    defer server.deinit();
    server.run() catch {
        state.failed.store(true, .release);
        return;
    };
    state.failed.store(true, .release);
}

fn wait_server_ready(io: std.Io, port: u16, deadline_start_ns: u64) !void {
    const local_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const server_addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const probe = try local_addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer probe.close(io);
    const token = "zix-ready";
    var reply_buf: [32]u8 = undefined;
    while (true) {
        try zix_common.check_server(&udp_server.failed, deadline_start_ns, io);
        probe.send(io, &server_addr, token) catch {};
        const ready = zix.utils.socket_poll.waitReady(
            probe.handle,
            zix.utils.socket_poll.READABLE,
            5,
        ) catch false;
        if (ready) {
            const message = probe.receive(io, &reply_buf) catch {
                try zix_common.check_server(&udp_server.failed, deadline_start_ns, io);
                continue;
            };
            try zix_common.check_server(&udp_server.failed, deadline_start_ns, io);
            if (std.mem.eql(u8, message.data, token)) return;
        }
    }
}

const PairState = enum { send, recv, done };

const Pair = struct {
    fd: std.posix.fd_t = -1,
    quota: u32,
    sample_offset: usize,
    rounds: u32 = 0,
    state: PairState = .send,
    round_started_ns: u64 = 0,
};

const UdpRun = struct {
    io: std.Io,
    pairs: []Pair,
    payload: []const u8,
    server_addr: std.os.linux.sockaddr.in,
    recv_buf: [common.max_payload]u8 = undefined,
    samples: []u64,
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,

    fn startRound(self: *UdpRun, pair: *Pair, now: u64) void {
        _ = self;
        pair.round_started_ns = now;
        pair.state = .send;
    }

    fn failPair(self: *UdpRun, pair: *Pair) void {
        if (pair.state == .done) return;
        self.failures += 1;
        pair.state = .done;
    }

    fn allDone(self: *const UdpRun) bool {
        for (self.pairs) |pair| {
            if (pair.state != .done) return false;
        }
        return true;
    }

    fn drivePair(self: *UdpRun, pair: *Pair, io: std.Io) bool {
        var progressed = false;
        if (pair.state == .send) {
            while (true) {
                const sent = zix_common.socket_impl.send(
                    pair.fd,
                    self.payload,
                    &self.server_addr,
                ) catch |err| switch (err) {
                    error.WouldBlock => return progressed,
                    error.Interrupted => continue,
                    else => {
                        self.failPair(pair);
                        return true;
                    },
                };
                if (sent != self.payload.len) {
                    self.failPair(pair);
                    return true;
                }
                progressed = true;
                pair.state = .recv;
                break;
            }
        }
        if (pair.state == .recv) {
            while (true) {
                const n = zix_common.socket_impl.recv(pair.fd, &self.recv_buf) catch |err| switch (err) {
                    error.WouldBlock => return progressed,
                    error.Interrupted => continue,
                    else => {
                        self.failPair(pair);
                        return true;
                    },
                };
                if (n != self.payload.len or
                    !std.mem.eql(u8, self.recv_buf[0..n], self.payload))
                {
                    self.failPair(pair);
                    return true;
                }
                const now = common.now_ns(io);
                const sample_index = pair.sample_offset + pair.rounds;
                if (sample_index < self.samples.len) {
                    self.samples[sample_index] =
                        common.elapsed_ns(pair.round_started_ns, now);
                }
                self.completed += 1;
                self.bytes += 2 * @as(u64, self.payload.len);
                pair.rounds += 1;
                if (pair.rounds >= pair.quota) {
                    pair.state = .done;
                    return true;
                }
                self.startRound(pair, now);
                return true;
            }
        }
        return progressed;
    }
};

fn close_connected(pairs: *[common.max_pairs]Pair, count: usize) void {
    for (pairs[0..count]) |pair| {
        if (pair.fd >= 0) zix_common.socket_impl.close(pair.fd);
    }
}

pub fn run_udp_exchange(
    io: std.Io,
    spec: common.Spec,
    samples: []u64,
) anyerror!common.RunResult {
    if (comptime builtin.os.tag == .linux) {
        return run_udp_exchange_linux(io, spec, samples);
    } else {
        return error.ZixIoUringUnavailable;
    }
}

fn run_udp_exchange_linux(
    io: std.Io,
    spec: common.Spec,
    samples: []u64,
) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const run_entry_ns = common.now_ns(io);
    var payload: [common.max_payload]u8 = undefined;
    common.fill_payload(payload[0..spec.payload_len], spec.seed);

    var pairs: [common.max_pairs]Pair = undefined;
    var attempt: usize = 0;
    var connected: usize = 0;
    var ready = false;
    while (attempt < zix_common.max_bind_attempts and !ready) : (attempt += 1) {
        if (attempt > 0) zix_common.clear_server_error();
        const port = zix_common.free_port(io, false) catch return error.ZixBindFailed;
        udp_server.io = io;
        udp_server.port = port;
        udp_server.failed.store(false, .release);
        const server_thread = std.Thread.spawn(.{}, server_main, .{&udp_server}) catch {
            return error.ZixServerFailed;
        };
        server_thread.detach();
        var attempt_failed = false;
        wait_server_ready(io, port, run_entry_ns) catch |err| {
            if (err == error.ZixServerFailed) {
                attempt_failed = true;
            } else {
                return err;
            }
        };
        if (attempt_failed) continue;
        var offset: usize = 0;
        for (0..active) |index| {
            const fd = zix_common.socket_impl.open_dgram_ephemeral() catch {
                close_connected(&pairs, connected);
                return error.ZixSocketFailed;
            };
            const quota = common.quota_for(index, active, spec.iterations);
            pairs[index] = .{
                .fd = fd,
                .quota = quota,
                .sample_offset = offset,
            };
            offset += quota;
            connected += 1;
        }
        ready = true;
    }
    if (!ready) return error.ZixServerFailed;
    defer close_connected(&pairs, active);

    const work_start_ns = common.now_ns(io);
    const setup_ns = common.elapsed_ns(run_entry_ns, work_start_ns);
    var run = UdpRun{
        .io = io,
        .pairs = pairs[0..active],
        .payload = payload[0..spec.payload_len],
        .server_addr = zix_common.socket_impl.loopback(udp_server.port),
        .samples = samples,
    };
    for (run.pairs) |*pair| run.startRound(pair, common.now_ns(io));
    while (true) {
        if (zix_common.fallback_detected()) return error.ZixIoUringFallback;
        if (udp_server.failed.load(.acquire) or zix_common.server_error_logged()) {
            return error.ZixServerFailed;
        }
        if (common.deadline_exceeded(work_start_ns, io)) return error.ZixTimeout;
        if (run.allDone()) break;
        var progressed = false;
        for (run.pairs) |*pair| {
            if (pair.state == .done) continue;
            if (run.drivePair(pair, io)) progressed = true;
        }
        if (run.allDone()) break;
        if (progressed) continue;
        var pfds: [common.max_pairs]std.posix.pollfd = undefined;
        var map: [common.max_pairs]usize = undefined;
        var count: usize = 0;
        for (run.pairs, 0..) |pair, index| {
            if (pair.state == .done) continue;
            const events: i16 = if (pair.state == .send)
                std.posix.POLL.OUT
            else
                std.posix.POLL.IN;
            pfds[count] = .{ .fd = pair.fd, .events = events, .revents = 0 };
            map[count] = index;
            count += 1;
        }
        const ready_count = std.posix.poll(pfds[0..count], 20) catch {
            return error.ZixPollFailed;
        };
        if (ready_count == 0) continue;
        for (pfds[0..count], 0..) |pfd, slot| {
            if (pfd.revents == 0) continue;
            const pair = &run.pairs[map[slot]];
            if (pair.state == .done) continue;
            _ = run.drivePair(pair, io);
        }
    }
    if (zix_common.fallback_detected()) return error.ZixIoUringFallback;
    if (udp_server.failed.load(.acquire) or zix_common.server_error_logged()) {
        return error.ZixServerFailed;
    }
    var total_samples: usize = 0;
    for (pairs[0..active]) |pair| total_samples += pair.quota;
    return .{
        .outcome = .{
            .completed = run.completed,
            .bytes = run.bytes,
            .failures = run.failures,
        },
        .sample_count = if (run.failures != 0)
            0
        else
            @min(total_samples, samples.len),
        .setup_ns = setup_ns,
    };
}
