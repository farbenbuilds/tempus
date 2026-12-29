//! Pure NT namespace path prefix normalization for Windows final paths.

const std = @import("std");

/// Normalizes a `\\?\`, `\\?\UNC\`, or `\??\` prefix in place and returns the
/// normalized slice. UNC paths keep the normal `\\server\share\...` form.
pub fn normalize_in_place(buffer: []u8) []u8 {
    if (std.mem.startsWith(u8, buffer, "\\\\?\\UNC\\")) {
        const rest = buffer.len - 8;
        std.mem.copyForwards(u8, buffer[2 .. 2 + rest], buffer[8..]);
        buffer[0] = '\\';
        buffer[1] = '\\';
        return buffer[0 .. rest + 2];
    }
    if (std.mem.startsWith(u8, buffer, "\\\\?\\") or std.mem.startsWith(u8, buffer, "\\??\\")) {
        const rest = buffer.len - 4;
        std.mem.copyForwards(u8, buffer[0..rest], buffer[4..]);
        return buffer[0..rest];
    }
    return buffer;
}
