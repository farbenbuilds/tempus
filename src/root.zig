//! tempus public module entry point.
//!
//! Exposes the error taxonomy, raw OS code storage, result types, the
//! handle, request, work, and timer lifecycle state machines, the completion
//! queue, the eight-phase loop core, the caller-supplied std.Io executor, and
//! the platform contract and POSIX layer, streams, TCP, and UDP.

pub const async = @import("loop/async.zig");
pub const completion = @import("core/completion.zig");
pub const dns = @import("network/dns.zig");
pub const errors = @import("core/error.zig");
pub const executor = @import("executor/executor.zig");
pub const fs = @import("filesystem/fs.zig");
pub const fs_event = @import("filesystem/fs_event.zig");
pub const handle = @import("core/handle.zig");
pub const layout = @import("core/layout.zig");
pub const loop = @import("loop/loop.zig");
pub const metrics = @import("loop/metrics.zig");
pub const fs_event_driver = @import("loop/fs_event_driver.zig");
pub const signal_driver = @import("loop/signal_driver.zig");
pub const observers = @import("loop/observers.zig");
pub const pipe = @import("stream/pipe.zig");
pub const platform = @import("platform/platform.zig");
pub const process = @import("process/process.zig");
pub const random = @import("random/random.zig");
pub const request = @import("core/request.zig");
pub const signal = @import("process/signal.zig");
pub const simd = @import("core/simd.zig");
pub const stream = @import("stream/stream.zig");
pub const stream_simd = stream.simd;
pub const tcp = @import("network/tcp/tcp.zig");
pub const udp = @import("network/udp/udp.zig");
pub const udp_simd = udp.simd;
pub const timer = @import("loop/timer.zig");
pub const tty = @import("stream/tty.zig");
pub const work = @import("executor/work.zig");

pub const Interest = platform.contract.Interest;
pub const ReadyEvent = platform.contract.ReadyEvent;
pub const ReadyFlags = platform.contract.ReadyFlags;
pub const BackendKind = platform.contract.BackendKind;
pub const LinuxBackendPreference = platform.contract.LinuxBackendPreference;
pub const RingCapabilities = platform.contract.RingCapabilities;
pub const RingSetupStatus = platform.contract.RingSetupStatus;
pub const UserDataTag = platform.contract.UserDataTag;
pub const UserData = platform.contract.UserData;
pub const decide_linux_backend = platform.contract.decide_linux_backend;
pub const validate_backend = platform.contract.validate_backend;

pub const HandleWalk = loop.HandleWalk;
pub const LoopConfig = loop.Config;
pub const LoopPhase = loop.Phase;
pub const LoopPhaseHook = loop.PhaseHook;
pub const LoopType = loop.LoopType;
pub const LinuxLoop = platform.LinuxLoop;
pub const KqueueLoop = platform.KqueueLoop;
pub const WindowsLoop = platform.WindowsLoop;
pub const LinuxExecutor = platform.LinuxExecutor;
pub const KqueueExecutor = platform.KqueueExecutor;
pub const WindowsExecutor = platform.WindowsExecutor;
pub const LinuxFs = platform.LinuxFs;
pub const KqueueFs = platform.KqueueFs;
pub const WindowsFs = platform.WindowsFs;
pub const LinuxDns = platform.LinuxDns;
pub const KqueueDns = platform.KqueueDns;
pub const WindowsDns = platform.WindowsDns;
pub const LinuxRandom = platform.LinuxRandom;
pub const KqueueRandom = platform.KqueueRandom;
pub const WindowsRandom = platform.WindowsRandom;
pub const LinuxProcess = platform.LinuxProcess;
pub const KqueueProcess = platform.KqueueProcess;
pub const WindowsProcess = platform.WindowsProcess;

pub const ProcessType = process.ProcessType;
pub const ProcessTypeWith = process.ProcessTypeWith;
pub const Process = process.Process;
pub const ProcessCallback = process.Callback;
pub const ProcessOptions = process.Options;
pub const ProcessEvent = process.Event;
pub const ProcessExitStatus = process.ExitStatus;
pub const ProcessStatus = process.Status;
pub const ProcessNativeId = process.NativeId;
pub const ProcessCancelOutcome = process.CancelOutcome;
pub const ProcessCleanup = process.CleanupRecord;
pub const ProcessCleanupOutcome = process.CleanupOutcome;

pub const LinuxSignal = platform.LinuxSignal;
pub const KqueueSignal = platform.KqueueSignal;
pub const WindowsSignal = platform.WindowsSignal;

pub const FsType = fs.FsType;
pub const FsRequest = fs.Request;
pub const FsCallback = fs.Callback;
pub const FsOp = fs.Op;
pub const FsPlan = fs.Plan;
pub const FsFile = fs.File;
pub const FsStat = fs.Stat;
pub const FsFileKind = fs.FileKind;
pub const FsOpenOptions = fs.OpenOptions;
pub const FsAccessOptions = fs.AccessOptions;
pub const FsTimespec = fs.Timespec;
pub const FsTimestamps = fs.Timestamps;
pub const FsWalkEntry = fs.WalkEntry;
pub const FsWalkOptions = fs.WalkOptions;
pub const FsCopyOptions = fs.CopyOptions;
pub const FsMaxWalkDepth = fs.max_walk_depth;
pub const FsPoll = fs.FsPoll;
pub const FsPollCallback = fs.FsPollCallback;
pub const FsPollEvent = fs.FsPollEvent;
pub const FsEvent = fs.FsEvent;
pub const FsEventCallback = fs.FsEventCallback;
pub const FsEventFlags = fs.FsEventFlags;
pub const FsEventEvent = fs.FsEventEvent;
pub const FsEventOptions = fs.FsEventOptions;
pub const FsEventCapabilities = fs.FsEventCapabilities;

pub const ExecutorType = executor.ExecutorType;
pub const ExecutorConfig = executor.Config;
pub const ExecutorLifecycle = executor.Lifecycle;
pub const ExecutorSlotState = executor.SlotState;

pub const CompletionBatch = completion.Batch;
pub const CompletionQueue = completion.CompletionQueue;

pub const Error = errors.Error;
pub const Failure = errors.Failure;
pub const MapHook = errors.MapHook;
pub const OsDomain = errors.OsDomain;
pub const Progress = errors.Progress;
pub const RawOsCode = errors.RawOsCode;
pub const Result = errors.Result;
pub const map_os = errors.map_os;

pub const Handle = handle.Handle;
pub const HandleKind = handle.HandleKind;
pub const HandleState = handle.State;
pub const HandleFlags = handle.Flags;
pub const HandleSlotId = handle.SlotId;
pub const HandleHotRecord = handle.HotRecord;
pub const HandleEffect = handle.Effect;
pub const HandleEffectSet = handle.EffectSet;
pub const HandleTransition = handle.Transition;
pub const HandleCloseCallback = handle.CloseCallback;
pub const HandleReleaseCallback = handle.ReleaseCallback;
pub const HandlePrepareCloseCallback = handle.PrepareCloseCallback;

pub const Request = request.Request;
pub const RequestState = request.State;
pub const RequestCancelOutcome = request.CancelOutcome;
pub const RequestFlags = request.Flags;
pub const RequestControl = request.Control;
pub const RequestHotRecord = request.HotRecord;
pub const RequestEffect = request.Effect;
pub const RequestEffectSet = request.EffectSet;
pub const RequestTransition = request.Transition;
pub const RequestCancelTransition = request.CancelTransition;
pub const RequestCallback = request.Callback;

pub const StreamCancelDisposition = stream.CancelDisposition;
pub const StreamConfig = stream.Config;
pub const StreamState = stream.State;
pub const StreamType = stream.StreamType;

pub const PipeConfig = pipe.Config;
pub const PipeHandle = pipe.Handle;
pub const PipeKind = pipe.Kind;
pub const PipeState = pipe.State;
pub const PipeStreamType = pipe.StreamType;
pub const PipeEnds = pipe.PipeEnds;
pub const PipeUnixPair = pipe.UnixPair;
pub const create_pipe = pipe.create_pipe;
pub const create_unix_pair = pipe.create_unix_pair;

pub const TtyConfig = tty.Config;
pub const TtyHandle = tty.Handle;
pub const TtyMode = tty.Mode;
pub const TtyWindowSize = tty.WindowSize;
pub const TtyCapabilities = tty.Capabilities;
pub const TtyState = tty.State;
pub const TtyStreamType = tty.StreamType;
pub const TtyPty = tty.Pty;
pub const open_pty = tty.open_pty;

pub const TcpConfig = tcp.Config;
pub const TcpEndpoint = tcp.Endpoint;
pub const TcpSocket = tcp.Socket;
pub const TcpStreamType = tcp.StreamType;
pub const TcpListenerType = tcp.ListenerType;
pub const TcpListenerState = tcp.ListenerState;
pub const TcpAcceptRequest = tcp.AcceptRequest;
pub const TcpConnectRequest = tcp.ConnectRequest;

pub const UdpConfig = udp.Config;
pub const UdpEndpoint = udp.Endpoint;
pub const UdpState = udp.State;
pub const UdpSocketType = udp.SocketType;
pub const UdpSendRequest = udp.SendRequest;
pub const UdpReceiveRequest = udp.ReceiveRequest;

pub const DnsType = dns.DnsType;
pub const DnsTypeWith = dns.DnsTypeWith;
pub const DnsRequest = dns.Request;
pub const DnsCallback = dns.Callback;
pub const DnsOp = dns.Op;
pub const DnsAddress = dns.Address;
pub const DnsFamily = dns.Family;
pub const DnsSocketType = dns.SocketType;
pub const DnsProtocol = dns.Protocol;
pub const DnsAddrinfoOptions = dns.AddrinfoOptions;
pub const DnsNameinfoOptions = dns.NameinfoOptions;

pub const RandomType = random.RandomType;
pub const RandomTypeWith = random.RandomTypeWith;
pub const RandomRequest = random.Request;
pub const RandomCallback = random.Callback;
pub const RandomOp = random.Op;

pub const SignalType = signal.SignalType;
pub const SignalTypeWith = signal.SignalTypeWith;
pub const Signal = signal.Signal;
pub const SignalCallback = signal.Callback;
pub const SignalEvent = signal.Event;
pub const SignalKind = signal.Kind;
pub const SignalScope = signal.Scope;
pub const SignalPlan = signal.Plan;
pub const SignalOptions = signal.Options;
pub const SignalCapabilities = signal.Capabilities;
pub const SignalStatus = signal.Status;
pub const signal_executor_fallback_supported = signal.executor_fallback_supported;

pub const Timer = timer.Timer;
pub const TimerCallback = timer.Callback;
pub const TimerEffect = timer.Effect;
pub const TimerEffectSet = timer.EffectSet;
pub const TimerHotEntry = timer.HotEntry;
pub const TimerArmTransition = timer.ArmTransition;
pub const TimerFireTransition = timer.FireTransition;
pub const TimerDisarmTransition = timer.DisarmTransition;
pub const TimerHeap = timer.TimerHeap;

pub const Idle = observers.Idle;
pub const Prepare = observers.Prepare;
pub const Check = observers.Check;
pub const Poll = observers.Poll;
pub const PollCallback = observers.PollCallback;
pub const PollEvent = observers.PollEvent;
pub const IdleCallback = observers.Idle.Callback;
pub const PrepareCallback = observers.Prepare.Callback;
pub const CheckCallback = observers.Check.Callback;
pub const PollTokenFlag = observers.token_flag;

pub const Async = async.Async;
pub const AsyncCallback = async.Callback;
pub const AsyncState = async.State;
pub const AsyncWakeFn = async.WakeFn;

pub const Work = work.Work;
pub const WorkFn = work.WorkFn;
pub const WorkCallback = work.Callback;
pub const WorkState = work.State;
pub const WorkCancelOutcome = work.CancelOutcome;
