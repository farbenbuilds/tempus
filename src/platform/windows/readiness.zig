//! IOCP descriptor-readiness stubs: IOCP has no readiness path and rejects it.

const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const windows_mod = @import("../windows.zig");

const IocpBackend = windows_mod.IocpBackend;
const Fd = IocpBackend.Fd;

pub fn watch_fd(
    self: *IocpBackend,
    fd: Fd,
    interest: contract.Interest,
    token: u64,
) errors.Error!void {
    _ = self;
    if (!fd.is_valid()) return error.InvalidArgument;
    _ = interest;
    _ = token;
    return error.NotSupported;
}

pub fn register_fd(
    self: *IocpBackend,
    fd: Fd,
    interest: contract.Interest,
    token: u64,
) errors.Error!contract.RegistrationId {
    _ = self;
    if (!fd.is_valid()) return error.InvalidArgument;
    _ = interest;
    _ = token;
    return error.NotSupported;
}

pub fn update_fd(self: *IocpBackend, id: contract.RegistrationId, interest: contract.Interest) errors.Error!void {
    _ = self;
    _ = id;
    _ = interest;
    return error.NotSupported;
}

pub fn unregister_fd(self: *IocpBackend, id: contract.RegistrationId) errors.Error!void {
    _ = self;
    _ = id;
    return error.NotSupported;
}

pub fn cancel(self: *IocpBackend, id: contract.RegistrationId) errors.Error!void {
    _ = self;
    _ = id;
    return error.NotSupported;
}

pub fn close_fd_after_unregister(
    self: *IocpBackend,
    id: contract.RegistrationId,
    fd: Fd,
) errors.Error!void {
    _ = self;
    _ = id;
    _ = fd;
    return error.NotSupported;
}
