//! zix loopback TCP echo workload using its framed server and a single-thread
//! nonblocking client loop (4-byte big-endian length prefix per message).
//!
//! One pinned zix .URING worker serves all connections from one shared server
//! endpoint. The harness owns the client wire loop so it needs no per-pair
//! blocking client threads; the client work still uses one socket per pair and
//! the same per-pair quotas as the other comparison harnesses.

const std = @import("std");
const builtin = @import("builtin");
const zix = @import("zix");
const common = @import("common.zig");
const zix_common = @import("zix_common.zig");

const ServerState = struct {
    io: std.Io = undefined,
    port: u16 = 0,
    failed: std.atomic.Value(bool) = .init(false),
    handler_failed: std.atomic.Value(bool) = .init(false),
};

var tcp_server: ServerState = .{};

fn frame_handler(payload: []const u8, fd: std.posix.fd_t) void {
    zix.Tcp.frameRespond(fd, payload) catch {
        tcp_server.handler_failed.store(true, .release);
    };
}

fn server_main(state: *ServerState) void {
    if (zix_common.test_force_server_failure) {
        state.failed.store(true, .release);
        return;
    }
    const config: zix.Tcp.ServerConfig = .{
        .io = state.io,
        .ip = "127.0.0.1",
        .port = state.port,
        .dispatch_model = .URING,
        .workers = 1,
        .max_recv_buf = common.max_payload + 4,
    };
    var server = zix.Tcp.Server.initFramed(frame_handler, config) catch {
        state.failed.store(true, .release);
        return;
    };
    defer server.deinit();
    server.run() catch {
        state.failed.store(true, .release);
        return;
    };
    // run() returned while the harness is still active: listener/worker exited.
    state.failed.store(true, .release);
}

const PairState = enum { send, recv, done };

const Pair = struct {
    fd: std.posix.fd_t = -1,
    quota: u32,
    sample_offset: usize,
    rounds: u32 = 0,
    send_offset: usize = 0,
    recv_len: usize = 0,
    recv: [common.max_payload + 4]u8 = undefined,
    state: PairState = .send,
    round_started_ns: u64 = 0,
};

const TcpRun = struct {
    io: std.Io,
    pairs: []Pair,
    frame: []const u8,
    payload: []const u8,
    samples: []u64,
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,

    fn startRound(self: *TcpRun, pair: *Pair, now: u64) void {
        _ = self;
        pair.round_started_ns = now;
        pair.send_offset = 0;
        pair.recv_len = 0;
        pair.state = .send;
    }

    fn failPair(self: *TcpRun, pair: *Pair) void {
        if (pair.state == .done) return;
        self.failures += 1;
        pair.state = .done;
    }

    fn allDone(self: *const TcpRun) bool {
        for (self.pairs) |pair| {
            if (pair.state != .done) return false;
        }
        return true;
    }

    fn drivePair(self: *TcpRun, pair: *Pair, io: std.Io) bool {
        var progressed = false;
        while (pair.state == .send) {
            const sent = zix_common.socket_impl.send(
                pair.fd,
                self.frame[pair.send_offset..],
                null,
            ) catch |err| switch (err) {
                error.WouldBlock => return progressed,
                error.Interrupted => continue,
                else => {
                    self.failPair(pair);
                    return true;
                },
            };
            if (sent == 0) {
                self.failPair(pair);
                return true;
            }
            pair.send_offset += sent;
            progressed = true;
            if (pair.send_offset >= self.frame.len) {
                pair.recv_len = 0;
                pair.state = .recv;
            }
        }
        if (pair.state == .recv) {
            const expected = 4 + self.payload.len;
            while (pair.recv_len < expected) {
                const n = zix_common.socket_impl.recv(
                    pair.fd,
                    pair.recv[pair.recv_len..expected],
                ) catch |err| switch (err) {
                    error.WouldBlock => return progressed,
                    error.Interrupted => continue,
                    else => {
                        self.failPair(pair);
                        return true;
                    },
                };
                if (n == 0) {
                    self.failPair(pair);
                    return true;
                }
                pair.recv_len += n;
                progressed = true;
                if (pair.recv_len >= 4) {
                    const len = std.mem.readInt(u32, pair.recv[0..4], .big);
                    if (len != self.payload.len) {
                        self.failPair(pair);
                        return true;
                    }
                }
            }
            const body = pair.recv[4..expected];
            if (!std.mem.eql(u8, body, self.payload)) {
                self.failPair(pair);
                return true;
            }
            const now = common.now_ns(io);
            const sample_index = pair.sample_offset + pair.rounds;
            if (sample_index < self.samples.len) {
                self.samples[sample_index] = common.elapsed_ns(pair.round_started_ns, now);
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
        return progressed;
    }
};

fn close_connected(pairs: *[common.max_pairs]Pair, count: usize) void {
    for (pairs[0..count]) |pair| {
        if (pair.fd >= 0) zix_common.socket_impl.close(pair.fd);
    }
}

pub fn run_tcp_echo(
    io: std.Io,
    spec: common.Spec,
    samples: []u64,
) anyerror!common.RunResult {
    if (comptime builtin.os.tag == .linux) {
        return run_tcp_echo_linux(io, spec, samples);
    } else {
        return error.ZixIoUringUnavailable;
    }
}

fn run_tcp_echo_linux(
    io: std.Io,
    spec: common.Spec,
    samples: []u64,
) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const run_entry_ns = common.now_ns(io);
    var payload: [common.max_payload]u8 = undefined;
    common.fill_payload(payload[0..spec.payload_len], spec.seed);
    var frame: [common.max_payload + 4]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], @intCast(spec.payload_len), .big);
    @memcpy(frame[4..][0..spec.payload_len], payload[0..spec.payload_len]);
    const frame_slice = frame[0 .. 4 + spec.payload_len];

    var pairs: [common.max_pairs]Pair = undefined;
    var attempt: usize = 0;
    var connected: usize = 0;
    var ready = false;
    while (attempt < zix_common.max_bind_attempts and !ready) : (attempt += 1) {
        if (attempt > 0) zix_common.clear_server_error();
        const port = zix_common.free_port(io, true) catch return error.ZixBindFailed;
        tcp_server.io = io;
        tcp_server.port = port;
        tcp_server.failed.store(false, .release);
        tcp_server.handler_failed.store(false, .release);
        const server_thread = std.Thread.spawn(.{}, server_main, .{&tcp_server}) catch {
            return error.ZixServerFailed;
        };
        server_thread.detach();
        var offset: usize = 0;
        var attempt_failed = false;
        for (0..active) |index| {
            var client_fd: ?std.posix.fd_t = null;
            while (client_fd == null) {
                if (zix_common.fallback_detected()) {
                    close_connected(&pairs, connected);
                    return error.ZixIoUringFallback;
                }
                if (common.deadline_exceeded(run_entry_ns, io)) {
                    close_connected(&pairs, connected);
                    return error.ZixTimeout;
                }
                if (tcp_server.failed.load(.acquire) or zix_common.server_error_logged()) {
                    attempt_failed = true;
                    break;
                }
                const candidate = zix_common.socket_impl.open_stream() catch {
                    close_connected(&pairs, connected);
                    return error.ZixSocketFailed;
                };
                zix_common.socket_impl.connect_loopback(
                    candidate,
                    port,
                    &tcp_server.failed,
                    run_entry_ns,
                    io,
                ) catch |err| {
                    zix_common.socket_impl.close(candidate);
                    switch (err) {
                        error.ZixIoUringFallback, error.ZixTimeout => {
                            close_connected(&pairs, connected);
                            return err;
                        },
                        error.ZixServerFailed => {
                            attempt_failed = true;
                            break;
                        },
                        else => {
                            std.Io.sleep(
                                io,
                                std.Io.Duration.fromMilliseconds(1),
                                .awake,
                            ) catch {};
                            continue;
                        },
                    }
                };
                client_fd = candidate;
            }
            if (attempt_failed) break;
            const quota = common.quota_for(index, active, spec.iterations);
            pairs[index] = .{
                .fd = client_fd.?,
                .quota = quota,
                .sample_offset = offset,
            };
            offset += quota;
            connected += 1;
        }
        if (!attempt_failed and connected == active) {
            ready = true;
        } else {
            close_connected(&pairs, connected);
            connected = 0;
        }
    }
    if (!ready) return error.ZixServerFailed;
    defer close_connected(&pairs, active);

    const work_start_ns = common.now_ns(io);
    const setup_ns = common.elapsed_ns(run_entry_ns, work_start_ns);
    var run = TcpRun{
        .io = io,
        .pairs = pairs[0..active],
        .frame = frame_slice,
        .payload = payload[0..spec.payload_len],
        .samples = samples,
    };
    for (run.pairs) |*pair| run.startRound(pair, common.now_ns(io));
    while (true) {
        if (zix_common.fallback_detected()) return error.ZixIoUringFallback;
        if (tcp_server.failed.load(.acquire) or zix_common.server_error_logged()) {
            return error.ZixServerFailed;
        }
        if (tcp_server.handler_failed.load(.acquire)) return error.ZixFrameHandlerFailed;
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
    if (tcp_server.failed.load(.acquire) or zix_common.server_error_logged()) {
        return error.ZixServerFailed;
    }
    if (tcp_server.handler_failed.load(.acquire)) return error.ZixFrameHandlerFailed;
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
