//! tempus public module entry point.
//!
//! M0 exposes the error taxonomy, raw OS code storage, and result types.
//! Loop, handle, request, and platform modules are not implemented yet.

pub const errors = @import("error.zig");
pub const Error = errors.Error;
pub const Failure = errors.Failure;
pub const MapHook = errors.MapHook;
pub const OsDomain = errors.OsDomain;
pub const Progress = errors.Progress;
pub const RawOsCode = errors.RawOsCode;
pub const Result = errors.Result;
pub const map_os = errors.map_os;
