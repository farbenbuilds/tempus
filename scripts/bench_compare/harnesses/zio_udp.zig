//! zio.ev loopback UDP exchange workload.

const std = @import("std");
const zio = @import("zio");
const common = @import("common.zig");

const ev = zio.ev;
const os = zio.os;
const net = os.net;

const bit_sr: u8 = 1;
const bit_ss: u8 = 2;
const bit_cr: u8 = 4;
const bit_cs: u8 = 8;

pub fn run_udp_exchange(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = UdpExchange;
    var loop: ev.Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .payload_len = spec.payload_len,
    };
    common.fill_payload(state.payload[0..spec.payload_len], spec.seed);
    const any_addr = net.sockaddr.in{
        .family = net.AF.INET,
        .port = 0,
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = @splat(0),
    };
    const addr_len: net.socklen_t = @sizeOf(net.sockaddr.in);
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
            .server_addr = any_addr,
            .client_addr = any_addr,
        };
        slot.server_fd = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = true });
        slot.server_ready = true;
        var saddr = any_addr;
        var slen: net.socklen_t = addr_len;
        try net.bind(slot.server_fd, @ptrCast(&saddr), addr_len);
        try net.getsockname(slot.server_fd, @ptrCast(&saddr), &slen);
        slot.server_addr = saddr;
        slot.client_fd = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = true });
        slot.client_ready = true;
        var caddr = any_addr;
        var clen: net.socklen_t = addr_len;
        try net.bind(slot.client_fd, @ptrCast(&caddr), addr_len);
        try net.getsockname(slot.client_fd, @ptrCast(&caddr), &clen);
        slot.client_addr = caddr;
        state.start_server(slot);
        state.start_client_round(slot);
    }
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (!state.all_done()) {
        try loop.poll(.zero);
        steps += 1;
        if (steps % 64 == 0) {
            if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
            common.yield_best_effort();
        }
    }
    return .{
        .outcome = .{
            .completed = state.completed,
            .bytes = state.bytes,
            .failures = state.failures,
        },
        .sample_count = state.sample_count,
    };
}

const UdpExchange = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        server_fd: net.fd_t = undefined,
        client_fd: net.fd_t = undefined,
        server_addr: net.sockaddr.in = undefined,
        client_addr: net.sockaddr.in = undefined,
        server_ready: bool = false,
        client_ready: bool = false,
        server_recv: ev.NetRecvFrom = undefined,
        server_send: ev.NetSendTo = undefined,
        client_recv: ev.NetRecvFrom = undefined,
        client_send: ev.NetSendTo = undefined,
        close_server: ev.NetClose = undefined,
        close_client: ev.NetClose = undefined,
        server_recv_iov: [1]os.iovec = undefined,
        server_send_iov: [1]os.iovec_const = undefined,
        client_recv_iov: [1]os.iovec = undefined,
        client_send_iov: [1]os.iovec_const = undefined,
        server_peer: net.sockaddr.in = undefined,
        client_peer: net.sockaddr.in = undefined,
        server_peer_len: net.socklen_t = @sizeOf(net.sockaddr.in),
        client_peer_len: net.socklen_t = @sizeOf(net.sockaddr.in),
        active_mask: u8 = 0,
        closes_pending: usize = 0,
        quota: u32 = 0,
        rounds: u32 = 0,
        round_started_ns: u64 = 0,
        send_needed: bool = false,
        finishing: bool = false,
        closing: bool = false,
        server_buf: [common.max_payload]u8 = undefined,
        client_buf: [common.max_payload]u8 = undefined,
    };

    loop: *ev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,
    payload_len: usize,
    payload: [common.max_payload]u8 = undefined,
    slots: [common.max_pairs]Slot = undefined,

    fn fail_pair(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        self.failures += 1;
        self.finish_pair(slot);
    }

    fn finish_pair(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.finishing = true;
        if (slot.active_mask & bit_sr != 0) self.loop.cancel(&slot.server_recv.c);
        if (slot.active_mask & bit_ss != 0) self.loop.cancel(&slot.server_send.c);
        if (slot.active_mask & bit_cr != 0) self.loop.cancel(&slot.client_recv.c);
        if (slot.active_mask & bit_cs != 0) self.loop.cancel(&slot.client_send.c);
        self.maybe_close(slot);
    }

    fn maybe_close(self: *Self, slot: *Slot) void {
        if (!slot.finishing or slot.closing or slot.active_mask != 0) return;
        slot.closing = true;
        if (slot.server_ready) {
            slot.closes_pending += 1;
            slot.close_server = ev.NetClose.init(slot.server_fd);
            slot.close_server.c.callback = on_close_server;
            slot.close_server.c.userdata = slot;
            self.loop.add(&slot.close_server.c);
        }
        if (slot.client_ready) {
            slot.closes_pending += 1;
            slot.close_client = ev.NetClose.init(slot.client_fd);
            slot.close_client.c.callback = on_close_client;
            slot.close_client.c.userdata = slot;
            self.loop.add(&slot.close_client.c);
        }
    }

    fn all_done(self: *Self) bool {
        for (self.slots[0..self.active]) |slot| {
            if (!slot.finishing or !slot.closing or slot.closes_pending != 0) return false;
        }
        return true;
    }

    fn start_server(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        if ((slot.active_mask & (bit_sr | bit_ss)) != 0) return;
        slot.server_recv = ev.NetRecvFrom.init(
            slot.server_fd,
            .fromSlice(slot.server_buf[0..self.payload_len], &slot.server_recv_iov),
            .{},
            @ptrCast(&slot.server_peer),
            &slot.server_peer_len,
        );
        slot.server_recv.c.callback = on_server_recv;
        slot.server_recv.c.userdata = slot;
        slot.active_mask |= bit_sr;
        self.loop.add(&slot.server_recv.c);
    }

    fn start_client_round(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.send_needed = true;
        slot.round_started_ns = common.now_ns(self.io);
        self.pump_client(slot);
    }

    fn pump_client(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        if ((slot.active_mask & bit_cr) == 0) {
            slot.client_recv = ev.NetRecvFrom.init(
                slot.client_fd,
                .fromSlice(slot.client_buf[0..self.payload_len], &slot.client_recv_iov),
                .{},
                @ptrCast(&slot.client_peer),
                &slot.client_peer_len,
            );
            slot.client_recv.c.callback = on_client_recv;
            slot.client_recv.c.userdata = slot;
            slot.active_mask |= bit_cr;
            self.loop.add(&slot.client_recv.c);
        }
        if (!slot.send_needed or (slot.active_mask & bit_cs) != 0) return;
        slot.client_send = ev.NetSendTo.init(
            slot.client_fd,
            .fromSlice(self.payload[0..self.payload_len], &slot.client_send_iov),
            .{},
            @ptrCast(&slot.server_addr),
            @sizeOf(net.sockaddr.in),
        );
        slot.client_send.c.callback = on_client_send;
        slot.client_send.c.userdata = slot;
        slot.active_mask |= bit_cs;
        slot.send_needed = false;
        self.loop.add(&slot.client_send.c);
    }

    fn on_server_recv(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const received = slot.server_recv.getResult() catch {
            slot.active_mask &= ~bit_sr;
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        slot.active_mask &= ~bit_sr;
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (received != self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        self.bytes += received;
        slot.server_send = ev.NetSendTo.init(
            slot.server_fd,
            .fromSlice(slot.server_buf[0..received], &slot.server_send_iov),
            .{},
            @ptrCast(&slot.client_addr),
            @sizeOf(net.sockaddr.in),
        );
        slot.server_send.c.callback = on_server_send;
        slot.server_send.c.userdata = slot;
        slot.active_mask |= bit_ss;
        self.loop.add(&slot.server_send.c);
    }

    fn on_server_send(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const written = slot.server_send.getResult() catch {
            slot.active_mask &= ~bit_ss;
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        slot.active_mask &= ~bit_ss;
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (written != self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        self.start_server(slot);
    }

    fn on_client_send(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const written = slot.client_send.getResult() catch {
            slot.active_mask &= ~bit_cs;
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        slot.active_mask &= ~bit_cs;
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (written != self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        self.pump_client(slot);
    }

    fn on_client_recv(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const received = slot.client_recv.getResult() catch {
            slot.active_mask &= ~bit_cr;
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        slot.active_mask &= ~bit_cr;
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (received != self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        if (!std.mem.eql(
            u8,
            slot.client_buf[0..self.payload_len],
            self.payload[0..self.payload_len],
        )) {
            self.failures += 1;
        }
        self.bytes += received;
        self.completed += 1;
        slot.rounds += 1;
        const now = common.now_ns(self.io);
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.round_started_ns, now),
        );
        if (slot.rounds >= slot.quota) {
            self.finish_pair(slot);
            return;
        }
        self.start_client_round(slot);
    }

    fn on_close_server(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.close_server.getResult()) |_| {} else |_| slot.state.failures += 1;
        slot.closes_pending -= 1;
    }

    fn on_close_client(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.close_client.getResult()) |_| {} else |_| slot.state.failures += 1;
        slot.closes_pending -= 1;
    }
};
