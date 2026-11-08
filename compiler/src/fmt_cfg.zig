//! Canonical formatters for the two configuration/source files `z fmt` must
//! cover besides `.z`/`.zui` (spec §17.1): `.ztheme` (§11.1.8) and `z.pkg`
//! (§13.1 TOML subset). Owned by tooling; called from `fmt.zig`.
//!
//! Both formatters are canonicalising and idempotent, and self-check semantic
//! equivalence: `format(canonical_format)` is parsed again and compared to the
//! input model before the result is returned (mismatch => error.FormatFailed).
//!
//! Rules
//! -----
//! `.ztheme`:
//!   * blocks are 4-space indented; `theme <name> {`, section blocks, and
//!     `key = value` entries one per line;
//!   * **key/block order is preserved** (documented policy: theme files are
//!     hand-curated; the formatter never reorders tokens, so light/dark stay
//!     where the author put them);
//!   * comments (`# ...`) are preserved and re-indented to their block;
//!   * trailing whitespace is removed; consecutive blank lines collapse to at
//!     most one and are only kept between top-level blocks (none inside
//!     blocks); exactly one trailing newline;
//!   * values are kept verbatim (trimmed) — semantic equality is checked on the
//!     block-path + key + value triples, ignoring comments/order/blank lines.
//!
//! `z.pkg` (TOML subset: tables, `key = value`, inline tables, arrays,
//! comments):
//!   * known tables use the canonical order `[package]`, `[build]`,
//!     `[dependencies]`, `[zig-dependencies]`, `[compiler]`, `[trust]`; unknown
//!     tables follow in their original relative order;
//!   * key order inside a table and inline-table field order are preserved;
//!   * `key = value` (single spaces); inline tables `{ a = 1, b = 2 }`; arrays
//!     `[a, b]`; comments are preserved (including trailing comments);
//!   * one blank line between tables, no trailing whitespace, exactly one
//!     trailing newline;
//!   * semantic equality compares the table/key/value model (comments and
//!     ordering ignored); duplicate tables/keys are rejected rather than
//!     silently changed.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = error{ FormatFailed, OutOfMemory };

// ===========================================================================
// Public entry points
// ===========================================================================

pub fn formatTheme(alloc: Allocator, source: []const u8) ![]u8 {
    const doc = try parseTheme(alloc, source);
    const out = try renderTheme(alloc, doc);
    const reparsed = parseTheme(alloc, out) catch return error.FormatFailed;
    if (!try themeSemanticEqual(alloc, doc, reparsed)) return error.FormatFailed;
    const out2 = try renderTheme(alloc, reparsed);
    if (!std.mem.eql(u8, out, out2)) return error.FormatFailed;
    return out;
}

pub fn formatManifest(alloc: Allocator, source: []const u8) ![]u8 {
    const doc = try parseManifest(alloc, source);
    const out = try renderManifest(alloc, doc);
    const reparsed = parseManifest(alloc, out) catch return error.FormatFailed;
    if (!try manifestSemanticEqual(alloc, doc, reparsed)) return error.FormatFailed;
    const out2 = try renderManifest(alloc, reparsed);
    if (!std.mem.eql(u8, out, out2)) return error.FormatFailed;
    return out;
}

// ===========================================================================
// Shared helpers
// ===========================================================================

fn splitLines(alloc: Allocator, source: []const u8) ![][]const u8 {
    var list = std.ArrayList([]const u8).init(alloc);
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| try list.append(line);
    if (source.len != 0 and source[source.len - 1] == '\n' and list.items.len != 0 and
        list.items[list.items.len - 1].len == 0)
    {
        _ = list.pop();
    }
    return list.toOwnedSlice();
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn validIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn validKey(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    }
    return true;
}

fn writeIndent(w: anytype, depth: usize) !void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try w.writeAll("    ");
}

fn dup(alloc: Allocator, text: []const u8) ![]const u8 {
    return alloc.dupe(u8, text);
}

/// Split at top-level `sep` (commas), respecting strings and ()[]{} nesting.
fn splitTopLevel(alloc: Allocator, text: []const u8, sep: u8) ![][]const u8 {
    var parts = std.ArrayList([]const u8).init(alloc);
    var start: usize = 0;
    var depth: i32 = 0;
    var i: usize = 0;
    var quote = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') quote = false;
            continue;
        }
        switch (c) {
            '"' => quote = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -= 1,
            else => {},
        }
        if (depth < 0) return error.FormatFailed;
        if (c == sep and depth == 0) {
            try parts.append(text[start..i]);
            start = i + 1;
        }
    }
    if (depth != 0) return error.FormatFailed;
    try parts.append(text[start..]);
    return parts.toOwnedSlice();
}

/// Index of the first top-level `=` (not inside strings/brackets), if any.
fn findTopLevelEq(text: []const u8) ?usize {
    var depth: i32 = 0;
    var i: usize = 0;
    var quote = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') quote = false;
            continue;
        }
        switch (c) {
            '"' => quote = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -= 1,
            '=' => if (depth == 0) return i,
            else => {},
        }
    }
    return null;
}

// ===========================================================================
// .ztheme
// ===========================================================================

const ThemeEntry = struct {
    key: []const u8,
    value: []const u8,
};

const ThemeItem = union(enum) {
    comment: []const u8,
    blank,
    entry: ThemeEntry,
    block: ThemeBlock,
};

const ThemeBlock = struct {
    name: []const u8,
    items: []ThemeItem,
};

const ThemeDoc = struct {
    name: []const u8,
    prologue: []ThemeItem,
    items: []ThemeItem,
    epilogue: []ThemeItem,
};

fn parseTheme(alloc: Allocator, source: []const u8) !ThemeDoc {
    const lines = try splitLines(alloc, source);
    var pos: usize = 0;
    var prologue = std.ArrayList(ThemeItem).init(alloc);
    // Everything before `theme <name> {` must be comments/blank lines.
    while (pos < lines.len) {
        const t = trimLine(lines[pos]);
        if (t.len == 0) {
            try prologue.append(.blank);
            pos += 1;
            continue;
        }
        if (t[0] == '#') {
            try prologue.append(.{ .comment = try dup(alloc, std.mem.trimRight(u8, t, " \t\r")) });
            pos += 1;
            continue;
        }
        break;
    }
    if (pos >= lines.len) return error.FormatFailed;
    const header = trimLine(lines[pos]);
    if (!std.mem.startsWith(u8, header, "theme ")) return error.FormatFailed;
    var rest = std.mem.trim(u8, header["theme ".len..], " \t\r");
    if (!std.mem.endsWith(u8, rest, "{")) return error.FormatFailed;
    rest = std.mem.trimRight(u8, rest[0 .. rest.len - 1], " \t\r");
    if (!validIdent(rest)) return error.FormatFailed;
    const name = try dup(alloc, rest);
    pos += 1;
    var items = std.ArrayList(ThemeItem).init(alloc);
    try parseThemeItems(alloc, &items, lines, &pos);
    if (pos >= lines.len) return error.FormatFailed;
    if (!std.mem.eql(u8, trimLine(lines[pos]), "}")) return error.FormatFailed;
    pos += 1;
    // Trailing comments after the theme block are kept in the epilogue.
    var epilogue = std.ArrayList(ThemeItem).init(alloc);
    while (pos < lines.len) {
        const t = trimLine(lines[pos]);
        if (t.len == 0) {
            try epilogue.append(.blank);
            pos += 1;
            continue;
        }
        if (t[0] == '#') {
            try epilogue.append(.{ .comment = try dup(alloc, std.mem.trimRight(u8, t, " \t\r")) });
            pos += 1;
            continue;
        }
        return error.FormatFailed;
    }
    return .{
        .name = name,
        .prologue = try prologue.toOwnedSlice(),
        .items = try items.toOwnedSlice(),
        .epilogue = try epilogue.toOwnedSlice(),
    };
}

fn parseThemeItems(alloc: Allocator, items: *std.ArrayList(ThemeItem), lines: [][]const u8, pos: *usize) !void {
    while (pos.* < lines.len) {
        const t = trimLine(lines[pos.*]);
        if (t.len == 0) {
            try items.append(.blank);
            pos.* += 1;
            continue;
        }
        if (t[0] == '#') {
            try items.append(.{ .comment = try dup(alloc, std.mem.trimRight(u8, t, " \t\r")) });
            pos.* += 1;
            continue;
        }
        if (std.mem.eql(u8, t, "}")) return;
        if (std.mem.endsWith(u8, t, "{")) {
            const name = std.mem.trimRight(u8, t[0 .. t.len - 1], " \t\r");
            if (!validIdent(name)) return error.FormatFailed;
            pos.* += 1;
            var children = std.ArrayList(ThemeItem).init(alloc);
            try parseThemeItems(alloc, &children, lines, pos);
            if (pos.* >= lines.len) return error.FormatFailed;
            if (!std.mem.eql(u8, trimLine(lines[pos.*]), "}")) return error.FormatFailed;
            pos.* += 1;
            try items.append(.{ .block = .{ .name = try dup(alloc, name), .items = try children.toOwnedSlice() } });
            continue;
        }
        const eq = findTopLevelEq(t) orelse return error.FormatFailed;
        const key = std.mem.trim(u8, t[0..eq], " \t");
        const value = std.mem.trim(u8, t[eq + 1 ..], " \t");
        if (!validKey(key) or value.len == 0) return error.FormatFailed;
        try items.append(.{ .entry = .{ .key = try dup(alloc, key), .value = try dup(alloc, value) } });
        pos.* += 1;
    }
}

fn isBlankItem(item: ThemeItem) bool {
    return item == .blank;
}

fn renderTheme(alloc: Allocator, doc: ThemeDoc) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try renderThemeItems(w, doc.prologue, 0);
    try w.print("theme {s} {{\n", .{doc.name});
    try renderThemeItems(w, doc.items, 1);
    try w.writeAll("}\n");
    try renderThemeItems(w, doc.epilogue, 0);
    return out.toOwnedSlice();
}

fn renderThemeItems(w: anytype, items: []const ThemeItem, depth: usize) !void {
    var i: usize = 0;
    while (i < items.len) {
        switch (items[i]) {
            .comment => |c| {
                try writeIndent(w, depth);
                try w.print("{s}\n", .{c});
                i += 1;
            },
            .blank => {
                // Keep at most one blank line, only between top-level items.
                var j = i;
                while (j < items.len and isBlankItem(items[j])) j += 1;
                if (depth == 0 and i > 0 and !isBlankItem(items[i - 1]) and j < items.len) {
                    try w.writeAll("\n");
                }
                i = j;
            },
            .entry => |e| {
                try writeIndent(w, depth);
                try w.print("{s} = {s}\n", .{ e.key, e.value });
                i += 1;
            },
            .block => |b| {
                try writeIndent(w, depth);
                try w.print("{s} {{\n", .{b.name});
                try renderThemeItems(w, b.items, depth + 1);
                try writeIndent(w, depth);
                try w.writeAll("}\n");
                i += 1;
            },
        }
    }
}

const ThemeFlatEntry = struct {
    path: []const u8,
    key: []const u8,
    value: []const u8,
};

fn collectThemeEntries(alloc: Allocator, items: []const ThemeItem, path: []const u8, out: *std.ArrayList(ThemeFlatEntry)) !void {
    for (items) |item| {
        switch (item) {
            .comment, .blank => {},
            .entry => |e| try out.append(.{ .path = path, .key = e.key, .value = e.value }),
            .block => |b| {
                const child = if (path.len == 0)
                    try dup(alloc, b.name)
                else
                    try std.fmt.allocPrint(alloc, "{s}.{s}", .{ path, b.name });
                try collectThemeEntries(alloc, b.items, child, out);
            },
        }
    }
}

fn themeSemanticEqual(alloc: Allocator, a: ThemeDoc, b: ThemeDoc) !bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    var ea = std.ArrayList(ThemeFlatEntry).init(alloc);
    var eb = std.ArrayList(ThemeFlatEntry).init(alloc);
    try collectThemeEntries(alloc, a.items, "", &ea);
    try collectThemeEntries(alloc, b.items, "", &eb);
    if (ea.items.len != eb.items.len) return false;
    for (ea.items) |x| {
        var found = false;
        for (eb.items) |y| {
            if (std.mem.eql(u8, x.path, y.path) and
                std.mem.eql(u8, x.key, y.key) and
                std.mem.eql(u8, x.value, y.value))
            {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

// ===========================================================================
// z.pkg (TOML subset)
// ===========================================================================

const ManifestValue = union(enum) {
    raw: []const u8,
    array: []ManifestValue,
    table: []ManifestField,
};

const ManifestField = struct {
    key: []const u8,
    value: ManifestValue,
    trailing_comment: ?[]const u8 = null,
};

const ManifestItem = union(enum) {
    comment: []const u8,
    blank,
    field: ManifestField,
};

const ManifestTable = struct {
    name: []const u8,
    items: []ManifestItem,
};

const ManifestDoc = struct {
    prologue: []ManifestItem,
    tables: []ManifestTable,
};

/// Canonical table order (task-109 / docs/packages.md): unknown tables keep
/// their relative input order after these.
pub const known_table_order = [_][]const u8{
    "package",
    "build",
    "dependencies",
    "zig-dependencies",
    "compiler",
    "trust",
};

fn parseManifest(alloc: Allocator, source: []const u8) !ManifestDoc {
    const lines = try splitLines(alloc, source);
    var prologue = std.ArrayList(ManifestItem).init(alloc);
    var tables = std.ArrayList(ManifestTable).init(alloc);
    var current_items = std.ArrayList(ManifestItem).init(alloc);
    var current_name: ?[]const u8 = null;

    for (lines) |raw| {
        const t = trimLine(raw);
        if (t.len == 0) {
            if (current_name == null) {
                try prologue.append(.blank);
            } else {
                try current_items.append(.blank);
            }
            continue;
        }
        if (t[0] == '#') {
            const comment = try dup(alloc, std.mem.trimRight(u8, t, " \t\r"));
            if (current_name == null) {
                try prologue.append(.{ .comment = comment });
            } else {
                try current_items.append(.{ .comment = comment });
            }
            continue;
        }
        if (t[0] == '[') {
            if (!std.mem.endsWith(u8, t, "]")) return error.FormatFailed;
            const name = std.mem.trim(u8, t[1 .. t.len - 1], " \t");
            if (!validKey(name)) return error.FormatFailed;
            if (current_name != null) {
                try tables.append(.{ .name = current_name.?, .items = try current_items.toOwnedSlice() });
                current_items = std.ArrayList(ManifestItem).init(alloc);
            } else {
                // Root key-values before the first table are not part of the
                // manifest subset; comments/blank lines are prologue only.
                for (prologue.items) |item| switch (item) {
                    .comment, .blank => {},
                    else => return error.FormatFailed,
                };
            }
            current_name = try dup(alloc, name);
            continue;
        }
        if (current_name == null) return error.FormatFailed;
        try current_items.append(.{ .field = try parseManifestField(alloc, t) });
    }
    if (current_name) |name| {
        try tables.append(.{ .name = name, .items = try current_items.toOwnedSlice() });
    }

    // Duplicate tables are rejected (they would not round-trip semantically).
    for (tables.items, 0..) |tbl, idx| {
        for (tables.items[idx + 1 ..]) |other| {
            if (std.mem.eql(u8, tbl.name, other.name)) return error.FormatFailed;
        }
    }
    return .{
        .prologue = try prologue.toOwnedSlice(),
        .tables = try tables.toOwnedSlice(),
    };
}

fn parseManifestField(alloc: Allocator, line: []const u8) !ManifestField {
    const eq = findTopLevelEq(line) orelse return error.FormatFailed;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    if (!validKey(key)) return error.FormatFailed;
    var rest = line[eq + 1 ..];
    var trailing: ?[]const u8 = null;
    // Split an unquoted trailing `#` comment.
    var i: usize = 0;
    var quote = false;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (quote) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') quote = false;
            continue;
        }
        if (c == '"') {
            quote = true;
            continue;
        }
        if (c == '#') {
            trailing = try dup(alloc, std.mem.trimRight(u8, rest[i..], " \t\r"));
            rest = rest[0..i];
            break;
        }
    }
    const value_text = std.mem.trim(u8, rest, " \t");
    if (value_text.len == 0) return error.FormatFailed;
    return .{
        .key = try dup(alloc, key),
        .value = try parseManifestValue(alloc, value_text),
        .trailing_comment = trailing,
    };
}

fn parseManifestValue(alloc: Allocator, text: []const u8) !ManifestValue {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return error.FormatFailed;
    if (t[0] == '"') {
        // Basic string: keep the literal verbatim (escapes untouched) and
        // require the remainder to be empty.
        var i: usize = 1;
        var closed = false;
        while (i < t.len) : (i += 1) {
            const c = t[i];
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') {
                closed = true;
                break;
            }
        }
        if (!closed) return error.FormatFailed;
        if (std.mem.trim(u8, t[i + 1 ..], " \t").len != 0) return error.FormatFailed;
        return .{ .raw = try dup(alloc, t) };
    }
    if (t[0] == '[') {
        if (!std.mem.endsWith(u8, t, "]")) return error.FormatFailed;
        const body = t[1 .. t.len - 1];
        var items = std.ArrayList(ManifestValue).init(alloc);
        const parts = try splitTopLevel(alloc, body, ',');
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            if (std.mem.indexOfScalar(u8, p, '#') != null) return error.FormatFailed;
            try items.append(try parseManifestValue(alloc, p));
        }
        return .{ .array = try items.toOwnedSlice() };
    }
    if (t[0] == '{') {
        if (!std.mem.endsWith(u8, t, "}")) return error.FormatFailed;
        const body = t[1 .. t.len - 1];
        var fields = std.ArrayList(ManifestField).init(alloc);
        const parts = try splitTopLevel(alloc, body, ',');
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            const eq = findTopLevelEq(p) orelse return error.FormatFailed;
            const key = std.mem.trim(u8, p[0..eq], " \t");
            const val = std.mem.trim(u8, p[eq + 1 ..], " \t");
            if (!validKey(key) or val.len == 0) return error.FormatFailed;
            // Duplicate inline-table fields would change semantics; reject.
            for (fields.items) |existing| {
                if (std.mem.eql(u8, existing.key, key)) return error.FormatFailed;
            }
            try fields.append(.{ .key = try dup(alloc, key), .value = try parseManifestValue(alloc, val) });
        }
        return .{ .table = try fields.toOwnedSlice() };
    }
    if (std.mem.indexOfAny(u8, t, "{}[]") != null) return error.FormatFailed;
    return .{ .raw = try dup(alloc, t) };
}

fn renderManifest(alloc: Allocator, doc: ManifestDoc) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();

    // Prologue comments only (blank lines are canonicalised around tables).
    var wrote_any = false;
    for (doc.prologue) |item| switch (item) {
        .comment => |c| {
            try w.print("{s}\n", .{c});
            wrote_any = true;
        },
        .blank, .field => {},
    };

    // Canonical table order: known tables first, unknown tables afterwards in
    // their original relative order.
    var emitted = std.ArrayList(bool).init(alloc);
    try emitted.resize(doc.tables.len);
    @memset(emitted.items, false);

    var order = std.ArrayList(usize).init(alloc);
    for (known_table_order) |known| {
        for (doc.tables, 0..) |tbl, idx| {
            if (!emitted.items[idx] and std.mem.eql(u8, tbl.name, known)) {
                try order.append(idx);
                emitted.items[idx] = true;
            }
        }
    }
    for (doc.tables, 0..) |_, idx| {
        if (!emitted.items[idx]) try order.append(idx);
    }

    for (order.items) |idx| {
        if (wrote_any) try w.writeAll("\n");
        const tbl = doc.tables[idx];
        try w.print("[{s}]\n", .{tbl.name});
        try renderManifestItems(alloc, w, tbl.items);
        wrote_any = true;
    }
    if (out.items.len != 0 and out.items[out.items.len - 1] != '\n') try out.append('\n');
    return out.toOwnedSlice();
}

fn renderManifestItems(alloc: Allocator, w: anytype, items: []const ManifestItem) !void {
    _ = alloc;
    var pending_blank = false;
    var wrote = false;
    for (items) |item| {
        switch (item) {
            .blank => pending_blank = true,
            .comment => |c| {
                if (pending_blank and wrote) try w.writeAll("\n");
                pending_blank = false;
                try w.print("{s}\n", .{c});
                wrote = true;
            },
            .field => |f| {
                if (pending_blank and wrote) try w.writeAll("\n");
                pending_blank = false;
                try w.print("{s} = ", .{f.key});
                try renderManifestValue(w, f.value);
                if (f.trailing_comment) |tc| try w.print(" {s}", .{tc});
                try w.writeAll("\n");
                wrote = true;
            },
        }
    }
}

fn renderManifestValue(w: anytype, value: ManifestValue) !void {
    switch (value) {
        .raw => |r| try w.writeAll(r),
        .array => |arr| {
            try w.writeAll("[");
            for (arr, 0..) |v, idx| {
                if (idx != 0) try w.writeAll(", ");
                try renderManifestValue(w, v);
            }
            try w.writeAll("]");
        },
        .table => |fields| {
            if (fields.len == 0) {
                try w.writeAll("{}");
                return;
            }
            try w.writeAll("{ ");
            for (fields, 0..) |f, idx| {
                if (idx != 0) try w.writeAll(", ");
                try w.print("{s} = ", .{f.key});
                try renderManifestValue(w, f.value);
            }
            try w.writeAll(" }");
        },
    }
}

fn manifestValueEqual(a: ManifestValue, b: ManifestValue) bool {
    return switch (a) {
        .raw => |x| switch (b) {
            .raw => |y| std.mem.eql(u8, x, y),
            else => false,
        },
        .array => |x| switch (b) {
            .array => |y| blk: {
                if (x.len != y.len) break :blk false;
                for (x, y) |xa, ya| {
                    if (!manifestValueEqual(xa, ya)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .table => |x| switch (b) {
            .table => |y| blk: {
                if (x.len != y.len) break :blk false;
                for (x) |xf| {
                    var found = false;
                    for (y) |yf| {
                        if (std.mem.eql(u8, xf.key, yf.key) and manifestValueEqual(xf.value, yf.value)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
    };
}

fn manifestSemanticEqual(alloc: Allocator, a: ManifestDoc, b: ManifestDoc) !bool {
    _ = alloc;
    if (a.tables.len != b.tables.len) return false;
    for (a.tables) |ta| {
        var tb_opt: ?ManifestTable = null;
        for (b.tables) |tb| {
            if (std.mem.eql(u8, ta.name, tb.name)) tb_opt = tb;
        }
        const tb = tb_opt orelse return false;
        // Count fields (order independent, comments ignored).
        var fa_count: usize = 0;
        var fb_count: usize = 0;
        for (ta.items) |item| if (item == .field) {
            fa_count += 1;
        };
        for (tb.items) |item| if (item == .field) {
            fb_count += 1;
        };
        if (fa_count != fb_count) return false;
        for (ta.items) |item| switch (item) {
            .field => |fa| {
                var found = false;
                for (tb.items) |bitem| switch (bitem) {
                    .field => |fb| {
                        if (std.mem.eql(u8, fa.key, fb.key) and manifestValueEqual(fa.value, fb.value)) found = true;
                    },
                    else => {},
                };
                if (!found) return false;
            },
            else => {},
        };
    }
    return true;
}
