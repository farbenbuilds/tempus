//! Asynchronous getaddrinfo/getnameinfo requests over the caller executor.
//!
//! Resolution always runs on the caller-supplied bounded executor. Native
//! addrinfo lists are copied into caller result capacity and freed on the
//! worker before the loop-thread completion, so no OS storage is retained at
//! callback. Tempus performs no per-request allocation.

const std = @import("std");
const errors = @import("../core/error.zig");
const request_mod = @import("../core/request.zig");
const work_mod = @import("../executor/work.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_dns = @import("../platform/dns.zig");

pub const Family = platform_dns.Family;
pub const SocketType = platform_dns.SocketType;
pub const Protocol = platform_dns.Protocol;
pub const Address = platform_dns.Address;
pub const AddrinfoOptions = platform_dns.AddrinfoOptions;
pub const NameinfoOptions = platform_dns.NameinfoOptions;
pub const max_name_len = platform_dns.max_name_len;
pub const max_service_len = platform_dns.max_service_len;

pub const Op = enum(u8) {
    getaddrinfo = 0,
    getnameinfo = 1,
};

pub const Callback = *const fn (*Request) void;

/// Caller-owned DNS request; keep it stable until its callback returns.
///
/// Host/service names, result address capacity, and nameinfo output buffers
/// stay borrowed until the loop-thread callback. Insufficient result capacity
/// is reported as BufferTooSmall after any OS storage is released.
pub const Request = struct {
    // Auto layout reorders equal-alignment fields; pin Work first for layout checks.
    work: work_mod.Work align(16) = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    operation: Op = .getaddrinfo,
    host: []const u8 = &.{},
    service: []const u8 = &.{},
    addrinfo_options: AddrinfoOptions = .{},
    addresses: []Address = &.{},
    address_count_value: usize = 0,
    address: Address = .{},
    host_buffer: []u8 = &.{},
    service_buffer: []u8 = &.{},
    host_len_value: usize = 0,
    service_len_value: usize = 0,
    nameinfo_options: NameinfoOptions = .{},

    pub fn init_in_place(self: *Request, callback: Callback, userdata: ?*anyopaque) void {
        self.* = .{};
        self.work.init_in_place(execute_native, complete_work, null);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn validate_submission(self: *const Request) errors.Error!void {
        if (self.callback == null) return error.InvalidArgument;
        try self.work.validate_submission();
        if (self.work.request.handle != null) return error.InvalidArgument;
    }

    pub fn result(self: *const Request) errors.Result {
        return self.work.request.result;
    }

    pub fn op(self: *const Request) Op {
        return self.operation;
    }

    pub fn address_count(self: *const Request) usize {
        return self.address_count_value;
    }

    pub fn host_len(self: *const Request) usize {
        return self.host_len_value;
    }

    pub fn service_len(self: *const Request) usize {
        return self.service_len_value;
    }

    pub fn is_canceled(self: *const Request) bool {
        const ctrl = self.work.request.load_control_atomic();
        if (ctrl.cancel_outcome == .accepted) return true;
        return switch (ctrl.state) {
            .completing, .callback => switch (self.work.request.result) {
                .failure => |failure| failure.kind == error.Canceled,
                .progress => false,
            },
            else => false,
        };
    }
};

fn request_from_work(work: *work_mod.Work) *Request {
    const aligned: *align(16) work_mod.Work = @alignCast(work);
    return @fieldParentPtr("work", aligned);
}

fn execute_native(work: *work_mod.Work) errors.Result {
    const req: *Request = request_from_work(work);
    return switch (req.operation) {
        .getaddrinfo => platform_dns.getaddrinfo(
            req.host,
            req.service,
            req.addrinfo_options,
            req.addresses,
            &req.address_count_value,
        ),
        .getnameinfo => platform_dns.getnameinfo(
            req.address,
            req.host_buffer,
            req.service_buffer,
            req.nameinfo_options,
            &req.host_len_value,
            &req.service_len_value,
        ),
    };
}

fn complete_work(work: *work_mod.Work) void {
    const req: *Request = request_from_work(work);
    const callback = req.callback orelse {
        std.debug.assert(false);
        return;
    };
    callback(req);
}

const NativeBackend = struct {
    pub fn getaddrinfo(req: *Request) errors.Result {
        return platform_dns.getaddrinfo(
            req.host,
            req.service,
            req.addrinfo_options,
            req.addresses,
            &req.address_count_value,
        );
    }

    pub fn getnameinfo(req: *Request) errors.Result {
        return platform_dns.getnameinfo(
            req.address,
            req.host_buffer,
            req.service_buffer,
            req.nameinfo_options,
            &req.host_len_value,
            &req.service_len_value,
        );
    }
};

/// Comptime-specialized DNS driver over one loop and caller executor.
pub fn DnsType(comptime Loop: type) type {
    return DnsDriver(Loop, NativeBackend);
}

/// Comptime deterministic resolver seam: Backend getaddrinfo/getnameinfo run on the worker.
pub fn DnsTypeWith(comptime Loop: type, comptime Backend: type) type {
    comptime {
        if (!@hasDecl(Backend, "getaddrinfo")) @compileError("dns Backend must declare getaddrinfo");
        if (!@hasDecl(Backend, "getnameinfo")) @compileError("dns Backend must declare getnameinfo");
    }
    return DnsDriver(Loop, Backend);
}

fn DnsDriver(comptime Loop: type, comptime Backend: type) type {
    return struct {
        const Self = @This();

        pub const Executor = executor_mod.ExecutorType(Loop);

        loop: *Loop,
        executor: *Executor,

        /// Binds caller-owned loop and executor storage; no allocation occurs.
        pub fn init_in_place(self: *Self, loop: *Loop, executor: *Executor) errors.Error!void {
            if (executor.loop != loop) return error.InvalidArgument;
            self.* = .{ .loop = loop, .executor = executor };
        }

        fn reset_request(request: *Request) void {
            request.operation = .getaddrinfo;
            request.host = &.{};
            request.service = &.{};
            request.addrinfo_options = .{};
            request.addresses = &.{};
            request.address_count_value = 0;
            request.address = .{};
            request.host_buffer = &.{};
            request.service_buffer = &.{};
            request.host_len_value = 0;
            request.service_len_value = 0;
            request.nameinfo_options = .{};
        }

        fn execute_worker(work: *work_mod.Work) errors.Result {
            const req: *Request = request_from_work(work);
            return switch (req.operation) {
                .getaddrinfo => Backend.getaddrinfo(req),
                .getnameinfo => Backend.getnameinfo(req),
            };
        }

        fn begin(self: *Self, request: *Request, operation: Op) errors.Error!void {
            _ = self;
            try request.validate_submission();
            reset_request(request);
            request.operation = operation;
            request.work.work_fn = execute_worker;
        }

        /// Resolves host/service into caller address capacity; capacity errors are typed.
        pub fn getaddrinfo(
            self: *Self,
            request: *Request,
            host: []const u8,
            service: []const u8,
            options: AddrinfoOptions,
            addresses: []Address,
        ) errors.Error!void {
            try self.begin(request, .getaddrinfo);
            if (host.len == 0) return error.InvalidArgument;
            try platform_dns.validate_name(host, max_name_len);
            try platform_dns.validate_name(service, max_service_len);
            if (addresses.len == 0) return error.BufferTooSmall;
            request.host = host;
            request.service = service;
            request.addrinfo_options = options;
            request.addresses = addresses;
            return self.executor.submit(&request.work);
        }

        /// Resolves an address into caller host/service buffers; small buffers are typed.
        pub fn getnameinfo(
            self: *Self,
            request: *Request,
            address: Address,
            host_buffer: []u8,
            service_buffer: []u8,
            options: NameinfoOptions,
        ) errors.Error!void {
            try self.begin(request, .getnameinfo);
            try address.validate();
            try platform_dns.validate_nameinfo_buffer(host_buffer);
            try platform_dns.validate_nameinfo_buffer(service_buffer);
            request.address = address;
            request.host_buffer = host_buffer;
            request.service_buffer = service_buffer;
            request.nameinfo_options = options;
            return self.executor.submit(&request.work);
        }

        /// Cancels queued work; active blocking work reports Busy and completes normally.
        pub fn cancel(self: *Self, request: *Request) request_mod.CancelOutcome {
            return self.executor.cancel_work(&request.work);
        }
    };
}

comptime {
    std.debug.assert(@offsetOf(Request, "work") == 0);
    std.debug.assert(@offsetOf(work_mod.Work, "request") == 0);
}
