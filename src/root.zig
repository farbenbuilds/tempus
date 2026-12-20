//! tempus public module entry point.
//!
//! Exposes the error taxonomy, raw OS code storage, result types, and the
//! handle lifecycle state machine. Loop, request, and platform modules are not
//! implemented yet.

pub const errors = @import("error.zig");
pub const handle = @import("handle.zig");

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
