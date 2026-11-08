//! §18 security lint rules — pure, line-based detection helpers (M3-2).
//!
//! This module is deliberately **not** AST based: `pipeline.zig` (owned by
//! backend) can call these helpers per source line and turn the emitted
//! diagnostics into warnings without any new parser state. The rules are
//! conservative and may produce false positives; see the limitations below.
//!
//! Public API:
//!   pub const Rule = struct { code, name, message }
//!   pub const RULES: [3]Rule
//!   pub fn check_line(line, line_no, sink: *Sink) void
//!   pub fn check_source(source, sink: *Sink) void
//!   pub const Diagnostic = struct { code, line, column, message }
//!   pub const Sink = struct { ctx, emit_fn; emit(diag) }
//!
//! Rules:
//!   L0007 hardcoded secret: secret-looking identifier assigned/passed a string
//!         literal of length >= 8. Secret names: password/passwd/secret/token/
//!         api_key/apikey/access_key/private_key/auth_key/credential (ignoring
//!         case, `_` and `-`).
//!   L0008 path traversal: a string literal containing `../`, or a filesystem
//!         call (fs_read/fs_write/fs_open/fs_remove/fs_create/fs_rename/
//!         readFile/writeFile/read_file/write_file) combined with `+` where at
//!         least one operand is not a string literal (possible user input).
//!   L0009 SQL concatenation: a SELECT/INSERT/UPDATE/DELETE string literal
//!         concatenated with `+` in the same statement.
//!
//! Limitations (false positives are possible, by design "conservative"):
//!   * line based: no AST/type/dataflow, no interprocedural analysis, no
//!     unsafe-block tracking (L0009 fires inside or outside `unsafe`);
//!   * comment-only and trailing `//` comments are ignored; a `//` inside a
//!     string literal is not treated as a comment;
//!   * single-quoted char literals are skipped, multi-line strings unsupported;
//!   * L0007 flags secret-looking token names even when they hold placeholders;
//!     L0008 flags any `../` literal even without a filesystem call.
//!
//! Owner: tooling. `main.zig`/`pipeline.zig` wiring is done by the Lead.

const std = @import("std");

pub const Rule = struct {
    code: []const u8,
    name: []const u8,
    message: []const u8,
};

pub const L0007 = Rule{
    .code = "L0007",
    .name = "hardcoded-secret",
    .message = "hardcoded secret in string literal (length >= 8); load it from config/env instead",
};

pub const L0008 = Rule{
    .code = "L0008",
    .name = "path-traversal-risk",
    .message = "possible path traversal: '..' literal or user input concatenated into a filesystem call",
};

pub const L0009 = Rule{
    .code = "L0009",
    .name = "sql-string-concatenation",
    .message = "SQL statement built by string concatenation; use parameterized queries",
};

pub const RULES = [_]Rule{ L0007, L0008, L0009 };

pub const Diagnostic = struct {
    code: []const u8,
    /// 1-based source line.
    line: usize,
    /// 1-based column of the first relevant token/literal.
    column: usize,
    message: []const u8,
};

/// Minimal no-allocation diagnostic sink. `pipeline.zig` supplies a callback
/// that forwards to its `diag.DiagBag` (warnings are best effort).
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    emit_fn: ?*const fn (ctx: ?*anyopaque, diagnostic: Diagnostic) void = null,

    pub fn emit(self: *Sink, diagnostic: Diagnostic) void {
        if (self.emit_fn) |f| f(self.ctx, diagnostic);
    }
};

/// Check one source line (without the trailing newline). `line_no` is 1-based.
pub fn check_line(line: []const u8, line_no: usize, sink: *Sink) void {
    const code = stripLineComment(line);
    if (std.mem.trim(u8, code, " \t\r").len == 0) return;

    if (findHardcodedSecret(code)) |col| {
        sink.emit(.{ .code = L0007.code, .line = line_no, .column = col + 1, .message = L0007.message });
    }
    if (findPathTraversal(code)) |col| {
        sink.emit(.{ .code = L0008.code, .line = line_no, .column = col + 1, .message = L0008.message });
    }
    if (findSqlConcatenation(code)) |col| {
        sink.emit(.{ .code = L0009.code, .line = line_no, .column = col + 1, .message = L0009.message });
    }
}

/// Check every line of `source`; reports 1-based line numbers.
pub fn check_source(source: []const u8, sink: *Sink) void {
    var it = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 1;
    while (it.next()) |line| : (line_no += 1) {
        check_line(line, line_no, sink);
    }
}

// ---------------------------------------------------------------------------
// Shared scanning helpers (no allocation)
// ---------------------------------------------------------------------------

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn skipSpace(code: []const u8, from: usize) usize {
    var i = from;
    while (i < code.len and (code[i] == ' ' or code[i] == '\t' or code[i] == '\r')) i += 1;
    return i;
}

/// Cut a trailing `//` comment, respecting string/char literals and escapes.
fn stripLineComment(line: []const u8) []const u8 {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') return line[0..i];
    }
    return line;
}

const StrLit = struct {
    /// Quote position (inclusive).
    quote_start: usize,
    /// First content byte.
    content_start: usize,
    /// One past the last content byte.
    content_end: usize,
};

fn parseStringAt(code: []const u8, quote_pos: usize) ?StrLit {
    if (quote_pos >= code.len or code[quote_pos] != '"') return null;
    var i = quote_pos + 1;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '"') {
            return .{ .quote_start = quote_pos, .content_start = quote_pos + 1, .content_end = i };
        }
    }
    return null;
}

/// First `"`-literal whose content contains `needle`; returns the quote index.
fn findLiteralContaining(code: []const u8, needle: []const u8) ?usize {
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        if (code[i] != '"') continue;
        const lit = parseStringAt(code, i) orelse return null;
        if (std.mem.indexOf(u8, code[lit.content_start..lit.content_end], needle) != null) return i;
        i = lit.content_end;
    }
    return null;
}

/// Start of the current statement-ish segment (used for L0007 key context).
fn segmentStart(code: []const u8, pos: usize) usize {
    var seg: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < pos) : (i += 1) {
        const c = code[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == ';' or c == '{' or c == '}') seg = i + 1;
    }
    return seg;
}

fn isAssignEq(code: []const u8, i: usize) bool {
    if (code[i] != '=') return false;
    if (i + 1 < code.len and (code[i + 1] == '=' or code[i + 1] == '>')) return false;
    if (i > 0) {
        const p = code[i - 1];
        if (p == '=' or p == '!' or p == '<' or p == '>' or p == '+' or p == '-' or
            p == '*' or p == '/' or p == '%' or p == '&' or p == '|') return false;
    }
    return true;
}

fn isFieldColon(code: []const u8, i: usize) bool {
    if (code[i] != ':') return false;
    if (i > 0 and code[i - 1] == ':') return false;
    if (i + 1 < code.len and code[i + 1] == ':') return false;
    return true;
}

// ---------------------------------------------------------------------------
// L0007: hardcoded secrets
// ---------------------------------------------------------------------------

fn compactSecretName(token: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    for (token) |c| {
        if (c == '_' or c == '-') continue;
        if (!std.ascii.isAlphanumeric(c)) return null;
        if (n >= out.len) return null;
        out[n] = std.ascii.toLower(c);
        n += 1;
    }
    if (n == 0) return null;
    return out[0..n];
}

fn looksLikeSecretName(token: []const u8) bool {
    var buf: [64]u8 = undefined;
    const compact = compactSecretName(token, &buf) orelse return false;
    const patterns = [_][]const u8{
        "password", "passwd", "secret", "token", "apikey", "accesskey", "privatekey", "authkey", "credential",
    };
    for (patterns) |p| {
        if (std.mem.indexOf(u8, compact, p) != null) return true;
    }
    return false;
}

/// First identifier in `segment` that looks like a secret key (index within segment).
fn findSecretKeyToken(segment: []const u8) ?usize {
    var i: usize = 0;
    while (i < segment.len) {
        if (!isIdentChar(segment[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < segment.len and isIdentChar(segment[i])) i += 1;
        if (looksLikeSecretName(segment[start..i])) return start;
    }
    return null;
}

fn findHardcodedSecret(code: []const u8) ?usize {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        const is_assign = isAssignEq(code, i);
        const is_field = isFieldColon(code, i);
        if (!is_assign and !is_field) continue;
        const rhs = skipSpace(code, i + 1);
        const lit = parseStringAt(code, rhs) orelse continue;
        if (lit.content_end - lit.content_start < 8) continue;
        const seg = segmentStart(code, i);
        if (findSecretKeyToken(code[seg..i])) |rel| return seg + rel;
    }
    return null;
}

// ---------------------------------------------------------------------------
// L0008: path traversal risk
// ---------------------------------------------------------------------------

const fs_calls = [_][]const u8{
    "fs_read",  "fs_write",  "fs_open",   "fs_remove",  "fs_create", "fs_rename",
    "readFile", "writeFile", "read_file", "write_file",
};

fn findFsCall(code: []const u8) ?usize {
    var i: usize = 0;
    while (i < code.len) {
        if (!isIdentChar(code[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < code.len and isIdentChar(code[i])) i += 1;
        const token = code[start..i];
        for (fs_calls) |name| {
            if (std.mem.eql(u8, token, name)) return start;
        }
    }
    return null;
}

/// True if the line has a `+` where at least one operand is not a string literal.
fn hasRiskyConcat(code: []const u8) bool {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c != '+') continue;
        // Inspect the characters immediately around `+`.
        var left = i;
        while (left > 0) {
            left -= 1;
            if (code[left] == ' ' or code[left] == '\t') continue;
            break;
        }
        const right = skipSpace(code, i + 1);
        const left_is_string = left < code.len and (code[left] == '"' or code[left] == '\'');
        const right_is_string = right < code.len and (code[right] == '"' or code[right] == '\'');
        if (!(left_is_string and right_is_string)) return true;
    }
    return false;
}

fn findPathTraversal(code: []const u8) ?usize {
    if (findLiteralContaining(code, "../")) |col| return col;
    if (findFsCall(code)) |col| {
        if (hasRiskyConcat(code)) return col;
    }
    return null;
}

// ---------------------------------------------------------------------------
// L0009: SQL string concatenation
// ---------------------------------------------------------------------------

fn sqlKeywordAt(content: []const u8, pos: usize) bool {
    const words = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE" };
    for (words) |w| {
        if (pos + w.len > content.len) continue;
        if (!std.ascii.eqlIgnoreCase(content[pos .. pos + w.len], w)) continue;
        if (pos > 0 and std.ascii.isAlphabetic(content[pos - 1])) continue;
        if (pos + w.len < content.len and std.ascii.isAlphabetic(content[pos + w.len])) continue;
        return true;
    }
    return false;
}

fn containsSqlKeyword(content: []const u8) bool {
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        if (sqlKeywordAt(content, i)) return true;
    }
    return false;
}

fn hasPlusOutsideStrings(segment: []const u8) bool {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < segment.len) : (i += 1) {
        const c = segment[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == '+') return true;
    }
    return false;
}

/// Find a SQL literal concatenated with `+` inside one `;`-separated segment.
fn segmentHasSqlConcat(segment: []const u8, base: usize) ?usize {
    var quote_pos = findLiteralContaining(segment, "SELECT");
    if (quote_pos == null) quote_pos = findLiteralContaining(segment, "INSERT");
    if (quote_pos == null) quote_pos = findLiteralContaining(segment, "UPDATE");
    if (quote_pos == null) quote_pos = findLiteralContaining(segment, "DELETE");
    var found = quote_pos;
    // Case-insensitive keyword scan (findLiteralContaining is case sensitive).
    if (found == null) {
        var i: usize = 0;
        while (i < segment.len) : (i += 1) {
            if (segment[i] != '"') continue;
            const lit = parseStringAt(segment, i) orelse break;
            if (containsSqlKeyword(segment[lit.content_start..lit.content_end])) {
                found = i;
                break;
            }
            i = lit.content_end;
        }
    }
    if (found == null) {
        // Lower/mixed-case keywords: scan again case-insensitively.
        var i: usize = 0;
        while (i < segment.len) : (i += 1) {
            if (segment[i] != '"') continue;
            const lit = parseStringAt(segment, i) orelse break;
            if (containsSqlKeyword(segment[lit.content_start..lit.content_end])) {
                found = i;
                break;
            }
            i = lit.content_end;
        }
    }
    const lit_pos = found orelse return null;
    if (!hasPlusOutsideStrings(segment)) return null;
    return base + lit_pos;
}

fn findSqlConcatenation(code: []const u8) ?usize {
    var seg_start: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == ';') {
            if (segmentHasSqlConcat(code[seg_start..i], seg_start)) |col| return col;
            seg_start = i + 1;
        }
    }
    if (segmentHasSqlConcat(code[seg_start..], seg_start)) |col| return col;
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Collector = struct {
    items: [16]Diagnostic = undefined,
    len: usize = 0,

    fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .emit_fn = push };
    }

    fn push(ctx: ?*anyopaque, diag: Diagnostic) void {
        const self: *Collector = @ptrCast(@alignCast(ctx orelse return));
        if (self.len < self.items.len) {
            self.items[self.len] = diag;
            self.len += 1;
        }
    }

    fn has(self: *const Collector, code: []const u8) bool {
        for (self.items[0..self.len]) |d| {
            if (std.mem.eql(u8, d.code, code)) return true;
        }
        return false;
    }

    fn count(self: *const Collector) usize {
        return self.len;
    }
};

fn collect(line: []const u8) Collector {
    var c = Collector{};
    var s = c.sink();
    check_line(line, 1, &s);
    return c;
}

fn expectHit(line: []const u8, code: []const u8) !void {
    var c = collect(line);
    try testing.expect(c.has(code));
}

fn expectMiss(line: []const u8, code: []const u8) !void {
    var c = collect(line);
    try testing.expect(!c.has(code));
}

test "lint L0007: hardcoded secret positives" {
    try expectHit("let password = \"hunter2hunter2\";", "L0007");
    try expectHit("const API_KEY: str = \"abcdefghijkl\";", "L0007");
    try expectHit("Cfg { token: \"0123456789abcdef\" }", "L0007");
    try expectHit("let access_key = \"AKIA12345678\";", "L0007");
}

test "lint L0007: negatives and false-positive boundaries" {
    try expectMiss("let password = \"short\";", "L0007"); // too short
    try expectMiss("if password == \"hunter2hunter2\" { }", "L0007"); // comparison
    try expectMiss("let token_count = 3;", "L0007"); // not a string
    try expectMiss("// let password = \"hunter2hunter2\";", "L0007"); // comment
    try expectMiss("let description = \"password must be long\";", "L0007"); // unrelated key
    try expectMiss("let note = \"user_token\";", "L0007"); // string on the RHS only
}

test "lint L0008: path traversal positives" {
    try expectHit("let p = fs_read(\"../etc/passwd\");", "L0008");
    try expectHit("let p = base_dir + user_name; fs_write(p);", "L0008");
    try expectHit("let path = \"../\" + user;", "L0008");
}

test "lint L0008: negatives and false-positive boundaries" {
    try expectMiss("let p = fs_read(\"config.txt\");", "L0008");
    try expectMiss("let q = fs_read(\"a\" + \"b\");", "L0008"); // both literals
    try expectMiss("// fs_read(\"../x\");", "L0008"); // comment
    try expectMiss("let msg = \"never go up\";", "L0008");
    try expectMiss("let x = a + b;", "L0008"); // no fs call / no '..'
}

test "lint L0009: SQL concatenation positives" {
    try expectHit("let q = \"SELECT * FROM users WHERE id = \" + id;", "L0009");
    try expectHit("let q = \"INSERT INTO t VALUES (\" + a + \")\";", "L0009");
    try expectHit("unsafe { let q = \"DELETE FROM t WHERE x = \" + x; }", "L0009");
    try expectHit("let q = \"update t set n = \" + n;", "L0009");
}

test "lint L0009: negatives and false-positive boundaries" {
    try expectMiss("let q = \"SELECT * FROM users\";", "L0009"); // no concatenation
    try expectMiss("let s = \"DELETE\";", "L0009"); // no plus
    try expectMiss("let n = a + b;", "L0009"); // no SQL literal
    try expectMiss("// let q = \"UPDATE t SET x=\" + x;", "L0009"); // comment
    try expectMiss("let sql = \"SELECT 1\"; let n = a + b;", "L0009"); // different statements
}

test "lint: check_source line numbers and sink no-op" {
    var c = Collector{};
    var s = c.sink();
    const src =
        \\fn main() -> !void {
        \\    let password = "hunter2hunter2";
        \\    let p = fs_read("../x");
        \\    let q = "SELECT * FROM t WHERE id = " + id;
        \\}
        \\
    ;
    check_source(src, &s);
    try testing.expectEqual(@as(usize, 3), c.count());
    try testing.expectEqual(@as(usize, 2), c.items[0].line);
    try testing.expectEqualStrings("L0007", c.items[0].code);
    try testing.expectEqual(@as(usize, 3), c.items[1].line);
    try testing.expectEqualStrings("L0008", c.items[1].code);
    try testing.expectEqual(@as(usize, 4), c.items[2].line);
    try testing.expectEqualStrings("L0009", c.items[2].code);
    // A sink without a callback is a no-op.
    var empty = Sink{};
    check_line("let password = \"hunter2hunter2\";", 1, &empty);
}

test "lint: rules metadata is stable" {
    try testing.expectEqual(@as(usize, 3), RULES.len);
    try testing.expectEqualStrings("L0007", RULES[0].code);
    try testing.expectEqualStrings("L0008", RULES[1].code);
    try testing.expectEqualStrings("L0009", RULES[2].code);
    for (RULES) |rule| {
        try testing.expect(rule.name.len != 0);
        try testing.expect(rule.message.len != 0);
    }
}
