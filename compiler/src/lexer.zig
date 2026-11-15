//! Z lexer — tokenizes source into the `token.Token` stream.
//!
//! Contract: `token.zig` (frozen). The lexer is zero-copy: every `Token.text`
//! is a slice of the source buffer, including comments and the newline token.
//! String/char literal *decoding* (escape handling) is done lazily by the
//! parser through the `decodeStringLiteral` / `decodeCharLiteral` helpers
//! exported below, so that the lexer can stay allocation-free apart from the
//! token array itself.
//!
//! Lexical rules (docs/m1-language.md §2):
//!  * `//` line comment, `///` doc comment, `/* ... */` nestable block comment.
//!  * A physical `\n` produces one `newline` token. Since M1.1 (RFC-0001 /
//!    ADR-0004) statements are `;`-terminated and newlines are pure layout
//!    trivia for the parser; the lexer still emits newline tokens because
//!    `z fmt` reconstructs layout from them and some member lists (struct
//!    fields, enum variants, `match` arms, struct-literal fields) may use a
//!    newline as a separator. CRLF is accepted: `\r` is whitespace, `\n` is
//!    the newline token.
//!  * Newline handling is entirely the parser's business (`nl_trivia`).
//!  * Integers: `123`, `0x1f`, `0b1010`, `0o77`, `_` separators allowed.
//!  * Floats: `1.5`, `1e9`, `1.5e-3`.
//!  * `'c'` chars and `"..."` strings with `\n \t \r \\ \" \' \0 \xNN \u{...}`.
//!  * Identifiers are ASCII `[A-Za-z_][A-Za-z0-9_]*`; keywords via
//!    `token.lookupIdent`. Non-ASCII / invalid UTF-8 outside literals and
//!    comments is a lexical error (E0101).
//!
//! Diagnostics emitted here (AGENTS.md §4, E01xx segment):
//!  * E0101 illegal character / invalid UTF-8 outside a literal or comment.
//!  * E0102 unterminated string, char, or block comment.
//!  * E0103 malformed numeric literal, invalid escape, bad char literal.
//!  * E0104 / E0105 are produced by the parser (`parser.zig`).
//!
//! OWNER: frontend teammate. Contract: `token.zig` (contract v1.1 added the
//! real shift tags `lt_lt`, `gt_gt`, `lt_lt_eq`, `gt_gt_eq`; the old
//! text-length fallback has been removed).

const std = @import("std");
const token = @import("token.zig");
const diag = @import("diag.zig");

// ---------------------------------------------------------------------------
// Token-class helpers shared with the parser
// ---------------------------------------------------------------------------

/// True for a `<<` token.
pub fn isShiftLeft(t: token.Token) bool {
    return t.tag == .lt_lt;
}

/// True for a `>>` token.
pub fn isShiftRight(t: token.Token) bool {
    return t.tag == .gt_gt;
}

/// True for a `<<=` token.
pub fn isShiftLeftAssign(t: token.Token) bool {
    return t.tag == .lt_lt_eq;
}

/// True for a `>>=` token.
pub fn isShiftRightAssign(t: token.Token) bool {
    return t.tag == .gt_gt_eq;
}

/// A plain `<` (not a shift token). Used by the parser for type arguments.
pub fn isPlainLt(t: token.Token) bool {
    return t.tag == .lt;
}

/// A plain `>` (not a shift token).
pub fn isPlainGt(t: token.Token) bool {
    return t.tag == .gt;
}

// ---------------------------------------------------------------------------
// Escape decoding (shared with the parser)
// ---------------------------------------------------------------------------

pub const Decoded = struct {
    bytes: [4]u8 = .{ 0, 0, 0, 0 },
    len: u8 = 0,
    next: usize = 0,
    valid: bool = true,
};

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Decode the escape sequence starting at `src[i]` (which must be `\\`).
/// `next` is the index just past the consumed sequence. Never panics.
pub fn decodeEscape(src: []const u8, i: usize) Decoded {
    var d = Decoded{ .next = i + 1 };
    if (i + 1 >= src.len) {
        d.valid = false;
        d.next = src.len;
        return d;
    }
    const c = src[i + 1];
    switch (c) {
        'n' => {
            d.bytes[0] = '\n';
            d.len = 1;
            d.next = i + 2;
        },
        't' => {
            d.bytes[0] = '\t';
            d.len = 1;
            d.next = i + 2;
        },
        'r' => {
            d.bytes[0] = '\r';
            d.len = 1;
            d.next = i + 2;
        },
        '\\' => {
            d.bytes[0] = '\\';
            d.len = 1;
            d.next = i + 2;
        },
        '"' => {
            d.bytes[0] = '"';
            d.len = 1;
            d.next = i + 2;
        },
        '\'' => {
            d.bytes[0] = '\'';
            d.len = 1;
            d.next = i + 2;
        },
        '0' => {
            d.bytes[0] = 0;
            d.len = 1;
            d.next = i + 2;
        },
        'x' => {
            if (i + 3 < src.len) {
                if (hexVal(src[i + 2])) |hi| {
                    if (hexVal(src[i + 3])) |lo| {
                        d.bytes[0] = (hi << 4) | lo;
                        d.len = 1;
                        d.next = i + 4;
                        return d;
                    }
                }
            }
            d.valid = false;
            d.next = i + 2;
        },
        'u' => {
            if (i + 2 >= src.len or src[i + 2] != '{') {
                d.valid = false;
                d.next = i + 2;
                return d;
            }
            var j = i + 3;
            var cp: u32 = 0;
            var digits: usize = 0;
            while (j < src.len and digits < 6) : (j += 1) {
                const hv = hexVal(src[j]) orelse break;
                cp = cp * 16 + hv;
                digits += 1;
            }
            if (digits == 0 or j >= src.len or src[j] != '}') {
                d.valid = false;
                // Skip to the closing brace when there is one, else one byte.
                d.next = if (std.mem.indexOfScalarPos(u8, src, i + 2, '}')) |close| close + 1 else i + 2;
                return d;
            }
            if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) {
                d.valid = false;
                d.next = j + 1;
                return d;
            }
            const n = std.unicode.utf8Encode(@intCast(cp), &d.bytes) catch {
                d.valid = false;
                d.next = j + 1;
                return d;
            };
            d.len = @intCast(n);
            d.next = j + 1;
        },
        else => {
            d.valid = false;
            d.next = i + 1;
        },
    }
    return d;
}

/// Decode a string literal token's raw text (including the surrounding
/// quotes) into owned bytes. Invalid escapes are skipped leniently: the lexer
/// has already reported E0103 for them.
pub fn decodeStringLiteral(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const body = if (raw.len >= 2) raw[1 .. raw.len - 1] else "";
    var out = std.ArrayList(u8).init(alloc);
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '\\') {
            const d = decodeEscape(body, i);
            try out.appendSlice(d.bytes[0..d.len]);
            i = @max(d.next, i + 1);
        } else {
            try out.append(body[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice();
}

/// Decode a char literal token's raw text (including quotes) into a single
/// byte. Invalid literals (already reported by the lexer) decode to 0.
pub fn decodeCharLiteral(raw: []const u8) u8 {
    const body = if (raw.len >= 2) raw[1 .. raw.len - 1] else "";
    if (body.len == 0) return 0;
    if (body[0] == '\\') {
        const d = decodeEscape(body, 0);
        if (!d.valid or d.len == 0) return 0;
        return d.bytes[0];
    }
    if (body.len == 1) return body[0];
    return 0;
}

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    toks: std.ArrayList(token.Token),
    diags: *diag.DiagBag,

    fn init(alloc: std.mem.Allocator, src: []const u8, diags: *diag.DiagBag) Lexer {
        var toks = std.ArrayList(token.Token).init(alloc);
        // 预留 token 容量：平均每个 token 约 5 字节源码（标识符/字面量/标点混排），
        // 下限 64。这样大文件不再经历十几次"翻倍 + 整体拷贝"（878 KB 的
        // std/selfexpr.z 约 18 万个 token、每 token 40 字节 ≈ 7 MB）。
        // 预留在失败时**不是错误**：容量只是提示，`append` 仍会按需增长。
        toks.ensureTotalCapacity(src.len / 5 + 64) catch {};
        return .{
            .src = src,
            .toks = toks,
            .diags = diags,
        };
    }

    fn atEnd(self: *const Lexer) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Lexer) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }

    fn peekAt(self: *const Lexer, n: usize) ?u8 {
        const p = self.pos + n;
        return if (p < self.src.len) self.src[p] else null;
    }

    /// Advance one UTF-8 codepoint, tracking 1-based line/col.
    fn bump(self: *Lexer) void {
        if (self.pos >= self.src.len) return;
        const c = self.src[self.pos];
        if (c == '\n') {
            self.pos += 1;
            self.line += 1;
            self.col = 1;
            return;
        }
        if (c < 0x80) {
            self.pos += 1;
            self.col += 1;
            return;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        self.pos = @min(self.pos + n, self.src.len);
        self.col += 1;
    }

    fn emit(self: *Lexer, tag: token.Tag, start: usize, start_line: u32, start_col: u32) !void {
        try self.toks.append(.{
            .tag = tag,
            .text = self.src[start..self.pos],
            .line = start_line,
            .col = start_col,
            .offset = std.math.cast(u32, start) orelse std.math.maxInt(u32),
        });
    }

    fn errAt(
        self: *Lexer,
        code: []const u8,
        line: u32,
        col: u32,
        len: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        try self.diags.errf(code, .{ .line = line, .col = col, .len = len }, fmt, args);
    }

    fn run(self: *Lexer) !void {
        while (!self.atEnd()) {
            const c = self.peek().?;
            switch (c) {
                ' ', '\t', '\r', 0x0b, 0x0c => self.bump(),
                '\n' => {
                    const sl = self.line;
                    const sc = self.col;
                    const start = self.pos;
                    self.bump();
                    try self.emit(.newline, start, sl, sc);
                },
                '/' => try self.scanSlash(),
                '"' => try self.scanString(),
                '\'' => try self.scanChar(),
                '0'...'9' => try self.scanNumber(),
                'a'...'z', 'A'...'Z', '_' => try self.scanIdent(),
                else => {
                    if (c < 0x80) {
                        try self.scanPunct(c);
                    } else {
                        try self.scanNonAscii();
                    }
                },
            }
        }
        // EOF sentinel: zero-length text slice at the end of the buffer.
        try self.emit(.eof, self.pos, self.line, self.col);
    }

    // ---- comments / slashes ------------------------------------------------

    fn scanSlash(self: *Lexer) !void {
        const sl = self.line;
        const sc = self.col;
        const start = self.pos;
        const next = self.peekAt(1);
        if (next == '/') {
            const is_doc = self.peekAt(2) == '/';
            self.bump();
            self.bump();
            while (!self.atEnd() and self.peek().? != '\n') self.bump();
            try self.emit(if (is_doc) .doc_comment else .line_comment, start, sl, sc);
            return;
        }
        if (next == '*') {
            self.bump();
            self.bump();
            var depth: usize = 1;
            while (!self.atEnd()) {
                if (self.peek() == '/' and self.peekAt(1) == '*') {
                    self.bump();
                    self.bump();
                    depth += 1;
                } else if (self.peek() == '*' and self.peekAt(1) == '/') {
                    self.bump();
                    self.bump();
                    depth -= 1;
                    if (depth == 0) break;
                } else {
                    self.bump();
                }
            }
            if (depth != 0) {
                try self.errAt("E0102", sl, sc, 2, "unterminated block comment", .{});
            }
            try self.emit(.block_comment, start, sl, sc);
            return;
        }
        if (next == '=') {
            self.bump();
            self.bump();
            try self.emit(.slash_eq, start, sl, sc);
            return;
        }
        self.bump();
        try self.emit(.slash, start, sl, sc);
    }

    // ---- strings / chars ---------------------------------------------------

    fn scanString(self: *Lexer) !void {
        const sl = self.line;
        const sc = self.col;
        const start = self.pos;
        self.bump(); // opening quote
        while (!self.atEnd()) {
            const c = self.peek().?;
            if (c == '"') {
                self.bump();
                try self.emit(.string_lit, start, sl, sc);
                return;
            }
            if (c == '\n') {
                try self.errAt("E0102", sl, sc, 1, "unterminated string literal", .{});
                try self.emit(.string_lit, start, sl, sc);
                return;
            }
            if (c == '\\') {
                const d = decodeEscape(self.src, self.pos);
                if (!d.valid) {
                    try self.errAt("E0103", self.line, self.col, @intCast(@max(d.next - self.pos, 1)), "invalid escape sequence in string literal", .{});
                }
                const target = @max(d.next, self.pos + 1);
                while (self.pos < target) self.bump();
                continue;
            }
            self.bump();
        }
        try self.errAt("E0102", sl, sc, 1, "unterminated string literal", .{});
        try self.emit(.string_lit, start, sl, sc);
    }

    fn scanChar(self: *Lexer) !void {
        const sl = self.line;
        const sc = self.col;
        const start = self.pos;
        self.bump(); // opening quote
        if (self.atEnd() or self.peek().? == '\n') {
            try self.errAt("E0102", sl, sc, 1, "unterminated character literal", .{});
            try self.emit(.char_lit, start, sl, sc);
            return;
        }
        if (self.peek().? == '\'') {
            self.bump();
            try self.errAt("E0103", sl, sc, 2, "empty character literal", .{});
            try self.emit(.char_lit, start, sl, sc);
            return;
        }
        if (self.peek().? == '\\') {
            const d = decodeEscape(self.src, self.pos);
            if (!d.valid) {
                try self.errAt("E0103", self.line, self.col, @intCast(@max(d.next - self.pos, 1)), "invalid escape sequence in character literal", .{});
            } else if (d.len != 1) {
                try self.errAt("E0103", self.line, self.col, @intCast(@max(d.next - self.pos, 1)), "character literal escape must decode to a single byte", .{});
            }
            const target = @max(d.next, self.pos + 1);
            while (self.pos < target) self.bump();
        } else {
            if (self.peek().? >= 0x80) {
                const n = std.unicode.utf8ByteSequenceLength(self.peek().?) catch 1;
                try self.errAt("E0103", self.line, self.col, @intCast(n), "character literal must be a single-byte (ASCII) character", .{});
            }
            self.bump();
        }
        if (!self.atEnd() and self.peek().? == '\'') {
            self.bump();
            try self.emit(.char_lit, start, sl, sc);
            return;
        }
        if (self.atEnd() or self.peek().? == '\n') {
            try self.errAt("E0102", sl, sc, 1, "unterminated character literal", .{});
            try self.emit(.char_lit, start, sl, sc);
            return;
        }
        try self.errAt("E0103", sl, sc, 2, "character literal must contain exactly one character", .{});
        while (!self.atEnd() and self.peek().? != '\'' and self.peek().? != '\n') self.bump();
        if (!self.atEnd() and self.peek().? == '\'') self.bump();
        try self.emit(.char_lit, start, sl, sc);
    }

    // ---- numbers -----------------------------------------------------------

    fn scanNumber(self: *Lexer) !void {
        const sl = self.line;
        const sc = self.col;
        const start = self.pos;
        if (self.peek() == '0' and self.peekAt(1) != null) {
            const base: u8 = switch (self.peekAt(1).?) {
                'x', 'X' => 16,
                'b', 'B' => 2,
                'o', 'O' => 8,
                else => 0,
            };
            if (base != 0) {
                self.bump();
                self.bump();
                var any = false;
                var bad = false;
                while (!self.atEnd()) {
                    const c = self.peek().?;
                    if (c == '_') {
                        self.bump();
                        continue;
                    }
                    if (std.ascii.isAlphanumeric(c)) {
                        const v = hexVal(c);
                        const ok = if (v) |hv| hv < base else false;
                        if (!ok) bad = true;
                        any = true;
                        self.bump();
                        continue;
                    }
                    break;
                }
                if (!any) {
                    try self.errAt("E0103", sl, sc, @intCast(self.pos - start), "integer literal has no digits after base prefix", .{});
                } else if (bad) {
                    try self.errAt("E0103", sl, sc, @intCast(self.pos - start), "invalid digit in base-{d} integer literal", .{base});
                }
                try self.emit(.int_lit, start, sl, sc);
                return;
            }
        }
        var is_float = false;
        while (!self.atEnd() and (std.ascii.isDigit(self.peek().?) or self.peek().? == '_')) self.bump();
        if (!self.atEnd() and self.peek().? == '.' and self.peekAt(1) != null and std.ascii.isDigit(self.peekAt(1).?)) {
            is_float = true;
            self.bump();
            while (!self.atEnd() and (std.ascii.isDigit(self.peek().?) or self.peek().? == '_')) self.bump();
        }
        if (!self.atEnd() and (self.peek().? == 'e' or self.peek().? == 'E')) {
            var k: usize = 1;
            if (self.peekAt(k) == '+' or self.peekAt(k) == '-') k += 1;
            if (self.peekAt(k) != null and std.ascii.isDigit(self.peekAt(k).?)) {
                is_float = true;
                self.bump(); // e/E
                if (!self.atEnd() and (self.peek().? == '+' or self.peek().? == '-')) self.bump();
                while (!self.atEnd() and (std.ascii.isDigit(self.peek().?) or self.peek().? == '_')) self.bump();
            }
        }
        if (!self.atEnd() and (std.ascii.isAlphabetic(self.peek().?) or self.peek().? == '_')) {
            while (!self.atEnd() and (std.ascii.isAlphanumeric(self.peek().?) or self.peek().? == '_')) self.bump();
            try self.errAt("E0103", sl, sc, @intCast(self.pos - start), "malformed numeric literal", .{});
        }
        try self.emit(if (is_float) .float_lit else .int_lit, start, sl, sc);
    }

    // ---- identifiers -------------------------------------------------------

    fn scanIdent(self: *Lexer) !void {
        const start = self.pos;
        const sl = self.line;
        const sc = self.col;
        while (!self.atEnd()) {
            const c = self.peek().?;
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.bump();
            } else break;
        }
        const text = self.src[start..self.pos];
        try self.emit(token.lookupIdent(text), start, sl, sc);
    }

    // ---- non-ASCII outside literals ---------------------------------------

    fn scanNonAscii(self: *Lexer) !void {
        const sl = self.line;
        const sc = self.col;
        const c = self.peek().?;
        const n = std.unicode.utf8ByteSequenceLength(c) catch {
            try self.errAt("E0101", sl, sc, 1, "invalid UTF-8 byte in source", .{});
            self.bump();
            return;
        };
        if (self.pos + n > self.src.len or std.unicode.utf8Decode(self.src[self.pos .. self.pos + n]) == error.InvalidUtf8) {
            try self.errAt("E0101", sl, sc, @intCast(n), "invalid UTF-8 sequence in source", .{});
        } else {
            try self.errAt("E0101", sl, sc, @intCast(n), "illegal non-ASCII character outside a literal or comment", .{});
        }
        var i: usize = 0;
        while (i < n) : (i += 1) self.bump();
    }

    // ---- punctuation -------------------------------------------------------

    fn scanPunct(self: *Lexer, c: u8) !void {
        const sl = self.line;
        const sc = self.col;
        const start = self.pos;
        switch (c) {
            '(' => {
                self.bump();
                try self.emit(.l_paren, start, sl, sc);
            },
            ')' => {
                self.bump();
                try self.emit(.r_paren, start, sl, sc);
            },
            '{' => {
                self.bump();
                try self.emit(.l_brace, start, sl, sc);
            },
            '}' => {
                self.bump();
                try self.emit(.r_brace, start, sl, sc);
            },
            '[' => {
                self.bump();
                try self.emit(.l_bracket, start, sl, sc);
            },
            ']' => {
                self.bump();
                try self.emit(.r_bracket, start, sl, sc);
            },
            ',' => {
                self.bump();
                try self.emit(.comma, start, sl, sc);
            },
            ':' => {
                self.bump();
                try self.emit(.colon, start, sl, sc);
            },
            ';' => {
                self.bump();
                try self.emit(.semicolon, start, sl, sc);
            },
            '.' => {
                if (self.peekAt(1) == '.') {
                    self.bump();
                    self.bump();
                    try self.emit(.dot_dot, start, sl, sc);
                } else if (self.peekAt(1) == '?') {
                    self.bump();
                    self.bump();
                    try self.emit(.dot_question, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.dot, start, sl, sc);
                }
            },
            '?' => {
                self.bump();
                try self.emit(.question, start, sl, sc);
            },
            '!' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.bang_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.bang, start, sl, sc);
                }
            },
            '+' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.plus_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.plus, start, sl, sc);
                }
            },
            '-' => {
                if (self.peekAt(1) == '>') {
                    self.bump();
                    self.bump();
                    try self.emit(.arrow, start, sl, sc);
                } else if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.minus_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.minus, start, sl, sc);
                }
            },
            '*' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.star_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.star, start, sl, sc);
                }
            },
            '%' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.percent_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.percent, start, sl, sc);
                }
            },
            '&' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.amp_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.amp, start, sl, sc);
                }
            },
            '|' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.pipe_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.pipe, start, sl, sc);
                }
            },
            '^' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.caret_eq, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.caret, start, sl, sc);
                }
            },
            '~' => {
                self.bump();
                try self.emit(.tilde, start, sl, sc);
            },
            '=' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.eq_eq, start, sl, sc);
                } else if (self.peekAt(1) == '>') {
                    self.bump();
                    self.bump();
                    try self.emit(.fat_arrow, start, sl, sc);
                } else {
                    self.bump();
                    try self.emit(.eq, start, sl, sc);
                }
            },
            '<' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.lt_eq, start, sl, sc);
                } else if (self.peekAt(1) == '<') {
                    if (self.peekAt(2) == '=') {
                        self.bump();
                        self.bump();
                        self.bump();
                        try self.emit(.lt_lt_eq, start, sl, sc);
                    } else {
                        self.bump();
                        self.bump();
                        try self.emit(.lt_lt, start, sl, sc);
                    }
                } else {
                    self.bump();
                    try self.emit(.lt, start, sl, sc);
                }
            },
            '>' => {
                if (self.peekAt(1) == '=') {
                    self.bump();
                    self.bump();
                    try self.emit(.gt_eq, start, sl, sc);
                } else if (self.peekAt(1) == '>') {
                    if (self.peekAt(2) == '=') {
                        self.bump();
                        self.bump();
                        self.bump();
                        try self.emit(.gt_gt_eq, start, sl, sc);
                    } else {
                        self.bump();
                        self.bump();
                        try self.emit(.gt_gt, start, sl, sc);
                    }
                } else {
                    self.bump();
                    try self.emit(.gt, start, sl, sc);
                }
            },
            '@' => {
                self.bump();
                try self.emit(.at, start, sl, sc);
            },
            '#' => {
                self.bump();
                try self.emit(.hash, start, sl, sc);
            },
            else => {
                try self.errAt("E0101", sl, sc, 1, "illegal character '{c}'", .{c});
                self.bump();
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

/// Tokenize `source`. Tokens point into `source` (no lexeme copies). The
/// returned slice is allocated with `alloc` and always ends with an `eof`
/// token. Lexical diagnostics are appended to `diags`; the function still
/// returns a (best-effort) token stream so that the parser can continue.
pub fn tokenize(alloc: std.mem.Allocator, source: []const u8, diags: *diag.DiagBag) ![]token.Token {
    var lexer = Lexer.init(alloc, source, diags);
    try lexer.run();
    return lexer.toks.toOwnedSlice();
}

// Convenience for tests / fmt: true for all trivia tokens the parser drops.
pub fn isTriviaTag(t: token.Tag) bool {
    return switch (t) {
        .line_comment, .doc_comment, .block_comment => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn lexForTest(arena: *std.heap.ArenaAllocator, src: []const u8, bag: *diag.DiagBag) ![]token.Token {
    bag.* = diag.DiagBag.init(arena.allocator());
    return tokenize(arena.allocator(), src, bag);
}

fn expectTags(src: []const u8, expected: []const token.Tag) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var got = std.ArrayList(token.Tag).init(testing.allocator);
    defer got.deinit();
    for (toks) |t| {
        if (isTriviaTag(t.tag)) continue;
        try got.append(t.tag);
    }
    try testing.expectEqualSlices(token.Tag, expected, got.items);
}

fn expectCodes(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    _ = try tokenize(arena.allocator(), src, &bag);
    var got = std.ArrayList([]const u8).init(testing.allocator);
    defer got.deinit();
    for (bag.items.items) |d| try got.append(d.code);
    try testing.expectEqualSlices([]const u8, expected, got.items);
}

test "lexer: empty source yields eof" {
    try expectTags("", &.{.eof});
    try expectTags("   \n\n\t ", &.{ .newline, .newline, .eof });
}

test "lexer: keywords and identifiers" {
    try expectTags("fn let var struct if else while for return match", &.{
        .kw_fn,  .kw_let,    .kw_var,   .kw_struct, .kw_if, .kw_else, .kw_while,
        .kw_for, .kw_return, .kw_match, .eof,
    });
    try expectTags("foo _bar Baz9 _", &.{ .ident, .ident, .ident, .ident, .eof });
    try expectTags("Self self mut pub extern", &.{
        .kw_self_type, .kw_self, .kw_mut, .kw_pub, .kw_extern, .eof,
    });
}

test "lexer: concurrency keywords" {
    try expectTags("scope spawn detach async await", &.{
        .kw_scope, .kw_spawn, .kw_detach, .kw_async, .kw_await, .eof,
    });
}

test "lexer: punctuation" {
    try expectTags("(){}[],:;", &.{
        .l_paren, .r_paren, .l_brace,   .r_brace, .l_bracket, .r_bracket,
        .comma,   .colon,   .semicolon, .eof,
    });
    try expectTags(". .? .. ? ! # @", &.{
        .dot, .dot_question, .dot_dot, .question, .bang, .hash, .at, .eof,
    });
}

test "lexer: operators" {
    try expectTags("+ - * / % & | ^ ~ < > <= >= == != = -> =>", &.{
        .plus, .minus, .star,  .slash, .percent, .amp,     .pipe, .caret, .tilde,
        .lt,   .gt,    .lt_eq, .gt_eq, .eq_eq,   .bang_eq, .eq,   .arrow, .fat_arrow,
        .eof,
    });
}

test "lexer: compound assignment operators" {
    try expectTags("+= -= *= /= %= &= |= ^=", &.{
        .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq, .amp_eq,
        .pipe_eq, .caret_eq, .eof,
    });
}

test "lexer: shift operators are single tokens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "a << b >> c <<= d >>= e", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var shift_count: usize = 0;
    for (toks) |t| {
        if (isShiftLeft(t) or isShiftRight(t)) {
            try testing.expectEqual(@as(usize, 2), t.text.len);
            shift_count += 1;
        }
        if (isShiftLeftAssign(t) or isShiftRightAssign(t)) {
            try testing.expectEqual(@as(usize, 3), t.text.len);
            shift_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), shift_count);
}

test "lexer: integer literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "123 1_000 0x1f 0xFF 0b1010 0o77 0", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var n: usize = 0;
    for (toks) |t| {
        if (t.tag == .int_lit) n += 1;
    }
    try testing.expectEqual(@as(usize, 7), n);
}

test "lexer: float literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "1.5 1e9 1.5e-3 2E+4 1_0.5", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var n: usize = 0;
    for (toks) |t| {
        if (t.tag == .float_lit) n += 1;
    }
    try testing.expectEqual(@as(usize, 5), n);
}

test "lexer: dots vs floats vs ranges" {
    try expectTags("1..2", &.{ .int_lit, .dot_dot, .int_lit, .eof });
    try expectTags("1.5", &.{ .float_lit, .eof });
    try expectTags("x.?.y", &.{ .ident, .dot_question, .dot, .ident, .eof });
}

test "lexer: comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\// line
        \\/// doc
        \\/* block /* nested */ still */
        \\let x = 1;
    ;
    const toks = try tokenize(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var line_c: usize = 0;
    var doc_c: usize = 0;
    var block_c: usize = 0;
    var nl: usize = 0;
    for (toks) |t| switch (t.tag) {
        .line_comment => {
            line_c += 1;
            try testing.expectEqualStrings("// line", t.text);
        },
        .doc_comment => {
            doc_c += 1;
            try testing.expect(t.text.len >= 3);
        },
        .block_comment => {
            block_c += 1;
            try testing.expectEqualStrings("/* block /* nested */ still */", t.text);
        },
        .newline => nl += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), line_c);
    try testing.expectEqual(@as(usize, 1), doc_c);
    try testing.expectEqual(@as(usize, 1), block_c);
    // 4 physical newlines (last line has none)
    try testing.expectEqual(@as(usize, 3), nl);
}

test "lexer: string escapes decode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "\"a\\nb\\t\\\\\\\"\\0\\x41\\u{1F600}\"", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var found = false;
    for (toks) |t| {
        if (t.tag == .string_lit) {
            found = true;
            try testing.expectEqualStrings("\"a\\nb\\t\\\\\\\"\\0\\x41\\u{1F600}\"", t.text);
            const decoded = try decodeStringLiteral(arena.allocator(), t.text);
            try testing.expectEqualStrings("a\nb\t\\\"\x00A\xf0\x9f\x98\x80", decoded);
        }
    }
    try testing.expect(found);
}

test "lexer: char literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "'a' '\\n' '\\x41' '\\''", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var vals = std.ArrayList(u8).init(testing.allocator);
    defer vals.deinit();
    for (toks) |t| {
        if (t.tag == .char_lit) try vals.append(decodeCharLiteral(t.text));
    }
    try testing.expectEqualSlices(u8, &.{ 'a', '\n', 'A', '\'' }, vals.items);
}

test "lexer: E0103 char escape wider than one byte" {
    try expectCodes("'\\u{1F600}'", &.{"E0103"});
}

test "lexer: line and column tracking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "let x = 1;\nvar y = 2;\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var saw_var = false;
    for (toks) |t| {
        if (t.tag == .kw_var) {
            saw_var = true;
            try testing.expectEqual(@as(u32, 2), t.line);
            try testing.expectEqual(@as(u32, 1), t.col);
        }
        if (t.tag == .eq) {
            try testing.expectEqual(@as(u32, 7), t.col);
        }
    }
    try testing.expect(saw_var);
    // offsets are unique and sorted
    var prev: u32 = 0;
    for (toks) |t| {
        if (t.tag == .eof) break;
        try testing.expect(t.offset >= prev);
        prev = t.offset;
    }
}

test "lexer: E0101 illegal character" {
    try expectCodes("let x = $", &.{"E0101"});
}

test "lexer: E0101 non-ASCII identifier" {
    try expectCodes("let \xc3\xa9 = 1", &.{"E0101"});
}

test "lexer: E0102 unterminated string" {
    try expectCodes("let s = \"abc", &.{"E0102"});
}

test "lexer: E0102 unterminated block comment" {
    try expectCodes("/* nope", &.{"E0102"});
}

test "lexer: E0103 invalid escape" {
    try expectCodes("\"a\\qb\"", &.{"E0103"});
}

test "lexer: E0103 malformed numbers" {
    try expectCodes("0x", &.{"E0103"});
    try expectCodes("0xZZ", &.{"E0103"});
    try expectCodes("12abc", &.{"E0103"});
}

test "lexer: E0103 bad char literals" {
    try expectCodes("''", &.{"E0103"});
    try expectCodes("'ab'", &.{"E0103"});
}

test "lexer: UTF-8 inside strings is allowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const toks = try tokenize(arena.allocator(), "\"h\xc3\xa9llo \xe2\x9c\x93\"", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    for (toks) |t| {
        if (t.tag == .string_lit) {
            const decoded = try decodeStringLiteral(arena.allocator(), t.text);
            try testing.expectEqualStrings("h\xc3\xa9llo \xe2\x9c\x93", decoded);
        }
    }
}

test "lexer: every token text is a slice of the source" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src = "module main;\nlet s = \"hi\"; // c\n";
    const toks = try tokenize(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    for (toks) |t| {
        if (t.tag == .eof) continue;
        const start = t.offset;
        const end = start + t.text.len;
        try testing.expect(end <= src.len);
        try testing.expectEqualStrings(src[start..end], t.text);
    }
}
