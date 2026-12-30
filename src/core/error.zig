//! tempus typed errors, raw OS code storage, and result outcomes.
//!
//! Errors carry no allocation or formatted message. The raw platform code is
//! preserved separately so callers can format diagnostics without Tempus owning
//! message memory.

const std = @import("std");

/// Public typed error taxonomy for tempus operations.
pub const Error = error{
    Canceled,
    EndOfStream,
    Timeout,
    Busy,
    QueueFull,
    BufferTooSmall,
    NotSupported,
    InvalidArgument,
    Closing,
    ConcurrencyUnavailable,
    AccessDenied,
    NotFound,
    AlreadyExists,
    WouldBlock,
    ConnectionRefused,
    ConnectionReset,
    BrokenPipe,
    Interrupted,
    OutOfMemory,
    EntropyUnavailable,
    Os,
};

/// Platform family that produced a raw OS code.
pub const OsDomain = enum(u8) {
    none = 0,
    posix = 1,
    windows = 2,
};

/// Raw OS error code preserved separately from the typed error.
pub const RawOsCode = struct {
    domain: OsDomain = .none,
    value: u32 = 0,
};

/// Progress carried by a successful completion.
pub const Progress = struct {
    amount: u64 = 0,
};

/// Nonallocating hook mapping a raw OS code into the public taxonomy.
pub const MapHook = *const fn (RawOsCode) Error;

/// Failure carrying a typed error alongside the original OS code.
pub const Failure = struct {
    kind: Error,
    os: RawOsCode = .{},
};

/// Maps a raw OS code without allocating and preserves it in the failure.
pub fn map_os(raw: RawOsCode, comptime hook: MapHook) Failure {
    return .{ .kind = hook(raw), .os = raw };
}

/// Completion outcome: progress on success or a typed failure with OS code.
pub const Result = union(enum) {
    progress: Progress,
    failure: Failure,
};

comptime {
    std.debug.assert(@sizeOf(Progress) == @sizeOf(u64));
}
