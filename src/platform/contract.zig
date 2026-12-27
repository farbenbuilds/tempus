//! Shared platform contract types and pure Linux backend selection policy.
//!
//! Layouts are fixed here so Linux, BSD/macOS, and Windows backends share the
//! same ready-event and user-data encoding without platform-specific structs.

const std = @import("std");
const errors = @import("../core/error.zig");
const loop = @import("../loop/loop.zig");

/// Poll interest bits stored in one byte for kernel and backend registration.
pub const Interest = packed struct(u8) {
    readable: bool = false,
    writable: bool = false,
    oneshot: bool = false,
    error_event: bool = false,
    hangup: bool = false,
    rdhup: bool = false,
    reserved: u2 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Interest) == 1);
    std.debug.assert(@backingInt(Interest{}) == 0);
}

/// Ready-event outcome flags stored in one byte of the fixed ready record.
pub const ReadyFlags = packed struct(u8) {
    canceled: bool = false,
    more: bool = false,
    buffer_selected: bool = false,
    datagram_truncated: bool = false,
    reserved: u4 = 0,
};

comptime {
    std.debug.assert(@sizeOf(ReadyFlags) == 1);
    std.debug.assert(@backingInt(ReadyFlags{}) == 0);
}

/// Ready-event record with a fixed 16-byte ABI-friendly layout.
pub const ReadyEvent = extern struct {
    token: u64 align(8) = 0,
    interest: u8 = 0,
    flags: u8 = 0,
    reserved: u16 = 0,
    result_code: i32 = 0,

    pub fn get_interest(self: ReadyEvent) Interest {
        return @fromBackingInt(self.interest);
    }

    pub fn set_interest(self: *ReadyEvent, value: Interest) void {
        self.interest = @backingInt(value);
    }

    pub fn get_flags(self: ReadyEvent) ReadyFlags {
        return @fromBackingInt(self.flags);
    }

    pub fn set_flags(self: *ReadyEvent, value: ReadyFlags) void {
        self.flags = @backingInt(value);
    }
};

comptime {
    std.debug.assert(@sizeOf(ReadyEvent) == 16);
    std.debug.assert(@alignOf(ReadyEvent) == 8);
    std.debug.assert(@offsetOf(ReadyEvent, "token") == 0);
    std.debug.assert(@offsetOf(ReadyEvent, "interest") == 8);
    std.debug.assert(@offsetOf(ReadyEvent, "flags") == 9);
    std.debug.assert(@offsetOf(ReadyEvent, "reserved") == 10);
    std.debug.assert(@offsetOf(ReadyEvent, "result_code") == 12);
}

/// Portable IPv4 endpoint with host-order port and address bits.
pub const Endpoint = struct {
    port: u16 = 0,
    addr: u32 = loopback_addr,

    pub const loopback_addr: u32 = 0x7f00_0001;
    pub const any_addr: u32 = 0;

    pub fn loopback(port: u16) Endpoint {
        return .{ .port = port, .addr = loopback_addr };
    }

    pub fn any(port: u16) Endpoint {
        return .{ .port = port, .addr = any_addr };
    }

    pub fn eql(a: Endpoint, b: Endpoint) bool {
        return a.port == b.port and a.addr == b.addr;
    }
};

/// Compile-time selected polling backend family.
pub const BackendKind = enum(u8) {
    io_uring = 0,
    epoll = 1,
    kqueue = 2,
    iocp = 3,
    fake = 4,
};

/// Caller preference for Linux backend selection at loop initialization.
pub const LinuxBackendPreference = enum(u8) {
    auto = 0,
    force_io_uring = 1,
    force_epoll = 2,
};

/// Probed io_uring opcode support; optional features never imply baseline.
pub const RingCapabilities = packed struct(u16) {
    poll_add: bool = false,
    timeout: bool = false,
    async_cancel: bool = false,
    accept: bool = false,
    connect: bool = false,
    send_recv: bool = false,
    read_write: bool = false,
    multishot_accept: bool = false,
    multishot_recv: bool = false,
    provided_buffers: bool = false,
    registered_files: bool = false,
    registered_buffers: bool = false,
    sendmsg: bool = false,
    recvmsg: bool = false,
    reserved: u2 = 0,

    pub const baseline_mask: u16 = blk: {
        const baseline: @This() = .{
            .poll_add = true,
            .timeout = true,
            .async_cancel = true,
            .accept = true,
            .connect = true,
            .send_recv = true,
            .read_write = true,
        };
        break :blk @backingInt(baseline);
    };

    pub const ring_core_mask: u16 = blk: {
        const core: @This() = .{
            .poll_add = true,
            .timeout = true,
            .async_cancel = true,
            .read_write = true,
        };
        break :blk @backingInt(core);
    };

    pub fn has_baseline(self: RingCapabilities) bool {
        return (@backingInt(self) & baseline_mask) == baseline_mask;
    }

    pub fn has_ring_core(self: RingCapabilities) bool {
        return (@backingInt(self) & ring_core_mask) == ring_core_mask;
    }
};

comptime {
    std.debug.assert(@sizeOf(RingCapabilities) == 2);
    std.debug.assert(RingCapabilities.baseline_mask == 0x007f);
}

/// Result category from the initial io_uring setup and opcode probe.
pub const RingSetupStatus = enum(u8) {
    ready = 0,
    unavailable = 1,
    blocked = 2,
    missing_baseline = 3,
    resource_exhausted = 4,
    unexpected = 5,
};

/// Pure init-time selection; forced io_uring never falls back to epoll.
pub fn decide_linux_backend(
    preference: LinuxBackendPreference,
    setup_status: RingSetupStatus,
    capabilities: RingCapabilities,
) errors.Error!BackendKind {
    return switch (preference) {
        .force_epoll => .epoll,
        .auto => switch (setup_status) {
            .ready => if (capabilities.has_ring_core()) .io_uring else .epoll,
            .unavailable, .blocked, .missing_baseline => .epoll,
            .resource_exhausted => error.OutOfMemory,
            .unexpected => error.Os,
        },
        .force_io_uring => switch (setup_status) {
            .ready => if (capabilities.has_ring_core()) .io_uring else error.NotSupported,
            .unavailable, .missing_baseline => error.NotSupported,
            .blocked => error.AccessDenied,
            .resource_exhausted => error.OutOfMemory,
            .unexpected => error.Os,
        },
    };
}

/// 64-bit loop token namespaces shared by operation, observer, and stream drivers.
///
/// Bits 63 and 62 select the driver namespace, bits 61..32 hold the generation,
/// and bits 31..0 hold the slot index. The stream wait flag splits its index
/// space inside the low word. Every encoding and decoder uses this layout.
pub const TokenNamespace = struct {
    pub const observer_flag: u64 = 1 << 63;
    pub const stream_flag: u64 = 1 << 62;
    pub const namespace_mask: u64 = observer_flag | stream_flag;
    pub const wait_flag: u64 = 1 << 31;
    pub const generation_shift: u6 = 32;
    pub const generation_max: u32 = 0x3fff_ffff;
    pub const index_mask: u64 = 0xffff_ffff;

    pub const Decoded = struct {
        index: u32,
        generation: u32,
    };

    pub fn encode(namespace_flag: u64, index: u32, generation: u32) u64 {
        std.debug.assert(namespace_flag == 0 or namespace_flag == observer_flag or
            namespace_flag == stream_flag);
        std.debug.assert(generation != 0);
        std.debug.assert(generation <= generation_max);
        return namespace_flag | (@as(u64, generation) << generation_shift) | @as(u64, index);
    }

    pub fn decode(namespace_flag: u64, raw: u64) ?Decoded {
        std.debug.assert(namespace_flag == 0 or namespace_flag == observer_flag or
            namespace_flag == stream_flag);
        if ((raw & namespace_mask) != namespace_flag) return null;
        const generation: u32 = @truncate((raw >> generation_shift) & generation_max);
        if (generation == 0) return null;
        return .{ .index = @truncate(raw & index_mask), .generation = generation };
    }

    pub fn namespace_bits(raw: u64) u64 {
        return raw & namespace_mask;
    }
};

comptime {
    const generation_bits: u64 = @as(u64, TokenNamespace.generation_max) <<
        TokenNamespace.generation_shift;
    std.debug.assert(TokenNamespace.observer_flag == 0x8000_0000_0000_0000);
    std.debug.assert(TokenNamespace.stream_flag == 0x4000_0000_0000_0000);
    std.debug.assert(TokenNamespace.namespace_mask == 0xc000_0000_0000_0000);
    std.debug.assert(TokenNamespace.wait_flag == 0x0000_0000_8000_0000);
    std.debug.assert(TokenNamespace.generation_max == 0x3fff_ffff);
    std.debug.assert((generation_bits & TokenNamespace.namespace_mask) == 0);
    std.debug.assert((generation_bits & TokenNamespace.index_mask) == 0);
    std.debug.assert((TokenNamespace.wait_flag & TokenNamespace.namespace_mask) == 0);
    std.debug.assert((TokenNamespace.wait_flag & TokenNamespace.index_mask) ==
        TokenNamespace.wait_flag);
    std.debug.assert(TokenNamespace.observer_flag != TokenNamespace.stream_flag);
}

/// Socket operation kinds used to query per-kind direct backend capabilities.
pub const StreamOp = enum(u8) {
    accept = 0,
    connect = 1,
    send = 2,
    recv = 3,
    sendmsg = 4,
    recvmsg = 5,
};

/// Kernel user-data tag stored in the top byte of a completion token.
pub const UserDataTag = enum(u8) {
    wake = 0,
    timeout = 1,
    oneshot = 2,
    cancel = 3,
    multishot = 4,
};

/// Direct datagram receive submission outcome: pending completion or an
/// immediate synchronous truncated result that needs no completion packet.
pub const DatagramSubmitOutcome = enum(u8) {
    pending = 0,
    immediate_truncated = 1,
};

/// Packs slot index, generation, and tag into one 64-bit user_data word.
pub const UserData = struct {
    pub const Decoded = struct {
        index: u24,
        generation: u32,
        tag: UserDataTag,
    };

    pub fn encode(index: u24, generation: u32, tag: UserDataTag) u64 {
        const tag_bits: u64 = @as(u64, @backingInt(tag)) << 56;
        return @as(u64, index) | (@as(u64, generation) << 24) | tag_bits;
    }

    pub fn decode(raw: u64) ?Decoded {
        const tag_bits: u8 = @truncate(raw >> 56);
        if (tag_bits > @as(u8, @backingInt(UserDataTag.multishot))) return null;
        const index: u24 = @truncate(raw);
        const generation: u32 = @truncate(raw >> 24);
        const tag: UserDataTag = @fromBackingInt(tag_bits);
        return .{ .index = index, .generation = generation, .tag = tag };
    }
};

/// Shared dense-slot identity with a generation tag. Generation 0 is always invalid.
pub const RegistrationId = extern struct {
    index: u32 = invalid_index,
    generation: u32 = invalid_generation,

    pub const invalid_index: u32 = std.math.maxInt(u32);

    pub const invalid_generation: u32 = 0;

    pub const invalid: RegistrationId = .{};

    pub fn is_valid(self: RegistrationId) bool {
        return self.index != invalid_index and self.generation != invalid_generation;
    }

    pub fn eql(a: RegistrationId, b: RegistrationId) bool {
        return a.index == b.index and a.generation == b.generation;
    }

    /// Wraps past zero so a released slot never collides with the unused sentinel.
    pub fn next_generation(current: u32) u32 {
        const next = current +% 1;
        return if (next == invalid_generation) 1 else next;
    }
};

comptime {
    std.debug.assert(@sizeOf(RegistrationId) == 8);
    std.debug.assert(@alignOf(RegistrationId) == 4);
    std.debug.assert(@offsetOf(RegistrationId, "index") == 0);
    std.debug.assert(@offsetOf(RegistrationId, "generation") == 4);
}

const TestClock = struct {
    pub fn now(_: *const TestClock) u64 {
        return 0;
    }
};

/// Comptime verification that a backend satisfies the loop backend contract.
pub fn validate_backend(comptime Backend: type) void {
    comptime {
        _ = loop.LoopType(Backend, *TestClock);
        switch (@typeInfo(Backend)) {
            .@"struct" => {},
            else => @compileError("loop Backend must be a struct type"),
        }
        if (!@hasDecl(Backend, "Event")) @compileError("loop Backend must declare Event");
        if (!@hasDecl(Backend, "init")) @compileError("loop Backend must declare init");
        if (!@hasDecl(Backend, "deinit")) @compileError("loop Backend must declare deinit");
        if (!@hasDecl(Backend, "poll")) @compileError("loop Backend must declare poll");
        if (!@hasDecl(Backend, "wake")) @compileError("loop Backend must declare wake");

        const Event: type = Backend.Event;
        switch (@typeInfo(Event)) {
            .@"struct" => {},
            else => @compileError("loop Backend.Event must be a struct type"),
        }

        const init_info = switch (@typeInfo(@TypeOf(Backend.init))) {
            .@"fn" => |info| info,
            else => @compileError("loop Backend.init must be a function"),
        };
        if (init_info.param_types.len != 1) @compileError("loop Backend.init must take one parameter");
        const init_arg = init_info.param_types[0] orelse @compileError("loop Backend.init must be concrete");
        if (init_arg != std.mem.Allocator) @compileError("loop Backend.init must take Allocator");
        const init_return = init_info.return_type orelse @compileError("loop Backend.init must be concrete");
        const init_payload = switch (@typeInfo(init_return)) {
            .error_union => |info| info.payload,
            else => @compileError("loop Backend.init must return an error union"),
        };
        if (init_payload != Backend) @compileError("loop Backend.init must return Backend");

        const deinit_info = switch (@typeInfo(@TypeOf(Backend.deinit))) {
            .@"fn" => |info| info,
            else => @compileError("loop Backend.deinit must be a function"),
        };
        if (deinit_info.param_types.len != 1) @compileError("loop Backend.deinit must take one parameter");
        const deinit_arg = deinit_info.param_types[0] orelse @compileError("loop Backend.deinit must be concrete");
        if (deinit_arg != *Backend) @compileError("loop Backend.deinit must take *Backend");
        const deinit_return = deinit_info.return_type orelse @compileError("loop Backend.deinit must be concrete");
        if (deinit_return != void) @compileError("loop Backend.deinit must return void");

        const poll_info = switch (@typeInfo(@TypeOf(Backend.poll))) {
            .@"fn" => |info| info,
            else => @compileError("loop Backend.poll must be a function"),
        };
        if (poll_info.param_types.len != 2) @compileError("loop Backend.poll must take two parameters");
        const poll_backend = poll_info.param_types[0] orelse @compileError("loop Backend.poll must be concrete");
        if (poll_backend != *Backend) @compileError("loop Backend.poll must take *Backend");
        const poll_timeout = poll_info.param_types[1] orelse @compileError("loop Backend.poll must be concrete");
        if (poll_timeout != ?u64) @compileError("loop Backend.poll must take ?u64");
        const poll_return = poll_info.return_type orelse @compileError("loop Backend.poll must be concrete");
        const poll_payload = switch (@typeInfo(poll_return)) {
            .error_union => |info| info.payload,
            else => @compileError("loop Backend.poll must return an error union"),
        };
        if (poll_payload != []const Event) @compileError("loop Backend.poll must return []const Event");

        const wake_info = switch (@typeInfo(@TypeOf(Backend.wake))) {
            .@"fn" => |info| info,
            else => @compileError("loop Backend.wake must be a function"),
        };
        if (wake_info.param_types.len != 1) @compileError("loop Backend.wake must take one parameter");
        const wake_arg = wake_info.param_types[0] orelse @compileError("loop Backend.wake must be concrete");
        if (wake_arg != *Backend) @compileError("loop Backend.wake must take *Backend");
        const wake_return = wake_info.return_type orelse @compileError("loop Backend.wake must be concrete");
        if (wake_return != void) @compileError("loop Backend.wake must return void");

        // The low-level io_uring ring shares submit_write naming but is not a loop op driver.
        const is_low_level_ring = @hasDecl(Backend, "submit_poll_add");
        const has_any_ops = @hasDecl(Backend, "Fd") or @hasDecl(Backend, "Interest") or
            @hasDecl(Backend, "watch_fd") or @hasDecl(Backend, "submit_write") or
            @hasDecl(Backend, "cancel_token") or @hasDecl(Backend, "finish_token") or
            @hasDecl(Backend, "event_result");
        if (has_any_ops and !is_low_level_ring) {
            if (!@hasDecl(Backend, "Fd")) @compileError("loop Backend ops must declare Fd");
            if (!@hasDecl(Backend, "Interest")) @compileError("loop Backend ops must declare Interest");
            if (!@hasDecl(Backend, "watch_fd")) @compileError("loop Backend ops must declare watch_fd");
            if (!@hasDecl(Backend, "submit_read")) @compileError("loop Backend ops must declare submit_read");
            if (!@hasDecl(Backend, "cancel_token")) @compileError("loop Backend ops must declare cancel_token");
            if (!@hasDecl(Backend, "finish_token")) @compileError("loop Backend ops must declare finish_token");
            if (!@hasDecl(Backend, "event_result")) @compileError("loop Backend ops must declare event_result");
            if (!@hasDecl(Backend, "poll_event_limit")) {
                @compileError("loop Backend ops must declare poll_event_limit");
            }
            const FdType: type = Backend.Fd;
            const InterestType: type = Backend.Interest;
            if (@TypeOf(Backend.watch_fd) != fn (*Backend, FdType, InterestType, u64) errors.Error!void) {
                @compileError("loop Backend.watch_fd has the wrong signature");
            }
            if (@TypeOf(Backend.submit_read) != fn (*Backend, FdType, []u8, u64, u64) errors.Error!void) {
                @compileError("loop Backend.submit_read has the wrong signature");
            }
            if (@hasDecl(Backend, "submit_write")) {
                if (@TypeOf(Backend.submit_write) != fn (*Backend, FdType, []const u8, u64, u64) errors.Error!void) {
                    @compileError("loop Backend.submit_write has the wrong signature");
                }
            }
            if (@TypeOf(Backend.cancel_token) != fn (*Backend, u64) errors.Error!void) {
                @compileError("loop Backend.cancel_token has the wrong signature");
            }
            if (@TypeOf(Backend.finish_token) != fn (*Backend, u64) errors.Error!void) {
                @compileError("loop Backend.finish_token has the wrong signature");
            }
            if (@TypeOf(Backend.event_result) != fn (*const Backend, Event) errors.Result) {
                @compileError("loop Backend.event_result has the wrong signature");
            }
            if (@TypeOf(Backend.poll_event_limit) != fn (*const Backend) u32) {
                @compileError("loop Backend.poll_event_limit has the wrong signature");
            }
        }
    }
}

/// Comptime verification of the full registration and control surface shared
/// by the Linux, kqueue, and IOCP backends.
pub fn validate_full_backend(comptime Backend: type) void {
    comptime {
        validate_backend(Backend);
        if (!@hasDecl(Backend, "Config")) @compileError("full backend must declare Config");
        if (!@hasDecl(Backend, "init_with_config")) @compileError("full backend must declare init_with_config");
        if (!@hasDecl(Backend, "register_fd")) @compileError("full backend must declare register_fd");
        if (!@hasDecl(Backend, "update_fd")) @compileError("full backend must declare update_fd");
        if (!@hasDecl(Backend, "unregister_fd")) @compileError("full backend must declare unregister_fd");
        if (!@hasDecl(Backend, "cancel")) @compileError("full backend must declare cancel");
        if (!@hasDecl(Backend, "close_fd_after_unregister")) {
            @compileError("full backend must declare close_fd_after_unregister");
        }
        if (!@hasDecl(Backend, "active_count")) @compileError("full backend must declare active_count");
        if (!@hasDecl(Backend, "pending_cancel_count")) {
            @compileError("full backend must declare pending_cancel_count");
        }
        if (!@hasDecl(Backend, "active_kind")) @compileError("full backend must declare active_kind");

        const ConfigType: type = Backend.Config;
        if (@TypeOf(Backend.init_with_config) != fn (std.mem.Allocator, ConfigType) errors.Error!Backend) {
            @compileError("full backend init_with_config has the wrong signature");
        }
        const FdType: type = Backend.Fd;
        const InterestType: type = Backend.Interest;
        const register_info = @typeInfo(@TypeOf(Backend.register_fd)).@"fn";
        const register_return = register_info.return_type orelse @compileError("register_fd return missing");
        const register_payload = switch (@typeInfo(register_return)) {
            .error_union => |info| info.payload,
            else => @compileError("register_fd must return an error union"),
        };
        if (@TypeOf(Backend.register_fd) != fn (*Backend, FdType, InterestType, u64) errors.Error!register_payload) {
            @compileError("full backend register_fd has the wrong signature");
        }
        if (@TypeOf(Backend.update_fd) != fn (*Backend, register_payload, InterestType) errors.Error!void) {
            @compileError("full backend update_fd has the wrong signature");
        }
        if (@TypeOf(Backend.unregister_fd) != fn (*Backend, register_payload) errors.Error!void) {
            @compileError("full backend unregister_fd has the wrong signature");
        }
        if (@TypeOf(Backend.cancel) != fn (*Backend, register_payload) errors.Error!void) {
            @compileError("full backend cancel has the wrong signature");
        }
        if (@TypeOf(Backend.close_fd_after_unregister) != fn (*Backend, register_payload, FdType) errors.Error!void) {
            @compileError("full backend close_fd_after_unregister has the wrong signature");
        }
        if (@TypeOf(Backend.active_count) != fn (*const Backend) u32) {
            @compileError("full backend active_count has the wrong signature");
        }
        if (@TypeOf(Backend.pending_cancel_count) != fn (*const Backend) u32) {
            @compileError("full backend pending_cancel_count has the wrong signature");
        }
        if (@TypeOf(Backend.active_kind) != fn (*const Backend) BackendKind) {
            @compileError("full backend active_kind has the wrong signature");
        }
    }
}
