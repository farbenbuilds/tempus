const std = @import("std");
const core = @import("style_core.zig");
const naming = @import("style_naming.zig");

pub const max_source_bytes = core.max_source_bytes;
pub const Rule = core.Rule;
pub const Diagnostic = core.Diagnostic;
pub const Summary = core.Summary;
pub const Scan = core.Scan;

fn is_main_path(path: []const u8) bool {
    return std.mem.eql(u8, path, "tests/main.zig");
}

fn comment_on_line(comments: []const core.Comment, line: usize) bool {
    for (comments) |comment| {
        if (comment.line == line and comment.has_text) return true;
    }
    return false;
}

fn standalone_comment_on_line(comments: []const core.Comment, line: usize) bool {
    for (comments) |comment| {
        if (comment.line == line and comment.full_line and comment.has_text) return true;
    }
    return false;
}

fn leading_standalone_comment(comments: []const core.Comment, line: usize) bool {
    if (line <= 1) return false;
    return standalone_comment_on_line(comments, line - 1);
}

fn line_has_catch_token(source: []const u8, tokens: []const std.zig.Token, line: usize) bool {
    for (tokens) |token| {
        if (token.tag != .keyword_catch) continue;
        if (core.line_of_offset(source, token.loc.start) == line) return true;
    }
    return false;
}

fn leading_catch_group_comment(
    comments: []const core.Comment,
    source: []const u8,
    tokens: []const std.zig.Token,
    line: usize,
) bool {
    if (line <= 1) return false;
    var current = line - 1;
    while (current >= 1) {
        if (standalone_comment_on_line(comments, current)) return true;
        if (!line_has_catch_token(source, tokens, current)) return false;
        if (current == 1) return false;
        current -= 1;
    }
    return false;
}

fn statement_reason(comments: []const core.Comment, line: usize) bool {
    return comment_on_line(comments, line) or leading_standalone_comment(comments, line);
}

fn comment_inside(comments: []const core.Comment, start: usize, end: usize) bool {
    for (comments) |comment| {
        if (comment.has_text and comment.start >= start and comment.start < end) return true;
    }
    return false;
}

fn check_catch(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    comments: []const core.Comment,
    index: usize,
) !void {
    if (index + 1 >= tokens.len) return;
    const next = tokens[index + 1].tag;
    if (next == .l_brace) {
        if (index + 2 >= tokens.len or tokens[index + 2].tag != .r_brace) return;
        const catch_line = core.line_of_offset(source, tokens[index].loc.start);
        const brace_line = core.line_of_offset(source, tokens[index + 2].loc.start);
        const reason = statement_reason(comments, catch_line) or
            comment_on_line(comments, brace_line) or
            leading_standalone_comment(comments, brace_line) or
            leading_catch_group_comment(comments, source, tokens, catch_line) or
            comment_inside(comments, tokens[index + 1].loc.end, tokens[index + 2].loc.start);
        if (!reason) {
            try scan.report(path, catch_line, .catch_reason, "empty catch requires a reason comment");
        }
        return;
    }
    if (next == .keyword_unreachable) {
        const catch_line = core.line_of_offset(source, tokens[index].loc.start);
        const unreachable_line = core.line_of_offset(source, tokens[index + 1].loc.start);
        if (!statement_reason(comments, catch_line) and
            !statement_reason(comments, unreachable_line) and
            !leading_catch_group_comment(comments, source, tokens, catch_line))
        {
            try scan.report(
                path,
                catch_line,
                .catch_reason,
                "catch unreachable requires a written reason comment",
            );
        }
    }
}

fn check_while(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    comments: []const core.Comment,
    index: usize,
) !void {
    if (index + 3 >= tokens.len) return;
    if (tokens[index + 1].tag != .l_paren) return;
    if (tokens[index + 2].tag != .identifier) return;
    if (!std.mem.eql(u8, source[tokens[index + 2].loc.start..tokens[index + 2].loc.end], "true")) return;
    if (tokens[index + 3].tag != .r_paren) return;
    const line = core.line_of_offset(source, tokens[index].loc.start);
    if (!statement_reason(comments, line)) {
        try scan.report(path, line, .loop_reason, "while (true) requires a written bound comment");
    }
}

fn valid_test_name(raw: []const u8) bool {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return false;
    const name = raw[1 .. raw.len - 1];
    const separator = std.mem.indexOf(u8, name, ": ") orelse return false;
    if (separator == 0) return false;
    const behavior_start = separator + 2;
    if (behavior_start >= name.len) return false;
    const area = name[0..separator];
    const behavior = name[behavior_start..];
    if (std.mem.trim(u8, area, " \t").len != area.len) return false;
    if (std.mem.trim(u8, behavior, " \t").len != behavior.len) return false;
    return true;
}

fn check_test_name(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    index: usize,
) !void {
    if (index + 1 >= tokens.len or tokens[index + 1].tag != .string_literal) return;
    const token = tokens[index + 1];
    const raw = source[token.loc.start..token.loc.end];
    if (!valid_test_name(raw)) {
        try scan.report(
            path,
            core.line_of_offset(source, token.loc.start),
            .test_name,
            "named test must use '<Area>: <behavior>' format",
        );
    }
}

fn check_statements(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    comments: []const core.Comment,
) !void {
    var index: usize = 0;
    while (index < tokens.len) : (index += 1) {
        switch (tokens[index].tag) {
            .keyword_catch => try check_catch(scan, path, source, tokens, comments, index),
            .keyword_while => try check_while(scan, path, source, tokens, comments, index),
            .keyword_test => try check_test_name(scan, path, source, tokens, index),
            else => {},
        }
    }
}

fn is_import_builtin(source: []const u8, token: std.zig.Token) bool {
    if (token.tag != .builtin) return false;
    return std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import");
}

fn import_path_from_token(source: []const u8, token: std.zig.Token) ?[]const u8 {
    const raw = source[token.loc.start..token.loc.end];
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn check_test_block_imports(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
) !void {
    if (is_main_path(path)) return;
    var index: usize = 0;
    while (index + 2 < tokens.len) : (index += 1) {
        if (!is_import_builtin(source, tokens[index])) continue;
        if (tokens[index + 1].tag != .l_paren) continue;
        if (tokens[index + 2].tag != .string_literal) continue;
        const import_path = import_path_from_token(source, tokens[index + 2]) orelse continue;
        if (!std.mem.endsWith(u8, import_path, "_test.zig")) continue;
        try scan.report(
            path,
            core.line_of_offset(source, tokens[index].loc.start),
            .test_block_import,
            "test sources must be aggregated directly by tests/main.zig",
        );
    }
}

pub fn collect_imports(allocator: std.mem.Allocator, source: [:0]const u8) ![][]const u8 {
    const tokens = try core.tokenize(allocator, source);
    defer allocator.free(tokens);
    var imports: std.ArrayList([]const u8) = .empty;
    errdefer imports.deinit(allocator);
    var index: usize = 0;
    while (index + 2 < tokens.len) : (index += 1) {
        if (!is_import_builtin(source, tokens[index])) continue;
        if (tokens[index + 1].tag != .l_paren) continue;
        if (tokens[index + 2].tag != .string_literal) continue;
        const import_path = import_path_from_token(source, tokens[index + 2]) orelse continue;
        try imports.append(allocator, import_path);
    }
    return imports.toOwnedSlice(allocator);
}

pub fn has_test_keyword(source: [:0]const u8) bool {
    var tokenizer = std.zig.Tokenizer.init(source);
    // Tokenizer iteration is bounded by the finite source and ends at eof.
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return false;
        if (token.tag == .keyword_test) return true;
    }
}

fn has_import(imports: []const []const u8, rel_path: []const u8) bool {
    for (imports) |import_path| {
        if (std.mem.eql(u8, import_path, rel_path)) return true;
    }
    return false;
}

pub fn check_aggregation(
    scan: *Scan,
    rel_path: []const u8,
    display_path: []const u8,
    has_test_token: bool,
    main_imports: []const []const u8,
) !void {
    if (std.mem.eql(u8, rel_path, "main.zig")) return;
    const is_support = std.mem.eql(u8, rel_path, "support.zig");
    if (is_support) {
        if (has_test_token) {
            try scan.report(
                display_path,
                1,
                .support_test,
                "tests/support.zig must not contain test blocks",
            );
        }
        return;
    }
    const is_test_file = std.mem.endsWith(u8, rel_path, "_test.zig");
    if (!has_test_token and !is_test_file) return;
    if (!has_import(main_imports, rel_path)) {
        try scan.report(
            display_path,
            1,
            .test_aggregation,
            "test file must be directly aggregated by tests/main.zig",
        );
    }
}

pub fn collect_type_factories(scan: *Scan, source: [:0]const u8) !void {
    const tokens = try core.tokenize(scan.allocator, source);
    defer scan.allocator.free(tokens);
    try naming.collect_type_factories(scan, source, tokens);
}

pub fn check_source(scan: *Scan, path: []const u8, source: [:0]const u8) !Summary {
    try core.check_file_and_lines(scan, path, source);
    const tokens = try core.tokenize(scan.allocator, source);
    defer scan.allocator.free(tokens);
    const comments = try core.collect_comments(scan.allocator, source, tokens);
    defer scan.allocator.free(comments);
    try core.check_markers(scan, path, source, comments);
    try core.check_builtins(scan, path, source, tokens);
    try naming.check_names(scan, path, source, tokens);
    try check_statements(scan, path, source, tokens, comments);
    try check_test_block_imports(scan, path, source, tokens);
    var has_test = false;
    for (tokens) |token| {
        if (token.tag == .keyword_test) {
            has_test = true;
            break;
        }
    }
    return .{ .has_test_keyword = has_test };
}

fn check_debug_print(
    scan: *Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
) !void {
    var index: usize = 0;
    while (index + 4 < tokens.len) : (index += 1) {
        if (tokens[index].tag != .identifier) continue;
        if (tokens[index + 1].tag != .period) continue;
        if (tokens[index + 2].tag != .identifier) continue;
        if (tokens[index + 3].tag != .period) continue;
        if (tokens[index + 4].tag != .identifier) continue;
        const first = source[tokens[index].loc.start..tokens[index].loc.end];
        const second = source[tokens[index + 2].loc.start..tokens[index + 2].loc.end];
        const third = source[tokens[index + 4].loc.start..tokens[index + 4].loc.end];
        if (std.mem.eql(u8, first, "std") and std.mem.eql(u8, second, "debug") and
            std.mem.eql(u8, third, "print"))
        {
            try scan.report(
                path,
                core.line_of_offset(source, tokens[index].loc.start),
                .debug_print,
                "benchmark sources must not call std.debug.print",
            );
        }
    }
}

pub fn check_bench_source(scan: *Scan, path: []const u8, source: [:0]const u8) !void {
    const summary = try check_source(scan, path, source);
    if (summary.has_test_keyword) {
        try scan.report(path, 1, .bench_test, "benchmark sources must not contain test blocks");
    }
    const tokens = try core.tokenize(scan.allocator, source);
    defer scan.allocator.free(tokens);
    try check_debug_print(scan, path, source, tokens);
}
