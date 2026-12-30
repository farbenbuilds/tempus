//! Shared bounded positional transfer loop for copyfile and sendfile.

const std = @import("std");
const errors = @import("../../core/error.zig");
const types = @import("types.zig");

const windows_handle_eof: u32 = 38;

const ReadStep = union(enum) {
    bytes: usize,
    eof,
    failure: errors.Failure,
};

fn is_windows_read_eof(result: errors.Failure) bool {
    if (result.kind != error.EndOfStream) return false;
    if (result.os.domain != .windows) return false;
    return result.os.value == windows_handle_eof;
}

// Win32 reports reads at EOF as ERROR_HANDLE_EOF instead of a zero-length
// success, while POSIX returns a zero-length pread result.
fn decode_read(result: errors.Result, want: usize) ReadStep {
    return switch (result) {
        .progress => |progress| blk: {
            if (progress.amount == 0) break :blk .eof;
            if (progress.amount > want) {
                break :blk .{ .failure = .{ .kind = error.Os } };
            }
            break :blk .{ .bytes = @intCast(progress.amount) };
        },
        .failure => |failure| if (is_windows_read_eof(failure))
            .eof
        else
            .{ .failure = failure },
    };
}

fn canceled(cancel: ?types.CancelCheck) bool {
    const probe = cancel orelse return false;
    return probe.requested();
}

/// Copies at most `limit` bytes between explicit positional offsets. Both
/// descriptors are read and written positionally, so neither descriptor cursor
/// is modified and concurrent transfers on the same file do not race.
pub fn run(
    comptime Common: type,
    input: Common.File,
    output: Common.File,
    input_offset: u64,
    output_offset: u64,
    limit: u64,
    scratch: []u8,
    max_chunk: usize,
    transferred: *u64,
) errors.Result {
    return run_with_cancel(
        Common,
        input,
        output,
        input_offset,
        output_offset,
        limit,
        scratch,
        max_chunk,
        transferred,
        null,
    );
}

/// Same bounded transfer loop with optional cooperative cancellation checks
/// before each read and write syscall; the written prefix stays explicit.
pub fn run_with_cancel(
    comptime Common: type,
    input: Common.File,
    output: Common.File,
    input_offset: u64,
    output_offset: u64,
    limit: u64,
    scratch: []u8,
    max_chunk: usize,
    transferred: *u64,
    cancel: ?types.CancelCheck,
) errors.Result {
    var in_offset = input_offset;
    var out_offset = output_offset;
    var remaining = limit;
    const chunk_limit = @min(scratch.len, max_chunk);
    // Bounded by the finite limit, EOF, cancellation, or an error.
    while (remaining > 0) {
        if (canceled(cancel)) return Common.fail_error(error.Canceled);
        const want: usize = @intCast(@min(remaining, @as(u64, @intCast(chunk_limit))));
        const buffer = scratch[0..want];
        const read_step = decode_read(Common.read(input, buffer, in_offset), want);
        const read_amount: usize = switch (read_step) {
            .bytes => |amount| amount,
            .eof => break,
            .failure => |failure| return .{ .failure = failure },
        };
        var written: usize = 0;
        // Bounded by the bytes read for this chunk.
        while (written < read_amount) {
            if (canceled(cancel)) return Common.fail_error(error.Canceled);
            const write_result = Common.write(output, buffer[written..read_amount], out_offset);
            const written_now: usize = switch (write_result) {
                .progress => |progress| @intCast(progress.amount),
                .failure => return write_result,
            };
            if (written_now == 0 or written_now > read_amount - written) {
                return Common.fail_error(error.Os);
            }
            written += written_now;
            out_offset = std.math.add(u64, out_offset, @intCast(written_now)) catch {
                return Common.fail_error(error.InvalidArgument);
            };
            transferred.* = std.math.add(u64, transferred.*, @intCast(written_now)) catch {
                return Common.fail_error(error.InvalidArgument);
            };
        }
        in_offset = std.math.add(u64, in_offset, @intCast(read_amount)) catch {
            return Common.fail_error(error.InvalidArgument);
        };
        remaining -= @as(u64, @intCast(read_amount));
    }
    return Common.ok(transferred.*);
}
