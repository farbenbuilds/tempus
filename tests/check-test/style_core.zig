const std = @import("std");

pub const max_columns: usize = 120;
pub const max_lines: usize = 600;
pub const max_source_bytes: usize = 1 << 20;

pub const Rule = enum {
    file_name,
    line_length,
    file_length,
    comment_marker,
    forbidden_builtin,
    naming,
    catch_reason,
    loop_reason,
    test_name,
    test_block_import,
    test_aggregation,
    support_test,
    bench_test,
    debug_print,
};

pub const Diagnostic = struct {
    path: []u8,
    line: usize,
    rule: Rule,
    message: []u8,
};

pub const Summary = struct {
    has_test_keyword: bool,
};

pub const Scan = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,
    type_factories: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Scan {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scan) void {
        for (self.items.items) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.message);
        }
        self.items.deinit(self.allocator);
        for (self.type_factories.items) |name| self.allocator.free(name);
        self.type_factories.deinit(self.allocator);
    }

    pub fn has_type_factory(self: *const Scan, name: []const u8) bool {
        for (self.type_factories.items) |known| {
            if (std.mem.eql(u8, known, name)) return true;
        }
        return false;
    }

    pub fn add_type_factory(self: *Scan, name: []const u8) !void {
        if (self.has_type_factory(name)) return;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.type_factories.append(self.allocator, owned);
    }

    pub fn report(
        self: *Scan,
        path: []const u8,
        line: usize,
        rule: Rule,
        message: []const u8,
    ) !void {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_message = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(owned_message);
        try self.items.append(self.allocator, .{
            .path = owned_path,
            .line = line,
            .rule = rule,
            .message = owned_message,
        });
    }

    pub fn report_fmt(
        self: *Scan,
        path: []const u8,
        line: usize,
        rule: Rule,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const message = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(message);
        try self.report(path, line, rule, message);
    }

    pub fn has_rule(self: *const Scan, rule: Rule) bool {
        for (self.items.items) |item| {
            if (item.rule == rule) return true;
        }
        return false;
    }
};

pub const Comment = struct {
    start: usize,
    end: usize,
    line: usize,
    full_line: bool,
    has_text: bool,
};

pub fn line_of_offset(source: []const u8, offset: usize) usize {
    const limit = @min(offset, source.len);
    return std.mem.count(u8, source[0..limit], "\n") + 1;
}

pub fn tokenize(allocator: std.mem.Allocator, source: [:0]const u8) ![]std.zig.Token {
    var list: std.ArrayList(std.zig.Token) = .empty;
    errdefer list.deinit(allocator);
    var tokenizer = std.zig.Tokenizer.init(source);
    // Tokenizer iteration is bounded by the finite source and ends at eof.
    while (true) {
        const token = tokenizer.next();
        try list.append(allocator, token);
        if (token.tag == .eof) break;
    }
    return list.toOwnedSlice(allocator);
}

fn comment_body(source: []const u8, start: usize, end: usize) []const u8 {
    const raw = source[start..end];
    if (raw.len <= 2) return "";
    var body = raw[2..];
    if (body.len > 0 and (body[0] == '/' or body[0] == '!')) body = body[1..];
    return body;
}

pub fn comment_content(source: []const u8, comment: Comment) []const u8 {
    return comment_body(source, comment.start, comment.end);
}

fn is_full_line_comment(source: []const u8, start: usize) bool {
    var index = start;
    while (index > 0) {
        index -= 1;
        const byte = source[index];
        if (byte == '\n') return true;
        if (byte != ' ' and byte != '\t' and byte != '\r') return false;
    }
    return true;
}

fn append_comment(
    allocator: std.mem.Allocator,
    source: []const u8,
    start: usize,
    end: usize,
    comments: *std.ArrayList(Comment),
) !void {
    var stop = end;
    if (stop > start and source[stop - 1] == '\r') stop -= 1;
    if (stop < start + 2) return;
    const raw = source[start..stop];
    if (raw[0] != '/' or raw[1] != '/') return;
    const body = comment_body(source, start, stop);
    try comments.append(allocator, .{
        .start = start,
        .end = stop,
        .line = line_of_offset(source, start),
        .full_line = is_full_line_comment(source, start),
        .has_text = std.mem.trim(u8, body, " \t\r").len > 0,
    });
}

fn scan_comment_gap(
    allocator: std.mem.Allocator,
    source: []const u8,
    start: usize,
    end: usize,
    comments: *std.ArrayList(Comment),
) !void {
    var index = start;
    while (index < end) {
        const found = std.mem.indexOfPos(u8, source[0..end], index, "//") orelse return;
        const newline = std.mem.indexOfScalarPos(u8, source, found, '\n') orelse source.len;
        const stop = @min(newline, end);
        try append_comment(allocator, source, found, stop, comments);
        if (newline >= end) return;
        index = newline + 1;
    }
}

pub fn collect_comments(
    allocator: std.mem.Allocator,
    source: []const u8,
    tokens: []const std.zig.Token,
) ![]Comment {
    var comments: std.ArrayList(Comment) = .empty;
    errdefer comments.deinit(allocator);
    var cursor: usize = 0;
    for (tokens) |token| {
        if (token.tag == .eof) {
            try scan_comment_gap(allocator, source, cursor, source.len, &comments);
            cursor = source.len;
            break;
        }
        try scan_comment_gap(allocator, source, cursor, token.loc.start, &comments);
        if (token.tag == .doc_comment or token.tag == .container_doc_comment) {
            try append_comment(allocator, source, token.loc.start, token.loc.end, &comments);
        }
        cursor = token.loc.end;
    }
    return comments.toOwnedSlice(allocator);
}

pub fn is_identifier_char(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

pub fn contains_marker(comment: []const u8, marker: []const u8) bool {
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, comment, search_from, marker)) |position| {
        const before_ok = position == 0 or !is_identifier_char(comment[position - 1]);
        const after_position = position + marker.len;
        const after_ok = after_position == comment.len or !is_identifier_char(comment[after_position]);
        if (before_ok and after_ok) return true;
        search_from = position + 1;
    }
    return false;
}

fn is_snake_file(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".zig")) return false;
    const stem = name[0 .. name.len - 4];
    if (stem.len == 0) return false;
    for (stem) |byte| {
        if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_')) return false;
    }
    return true;
}

pub fn check_file_and_lines(scan: *Scan, path: []const u8, source: []const u8) !void {
    const base_name = std.fs.path.basename(path);
    if (!is_snake_file(base_name)) {
        try scan.report_fmt(path, 1, .file_name, "source file name '{s}' must be snake_case", .{base_name});
    }
    var line_number: usize = 1;
    var iterator = std.mem.splitScalar(u8, source, '\n');
    while (iterator.next()) |raw_line| : (line_number += 1) {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len > max_columns) {
            try scan.report_fmt(path, line_number, .line_length, "line exceeds {d} columns", .{max_columns});
        }
    }
    const trailing = if (source.len > 0 and source[source.len - 1] != '\n') @as(usize, 1) else 0;
    const line_count = if (source.len == 0) 0 else std.mem.count(u8, source, "\n") + trailing;
    if (line_count > max_lines) {
        try scan.report_fmt(path, max_lines + 1, .file_length, "file exceeds {d} lines", .{max_lines});
    }
}

pub fn check_markers(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    comments: []const Comment,
) !void {
    const markers = [_][]const u8{ "TODO", "FIXME", "XXX", "HACK" };
    for (comments) |comment| {
        const content = comment_content(source, comment);
        for (markers) |marker| {
            if (!contains_marker(content, marker)) continue;
            try scan.report_fmt(path, comment.line, .comment_marker, "forbidden comment marker {s}", .{marker});
            break;
        }
    }
}

pub fn check_builtins(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
) !void {
    const forbidden = [_][]const u8{
        "@setRuntimeSafety",
        "@intFromEnum",
        "@enumFromInt",
    };
    for (tokens) |token| {
        if (token.tag != .builtin) continue;
        const text = source[token.loc.start..token.loc.end];
        for (forbidden) |builtin_name| {
            if (!std.mem.eql(u8, text, builtin_name)) continue;
            try scan.report_fmt(
                path,
                line_of_offset(source, token.loc.start),
                .forbidden_builtin,
                "forbidden builtin {s}",
                .{builtin_name},
            );
            break;
        }
    }
}
