const std = @import("std");
const core = @import("style_core.zig");

fn token_text(source: []const u8, token: std.zig.Token) []const u8 {
    return source[token.loc.start..token.loc.end];
}

fn is_snake_case(name: []const u8) bool {
    var index: usize = 0;
    while (index < name.len and name[index] == '_') : (index += 1) {}
    if (index == name.len) return true;
    if (!std.ascii.isLower(name[index])) return false;
    for (name[index + 1 ..]) |byte| {
        if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_')) return false;
    }
    return true;
}

fn is_pascal_case(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isUpper(name[0])) return false;
    for (name[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    return true;
}

fn is_mixed_case_snake(name: []const u8) bool {
    var index: usize = 0;
    while (index < name.len and name[index] == '_') : (index += 1) {}
    if (index >= name.len) return false;
    if (!std.ascii.isLower(name[index])) return false;
    for (name[index + 1 ..]) |byte| {
        if (std.ascii.isUpper(byte)) return true;
    }
    return false;
}

fn report_name(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    token: std.zig.Token,
    kind: []const u8,
    name: []const u8,
) !void {
    try scan.report_fmt(
        path,
        core.line_of_offset(source, token.loc.start),
        .naming,
        "{s} name '{s}' violates naming conventions",
        .{ kind, name },
    );
}

fn is_primitive_type_name(name: []const u8) bool {
    const primitives = [_][]const u8{
        "anyerror",     "anyframe", "anyopaque", "anytype",      "bool",           "void",       "noreturn",
        "type",         "usize",    "isize",     "comptime_int", "comptime_float", "c_char",     "c_short",
        "c_ushort",     "c_int",    "c_uint",    "c_long",       "c_ulong",        "c_longlong", "c_ulonglong",
        "c_longdouble", "c_void",
    };
    for (primitives) |primitive| {
        if (std.mem.eql(u8, name, primitive)) return true;
    }
    if (name.len >= 2 and (name[0] == 'u' or name[0] == 'i' or name[0] == 'f')) {
        for (name[1..]) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
        }
        return true;
    }
    return false;
}

fn is_import_bound(tokens: []const std.zig.Token, source: []const u8, name: []const u8) bool {
    var index: usize = 0;
    while (index + 3 < tokens.len) : (index += 1) {
        if (tokens[index].tag != .keyword_const) continue;
        if (tokens[index + 1].tag != .identifier) continue;
        if (!std.mem.eql(u8, token_text(source, tokens[index + 1]), name)) continue;
        if (tokens[index + 2].tag != .equal) continue;
        if (tokens[index + 3].tag != .builtin) continue;
        if (std.mem.eql(u8, token_text(source, tokens[index + 3]), "@import")) return true;
    }
    return false;
}

fn is_type_start(
    scan: *const core.Scan,
    tokens: []const std.zig.Token,
    source: []const u8,
    index: usize,
) bool {
    if (index >= tokens.len) return false;
    const tag = tokens[index].tag;
    switch (tag) {
        .keyword_struct,
        .keyword_enum,
        .keyword_union,
        .keyword_opaque,
        .keyword_error,
        .keyword_fn,
        .keyword_extern,
        .keyword_packed,
        .keyword_align,
        .keyword_volatile,
        .keyword_allowzero,
        .keyword_addrspace,
        .keyword_if,
        .keyword_switch,
        .asterisk,
        .question_mark,
        .l_bracket,
        .l_paren,
        .builtin,
        => return true,
        .identifier => {
            const first_text = token_text(source, tokens[index]);
            if (is_primitive_type_name(first_text)) return true;
            var cursor = index;
            var last_text = first_text;
            while (cursor + 2 < tokens.len and tokens[cursor + 1].tag == .period and
                tokens[cursor + 2].tag == .identifier)
            {
                cursor += 2;
                last_text = token_text(source, tokens[cursor]);
            }
            const next_index = cursor + 1;
            const next_tag = if (next_index < tokens.len) tokens[next_index].tag else .eof;
            if (next_tag == .l_paren) {
                if (std.ascii.isUpper(last_text[0])) return true;
                if (is_primitive_type_name(last_text)) return true;
                return scan.has_type_factory(last_text);
            }
            if (std.ascii.isUpper(last_text[0])) return true;
            if (is_primitive_type_name(last_text)) return true;
            if (next_tag == .period and next_index + 1 < tokens.len and
                tokens[next_index + 1].tag == .question_mark)
            {
                return true;
            }
            return cursor != index and is_import_bound(tokens, source, first_text);
        },
        else => return false,
    }
}

fn is_type_valued_const(
    scan: *const core.Scan,
    tokens: []const std.zig.Token,
    source: []const u8,
    name_index: usize,
) bool {
    var cursor = name_index + 1;
    if (cursor < tokens.len and tokens[cursor].tag == .colon) {
        cursor += 1;
        if (cursor < tokens.len and tokens[cursor].tag == .identifier and
            std.mem.eql(u8, token_text(source, tokens[cursor]), "type"))
        {
            return true;
        }
        while (cursor < tokens.len) : (cursor += 1) {
            if (tokens[cursor].tag == .equal) break;
            if (tokens[cursor].tag == .semicolon) return true;
        }
    }
    if (cursor >= tokens.len or tokens[cursor].tag != .equal) return true;
    return is_type_start(scan, tokens, source, cursor + 1);
}

fn is_const_type_qualifier(tokens: []const std.zig.Token, const_index: usize) bool {
    if (const_index == 0) return false;
    const previous = tokens[const_index - 1].tag;
    return previous == .asterisk or previous == .r_bracket or previous == .r_paren or
        previous == .keyword_align or previous == .keyword_volatile or
        previous == .keyword_allowzero;
}

fn is_native_fn(tokens: []const std.zig.Token, fn_index: usize) bool {
    var index = fn_index;
    while (index > 0) {
        index -= 1;
        const tag = tokens[index].tag;
        if (tag == .keyword_extern or tag == .keyword_export) return true;
        if (tag == .keyword_pub or tag == .string_literal) continue;
        return false;
    }
    return false;
}

fn is_type_factory(
    tokens: []const std.zig.Token,
    source: []const u8,
    l_paren_index: usize,
) bool {
    var cursor = l_paren_index;
    var paren_depth: usize = 0;
    while (cursor < tokens.len) : (cursor += 1) {
        const tag = tokens[cursor].tag;
        if (tag == .l_paren) {
            paren_depth += 1;
        } else if (tag == .r_paren) {
            if (paren_depth == 0) return false;
            paren_depth -= 1;
            if (paren_depth == 0) {
                cursor += 1;
                break;
            }
        }
    }
    if (paren_depth != 0) return false;

    var last: ?std.zig.Token = null;
    var nested_paren: usize = 0;
    var nested_bracket: usize = 0;
    while (cursor < tokens.len) : (cursor += 1) {
        const tag = tokens[cursor].tag;
        if (tag == .l_brace) break;
        if (tag == .semicolon and nested_paren == 0 and nested_bracket == 0) break;
        if (tag == .l_paren) {
            nested_paren += 1;
        } else if (tag == .r_paren and nested_paren > 0) {
            nested_paren -= 1;
        } else if (tag == .l_bracket) {
            nested_bracket += 1;
        } else if (tag == .r_bracket and nested_bracket > 0) {
            nested_bracket -= 1;
        }
        last = tokens[cursor];
    }
    const final = last orelse return false;
    return final.tag == .identifier and std.mem.eql(u8, token_text(source, final), "type");
}

fn type_is_type_literal(
    tokens: []const std.zig.Token,
    source: []const u8,
    start: usize,
    end: usize,
) bool {
    var index = start;
    while (index < end) : (index += 1) {
        if (tokens[index].tag != .identifier) continue;
        return std.mem.eql(u8, token_text(source, tokens[index]), "type");
    }
    return false;
}

fn check_param_segment(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    start: usize,
    end: usize,
) !void {
    if (start >= end) return;
    var is_comptime = false;
    var colon_index: ?usize = null;
    var name_index: ?usize = null;
    var index = start;
    while (index < end) : (index += 1) {
        const tag = tokens[index].tag;
        if (tag == .keyword_comptime) {
            is_comptime = true;
            continue;
        }
        if (tag == .colon) {
            colon_index = index;
            break;
        }
        if (tag == .identifier and name_index == null) name_index = index;
    }
    const colon = colon_index orelse return;
    const name_at = name_index orelse return;
    const name = token_text(source, tokens[name_at]);
    if (std.mem.eql(u8, name, "_")) return;
    if (is_mixed_case_snake(name)) {
        try report_name(scan, path, source, tokens[name_at], "parameter", name);
        return;
    }
    if (is_pascal_case(name)) {
        if (is_comptime or type_is_type_literal(tokens, source, colon + 1, end)) return;
        try report_name(scan, path, source, tokens[name_at], "parameter", name);
        return;
    }
    if (!is_snake_case(name)) {
        try report_name(scan, path, source, tokens[name_at], "parameter", name);
    }
}

fn check_fn_params(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    l_paren_index: usize,
) !void {
    var index = l_paren_index + 1;
    var paren_depth: usize = 1;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var segment_start = index;
    while (index < tokens.len) : (index += 1) {
        const tag = tokens[index].tag;
        switch (tag) {
            .l_paren => paren_depth += 1,
            .r_paren => {
                if (paren_depth == 1 and bracket_depth == 0 and brace_depth == 0) {
                    try check_param_segment(scan, path, source, tokens, segment_start, index);
                    return;
                }
                if (paren_depth > 0) paren_depth -= 1;
            },
            .l_bracket => bracket_depth += 1,
            .r_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
            },
            .comma => if (paren_depth == 1 and bracket_depth == 0 and brace_depth == 0) {
                try check_param_segment(scan, path, source, tokens, segment_start, index);
                segment_start = index + 1;
            },
            else => {},
        }
    }
}

fn check_fn(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    fn_index: usize,
) !void {
    var cursor = fn_index + 1;
    var name_token: ?std.zig.Token = null;
    if (cursor < tokens.len and tokens[cursor].tag == .identifier) {
        name_token = tokens[cursor];
        cursor += 1;
    }
    while (cursor < tokens.len and tokens[cursor].tag != .l_paren) : (cursor += 1) {
        if (tokens[cursor].tag == .semicolon or tokens[cursor].tag == .l_brace or
            tokens[cursor].tag == .r_brace)
        {
            return;
        }
    }
    if (cursor >= tokens.len or tokens[cursor].tag != .l_paren) return;
    const l_paren_index = cursor;
    if (name_token) |token| {
        const name = token_text(source, token);
        if (!is_native_fn(tokens, fn_index)) {
            if (is_pascal_case(name)) {
                if (!is_type_factory(tokens, source, l_paren_index)) {
                    try report_name(scan, path, source, token, "function", name);
                }
            } else if (!is_snake_case(name)) {
                try report_name(scan, path, source, token, "function", name);
            }
        }
    }
    try check_fn_params(scan, path, source, tokens, l_paren_index);
}

fn is_capture_open(tokens: []const std.zig.Token, pipe_index: usize) bool {
    if (pipe_index == 0) return false;
    switch (tokens[pipe_index - 1].tag) {
        .keyword_catch, .keyword_errdefer, .keyword_else, .equal_angle_bracket_right => return true,
        .r_paren => {
            var depth: usize = 0;
            var cursor = pipe_index;
            while (cursor > 0) {
                cursor -= 1;
                const tag = tokens[cursor].tag;
                if (tag == .r_paren) {
                    depth += 1;
                } else if (tag == .l_paren) {
                    if (depth == 0) return false;
                    depth -= 1;
                    if (depth == 0) {
                        if (cursor == 0) return false;
                        const before = tokens[cursor - 1].tag;
                        return before == .keyword_if or before == .keyword_while or
                            before == .keyword_for;
                    }
                }
            }
            return false;
        },
        else => return false,
    }
}

fn check_capture(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
    pipe_index: usize,
) !void {
    if (!is_capture_open(tokens, pipe_index)) return;
    var cursor = pipe_index + 1;
    while (cursor < tokens.len and tokens[cursor].tag != .pipe) : (cursor += 1) {
        const tag = tokens[cursor].tag;
        if (tag == .identifier) {
            const name = token_text(source, tokens[cursor]);
            if (!std.mem.eql(u8, name, "_") and !is_snake_case(name)) {
                try report_name(scan, path, source, tokens[cursor], "capture", name);
            }
        } else if (tag != .asterisk and tag != .comma) {
            return;
        }
    }
}

pub fn collect_type_factories(
    scan: *core.Scan,
    source: []const u8,
    tokens: []const std.zig.Token,
) !void {
    var index: usize = 0;
    while (index < tokens.len) : (index += 1) {
        if (tokens[index].tag != .keyword_fn) continue;
        const name_index = index + 1;
        if (name_index >= tokens.len or tokens[name_index].tag != .identifier) continue;
        var cursor = name_index + 1;
        while (cursor < tokens.len and tokens[cursor].tag != .l_paren) : (cursor += 1) {
            if (tokens[cursor].tag == .semicolon or tokens[cursor].tag == .l_brace) break;
        }
        if (cursor >= tokens.len or tokens[cursor].tag != .l_paren) continue;
        var depth: usize = 0;
        while (cursor < tokens.len) : (cursor += 1) {
            if (tokens[cursor].tag == .l_paren) {
                depth += 1;
            } else if (tokens[cursor].tag == .r_paren) {
                if (depth == 0) break;
                depth -= 1;
                if (depth == 0) {
                    cursor += 1;
                    break;
                }
            }
        }
        if (depth != 0 or cursor >= tokens.len) continue;
        var returns_type = false;
        while (cursor < tokens.len) : (cursor += 1) {
            const tag = tokens[cursor].tag;
            if (tag == .l_brace or tag == .semicolon) break;
            if (tag == .identifier and std.mem.eql(u8, token_text(source, tokens[cursor]), "type")) {
                returns_type = true;
            }
        }
        if (returns_type) try scan.add_type_factory(token_text(source, tokens[name_index]));
    }
}

pub fn check_names(
    scan: *core.Scan,
    path: []const u8,
    source: []const u8,
    tokens: []const std.zig.Token,
) !void {
    try collect_type_factories(scan, source, tokens);
    var index: usize = 0;
    while (index < tokens.len) : (index += 1) {
        switch (tokens[index].tag) {
            .keyword_const, .keyword_var => {
                if (tokens[index].tag == .keyword_const and is_const_type_qualifier(tokens, index)) continue;
                const name_index = index + 1;
                if (name_index >= tokens.len or tokens[name_index].tag != .identifier) continue;
                const name = token_text(source, tokens[name_index]);
                if (std.mem.eql(u8, name, "_")) continue;
                const valid = if (tokens[index].tag == .keyword_var)
                    is_snake_case(name)
                else if (is_pascal_case(name))
                    is_type_valued_const(scan, tokens, source, name_index)
                else
                    is_snake_case(name);
                if (!valid) {
                    try report_name(scan, path, source, tokens[name_index], "declaration", name);
                }
            },
            .keyword_fn => try check_fn(scan, path, source, tokens, index),
            .pipe => try check_capture(scan, path, source, tokens, index),
            else => {},
        }
    }
}
