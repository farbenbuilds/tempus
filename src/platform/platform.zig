//! Platform contract and POSIX layer selection.

const builtin = @import("builtin");
const loop = @import("../loop/loop.zig");
const executor = @import("../executor/executor.zig");
const filesystem = @import("../filesystem/fs.zig");
const network_dns = @import("../network/dns.zig");
const random_driver = @import("../random/random.zig");
const process_driver = @import("../process/process.zig");
const process_signal = @import("../process/signal.zig");

pub const contract = @import("contract.zig");
pub const wake_gate = @import("wake_gate.zig");
pub const io_uring_state = @import("io_uring/state.zig");
pub const posix = @import("posix.zig");
pub const winsock_startup = @import("windows/winsock_startup.zig");

pub const dns = @import("dns.zig");
pub const random = @import("random.zig");
pub const fs = @import("fs.zig");
pub const fs_event = @import("fs_event.zig");
pub const process = @import("process.zig");
pub const signal = @import("signal.zig");
pub const pipe = @import("pipe.zig");
pub const tty = @import("tty.zig");
pub const is_posix = posix.is_posix;
pub const is_linux = builtin.target.os.tag == .linux;
pub const is_macos = builtin.target.os.tag == .macos;
pub const is_windows = builtin.target.os.tag == .windows;

pub const epoll = if (is_linux) @import("epoll.zig") else void;
pub const io_uring = if (is_linux) @import("io_uring.zig") else void;
pub const io_uring_optional = if (is_linux) @import("io_uring/optional.zig") else void;
pub const is_kqueue: bool = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
pub const kqueue = if (is_kqueue) @import("kqueue.zig") else void;
pub const windows = if (is_windows) @import("windows.zig") else void;
pub const linux = if (is_linux) @import("linux.zig") else void;
pub const LinuxLoop = if (is_linux) loop.LoopType(linux.Backend, posix.MonotonicClock) else void;
pub const KqueueLoop = if (is_kqueue) loop.LoopType(kqueue.Backend, posix.MonotonicClock) else void;
pub const WindowsLoop = if (is_windows) loop.LoopType(windows.Backend, windows.MonotonicClock) else void;
pub const LinuxExecutor = if (is_linux) executor.ExecutorType(LinuxLoop) else void;
pub const KqueueExecutor = if (is_kqueue) executor.ExecutorType(KqueueLoop) else void;
pub const WindowsExecutor = if (is_windows) executor.ExecutorType(WindowsLoop) else void;
pub const LinuxFs = if (is_linux) filesystem.FsType(LinuxLoop) else void;
pub const KqueueFs = if (is_kqueue) filesystem.FsType(KqueueLoop) else void;
pub const WindowsFs = if (is_windows) filesystem.FsType(WindowsLoop) else void;
pub const LinuxDns = if (is_linux) network_dns.DnsType(LinuxLoop) else void;
pub const KqueueDns = if (is_kqueue) network_dns.DnsType(KqueueLoop) else void;
pub const WindowsDns = if (is_windows) network_dns.DnsType(WindowsLoop) else void;
pub const LinuxRandom = if (is_linux) random_driver.RandomType(LinuxLoop) else void;
pub const KqueueRandom = if (is_kqueue) random_driver.RandomType(KqueueLoop) else void;
pub const WindowsRandom = if (is_windows) random_driver.RandomType(WindowsLoop) else void;
pub const LinuxProcess = if (is_linux) process_driver.ProcessType(LinuxLoop) else void;
pub const KqueueProcess = if (is_kqueue) process_driver.ProcessType(KqueueLoop) else void;
pub const WindowsProcess = if (is_windows) process_driver.ProcessType(WindowsLoop) else void;
pub const LinuxSignal = if (is_linux) process_signal.SignalType(LinuxLoop) else void;
pub const KqueueSignal = if (is_kqueue) process_signal.SignalType(KqueueLoop) else void;
pub const WindowsSignal = if (is_windows) process_signal.SignalType(WindowsLoop) else void;
