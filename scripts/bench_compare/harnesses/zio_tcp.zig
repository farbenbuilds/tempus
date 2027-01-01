//! zio.ev loopback TCP echo workload.

const std = @import("std");
const zio = @import("zio");
const common = @import("common.zig");

const ev = zio.ev;
const os = zio.os;
const net = os.net;

const bit_cw: u8 = 1;
const bit_cr: u8 = 2;
const bit_sr: u8 = 4;
const bit_sw: u8 = 8;
const bit_accept: u8 = 16;
const bit_connect: u8 = 32;

pub fn run_tcp_echo(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = TcpEcho;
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
        };
        slot.listener_fd = try net.socket(.ipv4, .stream, .ip, .{ .nonblocking = true });
        slot.listener_ready = true;
        var bind_addr = any_addr;
        var bind_len: net.socklen_t = addr_len;
        try net.bind(slot.listener_fd, @ptrCast(&bind_addr), addr_len);
        try net.listen(slot.listener_fd, 8);
        try net.getsockname(slot.listener_fd, @ptrCast(&bind_addr), &bind_len);
        slot.server_addr = bind_addr;
        slot.client_fd = try net.socket(.ipv4, .stream, .ip, .{ .nonblocking = true });
        slot.client_ready = true;
        slot.accept = ev.NetAccept.init(slot.listener_fd, null, null);
        slot.accept.c.callback = State.on_accept;
        slot.accept.c.userdata = slot;
        mark_bit(slot, bit_accept);
        loop.add(&slot.accept.c);
        slot.connect = ev.NetConnect.init(slot.client_fd, @ptrCast(&slot.server_addr), addr_len);
        slot.connect.c.callback = State.on_connect;
        slot.connect.c.userdata = slot;
        mark_bit(slot, bit_connect);
        loop.add(&slot.connect.c);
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

fn mark_bit(slot: anytype, bit: u8) void {
    slot.active_mask |= bit;
}

fn clear_bit(slot: anytype, bit: u8) void {
    slot.active_mask &= ~bit;
}

const TcpEcho = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        listener_fd: net.fd_t = undefined,
        client_fd: net.fd_t = undefined,
        server_fd: net.fd_t = undefined,
        server_addr: net.sockaddr.in = undefined,
        listener_ready: bool = false,
        client_ready: bool = false,
        server_ready: bool = false,
        accept: ev.NetAccept = undefined,
        connect: ev.NetConnect = undefined,
        client_write: ev.NetSend = undefined,
        client_read: ev.NetRecv = undefined,
        server_read: ev.NetRecv = undefined,
        server_write: ev.NetSend = undefined,
        close_listener: ev.NetClose = undefined,
        close_client: ev.NetClose = undefined,
        close_server: ev.NetClose = undefined,
        client_write_iov: [1]os.iovec_const = undefined,
        client_read_iov: [1]os.iovec = undefined,
        server_read_iov: [1]os.iovec = undefined,
        server_write_iov: [1]os.iovec_const = undefined,
        active_mask: u8 = 0,
        closes_pending: usize = 0,
        quota: u32 = 0,
        rounds: u32 = 0,
        client_write_offset: usize = 0,
        client_read_offset: usize = 0,
        server_read_offset: usize = 0,
        server_write_offset: usize = 0,
        round_started_ns: u64 = 0,
        finishing: bool = false,
        closing: bool = false,
        client_buf: [common.max_payload]u8 = undefined,
        server_buf: [common.max_payload]u8 = undefined,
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
        self.cancel_pending(slot);
        self.maybe_close(slot);
    }

    fn cancel_pending(self: *Self, slot: *Slot) void {
        if (slot.active_mask & bit_cw != 0) self.loop.cancel(&slot.client_write.c);
        if (slot.active_mask & bit_cr != 0) self.loop.cancel(&slot.client_read.c);
        if (slot.active_mask & bit_sr != 0) self.loop.cancel(&slot.server_read.c);
        if (slot.active_mask & bit_sw != 0) self.loop.cancel(&slot.server_write.c);
        if (slot.active_mask & bit_accept != 0) self.loop.cancel(&slot.accept.c);
        if (slot.active_mask & bit_connect != 0) self.loop.cancel(&slot.connect.c);
    }

    fn maybe_close(self: *Self, slot: *Slot) void {
        if (!slot.finishing or slot.closing or slot.active_mask != 0) return;
        slot.closing = true;
        if (slot.listener_ready) {
            slot.closes_pending += 1;
            slot.close_listener = ev.NetClose.init(slot.listener_fd);
            slot.close_listener.c.callback = on_close_listener;
            slot.close_listener.c.userdata = slot;
            self.loop.add(&slot.close_listener.c);
        }
        if (slot.client_ready) {
            slot.closes_pending += 1;
            slot.close_client = ev.NetClose.init(slot.client_fd);
            slot.close_client.c.callback = on_close_client;
            slot.close_client.c.userdata = slot;
            self.loop.add(&slot.close_client.c);
        }
        if (slot.server_ready) {
            slot.closes_pending += 1;
            slot.close_server = ev.NetClose.init(slot.server_fd);
            slot.close_server.c.callback = on_close_server;
            slot.close_server.c.userdata = slot;
            self.loop.add(&slot.close_server.c);
        }
    }

    fn all_done(self: *Self) bool {
        for (self.slots[0..self.active]) |slot| {
            if (!slot.finishing or !slot.closing or slot.closes_pending != 0) return false;
        }
        return true;
    }

    fn start_client_round(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.round_started_ns = common.now_ns(self.io);
        slot.client_write_offset = 0;
        self.start_client_write(slot);
    }

    fn start_client_write(self: *Self, slot: *Slot) void {
        const data = self.payload[slot.client_write_offset..self.payload_len];
        slot.client_write = ev.NetSend.init(
            slot.client_fd,
            .fromSlice(data, &slot.client_write_iov),
            .{},
        );
        slot.client_write.c.callback = on_client_write_cb;
        slot.client_write.c.userdata = slot;
        mark_bit(slot, bit_cw);
        self.loop.add(&slot.client_write.c);
    }

    fn start_client_read(self: *Self, slot: *Slot) void {
        const data = slot.client_buf[slot.client_read_offset..self.payload_len];
        slot.client_read = ev.NetRecv.init(
            slot.client_fd,
            .fromSlice(data, &slot.client_read_iov),
            .{},
        );
        slot.client_read.c.callback = on_client_read_cb;
        slot.client_read.c.userdata = slot;
        mark_bit(slot, bit_cr);
        self.loop.add(&slot.client_read.c);
    }

    fn start_server_read(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.server_read_offset = 0;
        slot.server_read = ev.NetRecv.init(
            slot.server_fd,
            .fromSlice(slot.server_buf[0..self.payload_len], &slot.server_read_iov),
            .{},
        );
        slot.server_read.c.callback = on_server_read_cb;
        slot.server_read.c.userdata = slot;
        mark_bit(slot, bit_sr);
        self.loop.add(&slot.server_read.c);
    }

    fn start_server_write(self: *Self, slot: *Slot) void {
        slot.server_write_offset = 0;
        slot.server_write = ev.NetSend.init(
            slot.server_fd,
            .fromSlice(slot.server_buf[0..self.payload_len], &slot.server_write_iov),
            .{},
        );
        slot.server_write.c.callback = on_server_write_cb;
        slot.server_write.c.userdata = slot;
        mark_bit(slot, bit_sw);
        self.loop.add(&slot.server_write.c);
    }

    fn on_accept(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        clear_bit(slot, bit_accept);
        const accepted = slot.accept.getResult() catch {
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        slot.server_fd = accepted;
        slot.server_ready = true;
        self.start_server_read(slot);
    }

    fn on_connect(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        clear_bit(slot, bit_connect);
        slot.connect.getResult() catch {
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        self.start_client_round(slot);
    }

    fn on_client_write_cb(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const written = slot.client_write.getResult() catch {
            clear_bit(slot, bit_cw);
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        clear_bit(slot, bit_cw);
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (written == 0 or slot.client_write_offset + written > self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        slot.client_write_offset += written;
        if (slot.client_write_offset < self.payload_len) {
            self.start_client_write(slot);
            return;
        }
        self.bytes += self.payload_len;
        slot.client_read_offset = 0;
        self.start_client_read(slot);
    }

    fn on_client_read_cb(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const received = slot.client_read.getResult() catch {
            clear_bit(slot, bit_cr);
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        clear_bit(slot, bit_cr);
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (received == 0 or slot.client_read_offset + received > self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        slot.client_read_offset += received;
        self.bytes += received;
        if (slot.client_read_offset < self.payload_len) {
            self.start_client_read(slot);
            return;
        }
        if (!std.mem.eql(
            u8,
            slot.client_buf[0..self.payload_len],
            self.payload[0..self.payload_len],
        )) {
            self.failures += 1;
        }
        const now = common.now_ns(self.io);
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.round_started_ns, now),
        );
        self.completed += 1;
        slot.rounds += 1;
        if (slot.rounds >= slot.quota) {
            self.finish_pair(slot);
            return;
        }
        self.start_client_round(slot);
    }

    fn on_server_read_cb(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const received = slot.server_read.getResult() catch {
            clear_bit(slot, bit_sr);
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        clear_bit(slot, bit_sr);
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (received == 0 or slot.server_read_offset + received > self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        slot.server_read_offset += received;
        if (slot.server_read_offset < self.payload_len) {
            const data = slot.server_buf[slot.server_read_offset..self.payload_len];
            slot.server_read = ev.NetRecv.init(
                slot.server_fd,
                .fromSlice(data, &slot.server_read_iov),
                .{},
            );
            slot.server_read.c.callback = on_server_read_cb;
            slot.server_read.c.userdata = slot;
            mark_bit(slot, bit_sr);
            self.loop.add(&slot.server_read.c);
            return;
        }
        self.start_server_write(slot);
    }

    fn on_server_write_cb(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        const self = slot.state;
        const written = slot.server_write.getResult() catch {
            clear_bit(slot, bit_sw);
            if (!slot.finishing) {
                self.fail_pair(slot);
            } else {
                self.maybe_close(slot);
            }
            return;
        };
        clear_bit(slot, bit_sw);
        if (slot.finishing) {
            self.maybe_close(slot);
            return;
        }
        if (written == 0 or slot.server_write_offset + written > self.payload_len) {
            self.fail_pair(slot);
            return;
        }
        slot.server_write_offset += written;
        if (slot.server_write_offset < self.payload_len) {
            const data = slot.server_buf[slot.server_write_offset..self.payload_len];
            slot.server_write = ev.NetSend.init(
                slot.server_fd,
                .fromSlice(data, &slot.server_write_iov),
                .{},
            );
            slot.server_write.c.callback = on_server_write_cb;
            slot.server_write.c.userdata = slot;
            mark_bit(slot, bit_sw);
            self.loop.add(&slot.server_write.c);
            return;
        }
        self.start_server_read(slot);
    }

    fn on_close_listener(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.close_listener.getResult()) |_| {} else |_| slot.state.failures += 1;
        slot.closes_pending -= 1;
    }

    fn on_close_client(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.close_client.getResult()) |_| {} else |_| slot.state.failures += 1;
        slot.closes_pending -= 1;
    }

    fn on_close_server(_: *ev.Loop, c: *ev.Completion) void {
        const slot: *Slot = @ptrCast(@alignCast(c.userdata.?));
        if (slot.close_server.getResult()) |_| {} else |_| slot.state.failures += 1;
        slot.closes_pending -= 1;
    }
};
