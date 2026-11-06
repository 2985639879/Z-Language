//! `z fmt` — the single authority for .z and .zui formatting (§3.1.5,
//! §11.1.6). Formatting must be stable/idempotent and comment preserving.
//! OWNER: tooling teammate.
//!
//! `.z` formatter design (token-driven, no parser dependency):
//!   * input is `lexer.tokenize`'s token stream (the frozen `token.zig`
//!     contract); the formatter never re-scans the raw source itself,
//!   * 4-space indentation per brace level,
//!   * one statement per line: physical `newline` tokens at bracket depth 0
//!     terminate a line; `;` is accepted on input and removed,
//!   * canonical spacing around operators, `:`, `,`, `.`, `..`, `.?`, `?T`,
//!     `!T`, `&mut T`, `|v|` captures, generic `<>` vs comparison `<`,
//!   * `{ ... }` blocks are multi-line; empty blocks are `{}`; struct/enum
//!     initializers (`Point { x: 1.0, y: 2.0 }`) stay on one line when they
//!     fit in 100 columns, otherwise break at commas; typed array literals use
//!     `[3]i32{ 1, 2, 3 }` (short) or break one element per line (long),
//!   * comments (`//`, `///`, `/* */`) are preserved; leading comments stay on
//!     their own line, trailing line comments stay trailing,
//!   * at most one consecutive blank line is kept; blank lines directly after
//!     `{` or before `}` are dropped,
//!   * lines longer than 100 columns are wrapped at comma boundaries inside
//!     `()` / `[]` / `<>` (one extra indent level),
//!   * `format(format(x)) == format(x)` by construction: every layout
//!     decision is a pure function of the token stream, so a second pass sees
//!     the same tokens and repeats the same decisions.
//!
//! Known gaps (reported to the Lead):
//!   * expression lines that cannot break at a comma are left long (> 100),
//!   * physical newlines inside `<...>` generic argument lists that are *not*
//!     recognised as generic are treated as statement boundaries,
//!   * `.ztheme` / `z.pkg` formatting is not implemented (M2).

const std = @import("std");
const Allocator = std.mem.Allocator;

const token = @import("token.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");
const zui = @import("zui.zig");

/// §11.1.2 / §3.1: forced wrap threshold (UTF-8 code points).
pub const max_line_width: usize = 100;

pub fn isUiPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zui");
}

/// Format a `.z` source file. Returns a newly allocated buffer.
pub fn formatSource(alloc: Allocator, path: []const u8, source: []const u8) ![]u8 {
    _ = path;
    var diags = diag.DiagBag.init(alloc);
    const toks = try lexer.tokenize(alloc, source, &diags);
    if (diags.hasErrors()) return error.FormatFailed;
    var f = Formatter.init(alloc, toks);
    return f.run();
}

/// Format a `.zui` source file: §11.1.6 delegates to the zui module, which
/// owns the `.zui` grammar and the §11.1.3 attribute ordering.
pub fn formatUiSource(alloc: Allocator, path: []const u8, source: []const u8) ![]u8 {
    return zui.formatUi(alloc, path, source);
}

// ===========================================================================
// Token helpers
// ===========================================================================

fn isCloser(t: token.Tag) bool {
    return switch (t) {
        .r_paren, .r_bracket, .r_brace, .gt, .gt_gt, .comma, .semicolon => true,
        else => false,
    };
}

fn isComment(t: token.Tag) bool {
    return t == .line_comment or t == .doc_comment or t == .block_comment;
}

fn widthOf(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// Tokens that can legally end an expression — used to tell prefix from
/// infix `- + & * ~`.
fn canEndExpr(t: token.Tag) bool {
    return switch (t) {
        .ident, .int_lit, .float_lit, .string_lit, .char_lit => true,
        .kw_true, .kw_false, .kw_null, .kw_self, .kw_self_type => true,
        .r_paren, .r_bracket, .dot_question, .r_brace => true,
        else => false,
    };
}

/// Tokens after which a physical newline is a layout break, not a statement
/// terminator.
fn isContinuation(t: token.Tag) bool {
    return switch (t) {
        .comma, .colon, .l_paren, .l_bracket => true,
        .plus, .minus, .star, .slash, .percent => true,
        .amp, .pipe, .caret, .tilde => true,
        .eq, .eq_eq, .bang_eq, .lt, .lt_eq, .gt, .gt_eq => true,
        .lt_lt, .gt_gt => true,
        .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq => true,
        .amp_eq, .pipe_eq, .caret_eq => true,
        .arrow, .fat_arrow => true,
        .kw_and, .kw_or, .kw_not, .kw_in, .kw_orelse, .kw_catch => true,
        .kw_else, .kw_try, .kw_defer, .kw_return, .kw_let, .kw_var => true,
        else => false,
    };
}

// ===========================================================================
// Formatter
// ===========================================================================

const InlineStyle = enum { array, struct_init };
const max_inline_stack = 32;

const Formatter = struct {
    alloc: Allocator,
    toks: []const token.Token,

    out: std.ArrayList(u8),
    line: std.ArrayList(u8),
    line_width: usize = 0,
    line_first_tag: ?token.Tag = null,

    indent: u32 = 0,
    paren_depth: u32 = 0,
    bracket_depth: u32 = 0,
    angle_depth: u32 = 0,

    inline_depth: u32 = 0,
    inline_pad: [max_inline_stack]bool = [_]bool{false} ** max_inline_stack,
    pending_inline_pad: bool = false,

    pending_newlines: u32 = 0,
    at_start: bool = true,
    last_line_opens_block: bool = false,

    prev: ?token.Tag = null,
    prev_prev: ?token.Tag = null,
    prev_unary: bool = false,
    capture_open: bool = false,
    /// Set right before emitting an array-literal `{` so spacing skips it.
    brace_no_space: bool = false,

    fn init(alloc: Allocator, toks: []const token.Token) Formatter {
        return .{
            .alloc = alloc,
            .toks = toks,
            .out = std.ArrayList(u8).init(alloc),
            .line = std.ArrayList(u8).init(alloc),
        };
    }

    fn run(self: *Formatter) ![]u8 {
        var i: usize = 0;
        while (i < self.toks.len) {
            const t = self.toks[i];
            if (self.inline_depth > 0) {
                try self.stepInline(t, &i);
                continue;
            }
            switch (t.tag) {
                .eof => break,
                .newline => {
                    try self.handleNewline(i);
                    i += 1;
                },
                .line_comment, .doc_comment => {
                    try self.handleLineComment(t);
                    i += 1;
                },
                .block_comment => {
                    try self.handleBlockComment(t);
                    i += 1;
                },
                .semicolon => {
                    // §2: `;` accepted on input, removed by fmt.
                    if (self.line.items.len != 0) try self.endLine();
                    i += 1;
                },
                .l_brace => {
                    i = try self.handleOpenBrace(i);
                    continue;
                },
                .r_brace => {
                    i = try self.handleCloseBrace(i);
                    continue;
                },
                .comma => {
                    try self.emitToken(t, false);
                    if (self.paren_depth == 0 and self.bracket_depth == 0 and self.angle_depth == 0 and self.indent > 0) {
                        // Field / enum-variant / struct-init list.
                        try self.endLine();
                    }
                    i += 1;
                },
                else => {
                    try self.emitExprToken(t, i);
                    i += 1;
                },
            }
        }
        try self.endLine();
        return self.out.toOwnedSlice();
    }

    // ---- low-level line handling -------------------------------------------

    fn writeSpaces(self: *Formatter, n: u32) !void {
        var k: u32 = 0;
        while (k < n) : (k += 1) try self.out.append(' ');
    }

    fn continuationLevel(self: *Formatter) u32 {
        return self.indent + @as(u32, if (self.paren_depth + self.bracket_depth + self.angle_depth > 0) 1 else 0);
    }

    fn ensureLineStart(self: *Formatter) !void {
        if (self.line.items.len != 0) return;
        if (self.pending_newlines >= 2 and !self.at_start and !self.last_line_opens_block) {
            try self.out.append('\n');
        }
        self.pending_newlines = 0;
        try self.writeSpaces(self.continuationLevel() * 4);
    }

    /// Start a line without the blank-line decision (used for `}`).
    fn forceLineStart(self: *Formatter) !void {
        if (self.line.items.len != 0) return;
        self.pending_newlines = 0;
        try self.writeSpaces(self.indent * 4);
    }

    fn setPrev(self: *Formatter, tag: token.Tag, unary: bool) void {
        self.prev_prev = self.prev;
        self.prev = tag;
        self.prev_unary = unary;
    }

    fn appendText(self: *Formatter, text: []const u8) !void {
        if (self.line.items.len == 0) try self.ensureLineStart();
        try self.line.appendSlice(text);
        self.line_width += widthOf(text);
    }

    fn endLine(self: *Formatter) !void {
        if (self.line.items.len == 0) return;
        var end = self.line.items.len;
        while (end > 0) {
            const c = self.line.items[end - 1];
            if (c == ' ' or c == '\t' or c == '\r') end -= 1 else break;
        }
        try self.out.appendSlice(self.line.items[0..end]);
        try self.out.append('\n');
        self.last_line_opens_block = end > 0 and self.line.items[end - 1] == '{';
        self.at_start = false;
        self.line.clearRetainingCapacity();
        self.line_width = 0;
        self.line_first_tag = null;
        self.pending_newlines = 0;
        self.pending_inline_pad = false;
    }

    // ---- spacing -----------------------------------------------------------

    fn needsSpace(self: *Formatter, cur: token.Tag) bool {
        const prev = self.prev orelse return false;

        // Inside `<...>` generic argument lists: no space around the sigils.
        if (self.angle_depth > 0) {
            switch (cur) {
                .gt, .gt_gt, .lt, .l_paren => return false,
                else => {},
            }
            if (prev == .lt) return false;
        }

        // Array-literal inline groups are unpadded: `[3]i32{1, 2, 3}`.
        if (self.inline_depth > 0 and prev == .l_brace and self.inline_depth <= max_inline_stack) {
            if (!self.inline_pad[self.inline_depth - 1]) return false;
        }

        // Capture delimiters `|v|`.
        if (self.capture_open) {
            if (prev == .pipe) return false;
            if (cur == .pipe) return false;
        }

        // `.` is either field access (`x.y` — hugs) or an enum-literal prefix
        // (`= .add`, `return .add` — needs a preceding space).
        if (cur == .dot) {
            if (canEndExpr(prev)) return false;
            return switch (prev) {
                .l_paren, .l_bracket, .at, .hash, .dot, .dot_dot, .dot_question => false,
                else => true,
            };
        }

        // Nothing hugs the closing punctuation or the suffix operators.
        switch (cur) {
            .comma, .semicolon, .r_paren, .r_bracket, .dot, .dot_question, .dot_dot, .colon, .r_brace => return false,
            else => {},
        }

        // Prefix tokens never have a space after them.
        switch (prev) {
            .l_paren, .l_bracket, .dot, .dot_dot, .dot_question, .at, .hash => return false,
            else => {},
        }
        if (self.angle_depth > 0 and prev == .lt) return false;
        if (self.prev_unary) return false;

        // Type suffixes: `[]T`, `[N]T`, `[*]T`, `[]const u8`.
        if (prev == .r_bracket) {
            switch (cur) {
                .ident, .kw_self_type, .kw_mut, .kw_const, .l_bracket => return false,
                else => {},
            }
        }

        if (cur == .l_paren) {
            return switch (prev) {
                .ident, .r_paren, .r_bracket, .kw_self, .dot_question, .gt => false,
                else => true,
            };
        }
        if (cur == .l_bracket) {
            return switch (prev) {
                .ident, .r_paren, .r_bracket, .dot_question => false,
                else => true,
            };
        }
        if (cur == .l_brace) return !self.brace_no_space;
        if (cur == .question or cur == .bang) {
            return switch (prev) {
                .amp, .star, .question, .bang => false,
                else => true,
            };
        }
        // `f<T>(` and generic close before call.
        if (prev == .gt and cur == .l_paren) return false;
        return true;
    }

    fn emitToken(self: *Formatter, t: token.Token, unary: bool) !void {
        if (self.line.items.len == 0) {
            try self.ensureLineStart();
            self.line_first_tag = t.tag;
        } else {
            if (self.inline_depth == 0 and
                self.paren_depth + self.bracket_depth + self.angle_depth > 0 and
                !isCloser(t.tag))
            {
                const need_sep = self.needsSpace(t.tag);
                const projected = self.continuationLevel() * 4 + self.line_width +
                    @as(usize, if (need_sep) 1 else 0) + widthOf(t.text);
                if (projected > max_line_width) try self.endLine();
            }
            var need = self.needsSpace(t.tag);
            if (self.pending_inline_pad) {
                self.pending_inline_pad = false;
                need = true;
            }
            if (need) {
                try self.line.append(' ');
                self.line_width += 1;
            }
        }
        try self.line.appendSlice(t.text);
        self.line_width += widthOf(t.text);
        self.setPrev(t.tag, unary);
    }

    // ---- token classes -----------------------------------------------------

    fn emitExprToken(self: *Formatter, t: token.Token, i: usize) !void {
        switch (t.tag) {
            .l_paren => {
                try self.emitToken(t, false);
                self.paren_depth += 1;
            },
            .r_paren => {
                try self.emitToken(t, false);
                if (self.paren_depth > 0) self.paren_depth -= 1;
            },
            .l_bracket => {
                try self.emitToken(t, false);
                self.bracket_depth += 1;
            },
            .r_bracket => {
                try self.emitToken(t, false);
                if (self.bracket_depth > 0) self.bracket_depth -= 1;
                if (self.line_first_tag == .hash and self.bracket_depth == 0) try self.endLine();
            },
            .lt => {
                const generic = self.angle_depth > 0 or isGenericOpen(self.toks, i);
                if (generic) self.angle_depth += 1;
                try self.emitToken(t, false);
            },
            .gt => {
                const generic = self.angle_depth > 0;
                try self.emitToken(t, false);
                if (generic and self.angle_depth > 0) self.angle_depth -= 1;
            },
            .gt_gt => {
                if (self.angle_depth > 0) {
                    try self.emitToken(t, false);
                    self.angle_depth -|= 2;
                } else {
                    try self.emitToken(t, false);
                }
            },
            .pipe => {
                if (self.capture_open) {
                    try self.emitToken(t, false);
                    self.capture_open = false;
                } else if (self.prev != null and (self.prev.? == .r_paren or self.prev.? == .kw_catch)) {
                    try self.emitToken(t, false);
                    self.capture_open = true;
                } else {
                    try self.emitToken(t, false);
                }
            },
            .minus, .plus, .amp, .star, .tilde => {
                const unary = self.prev == null or !canEndExpr(self.prev.?);
                try self.emitToken(t, unary);
            },
            .question, .bang => {
                try self.emitToken(t, true);
            },
            else => try self.emitToken(t, false),
        }
    }

    // ---- newlines / comments ----------------------------------------------

    fn nextSigTag(self: *Formatter, from: usize, skip_comments: bool) ?token.Tag {
        var j = from;
        while (j < self.toks.len) : (j += 1) {
            const t = self.toks[j].tag;
            if (t == .newline) continue;
            if (isComment(t) and skip_comments) continue;
            return t;
        }
        return null;
    }

    fn handleNewline(self: *Formatter, i: usize) !void {
        // Inside brackets/TypeArgs newlines are ordinary whitespace.
        if (self.paren_depth + self.bracket_depth + self.angle_depth > 0) return;

        const prev = self.prev orelse {
            self.pending_newlines += 1;
            return;
        };
        // A brace opening on the next line joins the current header
        // (`if (x)` / `fn f()` / `struct P` / `} else`).
        if (self.line.items.len != 0) {
            if (self.nextSigTag(i + 1, false)) |nxt| {
                if (nxt == .l_brace and prev != .r_brace and prev != .l_brace) return;
            }
            if (isContinuation(prev)) return;
            try self.endLine();
            // The newline that terminates the statement counts as one; a blank
            // line then reaches 2 and is preserved as a single blank line.
            self.pending_newlines = 1;
        } else {
            self.pending_newlines += 1;
        }
    }

    fn handleLineComment(self: *Formatter, t: token.Token) !void {
        if (self.line.items.len != 0) {
            try self.line.append(' ');
            self.line_width += 1;
            try self.line.appendSlice(t.text);
            try self.endLine();
        } else {
            try self.ensureLineStart();
            self.line_first_tag = t.tag;
            try self.line.appendSlice(t.text);
            try self.endLine();
        }
    }

    fn handleBlockComment(self: *Formatter, t: token.Token) !void {
        const multiline = std.mem.indexOfScalar(u8, t.text, '\n') != null;
        if (!multiline and self.line.items.len != 0) {
            try self.line.append(' ');
            self.line_width += 1;
            try self.line.appendSlice(t.text);
            return;
        }
        if (self.line.items.len != 0) try self.endLine();
        try self.ensureLineStart();
        try self.out.appendSlice(t.text);
        try self.out.append('\n');
        self.at_start = false;
        self.pending_newlines = 0;
        self.last_line_opens_block = false;
        // Clear any pending state: no tokens were emitted.
        self.line_first_tag = null;
    }

    // ---- braces ------------------------------------------------------------

    /// `[3]i32{` / `[_]i32{` / `[N]u8{` — a typed array literal.  A `{` after
    /// a many-item pointer type (`[*]u8 {`) or a slice (`[]u8 {`) is a block.
    fn isTypedArrayLiteralBrace(self: *Formatter, open_i: usize) bool {
        // token before `{` must be a type name (`i32`, `List<T>`, ...)
        if (open_i == 0) return false;
        var j = open_i - 1;
        while (j > 0 and isComment(self.toks[j].tag)) : (j -= 1) {}
        switch (self.toks[j].tag) {
            .ident, .kw_self_type, .gt => {},
            else => return false,
        }
        // token before that must be `]`
        if (j == 0) return false;
        j -= 1;
        while (j > 0 and isComment(self.toks[j].tag)) : (j -= 1) {}
        if (self.toks[j].tag != .r_bracket) return false;
        // ... whose contents are a length: `[3]`, `[_]`, `[N]` — not `[*]`/`[]`.
        if (j == 0) return false;
        j -= 1;
        while (j > 0 and isComment(self.toks[j].tag)) : (j -= 1) {}
        return switch (self.toks[j].tag) {
            .int_lit, .ident => true,
            else => false,
        };
    }

    fn startsFieldList(self: *Formatter, open_i: usize) bool {
        var j = open_i + 1;
        while (j < self.toks.len and (self.toks[j].tag == .newline or isComment(self.toks[j].tag))) : (j += 1) {}
        if (j >= self.toks.len) return false;
        if (self.toks[j].tag == .r_brace) return true;
        if (self.toks[j].tag != .ident and self.toks[j].tag != .kw_self) return false;
        j += 1;
        while (j < self.toks.len and (self.toks[j].tag == .newline or isComment(self.toks[j].tag))) : (j += 1) {}
        return j < self.toks.len and self.toks[j].tag == .colon;
    }

    fn isStructInitBrace(self: *Formatter, open_i: usize) bool {
        const prev = self.prev orelse return false;
        if (prev != .ident and prev != .gt and prev != .kw_self_type) return false;
        if (self.prev_prev) |pp| {
            switch (pp) {
                .kw_if, .kw_while, .kw_for, .kw_match, .kw_else => return false,
                .kw_struct, .kw_class, .kw_enum, .kw_interface, .kw_impl => return false,
                .kw_fn, .kw_unsafe, .kw_try, .kw_catch, .kw_defer => return false,
                .kw_in, .kw_module, .kw_import => return false,
                else => {},
            }
        }
        return self.startsFieldList(open_i);
    }

    /// Return the index of the matching `}` when the brace group fits on the
    /// current line and contains no comments; null means "use block layout".
    fn scanInlineFit(self: *Formatter, open_i: usize) ?usize {
        var depth: i32 = 0;
        var width: usize = self.indent * 4 + self.line_width;
        var j = open_i;
        while (j < self.toks.len) : (j += 1) {
            const t = self.toks[j];
            switch (t.tag) {
                .eof => return null,
                .line_comment, .doc_comment, .block_comment => return null,
                .newline => continue,
                .l_brace => {
                    depth += 1;
                    width += 2;
                },
                .r_brace => {
                    depth -= 1;
                    width += 2;
                    if (depth == 0) return if (width <= max_line_width) j else null;
                },
                .comma => width += 2,
                else => width += widthOf(t.text) + 1,
            }
            if (width > max_line_width + 30) return null;
        }
        return null;
    }

    fn handleOpenBrace(self: *Formatter, i: usize) !usize {
        // Empty block / empty literal: `{}`.
        if (i + 1 < self.toks.len and self.toks[i + 1].tag == .r_brace) {
            if (!self.isTypedArrayLiteralBrace(i) and self.line.items.len != 0 and self.needsSpace(.l_brace)) {
                try self.line.append(' ');
                self.line_width += 1;
            }
            if (self.line.items.len == 0) {
                try self.ensureLineStart();
                self.line_first_tag = .l_brace;
            }
            try self.line.appendSlice("{}");
            self.line_width += 2;
            self.setPrev(.r_brace, false);
            return i + 2;
        }

        if (self.isTypedArrayLiteralBrace(i)) {
            if (self.scanInlineFit(i)) |_| {
                // `[3]i32{ 1, 2, 3 }` — no space before `{`, padded inside.
                try self.appendText("{");
                self.line_first_tag = self.line_first_tag orelse .l_brace;
                self.inline_depth = 1;
                self.inline_pad[0] = true;
                self.pending_inline_pad = true;
                self.setPrev(.l_brace, false);
                return i + 1;
            }
            // Long typed array literal: one element per line, one indent level.
            try self.appendText("{");
            self.setPrev(.l_brace, false);
            try self.endLine();
            self.indent += 1;
            return i + 1;
        }

        if (self.isStructInitBrace(i)) {
            if (self.scanInlineFit(i)) |_| {
                self.brace_no_space = false;
                try self.emitToken(self.toks[i], false);
                self.inline_depth = 1;
                self.inline_pad[0] = true;
                self.pending_inline_pad = true;
                return i + 1;
            }
        }

        // Ordinary block: `header {` then indented body.
        self.brace_no_space = false;
        try self.emitToken(self.toks[i], false);
        try self.endLine();
        self.indent += 1;
        return i + 1;
    }

    fn handleCloseBrace(self: *Formatter, i: usize) !usize {
        if (self.line.items.len != 0) try self.endLine();
        if (self.indent > 0) self.indent -= 1;
        try self.forceLineStart();
        try self.line.append('}');
        self.line_width = 1;
        self.line_first_tag = .r_brace;
        self.setPrev(.r_brace, false);

        // `} else {`, `} catch |e| {` stay on one line.  A match-arm pattern
        // `else =>` is *not* an else-block and must start a new line.
        var k = i + 1;
        while (k < self.toks.len and self.toks[k].tag == .newline) : (k += 1) {}
        if (k < self.toks.len and (self.toks[k].tag == .kw_else or self.toks[k].tag == .kw_catch)) {
            if (self.toks[k].tag == .kw_else) {
                var m = k + 1;
                while (m < self.toks.len and (self.toks[m].tag == .newline or isComment(self.toks[m].tag))) : (m += 1) {}
                if (m < self.toks.len and self.toks[m].tag == .fat_arrow) {
                    try self.endLine();
                    return i + 1;
                }
            }
            self.pending_newlines = 0;
            return k;
        }
        try self.endLine();
        return i + 1;
    }

    // ---- inline `{ x: 1 }` layout -----------------------------------------

    fn stepInline(self: *Formatter, t: token.Token, i: *usize) !void {
        switch (t.tag) {
            .newline => {
                i.* += 1;
            },
            .line_comment, .doc_comment, .block_comment => {
                // scanInlineFit refuses comments, so this is unreachable; be safe.
                try self.handleLineComment(t);
                i.* += 1;
            },
            .l_brace => {
                self.brace_no_space = self.isTypedArrayLiteralBrace(i.*);
                try self.emitToken(t, false);
                self.brace_no_space = false;
                if (self.inline_depth >= max_inline_stack - 1) {
                    // Defensive: absurd nesting, fall back to unpadded.
                    self.inline_depth += 1;
                    i.* += 1;
                    return;
                }
                self.inline_depth += 1;
                // Nested brace inside an inline group keeps `{ ... }` padding.
                self.inline_pad[self.inline_depth - 1] = true;
                self.pending_inline_pad = true;
                i.* += 1;
            },
            .r_brace => {
                const pad = self.inline_pad[self.inline_depth - 1];
                self.inline_depth -= 1;
                if (pad and self.prev != null and self.prev.? != .l_brace) {
                    try self.line.append(' ');
                    self.line_width += 1;
                }
                try self.line.append('}');
                self.line_width += 1;
                self.setPrev(.r_brace, false);
                self.pending_inline_pad = false;
                i.* += 1;
            },
            .comma => {
                try self.emitToken(t, false);
                i.* += 1;
            },
            .semicolon => i.* += 1,
            else => {
                try self.emitExprToken(t, i.*);
                i.* += 1;
            },
        }
    }
};

/// Heuristic: is this `<` the start of a generic argument list rather than a
/// comparison?  Scans forward for a matching `>` that is followed by a token
/// that can legally follow a type.
fn isGenericOpen(toks: []const token.Token, i: usize) bool {
    var depth: i32 = 0;
    var j = i;
    while (j < toks.len) : (j += 1) {
        switch (toks[j].tag) {
            .lt => depth += 1,
            .gt => {
                depth -= 1;
                if (depth == 0) return genericCloseFollows(toks, j + 1);
            },
            .gt_gt => {
                depth -= 2;
                if (depth <= 0) return genericCloseFollows(toks, j + 1);
            },
            .ident, .kw_self_type, .kw_self, .kw_mut, .kw_const => {},
            .comma, .dot, .colon, .arrow, .question, .amp, .star => {},
            .l_bracket, .r_bracket, .l_paren, .r_paren => {},
            else => return false,
        }
        // Never scan past the end of the physical line: generic lists in Z
        // are written on one line (newlines inside `<>` are whitespace, but a
        // comparison can never continue on the next line).
        if (toks[j].tag == .newline or toks[j].tag == .eof) return false;
    }
    return false;
}

fn genericCloseFollows(toks: []const token.Token, from: usize) bool {
    var j = from;
    while (j < toks.len and isComment(toks[j].tag)) : (j += 1) {}
    if (j >= toks.len) return false;
    return switch (toks[j].tag) {
        .l_paren, .l_brace, .l_bracket, .r_paren, .r_bracket, .comma, .colon => true,
        .question, .bang, .arrow, .eq, .dot, .lt, .gt, .gt_gt => true,
        .newline, .semicolon, .eof => true,
        .kw_as => true,
        else => false,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn fmtForTest(alloc: Allocator, src: []const u8) ![]u8 {
    return formatSource(alloc, "test.z", src);
}

fn expectFormat(alloc: Allocator, src: []const u8, want: []const u8) !void {
    const got = try fmtForTest(alloc, src);
    try testing.expectEqualStrings(want, got);
}

fn expectStable(alloc: Allocator, src: []const u8) ![]u8 {
    const once = try fmtForTest(alloc, src);
    const twice = try fmtForTest(alloc, once);
    try testing.expectEqualStrings(once, twice);
    return once;
}

test "fmt: function declarations and blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectFormat(a,
        \\fn add(a: i32,b: i32)->i32{return a+b}
        \\
    , "fn add(a: i32, b: i32) -> i32 {\n    return a + b\n}\n");
}

test "fmt: module + imports + blank line separation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        "module main\n\n\n\n" ++
        \\import std.io
        \\import std.text   as   txt
        \\
        \\fn main() -> !void {
        \\    io.println("hello")
        \\}
        \\
    );
    try testing.expect(std.mem.startsWith(u8, out, "module main\n\nimport std.io\nimport std.text as txt\n\nfn main() -> !void {\n"));
    try testing.expect(std.mem.indexOf(u8, out, "\n\n\n") == null);
}

test "fmt: semicolons are removed and split statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectFormat(a,
        \\fn f() -> void { var x = 1; x = x + 1; return }
        \\
    , "fn f() -> void {\n    var x = 1\n    x = x + 1\n    return\n}\n");
}

test "fmt: struct/enum declarations multi-line, empty blocks inline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\struct Point { x: f64, y: f64 }
        \\enum Op { add, sub, number(i32) }
        \\struct Empty {}
        \\
    );
    try testing.expectEqualStrings(
        "struct Point {\n    x: f64,\n    y: f64\n}\nenum Op {\n    add,\n    sub,\n    number(i32)\n}\nstruct Empty {}\n",
        out,
    );
}

test "fmt: struct initializer stays inline when short, breaks when long" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short = try expectStable(a, "fn f() -> void { let p = Point { x: 1.0, y: 2.0 } }\n");
    try testing.expect(std.mem.indexOf(u8, short, "let p = Point { x: 1.0, y: 2.0 }\n") != null);
    const long_src =
        "fn f() -> void { let p = Point { x: 1000000.0, y: 2000000.0, z: 3000000.0, w: 4000000.0, v: 5000000.0, u: 6000000.0 } }\n";
    const long = try expectStable(a, long_src);
    try testing.expect(std.mem.indexOf(u8, long, "let p = Point {\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "        x: 1000000.0,\n") != null);
}

test "fmt: typed array literals short and long" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short = try expectStable(a, "fn f() -> void { let a = [3]i32{1,2,3} }\n");
    try testing.expect(std.mem.indexOf(u8, short, "let a = [3]i32{ 1, 2, 3 }\n") != null);
    const short2 = try expectStable(a, "fn f() -> void { let a = [_]i32{ 1, 2, 3 } }\n");
    try testing.expect(std.mem.indexOf(u8, short2, "let a = [_]i32{ 1, 2, 3 }\n") != null);
    const long_src = "fn f() -> void { let a = [6]i32{111111111111, 222222222222, 333333333333, 444444444444, 555555555555, 666666666666} }\n";
    const long = try expectStable(a, long_src);
    try testing.expect(std.mem.indexOf(u8, long, "let a = [6]i32{\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "        111111111111,\n") != null);
}

test "fmt: array literal of struct initializers nests inline correctly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        "fn f() -> void { let ps = [2]Point{Point{x:1.0,y:2.0},Point{x:3.0,y:4.0}} }\n",
    );
    try testing.expect(std.mem.indexOf(u8, out, "let ps = [2]Point{ Point { x: 1.0, y: 2.0 }, Point { x: 3.0, y: 4.0 } }\n") != null);
}

test "fmt: generic angles vs comparison operators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn find_max<T: Ordered>(items: []T) -> ?T {
        \\    if (a<b) { return null }
        \\    if (a <= b) { return null }
        \\    let m = Map<str, i32> {}
        \\    return null
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "fn find_max<T: Ordered>(items: []T) -> ?T {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (a < b) {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (a <= b) {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Map<str, i32> {}") != null);
}

test "fmt: unary vs binary operators, &mut, not, ?T, !T" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f(mut x: i32) -> !void {
        \\    let y = -x + 2 * 3
        \\    let z = a & b | c ^ ~d
        \\    let p: &mut Point = &mut x
        \\    let q: ?*T = null
        \\    let n = not true and false
        \\    return error.nope
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let y = -x + 2 * 3") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let z = a & b | c ^ ~d") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let p: &mut Point = &mut x") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let q: ?*T = null") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let n = not true and false") != null);
}

test "fmt: if/else/while/for/match/capture" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f(items: []i32) -> void {
        \\    for item in items { if (item == 0) { break } else { continue } }
        \\    while (x < 10) { x += 1 }
        \\    if (maybe) |v| { use(v) } else { other() }
        \\    match value {
        \\        .add => { return 1 }
        \\        .number(n) => { return n }
        \\        else => { return 0 }
        \\    }
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "for item in items {\n        if (item == 0) {\n            break\n        } else {\n            continue\n        }\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "while (x < 10) {\n        x += 1\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (maybe) |v| {\n        use(v)\n    } else {\n        other()\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "match value {\n        .add => {\n            return 1\n        }") != null);
}

test "fmt: try / catch / orelse / defer / unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f() -> !void {
        \\    let r = safe_div(10, 2) catch |e| { return e }
        \\    let v = r orelse 0
        \\    try { risky() }
        \\    let x = maybe.?
        \\    defer buf.drop()
        \\    unsafe { let p = *raw }
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let r = safe_div(10, 2) catch |e| {\n        return e\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let v = r orelse 0") != null);
    try testing.expect(std.mem.indexOf(u8, out, "try {\n        risky()\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let x = maybe.?") != null);
    try testing.expect(std.mem.indexOf(u8, out, "defer buf.drop()") != null);
    try testing.expect(std.mem.indexOf(u8, out, "unsafe {\n        let p = *raw\n    }") != null);
}

test "fmt: pointer/slice types before a block brace are not array literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn alloc(n: usize) -> ![*]u8 {
        \\    return @alloc(n)
        \\}
        \\fn bytes(s: []u8) -> []const u8 {
        \\    return s[0..1]
        \\}
        \\fn grid(g: [4][4]u8) -> void {
        \\    return
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "fn alloc(n: usize) -> ![*]u8 {\n    return @alloc(n)\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn bytes(s: []u8) -> []const u8 {\n    return s[0..1]\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn grid(g: [4][4]u8) -> void {\n    return\n}") != null);
}

test "fmt: slices and ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "fn f(a: []i32) -> []i32 { return a[1..3] }\n");
    try testing.expect(std.mem.indexOf(u8, out, "return a[1..3]") != null);
}

test "fmt: comments are preserved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\// header
        \\/// doc for f
        \\fn f() -> void {
        \\    let x = 1 // trailing note
        \\    /* block */
        \\    let y = 2
        \\}
        \\
    );
    try testing.expect(std.mem.startsWith(u8, out, "// header\n/// doc for f\nfn f() -> void {\n"));
    try testing.expect(std.mem.indexOf(u8, out, "let x = 1 // trailing note\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    /* block */\n    let y = 2\n") != null);
}

test "fmt: blank lines collapse to one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn a() -> void {
        \\    let x = 1
        \\
        \\
        \\
        \\    let y = 2
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let x = 1\n\n    let y = 2") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\n\n\n") == null);
}

test "fmt: long argument lists wrap at commas under 100 columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "fn f() -> void { call_with_many_arguments(first_argument_value, second_argument_value, third_argument_value, fourth_argument_value, fifth_argument_value) }\n";
    const out = try expectStable(a, src);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(widthOf(line) <= max_line_width);
    }
    try testing.expect(std.mem.indexOf(u8, out, "call_with_many_arguments(first_argument_value,") != null);
}

test "fmt: attributes on their own line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "#[test] fn t() -> void { assert(true) }\n");
    try testing.expect(std.mem.indexOf(u8, out, "#[test]\nfn t() -> void {\n    assert(true)\n}\n") != null);
}

test "fmt: builtins, enum literals, struct init fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f() -> void {
        \\    let n = @sizeOf(Point) + @len(items)
        \\    let o = .number(3)
        \\    let p = Point{x:1.0,y:2.0}
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "@sizeOf(Point)") != null);
    try testing.expect(std.mem.indexOf(u8, out, ".number(3)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Point { x: 1.0, y: 2.0 }") != null);
}

test "fmt: larger program is idempotent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\module main
        \\
        \\import std.io
        \\import std.text
        \\
        \\struct Counter {
        \\    value: i32
        \\    fn add(self: &mut Counter,n: i32)->void { self.value=self.value+n }
        \\}
        \\
        \\fn safe_div(a: i32,b: i32)->!i32 {
        \\    if (b==0){return error.divide_by_zero}
        \\    return a/b
        \\}
        \\
        \\fn main() -> !void {
        \\    var c = Counter{value:0}
        \\    c.add(1);c.add(2)
        \\    io.print_int(c.value as i64)
        \\    let r = safe_div(10, 2) catch |e| { io.println("division failed"); return }
        \\    io.print_int(r as i64)
        \\    let maybe = text.find("hello world","wor")
        \\    if (maybe) |idx| { io.print("found at "); io.print_int(idx as i64) } else { io.println("not found") }
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expect(std.mem.indexOf(u8, out, "struct Counter {\n    value: i32\n    fn add(self: &mut Counter, n: i32) -> void {\n        self.value = self.value + n\n    }\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn safe_div(a: i32, b: i32) -> !i32 {\n    if (b == 0) {\n        return error.divide_by_zero\n    }\n    return a / b\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let r = safe_div(10, 2) catch |e| {\n        io.println(\"division failed\")\n        return\n    }") != null);
}

test "fmt: isUiPath and formatUiSource delegate to zui" {
    try testing.expect(isUiPath("a.zui"));
    try testing.expect(!isUiPath("a.z"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "window W {\n    row {\n        spacer\n    }\n}\n";
    const direct = try zui.formatUi(a, "w.zui", src);
    const via = try formatUiSource(a, "w.zui", src);
    try testing.expectEqualStrings(direct, via);
}

test "fmt: invalid source reports FormatFailed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.FormatFailed, formatSource(a, "bad.z", "\"unterminated\n"));
}
