//! Shared platform contract types and pure Linux backend selection policy.
//!
//! Layouts are fixed here so Linux, BSD/macOS, and Windows backends share the
//! same ready-event and user-data encoding without platform-specific structs.

const std = @import("std");
const errors = @import("../error.zig");
const loop = @import("../loop.zig");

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
    reserved: u5 = 0,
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
    reserved: u4 = 0,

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

    pub fn has_baseline(self: RingCapabilities) bool {
        return (@backingInt(self) & baseline_mask) == baseline_mask;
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
            .ready => if (capabilities.has_baseline()) .io_uring else .epoll,
            .unavailable, .blocked, .missing_baseline => .epoll,
            .resource_exhausted => error.OutOfMemory,
            .unexpected => error.Os,
        },
        .force_io_uring => switch (setup_status) {
            .ready => if (capabilities.has_baseline()) .io_uring else error.NotSupported,
            .unavailable, .missing_baseline => error.NotSupported,
            .blocked => error.AccessDenied,
            .resource_exhausted => error.OutOfMemory,
            .unexpected => error.Os,
        },
    };
}

/// Kernel user-data tag stored in the top byte of a completion token.
pub const UserDataTag = enum(u8) {
    wake = 0,
    timeout = 1,
    oneshot = 2,
    cancel = 3,
    multishot = 4,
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
    }
}
