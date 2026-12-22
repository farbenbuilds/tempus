//! Platform contract and POSIX layer selection.

const builtin = @import("builtin");
const loop = @import("loop.zig");

pub const contract = @import("platform/contract.zig");
pub const io_uring_state = @import("platform/io_uring/state.zig");
pub const posix = @import("platform/posix.zig");

pub const is_posix = posix.is_posix;
pub const is_linux = builtin.target.os.tag == .linux;
pub const is_macos = builtin.target.os.tag == .macos;
pub const is_windows = builtin.target.os.tag == .windows;

pub const epoll = if (is_linux) @import("platform/epoll.zig") else void;
pub const io_uring = if (is_linux) @import("platform/io_uring.zig") else void;
pub const io_uring_optional = if (is_linux) @import("platform/io_uring/optional.zig") else void;
pub const linux = if (is_linux) @import("platform/linux.zig") else void;
pub const LinuxLoop = if (is_linux) loop.LoopType(linux.Backend, posix.MonotonicClock) else void;
