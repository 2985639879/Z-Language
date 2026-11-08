//! §18 security lint rules — pure, line-based detection helpers (M3-2).
//!
//! This module is deliberately **not** AST based: `pipeline.zig` (owned by
//! backend) can call these helpers per source line and turn the emitted
//! diagnostics into warnings without any new parser state. The rules are
//! conservative and may produce false positives; see the limitations below.
//!
//! Public API:
//!   pub const Rule = struct { code, name, message }
//!   pub const RULES: [7]Rule
//!   pub fn check_line(line, line_no, sink: *Sink) void
//!   pub fn check_source(source, sink: *Sink) void
//!   pub const Diagnostic = struct { code, line, column, message }
//!   pub const Sink = struct { ctx, emit_fn; emit(diag) }
//!
//! Rules:
//!   L0004 error-forwarding: a fallible function (`-> !T` / `-> !void`) whose
//!         body has <= 2 statements and only forwards errors (`try`, no
//!         catch/match/error construction) is flagged. Boundary functions are
//!         excluded (L0005 covers them). Line/statement counts are token based.
//!   L0005 boundary try: a boundary function (`main`, `*_handler`, `handle_*`)
//!         containing >= 3 `try` calls without any catch/match is flagged.
//!   L0006 unused error-set variant: an `error Set { A, B }` declaration whose
//!         variant never appears as `error.X` or `.X` (match pattern) in the
//!         same file is flagged. Usage is tracked per variant *name* (conservative:
//!         if two sets declare the same name and it is used once, neither is
//!         flagged); declarations are bounded (256 variants) — overflow disables
//!         the rule rather than risking partial false positives.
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
//!   L0011 raw template interpolation: a line containing `{{{` in a string
//!         literal or a `template_*` call uses the explicit raw (unescaped)
//!         template form; use escaped `{{name}}` or sanitize the value.
//!
//! Limitations (false positives are possible, by design "conservative"):
//!   * line based: no AST/type/dataflow, no interprocedural analysis, no
//!     unsafe-block tracking (L0009 fires inside or outside `unsafe`);
//!   * L0004/L0005 use a small token scanner (strings/comments skipped) but no
//!     real AST: statement count is `;` count, "error construction" is an
//!     `error` identifier, nested closures/blocks are counted as body tokens;
//!   * L0006 is single-file only: usages in other files are not visible, and
//!     any `.name` token counts as usage (match patterns, field access), so
//!     false negatives are preferred over false positives;
//!     the current pipeline calls `check_source` twice (raw + per module), so
//!     these warnings can currently appear twice until the backend dedupes;
//!   * comment-only and trailing `//` comments are ignored; a `//` inside a
//!     string literal is not treated as a comment;
//!   * single-quoted char literals are skipped, multi-line strings unsupported;
//!   * L0007 flags secret-looking token names even when they hold placeholders;
//!     L0008 flags any `../` literal even without a filesystem call;
//!   * L0011 is line-based: `{{{` is flagged whenever the same line has any
//!     string literal or a `template_*` reference (even if unrelated), and only
//!     a trailing `// lint:allow L0011` suppresses it.
//!
//! Owner: tooling. `main.zig`/`pipeline.zig` wiring is done by the Lead.

const std = @import("std");

pub const Rule = struct {
    code: []const u8,
    name: []const u8,
    message: []const u8,
};

pub const L0004 = Rule{
    .code = "L0004",
    .name = "error-forwarding",
    .message = "function returns !T but only forwards errors; consider handling at the boundary or making it infallible",
};

pub const L0005 = Rule{
    .code = "L0005",
    .name = "boundary-try-without-handling",
    .message = "boundary function propagates multiple errors without catch/match; consider explicit error conversion",
};

pub const L0006 = Rule{
    .code = "L0006",
    .name = "unused-error-set-variant",
    .message = "error set variant is declared but never constructed (error.X) or matched (.X)",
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

pub const L0011 = Rule{
    .code = "L0011",
    .name = "raw-template-interpolation",
    .message = "raw template interpolation '{{{' bypasses HTML escaping; only use with trusted HTML (`unsafe_html`)",
};

pub const RULES = [_]Rule{ L0004, L0005, L0006, L0007, L0008, L0009, L0011 };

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

    if (!hasLintAllow(line, "L0011")) {
        if (findRawTemplateInterpolation(code)) |col| {
            sink.emit(.{ .code = L0011.code, .line = line_no, .column = col + 1, .message = L0011.message });
        }
    }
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

/// Check every line of `source` (L0007-L0009) and then run the function-level
/// error-handling rules (L0004/L0005); reports 1-based line/column numbers.
pub fn check_source(source: []const u8, sink: *Sink) void {
    var it = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 1;
    while (it.next()) |line| : (line_no += 1) {
        check_line(line, line_no, sink);
    }
    checkFunctions(source, sink);
    checkUnusedErrorVariants(source, sink);
}

// ---------------------------------------------------------------------------
// Function-level rules (L0004/L0005) — tiny token scanner, no allocation
// ---------------------------------------------------------------------------

const LintToken = struct {
    text: []const u8,
    line: usize,
    column: usize,
};

const TokenScanner = struct {
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    column: usize = 1,

    fn next(self: *TokenScanner) ?LintToken {
        const src = self.src;
        while (self.pos < src.len) {
            const c = src[self.pos];
            if (c == '\n') {
                self.pos += 1;
                self.line += 1;
                self.column = 1;
                continue;
            }
            if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
                self.column += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < src.len and src[self.pos + 1] == '/') {
                while (self.pos < src.len and src[self.pos] != '\n') {
                    self.pos += 1;
                    self.column += 1;
                }
                continue;
            }
            if (c == '/' and self.pos + 1 < src.len and src[self.pos + 1] == '*') {
                self.pos += 2;
                self.column += 2;
                while (self.pos + 1 < src.len) {
                    if (src[self.pos] == '*' and src[self.pos + 1] == '/') {
                        self.pos += 2;
                        self.column += 2;
                        break;
                    }
                    if (src[self.pos] == '\n') {
                        self.pos += 1;
                        self.line += 1;
                        self.column = 1;
                    } else {
                        self.pos += 1;
                        self.column += 1;
                    }
                }
                continue;
            }
            if (c == '"' or c == '\'') {
                const quote = c;
                self.pos += 1;
                self.column += 1;
                while (self.pos < src.len) {
                    const ch = src[self.pos];
                    if (ch == '\\') {
                        self.pos += 2;
                        self.column += 2;
                        continue;
                    }
                    if (ch == '\n') {
                        self.pos += 1;
                        self.line += 1;
                        self.column = 1;
                        continue;
                    }
                    self.pos += 1;
                    self.column += 1;
                    if (ch == quote) break;
                }
                continue;
            }
            const start_line = self.line;
            const start_col = self.column;
            const start = self.pos;
            if (std.ascii.isAlphabetic(c) or c == '_') {
                self.pos += 1;
                self.column += 1;
                while (self.pos < src.len and isIdentChar(src[self.pos])) {
                    self.pos += 1;
                    self.column += 1;
                }
                return .{ .text = src[start..self.pos], .line = start_line, .column = start_col };
            }
            if (c == '-' and self.pos + 1 < src.len and src[self.pos + 1] == '>') {
                self.pos += 2;
                self.column += 2;
                return .{ .text = "->", .line = start_line, .column = start_col };
            }
            self.pos += 1;
            self.column += 1;
            return .{ .text = src[start..self.pos], .line = start_line, .column = start_col };
        }
        return null;
    }
};

fn isIdentToken(t: LintToken) bool {
    return t.text.len != 0 and (std.ascii.isAlphabetic(t.text[0]) or t.text[0] == '_');
}

fn isBoundaryFunction(name: []const u8) bool {
    if (std.mem.eql(u8, name, "main")) return true;
    if (std.mem.endsWith(u8, name, "_handler")) return true;
    if (std.mem.startsWith(u8, name, "handle_")) return true;
    return false;
}

fn checkFunctions(source: []const u8, sink: *Sink) void {
    var sc = TokenScanner{ .src = source };
    while (sc.next()) |tok| {
        if (!isIdentToken(tok) or !std.mem.eql(u8, tok.text, "fn")) continue;
        const after_fn = sc;
        const name_tok = sc.next() orelse break;
        if (!isIdentToken(name_tok)) {
            // Not a declaration (e.g. `fn (...)` function-pointer type); let the
            // outer loop continue scanning from this token.
            sc = after_fn;
            continue;
        }
        const fn_name = name_tok.text;

        // Header: find the arrow/`!` fallible marker and the body opening brace.
        var arrow = false;
        var fallible = false;
        var has_body = false;
        while (sc.next()) |t| {
            if (std.mem.eql(u8, t.text, "->")) {
                arrow = true;
                continue;
            }
            if (arrow and std.mem.eql(u8, t.text, "!")) fallible = true;
            if (std.mem.eql(u8, t.text, "{")) {
                has_body = true;
                break;
            }
            if (std.mem.eql(u8, t.text, ";") or std.mem.eql(u8, t.text, "}")) break;
        }
        if (!has_body) continue;

        // Body: count tokens until the matching closing brace.
        var depth: usize = 1;
        var try_count: usize = 0;
        var catch_count: usize = 0;
        var match_count: usize = 0;
        var semicolons: usize = 0;
        var error_uses: usize = 0;
        var prev_was_error = false;
        while (sc.next()) |t| {
            if (std.mem.eql(u8, t.text, "{")) {
                depth += 1;
                prev_was_error = false;
                continue;
            }
            if (std.mem.eql(u8, t.text, "}")) {
                depth -= 1;
                prev_was_error = false;
                if (depth == 0) break;
                continue;
            }
            if (std.mem.eql(u8, t.text, "try")) {
                try_count += 1;
            } else if (std.mem.eql(u8, t.text, "catch")) {
                catch_count += 1;
            } else if (std.mem.eql(u8, t.text, "match")) {
                match_count += 1;
            } else if (std.mem.eql(u8, t.text, ";")) {
                semicolons += 1;
            }
            if (prev_was_error and std.mem.eql(u8, t.text, ".")) error_uses += 1;
            prev_was_error = isIdentToken(t) and std.mem.eql(u8, t.text, "error");
        }

        const boundary = isBoundaryFunction(fn_name);
        if (boundary) {
            // L0005: boundary functions must not rely on >=3 bare `try`s.
            if (try_count >= 3 and catch_count == 0 and match_count == 0) {
                sink.emit(.{
                    .code = L0005.code,
                    .line = name_tok.line,
                    .column = name_tok.column,
                    .message = L0005.message,
                });
            }
        } else if (fallible and try_count >= 1 and semicolons <= 2 and
            catch_count == 0 and match_count == 0 and error_uses == 0)
        {
            // L0004: fallible wrapper that only forwards errors.
            sink.emit(.{
                .code = L0004.code,
                .line = name_tok.line,
                .column = name_tok.column,
                .message = L0004.message,
            });
        }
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
// L0011: raw template interpolation
// ---------------------------------------------------------------------------

fn findRawTemplateInterpolation(code: []const u8) ?usize {
    var i: usize = 0;
    var quote: u8 = 0;
    var in_block_comment = false;
    var first: ?usize = null;
    var has_string = false;
    var has_template = false;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (in_block_comment) {
            if (c == '*' and i + 1 < code.len and code[i + 1] == '/') {
                in_block_comment = false;
                i += 1;
            }
            continue;
        }
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) {
                quote = 0;
                continue;
            }
            if (first == null and c == '{' and i + 2 < code.len and code[i + 1] == '{' and code[i + 2] == '{') first = i;
            continue;
        }
        if (c == '/' and i + 1 < code.len and code[i + 1] == '*') {
            in_block_comment = true;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            has_string = true;
            continue;
        }
        if (first == null and c == '{' and i + 2 < code.len and code[i + 1] == '{' and code[i + 2] == '{') first = i;
        if (!has_template and i + "template_".len <= code.len and
            std.mem.eql(u8, code[i .. i + "template_".len], "template_") and
            (i == 0 or !isIdentChar(code[i - 1])))
        {
            has_template = true;
        }
    }
    // Only template/string contexts are relevant; a bare `{{{` in other code
    // (e.g. a comparison) is a parser error, not this warning.
    if (first != null and (has_template or has_string)) return first;
    return null;
}

/// True when the trailing `//` comment (outside string literals) contains
/// `lint:allow` followed by `code` (e.g. `// lint:allow L0011`).
fn hasLintAllow(line: []const u8, code: []const u8) bool {
    const code_part = stripLineComment(line);
    if (code_part.len >= line.len) return false; // no trailing comment
    const comment = line[code_part.len..];
    const at = std.mem.indexOf(u8, comment, "lint:allow") orelse return false;
    var rest = comment[at + "lint:allow".len ..];
    if (rest.len != 0 and (rest[0] == ':' or rest[0] == '=')) rest = rest[1..];
    var it = std.mem.tokenizeAny(u8, rest, " \t,;[]()");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, code)) return true;
    }
    return false;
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
    try testing.expectEqual(@as(usize, 7), RULES.len);
    try testing.expectEqualStrings("L0004", RULES[0].code);
    try testing.expectEqualStrings("L0005", RULES[1].code);
    try testing.expectEqualStrings("L0006", RULES[2].code);
    try testing.expectEqualStrings("L0007", RULES[3].code);
    try testing.expectEqualStrings("L0008", RULES[4].code);
    try testing.expectEqualStrings("L0009", RULES[5].code);
    for (RULES) |rule| {
        try testing.expect(rule.name.len != 0);
        try testing.expect(rule.message.len != 0);
    }
}

// ---------------------------------------------------------------------------
// L0006: unused error-set variants (single-file, conservative)
// ---------------------------------------------------------------------------

const max_error_variants: usize = 256;

const ErrorVariantRec = struct {
    name: []const u8,
    line: usize,
    column: usize,
    used: bool = false,
};

/// Two-pass scan (no allocation): pass 1 records `error Set { ... }` variants,
/// pass 2 marks variants whose name appears as `.name` (which covers
/// `match .name =>` and `error.name`). The chosen conservative policy is
/// name-based across the whole file, so the same variant name in two sets
/// shares usage; this avoids false positives when files declare overlapping
/// error sets.
fn checkUnusedErrorVariants(source: []const u8, sink: *Sink) void {
    var records: [max_error_variants]ErrorVariantRec = undefined;
    var count: usize = 0;
    var overflow = false;

    // Pass 1: collect declarations and variant names.
    var sc = TokenScanner{ .src = source };
    while (sc.next()) |tok| {
        if (!isIdentToken(tok) or !std.mem.eql(u8, tok.text, "error")) continue;
        const after_error = sc;
        const set_name = sc.next() orelse break;
        if (!isIdentToken(set_name)) {
            sc = after_error;
            continue;
        }
        const brace = sc.next() orelse break;
        if (!std.mem.eql(u8, brace.text, "{")) {
            sc = after_error; // e.g. `error.name` expression
            continue;
        }
        var depth: usize = 1;
        var paren_depth: usize = 0;
        while (sc.next()) |t| {
            if (std.mem.eql(u8, t.text, "{")) {
                depth += 1;
                continue;
            }
            if (std.mem.eql(u8, t.text, "}")) {
                depth -= 1;
                if (depth == 0) break;
                continue;
            }
            if (paren_depth == 0 and std.mem.eql(u8, t.text, "(")) {
                paren_depth = 1;
                continue;
            }
            if (paren_depth != 0) {
                if (std.mem.eql(u8, t.text, "(")) paren_depth += 1;
                if (std.mem.eql(u8, t.text, ")")) paren_depth -= 1;
                continue;
            }
            if (depth == 1 and isIdentToken(t)) {
                if (count < max_error_variants) {
                    records[count] = .{ .name = t.text, .line = t.line, .column = t.column };
                    count += 1;
                } else {
                    overflow = true;
                }
            }
        }
    }
    if (overflow or count == 0) return;

    // Pass 2: any `.name` token marks that variant name as used (covers both
    // `error.name` constructions and `match err { .name => ... }` patterns).
    var usage_sc = TokenScanner{ .src = source };
    while (usage_sc.next()) |tok| {
        if (!std.mem.eql(u8, tok.text, ".")) continue;
        const probe = usage_sc;
        const next_tok = usage_sc.next() orelse break;
        if (!isIdentToken(next_tok)) {
            usage_sc = probe;
            continue;
        }
        for (records[0..count]) |*rec| {
            if (std.mem.eql(u8, rec.name, next_tok.text)) rec.used = true;
        }
    }

    for (records[0..count]) |rec| {
        if (rec.used) continue;
        sink.emit(.{
            .code = L0006.code,
            .line = rec.line,
            .column = rec.column,
            .message = L0006.message,
        });
    }
}

// ---------------------------------------------------------------------------
// L0004 / L0005 tests (function-level error handling, spec §6.6)
// ---------------------------------------------------------------------------

fn collectSourceCodes(source: []const u8) Collector {
    var c = Collector{};
    var s = c.sink();
    check_source(source, &s);
    return c;
}

fn countCode(c: *const Collector, code: []const u8) usize {
    var n: usize = 0;
    for (c.items[0..c.len]) |d| {
        if (std.mem.eql(u8, d.code, code)) n += 1;
    }
    return n;
}

test "lint L0004: fallible forwarding functions are flagged (4 positives)" {
    const cases = [_][]const u8{
        "fn forward() -> !void {\n    try work();\n}\n",
        "pub fn load(x: i32) -> !i32 {\n    try check(x);\n    return try fetch(x);\n}\n",
        "fn multi(\n    x: i32,\n) -> !void {\n    try do_it(x);\n}\n",
        "fn two_tries() -> !void {\n    try a();\n    try b();\n}\n",
    };
    for (cases) |src| {
        const c = collectSourceCodes(src);
        try testing.expectEqual(@as(usize, 1), countCode(&c, "L0004"));
    }
    // Boundary functions are covered by L0005 instead (no L0004 duplicate).
    const main_case = collectSourceCodes("fn main() -> !void {\n    try a();\n}\n");
    try testing.expectEqual(@as(usize, 0), countCode(&main_case, "L0004"));
}

test "lint L0004: handling/too-many-statements/non-fallible are not flagged" {
    const cases = [_][]const u8{
        // catch handles the error
        "fn handled() -> !void {\n    let x = try a() catch 0;\n}\n",
        // match handles the error
        "fn matched() -> !void {\n    match try a() {\n        0 => {},\n        _ => {},\n    }\n}\n",
        // error construction is not a bare forward
        "fn constructs() -> !void {\n    if false { return error.Failed; }\n}\n",
        // 3 statements: beyond the <=2 wrapper threshold (no warning)
        "fn three() -> !void {\n    try a();\n    try b();\n    try c();\n}\n",
        // more than 3 statements: not a trivial wrapper
        "fn busy() -> !void {\n    try a();\n    try b();\n    try c();\n    try d();\n}\n",
        // non-fallible return type
        "fn plain() -> void {\n    try a();\n}\n",
        // catch in a nested block still counts as handling
        "fn nested() -> !void {\n    if true {\n        _ = try a() catch 1;\n    }\n}\n",
    };
    for (cases) |src| {
        const c = collectSourceCodes(src);
        try testing.expectEqual(@as(usize, 0), countCode(&c, "L0004"));
    }
}

test "lint L0005: boundary functions with >=3 unhandled try are flagged (4 positives)" {
    const cases = [_][]const u8{
        "fn main() -> !void {\n    try a();\n    try b();\n    try c();\n}\n",
        "fn request_handler() -> !void {\n    try a();\n    try b();\n    try c();\n}\n",
        "fn handle_event() -> void {\n    try a();\n    try b();\n    try c();\n    try d();\n}\n",
        "pub fn handle_x<T>(x: T) -> !void {\n    try a(x);\n    try b(x);\n    try c(x);\n}\n",
    };
    for (cases) |src| {
        const c = collectSourceCodes(src);
        try testing.expectEqual(@as(usize, 1), countCode(&c, "L0005"));
    }
}

test "lint L0005: fewer tries, handled errors and non-boundary functions are not flagged" {
    const cases = [_][]const u8{
        // only 2 tries
        "fn main() -> !void {\n    try a();\n    try b();\n}\n",
        // catch present
        "fn request_handler() -> !void {\n    try a();\n    try b();\n    try c();\n    catch {}\n}\n",
        // match present
        "fn handle_event() -> !void {\n    try a();\n    try b();\n    try c();\n    match err { _ => {} }\n}\n",
        // non-boundary function name
        "fn helper() -> !void {\n    try a();\n    try b();\n    try c();\n}\n",
        // boundary name inside a comment/string must not trigger
        "// fn main() -> !void { try a(); try b(); try c(); }\nfn helper() -> void {}\n",
    };
    for (cases) |src| {
        const c = collectSourceCodes(src);
        try testing.expectEqual(@as(usize, 0), countCode(&c, "L0005"));
    }
}

test "lint L0004/L0005: line/column points at the function name" {
    const c = collectSourceCodes("\nfn main() -> !void {\n    try a();\n    try b();\n    try c();\n}\n");
    try testing.expectEqual(@as(usize, 1), countCode(&c, "L0005"));
    for (c.items[0..c.len]) |d| {
        if (std.mem.eql(u8, d.code, "L0005")) {
            try testing.expectEqual(@as(usize, 2), d.line);
            try testing.expectEqual(@as(usize, 4), d.column);
        }
    }
}

// ---------------------------------------------------------------------------
// L0006 tests (unused error-set variants)
// ---------------------------------------------------------------------------

test "lint L0006: unused variants are flagged (3+ positives)" {
    // One of two variants constructed.
    const one = collectSourceCodes(
        "error Io {\n    read_failed\n    write_failed\n}\nfn f() -> !void {\n    return error.read_failed;\n}\n",
    );
    try testing.expectEqual(@as(usize, 1), countCode(&one, "L0006"));

    // No variant used at all -> one warning per variant.
    const none = collectSourceCodes(
        "error Empty {\n    a\n    b\n}\nfn f() -> void {}\n",
    );
    try testing.expectEqual(@as(usize, 2), countCode(&none, "L0006"));

    // Match uses only `.a`, `.b`/`.c` remain unused.
    const matched = collectSourceCodes(
        "error E {\n    a\n    b\n    c\n}\nfn f(e: E) -> i32 {\n    return match e {\n        .a => 1,\n        _ => 0,\n    };\n}\n",
    );
    try testing.expectEqual(@as(usize, 2), countCode(&matched, "L0006"));

    // `pub error` and multi-line variant lists work too.
    const public_set = collectSourceCodes(
        "pub error ConfigError {\n    missing_key\n    bad_value\n}\nfn f() -> !void { return error.missing_key; }\n",
    );
    try testing.expectEqual(@as(usize, 1), countCode(&public_set, "L0006"));
}

test "lint L0006: constructed/matched/absent sets are not flagged (negatives)" {
    const all_constructed = collectSourceCodes(
        "error E {\n    a\n    b\n}\nfn f() -> !void {\n    if true { return error.a; }\n    return error.b;\n}\n",
    );
    try testing.expectEqual(@as(usize, 0), countCode(&all_constructed, "L0006"));

    const all_matched = collectSourceCodes(
        "error E {\n    a\n    b\n}\nfn f(e: E) -> i32 {\n    return match e {\n        .a => 1,\n        .b => 2,\n    };\n}\n",
    );
    try testing.expectEqual(@as(usize, 0), countCode(&all_matched, "L0006"));

    const no_declaration = collectSourceCodes("fn f() -> void {}\n");
    try testing.expectEqual(@as(usize, 0), countCode(&no_declaration, "L0006"));

    // Same-file two sets sharing a variant name: conservative name-based policy
    // means one usage silences the shared name in both sets; only the unique
    // unused names are reported.
    const shared = collectSourceCodes(
        "error SetA {\n    shared\n    only_a\n}\nerror SetB {\n    shared\n    only_b\n}\nfn f() -> !void { return error.shared; }\n",
    );
    try testing.expectEqual(@as(usize, 2), countCode(&shared, "L0006")); // only_a, only_b
}

test "lint L0006: comments/strings are not usage; declarations only" {
    // Mentioning a variant in a comment/string must not mark it used.
    const src =
        "// error.hidden is documented here but never constructed\n" ++
        "fn note() -> void { let s = \"error.also_hidden\"; }\n" ++
        "error E {\n    hidden\n    also_hidden\n}\n";
    const c = collectSourceCodes(src);
    try testing.expectEqual(@as(usize, 2), countCode(&c, "L0006"));

    // `error.name` expressions (not declarations) are usage, not new sets.
    const usage_only = collectSourceCodes("fn f() -> !void { return error.only; }\n");
    try testing.expectEqual(@as(usize, 0), countCode(&usage_only, "L0006"));
}

test "lint L0006: warning points at the unused variant line/column" {
    const c = collectSourceCodes("error E {\n    kept\n    unused_one\n}\nfn f() -> !void { return error.kept; }\n");
    try testing.expectEqual(@as(usize, 1), countCode(&c, "L0006"));
    for (c.items[0..c.len]) |d| {
        if (std.mem.eql(u8, d.code, "L0006")) {
            try testing.expectEqual(@as(usize, 3), d.line);
            try testing.expectEqual(@as(usize, 5), d.column);
        }
    }
}

test "lint L0006: payload variants and single-file scope" {
    // A variant with a payload is still a variant; `plain` is used, `payload` is not.
    const payload = collectSourceCodes(
        "error E {\n    plain\n    payload(i32)\n}\nfn f() -> !void { return error.plain; }\n",
    );
    try testing.expectEqual(@as(usize, 1), countCode(&payload, "L0006"));

    // Known limitation: usages in other files are not visible (single-file rule).
    const declaration_only = collectSourceCodes("error E {\n    used_elsewhere\n}\n");
    try testing.expectEqual(@as(usize, 1), countCode(&declaration_only, "L0006"));
    const usage_only = collectSourceCodes("fn f() -> !void { return error.used_elsewhere; }\n");
    try testing.expectEqual(@as(usize, 0), countCode(&usage_only, "L0006"));
}

test "lint L0011: raw template interpolation positives" {
    try expectHit("let tpl = \"<p>{{{html}}}</p>\";", "L0011");
    try expectHit("let n = template_render(\"<p>{{{html}}}</p>\", \"html\", \"<i>x</i>\", out, 256);", "L0011");
    try expectHit("let raw = 'x'; let tpl = \"{{{\";", "L0011"); // any string literal + {{{
}

test "lint L0011: negatives (escaped form, comments, no template context)" {
    try expectMiss("let tpl = \"<p>{{name}}</p>\";", "L0011"); // escaped interpolation
    try expectMiss("let x = 1;", "L0011");
    try expectMiss("// {{{html}}} is a raw interpolation documented here", "L0011");
    try expectMiss("let tpl = template_render(\"<p>{{name}}</p>\", \"name\", v, out, 256);", "L0011");
    try expectMiss("let cmp = a < b;", "L0011");
    try expectMiss("template_render(\"x\", v) /* {{{comment}}} */", "L0011");
}

test "lint L0011: // lint:allow L0011 suppresses only this rule" {
    try expectMiss("let tpl = \"<p>{{{html}}}</p>\"; // lint:allow L0011", "L0011");
    // A different allow code does not suppress L0011.
    var c = collect("template_render(\"<p>{{{html}}}</p>\", \"html\", v, out, 256) // lint:allow L0007");
    try testing.expect(c.has("L0011"));
    // The directive must be a trailing comment, not inside the template string.
    var c2 = collect("let tpl = \"<p>{{{html}}} // lint:allow L0011</p>\";");
    try testing.expect(c2.has("L0011"));
}

test "lint L0011: message/column metadata and rule registration" {
    const line = "const tpl = \"<p>{{{html}}}</p>\";";
    var c = collect(line);
    var found = false;
    for (c.items[0..c.len]) |d| {
        if (!std.mem.eql(u8, d.code, "L0011")) continue;
        found = true;
        try testing.expectEqual(@as(usize, 1), d.line);
        try testing.expectEqual(std.mem.indexOf(u8, line, "{{{").? + 1, d.column);
        try testing.expect(std.mem.indexOf(u8, d.message, "raw template interpolation") != null);
        try testing.expect(std.mem.indexOf(u8, d.message, "HTML escaping") != null);
        try testing.expect(std.mem.indexOf(u8, d.message, "{{{") != null);
    }
    try testing.expect(found);
    var registered = false;
    for (RULES) |r| {
        if (std.mem.eql(u8, r.code, "L0011")) registered = true;
    }
    try testing.expect(registered);
}
