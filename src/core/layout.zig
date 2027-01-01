//! Data-oriented layout proofs pinned across pointer widths.
//!
//! These constants do not change any struct definition. They prove the exact
//! hot-record sizes, alignments, field offsets, and cache-line separation the
//! loop relies on, and expose the same records to tests and benchmark reports.

const std = @import("std");
const handle_mod = @import("handle.zig");
const request_mod = @import("request.zig");
const timer_mod = @import("../loop/timer.zig");
const contract_mod = @import("../platform/contract.zig");
const completion_mod = @import("completion.zig");
const executor_mod = @import("../executor/executor.zig");
const observers_mod = @import("../loop/observers.zig");
const async_mod = @import("../loop/async.zig");
const wake_gate_mod = @import("../platform/wake_gate.zig");

/// One pinned record size and alignment proof.
pub const Proof = struct {
    name: []const u8,
    size: usize,
    alignment: usize,
};

/// One pinned field offset proof.
pub const Offset = struct {
    type_name: []const u8,
    field: []const u8,
    offset: usize,
};

/// Target cache-line size used for false-sharing separation.
pub const cache_line: usize = std.atomic.cache_line;

const pointer_size: usize = @sizeOf(usize);
const pointer_align: usize = @alignOf(usize);
const u32_size: usize = @sizeOf(u32);
const u32_align: usize = @alignOf(u32);
const u64_size: usize = @sizeOf(u64);
const u64_align: usize = @alignOf(u64);

fn align_up(value: usize, alignment: usize) usize {
    std.debug.assert(alignment != 0);
    return (value + alignment - 1) / alignment * alignment;
}

const AutoField = struct {
    size: usize,
    alignment: usize,
};

/// Computes field offsets for Zig auto-layout structs, which order fields by
/// descending alignment while preserving declaration order among equal
/// alignments.
fn auto_offsets(comptime fields: []const AutoField) [fields.len]usize {
    var order: [fields.len]usize = undefined;
    for (0..fields.len) |index| order[index] = index;
    var index: usize = 1;
    while (index < fields.len) : (index += 1) {
        var scan = index;
        while (scan > 0 and
            fields[order[scan - 1]].alignment < fields[order[scan]].alignment) : (scan -= 1)
        {
            const previous = order[scan - 1];
            order[scan - 1] = order[scan];
            order[scan] = previous;
        }
    }
    var result: [fields.len]usize = undefined;
    var cursor: usize = 0;
    for (order) |field_index| {
        cursor = align_up(cursor, fields[field_index].alignment);
        result[field_index] = cursor;
        cursor += fields[field_index].size;
    }
    return result;
}

fn AutoLayout(comptime fields: []const AutoField) type {
    return struct {
        const field_offsets: [fields.len]usize = auto_offsets(fields);
        const alignment: usize = blk: {
            var max_alignment: usize = 1;
            for (fields) |field| max_alignment = @max(max_alignment, field.alignment);
            break :blk max_alignment;
        };
        const size: usize = blk: {
            var end: usize = 0;
            for (fields, 0..) |field, field_index| {
                end = @max(end, field_offsets[field_index] + field.size);
            }
            break :blk align_up(end, alignment);
        };
    };
}

pub const handle_layout = struct {
    pub const slot_id_size: usize = 2 * u32_size;
    pub const slot_id_align: usize = u32_align;
    pub const slot_id_index_offset: usize = 0;
    pub const slot_id_generation_offset: usize = u32_size;
    pub const hot_size: usize = 3 * u32_size + 4;
    pub const hot_align: usize = u32_align;
    pub const hot_index_offset: usize = 0;
    pub const hot_generation_offset: usize = u32_size;
    pub const hot_state_offset: usize = 2 * u32_size;
    pub const hot_kind_offset: usize = 2 * u32_size + 1;
    pub const hot_flags_offset: usize = 2 * u32_size + 2;
    pub const hot_reserved_offset: usize = 2 * u32_size + 3;
    pub const hot_pending_ops_offset: usize = 3 * u32_size;
};
pub const request_layout = struct {
    pub const control_size: usize = u32_size;
    pub const control_align: usize = u32_align;
    pub const control_bits: usize = @bitSizeOf(u32);
    pub const hot_control_offset: usize = 0;
    pub const hot_generation_offset: usize = u32_size;
    pub const hot_sequence_offset: usize = align_up(2 * u32_size, u64_align);
    pub const hot_size: usize = align_up(hot_sequence_offset + u64_size, hot_align);
    pub const hot_align: usize = @max(u32_align, u64_align);
};
pub const timer_layout = struct {
    pub const deadline_offset: usize = 0;
    pub const sequence_offset: usize = align_up(u64_size, u64_align);
    pub const slot_index_offset: usize = align_up(sequence_offset + u64_size, u32_align);
    pub const generation_offset: usize = slot_index_offset + u32_size;
    pub const hot_entry_size: usize = align_up(
        generation_offset + u32_size,
        hot_entry_align,
    );
    pub const hot_entry_align: usize = @max(u64_align, u32_align);
};
pub const contract_layout = struct {
    pub const interest_size: usize = 1;
    pub const interest_align: usize = 1;
    pub const ready_flags_size: usize = 1;
    pub const ready_flags_align: usize = 1;
    pub const ready_event_size: usize = 16;
    pub const ready_event_align: usize = 8;
    pub const ready_event_token_offset: usize = 0;
    pub const ready_event_interest_offset: usize = 8;
    pub const ready_event_flags_offset: usize = 9;
    pub const ready_event_reserved_offset: usize = 10;
    pub const ready_event_result_code_offset: usize = 12;
};
const completion_auto = AutoLayout(&.{
    .{ .size = @sizeOf(std.Io.Mutex), .alignment = cache_line },
    .{ .size = pointer_size, .alignment = cache_line },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = u32_size, .alignment = u32_align },
    .{ .size = u32_size, .alignment = u32_align },
    .{ .size = u32_size, .alignment = u32_align },
    .{
        .size = @sizeOf(std.atomic.Value(bool)),
        .alignment = @alignOf(std.atomic.Value(bool)),
    },
    .{ .size = u64_size, .alignment = cache_line },
});

pub const completion_layout = struct {
    pub const queue_size: usize = completion_auto.size;
    pub const queue_align: usize = completion_auto.alignment;
    pub const lock_offset: usize = completion_auto.field_offsets[0];
    pub const head_offset: usize = completion_auto.field_offsets[1];
    pub const pending_offset: usize = completion_auto.field_offsets[6];
    pub const drained_total_offset: usize = completion_auto.field_offsets[7];
};

const executor_slot_auto = AutoLayout(&.{
    .{ .size = 1, .alignment = 1 },
    .{ .size = u32_size, .alignment = u32_align },
    .{ .size = pointer_size, .alignment = pointer_align },
});

pub const executor_layout = struct {
    pub const slot_size: usize = executor_slot_auto.size;
    pub const slot_align: usize = executor_slot_auto.alignment;
    pub const state_offset: usize = executor_slot_auto.field_offsets[0];
    pub const generation_offset: usize = executor_slot_auto.field_offsets[1];
    pub const work_offset: usize = executor_slot_auto.field_offsets[2];
};

const observers_slot_auto = AutoLayout(&.{
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = @sizeOf(?u32), .alignment = @alignOf(?u32) },
    .{ .size = u32_size, .alignment = u32_align },
    .{ .size = u64_size, .alignment = u64_align },
    .{ .size = 2 * u32_size, .alignment = u32_align },
    .{ .size = 1, .alignment = 1 },
    .{ .size = 1, .alignment = 1 },
    .{ .size = u64_size, .alignment = u64_align },
    .{ .size = 1, .alignment = 1 },
    .{ .size = 1, .alignment = 1 },
    .{ .size = 1, .alignment = 1 },
    .{ .size = u64_size, .alignment = u64_align },
    .{ .size = u32_size, .alignment = u32_align },
});

pub const observers_layout = struct {
    pub const poll_slot_size: usize = observers_slot_auto.size;
    pub const poll_slot_align: usize = observers_slot_auto.alignment;
    pub const handle_offset: usize = observers_slot_auto.field_offsets[0];
    pub const fd_offset: usize = observers_slot_auto.field_offsets[1];
    pub const generation_offset: usize = observers_slot_auto.field_offsets[2];
    pub const token_offset: usize = observers_slot_auto.field_offsets[3];
    pub const registration_offset: usize = observers_slot_auto.field_offsets[4];
    pub const interest_offset: usize = observers_slot_auto.field_offsets[5];
    pub const state_offset: usize = observers_slot_auto.field_offsets[6];
    pub const cancel_token_offset: usize = observers_slot_auto.field_offsets[7];
    pub const pending_cancel_offset: usize = observers_slot_auto.field_offsets[8];
    pub const cancel_retry_offset: usize = observers_slot_auto.field_offsets[9];
    pub const close_op_held_offset: usize = observers_slot_auto.field_offsets[10];
    pub const last_iteration_offset: usize = observers_slot_auto.field_offsets[11];
    pub const rearm_attempts_offset: usize = observers_slot_auto.field_offsets[12];
};

const handle_auto = AutoLayout(&.{
    .{ .size = 2 * u32_size, .alignment = u32_align },
    .{ .size = 1, .alignment = 1 },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
});

const async_auto = AutoLayout(&.{
    .{ .size = handle_auto.size, .alignment = handle_auto.alignment },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = 1, .alignment = 1 },
    .{ .size = u32_size, .alignment = u32_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = pointer_size, .alignment = pointer_align },
    .{ .size = 1, .alignment = 1 },
});

pub const async_layout = struct {
    pub const size: usize = async_auto.size;
    pub const align_value: usize = async_auto.alignment;
    pub const handle_offset: usize = async_auto.field_offsets[0];
    pub const callback_offset: usize = async_auto.field_offsets[1];
    pub const userdata_offset: usize = async_auto.field_offsets[2];
    pub const pending_offset: usize = async_auto.field_offsets[3];
    pub const state_word_offset: usize = async_auto.field_offsets[4];
    pub const wake_context_offset: usize = async_auto.field_offsets[5];
    pub const wake_fn_offset: usize = async_auto.field_offsets[6];
    pub const close_op_held_offset: usize = async_auto.field_offsets[7];
};
pub const wake_gate_layout = struct {
    pub const size: usize = cache_line;
    pub const align_value: usize = cache_line;
    pub const state_offset: usize = 0;
    pub const padding_offset: usize = @sizeOf(std.atomic.Value(u32));
};
pub const wake_metrics_layout = struct {
    pub const size: usize = cache_line;
    pub const align_value: usize = cache_line;
    pub const wake_calls_offset: usize = 0;
    pub const wake_syscalls_offset: usize = @sizeOf(std.atomic.Value(wake_gate_mod.AtomicCounter));
    pub const padding_offset: usize = 2 * wake_syscalls_offset;
};
pub const wake_hint_layout = struct {
    pub const size: usize = cache_line;
    pub const align_value: usize = cache_line;
    pub const pending_offset: usize = 0;
    pub const padding_offset: usize = @sizeOf(std.atomic.Value(bool));
};
/// Every verified hot or synchronization record with its pinned size/alignment.
pub const proofs = [_]Proof{
    .{ .name = "handle.SlotId", .size = handle_layout.slot_id_size, .alignment = handle_layout.slot_id_align },
    .{ .name = "handle.HotRecord", .size = handle_layout.hot_size, .alignment = handle_layout.hot_align },
    .{ .name = "request.Control", .size = request_layout.control_size, .alignment = request_layout.control_align },
    .{ .name = "request.HotRecord", .size = request_layout.hot_size, .alignment = request_layout.hot_align },
    .{ .name = "timer.HotEntry", .size = timer_layout.hot_entry_size, .alignment = timer_layout.hot_entry_align },
    .{
        .name = "contract.Interest",
        .size = contract_layout.interest_size,
        .alignment = contract_layout.interest_align,
    },
    .{
        .name = "contract.ReadyFlags",
        .size = contract_layout.ready_flags_size,
        .alignment = contract_layout.ready_flags_align,
    },
    .{
        .name = "contract.ReadyEvent",
        .size = contract_layout.ready_event_size,
        .alignment = contract_layout.ready_event_align,
    },
    .{
        .name = "completion.CompletionQueue",
        .size = completion_layout.queue_size,
        .alignment = completion_layout.queue_align,
    },
    .{ .name = "executor.Slot", .size = executor_layout.slot_size, .alignment = executor_layout.slot_align },
    .{
        .name = "observers.PollRegistry(u32).Slot",
        .size = observers_layout.poll_slot_size,
        .alignment = observers_layout.poll_slot_align,
    },
    .{ .name = "async.Async", .size = async_layout.size, .alignment = async_layout.align_value },
    .{ .name = "wake_gate.WakeGate", .size = wake_gate_layout.size, .alignment = wake_gate_layout.align_value },
    .{
        .name = "wake_gate.WakeMetrics",
        .size = wake_metrics_layout.size,
        .alignment = wake_metrics_layout.align_value,
    },
    .{ .name = "wake_gate.WakeHint", .size = wake_hint_layout.size, .alignment = wake_hint_layout.align_value },
};

const poll_slot_type = "observers.PollRegistry(u32).Slot";

/// Every verified field offset for the records in `proofs`.
pub const offsets = [_]Offset{
    .{ .type_name = "handle.SlotId", .field = "index", .offset = handle_layout.slot_id_index_offset },
    .{ .type_name = "handle.SlotId", .field = "generation", .offset = handle_layout.slot_id_generation_offset },
    .{ .type_name = "handle.HotRecord", .field = "index", .offset = handle_layout.hot_index_offset },
    .{ .type_name = "handle.HotRecord", .field = "generation", .offset = handle_layout.hot_generation_offset },
    .{ .type_name = "handle.HotRecord", .field = "state", .offset = handle_layout.hot_state_offset },
    .{ .type_name = "handle.HotRecord", .field = "kind", .offset = handle_layout.hot_kind_offset },
    .{ .type_name = "handle.HotRecord", .field = "flags", .offset = handle_layout.hot_flags_offset },
    .{ .type_name = "handle.HotRecord", .field = "reserved", .offset = handle_layout.hot_reserved_offset },
    .{ .type_name = "handle.HotRecord", .field = "pending_ops", .offset = handle_layout.hot_pending_ops_offset },
    .{
        .type_name = "request.HotRecord",
        .field = "control",
        .offset = request_layout.hot_control_offset,
    },
    .{
        .type_name = "request.HotRecord",
        .field = "generation",
        .offset = request_layout.hot_generation_offset,
    },
    .{
        .type_name = "request.HotRecord",
        .field = "sequence",
        .offset = request_layout.hot_sequence_offset,
    },
    .{ .type_name = "timer.HotEntry", .field = "deadline_ns", .offset = timer_layout.deadline_offset },
    .{ .type_name = "timer.HotEntry", .field = "sequence", .offset = timer_layout.sequence_offset },
    .{ .type_name = "timer.HotEntry", .field = "slot_index", .offset = timer_layout.slot_index_offset },
    .{ .type_name = "timer.HotEntry", .field = "generation", .offset = timer_layout.generation_offset },
    .{ .type_name = "contract.ReadyEvent", .field = "token", .offset = contract_layout.ready_event_token_offset },
    .{
        .type_name = "contract.ReadyEvent",
        .field = "interest",
        .offset = contract_layout.ready_event_interest_offset,
    },
    .{
        .type_name = "contract.ReadyEvent",
        .field = "flags",
        .offset = contract_layout.ready_event_flags_offset,
    },
    .{
        .type_name = "contract.ReadyEvent",
        .field = "reserved",
        .offset = contract_layout.ready_event_reserved_offset,
    },
    .{
        .type_name = "contract.ReadyEvent",
        .field = "result_code",
        .offset = contract_layout.ready_event_result_code_offset,
    },
    .{
        .type_name = "completion.CompletionQueue",
        .field = "lock",
        .offset = completion_layout.lock_offset,
    },
    .{
        .type_name = "completion.CompletionQueue",
        .field = "head",
        .offset = completion_layout.head_offset,
    },
    .{
        .type_name = "completion.CompletionQueue",
        .field = "pending",
        .offset = completion_layout.pending_offset,
    },
    .{
        .type_name = "completion.CompletionQueue",
        .field = "drained_total",
        .offset = completion_layout.drained_total_offset,
    },
    .{ .type_name = "executor.Slot", .field = "state", .offset = executor_layout.state_offset },
    .{ .type_name = "executor.Slot", .field = "generation", .offset = executor_layout.generation_offset },
    .{ .type_name = "executor.Slot", .field = "work", .offset = executor_layout.work_offset },
    .{ .type_name = poll_slot_type, .field = "handle", .offset = observers_layout.handle_offset },
    .{ .type_name = poll_slot_type, .field = "fd", .offset = observers_layout.fd_offset },
    .{ .type_name = poll_slot_type, .field = "generation", .offset = observers_layout.generation_offset },
    .{ .type_name = poll_slot_type, .field = "token", .offset = observers_layout.token_offset },
    .{ .type_name = poll_slot_type, .field = "registration", .offset = observers_layout.registration_offset },
    .{ .type_name = poll_slot_type, .field = "interest", .offset = observers_layout.interest_offset },
    .{ .type_name = poll_slot_type, .field = "state", .offset = observers_layout.state_offset },
    .{ .type_name = poll_slot_type, .field = "cancel_token", .offset = observers_layout.cancel_token_offset },
    .{ .type_name = poll_slot_type, .field = "pending_cancel", .offset = observers_layout.pending_cancel_offset },
    .{ .type_name = poll_slot_type, .field = "cancel_retry", .offset = observers_layout.cancel_retry_offset },
    .{ .type_name = poll_slot_type, .field = "close_op_held", .offset = observers_layout.close_op_held_offset },
    .{ .type_name = poll_slot_type, .field = "last_iteration", .offset = observers_layout.last_iteration_offset },
    .{ .type_name = poll_slot_type, .field = "rearm_attempts", .offset = observers_layout.rearm_attempts_offset },
    .{ .type_name = "async.Async", .field = "handle", .offset = async_layout.handle_offset },
    .{ .type_name = "async.Async", .field = "callback", .offset = async_layout.callback_offset },
    .{ .type_name = "async.Async", .field = "userdata", .offset = async_layout.userdata_offset },
    .{ .type_name = "async.Async", .field = "pending", .offset = async_layout.pending_offset },
    .{ .type_name = "async.Async", .field = "state_word", .offset = async_layout.state_word_offset },
    .{ .type_name = "async.Async", .field = "wake_context", .offset = async_layout.wake_context_offset },
    .{ .type_name = "async.Async", .field = "wake_fn", .offset = async_layout.wake_fn_offset },
    .{ .type_name = "async.Async", .field = "close_op_held", .offset = async_layout.close_op_held_offset },
    .{ .type_name = "wake_gate.WakeGate", .field = "state", .offset = wake_gate_layout.state_offset },
    .{ .type_name = "wake_gate.WakeGate", .field = "padding", .offset = wake_gate_layout.padding_offset },
    .{ .type_name = "wake_gate.WakeMetrics", .field = "wake_calls", .offset = wake_metrics_layout.wake_calls_offset },
    .{
        .type_name = "wake_gate.WakeMetrics",
        .field = "wake_syscalls",
        .offset = wake_metrics_layout.wake_syscalls_offset,
    },
    .{ .type_name = "wake_gate.WakeMetrics", .field = "padding", .offset = wake_metrics_layout.padding_offset },
    .{ .type_name = "wake_gate.WakeHint", .field = "pending", .offset = wake_hint_layout.pending_offset },
    .{ .type_name = "wake_gate.WakeHint", .field = "padding", .offset = wake_hint_layout.padding_offset },
};

comptime {
    std.debug.assert(@sizeOf(handle_mod.SlotId) == handle_layout.slot_id_size);
    std.debug.assert(@alignOf(handle_mod.SlotId) == handle_layout.slot_id_align);
    std.debug.assert(@offsetOf(handle_mod.SlotId, "index") == handle_layout.slot_id_index_offset);
    std.debug.assert(@offsetOf(handle_mod.SlotId, "generation") == handle_layout.slot_id_generation_offset);
    std.debug.assert(@sizeOf(handle_mod.HotRecord) == handle_layout.hot_size);
    std.debug.assert(@alignOf(handle_mod.HotRecord) == handle_layout.hot_align);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "index") == handle_layout.hot_index_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "generation") == handle_layout.hot_generation_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "state") == handle_layout.hot_state_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "kind") == handle_layout.hot_kind_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "flags") == handle_layout.hot_flags_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "reserved") == handle_layout.hot_reserved_offset);
    std.debug.assert(@offsetOf(handle_mod.HotRecord, "pending_ops") == handle_layout.hot_pending_ops_offset);

    std.debug.assert(@sizeOf(request_mod.Control) == request_layout.control_size);
    std.debug.assert(@alignOf(request_mod.Control) == request_layout.control_align);
    std.debug.assert(@bitSizeOf(request_mod.Control) == request_layout.control_bits);
    std.debug.assert(@sizeOf(request_mod.HotRecord) == request_layout.hot_size);
    std.debug.assert(@alignOf(request_mod.HotRecord) == request_layout.hot_align);
    std.debug.assert(@offsetOf(request_mod.HotRecord, "control") == request_layout.hot_control_offset);
    std.debug.assert(@offsetOf(request_mod.HotRecord, "generation") == request_layout.hot_generation_offset);
    std.debug.assert(@offsetOf(request_mod.HotRecord, "sequence") == request_layout.hot_sequence_offset);

    std.debug.assert(@sizeOf(timer_mod.HotEntry) == timer_layout.hot_entry_size);
    std.debug.assert(@alignOf(timer_mod.HotEntry) == timer_layout.hot_entry_align);
    std.debug.assert(@offsetOf(timer_mod.HotEntry, "deadline_ns") == timer_layout.deadline_offset);
    std.debug.assert(@offsetOf(timer_mod.HotEntry, "sequence") == timer_layout.sequence_offset);
    std.debug.assert(@offsetOf(timer_mod.HotEntry, "slot_index") == timer_layout.slot_index_offset);
    std.debug.assert(@offsetOf(timer_mod.HotEntry, "generation") == timer_layout.generation_offset);

    std.debug.assert(@sizeOf(contract_mod.Interest) == contract_layout.interest_size);
    std.debug.assert(@alignOf(contract_mod.Interest) == contract_layout.interest_align);
    std.debug.assert(@sizeOf(contract_mod.ReadyFlags) == contract_layout.ready_flags_size);
    std.debug.assert(@alignOf(contract_mod.ReadyFlags) == contract_layout.ready_flags_align);
    std.debug.assert(@sizeOf(contract_mod.ReadyEvent) == contract_layout.ready_event_size);
    std.debug.assert(@alignOf(contract_mod.ReadyEvent) == contract_layout.ready_event_align);
    std.debug.assert(@offsetOf(contract_mod.ReadyEvent, "token") == contract_layout.ready_event_token_offset);
    std.debug.assert(@offsetOf(contract_mod.ReadyEvent, "interest") == contract_layout.ready_event_interest_offset);
    std.debug.assert(@offsetOf(contract_mod.ReadyEvent, "flags") == contract_layout.ready_event_flags_offset);
    std.debug.assert(@offsetOf(contract_mod.ReadyEvent, "reserved") == contract_layout.ready_event_reserved_offset);
    std.debug.assert(
        @offsetOf(contract_mod.ReadyEvent, "result_code") == contract_layout.ready_event_result_code_offset,
    );

    const CompletionQueue = completion_mod.CompletionQueue;
    std.debug.assert(@sizeOf(CompletionQueue) == completion_layout.queue_size);
    std.debug.assert(@alignOf(CompletionQueue) == completion_layout.queue_align);
    std.debug.assert(@alignOf(CompletionQueue) >= cache_line);
    std.debug.assert(@offsetOf(CompletionQueue, "lock") == completion_layout.lock_offset);
    std.debug.assert(completion_layout.lock_offset == 0);
    std.debug.assert(@offsetOf(CompletionQueue, "head") == completion_layout.head_offset);
    std.debug.assert(completion_layout.head_offset > 0);
    std.debug.assert(completion_layout.head_offset % cache_line == 0);
    std.debug.assert(@offsetOf(CompletionQueue, "pending") == completion_layout.pending_offset);
    std.debug.assert(completion_layout.pending_offset > completion_layout.head_offset);
    std.debug.assert(
        completion_layout.pending_offset / cache_line ==
            completion_layout.drained_total_offset / cache_line,
    );
    std.debug.assert(
        @offsetOf(CompletionQueue, "drained_total") == completion_layout.drained_total_offset,
    );
    std.debug.assert(completion_layout.drained_total_offset % cache_line == 0);
    std.debug.assert(completion_layout.drained_total_offset > completion_layout.head_offset);
    std.debug.assert(completion_layout.pending_offset > completion_layout.drained_total_offset);
    std.debug.assert(completion_layout.drained_total_offset != completion_layout.head_offset);
    std.debug.assert(completion_layout.drained_total_offset != completion_layout.lock_offset);

    const ExecutorSlot = executor_mod.Slot;
    std.debug.assert(@sizeOf(ExecutorSlot) == executor_layout.slot_size);
    std.debug.assert(@alignOf(ExecutorSlot) == executor_layout.slot_align);
    std.debug.assert(@offsetOf(ExecutorSlot, "state") == executor_layout.state_offset);
    std.debug.assert(@offsetOf(ExecutorSlot, "generation") == executor_layout.generation_offset);
    std.debug.assert(@offsetOf(ExecutorSlot, "work") == executor_layout.work_offset);

    const PollSlot = observers_mod.PollRegistry(u32).Slot;
    std.debug.assert(@sizeOf(PollSlot) == observers_layout.poll_slot_size);
    std.debug.assert(@alignOf(PollSlot) == observers_layout.poll_slot_align);
    std.debug.assert(@offsetOf(PollSlot, "handle") == observers_layout.handle_offset);
    std.debug.assert(@offsetOf(PollSlot, "fd") == observers_layout.fd_offset);
    std.debug.assert(@offsetOf(PollSlot, "generation") == observers_layout.generation_offset);
    std.debug.assert(@offsetOf(PollSlot, "token") == observers_layout.token_offset);
    std.debug.assert(@offsetOf(PollSlot, "registration") == observers_layout.registration_offset);
    std.debug.assert(@offsetOf(PollSlot, "interest") == observers_layout.interest_offset);
    std.debug.assert(@offsetOf(PollSlot, "state") == observers_layout.state_offset);
    std.debug.assert(@offsetOf(PollSlot, "cancel_token") == observers_layout.cancel_token_offset);
    std.debug.assert(@offsetOf(PollSlot, "pending_cancel") == observers_layout.pending_cancel_offset);
    std.debug.assert(@offsetOf(PollSlot, "cancel_retry") == observers_layout.cancel_retry_offset);
    std.debug.assert(@offsetOf(PollSlot, "close_op_held") == observers_layout.close_op_held_offset);
    std.debug.assert(@offsetOf(PollSlot, "last_iteration") == observers_layout.last_iteration_offset);
    std.debug.assert(@offsetOf(PollSlot, "rearm_attempts") == observers_layout.rearm_attempts_offset);
    std.debug.assert(observers_layout.token_offset % u64_align == 0);
    std.debug.assert(observers_layout.token_offset != observers_layout.generation_offset);

    std.debug.assert(@sizeOf(handle_mod.Handle) == handle_auto.size);
    std.debug.assert(@alignOf(handle_mod.Handle) == handle_auto.alignment);
    const Async = async_mod.Async;
    std.debug.assert(@sizeOf(Async) == async_layout.size);
    std.debug.assert(@alignOf(Async) == async_layout.align_value);
    std.debug.assert(@offsetOf(Async, "handle") == async_layout.handle_offset);
    std.debug.assert(async_layout.handle_offset == 0);
    std.debug.assert(@offsetOf(Async, "callback") == async_layout.callback_offset);
    std.debug.assert(@offsetOf(Async, "userdata") == async_layout.userdata_offset);
    std.debug.assert(@offsetOf(Async, "pending") == async_layout.pending_offset);
    std.debug.assert(@offsetOf(Async, "state_word") == async_layout.state_word_offset);
    std.debug.assert(@offsetOf(Async, "wake_context") == async_layout.wake_context_offset);
    std.debug.assert(@offsetOf(Async, "wake_fn") == async_layout.wake_fn_offset);
    std.debug.assert(@offsetOf(Async, "close_op_held") == async_layout.close_op_held_offset);
    // In-flight sender count and finishing bit live inside state_word.
    std.debug.assert(async_layout.state_word_offset != async_layout.pending_offset);
    std.debug.assert(async_layout.pending_offset != async_layout.close_op_held_offset);

    const WakeGate = wake_gate_mod.WakeGate;
    const WakeMetrics = wake_gate_mod.WakeMetrics;
    const WakeHint = wake_gate_mod.WakeHint;
    std.debug.assert(@sizeOf(WakeGate) == cache_line and @alignOf(WakeGate) == cache_line);
    std.debug.assert(@offsetOf(WakeGate, "state") == wake_gate_layout.state_offset);
    std.debug.assert(@offsetOf(WakeGate, "padding") == wake_gate_layout.padding_offset);
    std.debug.assert(@sizeOf(WakeMetrics) == cache_line and @alignOf(WakeMetrics) == cache_line);
    std.debug.assert(@offsetOf(WakeMetrics, "wake_calls") == wake_metrics_layout.wake_calls_offset);
    std.debug.assert(@offsetOf(WakeMetrics, "wake_syscalls") == wake_metrics_layout.wake_syscalls_offset);
    std.debug.assert(@offsetOf(WakeMetrics, "padding") == wake_metrics_layout.padding_offset);
    std.debug.assert(@sizeOf(WakeHint) == cache_line and @alignOf(WakeHint) == cache_line);
    std.debug.assert(@offsetOf(WakeHint, "pending") == wake_hint_layout.pending_offset);
    std.debug.assert(@offsetOf(WakeHint, "padding") == wake_hint_layout.padding_offset);
}
