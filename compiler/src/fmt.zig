//! `z fmt` — the single authority for .z and .zui formatting (§3.1.5,
//! §11.1.6). Formatting must be stable/idempotent and comment preserving.
//! OWNER: tooling teammate.
//!
//! `.z` formatter design (token-driven, no parser dependency):
//!   * input is `lexer.tokenize`'s token stream (the frozen `token.zig`
//!     contract); the formatter never re-scans the raw source itself,
//!   * **statements end with `;`** (RFC-0001 / ADR-0004): the formatter
//!     preserves the `;`, prints it with no preceding space and puts the next
//!     statement on its own line. Block-like statements (`if`/`while`/`for`/
//!     `match`/bare block/`unsafe {}`/`try {}`/`defer {}`) and declarations
//!     end with `}`; one optional `;` after them is swallowed (empty
//!     statement) so there is exactly one way to write a block-like statement,
//!   * physical newlines are pure layout trivia (no automatic semicolon
//!     insertion); they only separate declarations/members/match arms and
//!     preserve up to one blank line between statements,
//!   * `fmt` is **not** a syntax fixer: a missing `;` is left as-is (the
//!     parser reports E0104) rather than being invented,
//!   * 4-space indentation per brace level,
//!   * canonical spacing around operators, `:`, `,`, `.`, `..`, `.?`, `?T`,
//!     `!T`, `?*T`, `&mut T`, `|v|` captures, generic `<>` vs comparison `<`,
//!   * `{ ... }` blocks are multi-line; empty blocks are `{}`; struct/enum
//!     initializers (`Point { x: 1.0, y: 2.0 }`) stay on one line when they
//!     fit in 100 columns, otherwise break at commas; typed array literals use
//!     `[3]i32{ 1, 2, 3 }` (short) or break one element per line (long),
//!   * declaration bodies (`struct`/`class`/`enum`/`interface`/`impl` and
//!     `error Name { ... }` error sets) put one member/variant per line without
//!     commas; body-less `fn` signatures keep their `;`; match arms keep commas
//!     and go one per line,
//!   * concrete error-set unions `Set!T` (RFC-0002) are printed tight, exactly
//!     like `!T`, including `Set!?T`, `Set![]u8`, `Set![N]T`, `Set![*]u8`;
//!   * comments (`//`, `///`, `/* */`) are preserved; leading comments stay on
//!     their own line, trailing line comments stay trailing,
//!   * at most one consecutive blank line is kept; blank lines directly after
//!     `{` or before `}` are dropped,
//!   * lines longer than 100 columns are wrapped at token boundaries inside
//!     `()` / `[]` / `<>` (one extra indent level),
//!   * `format(format(x)) == format(x)` by construction: every layout
//!     decision is a pure function of the token stream, so a second pass sees
//!     the same tokens and repeats the same decisions.
//!
//! Known gaps (reported to the Lead):
//!   * expression lines that cannot break at a comma are left long (> 100),
//!   * physical newlines inside `<...>` generic argument lists that are *not*
//!     recognised as generic are treated as statement boundaries,
//!   * `.ztheme` / `z.pkg` formatting is not implemented (M2),
//!   * a comment after a block-like statement `}` is moved to its own next
//!     line (trailing comments after `;` stay trailing).

const std = @import("std");
const Allocator = std.mem.Allocator;

const token = @import("token.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");
/// Only used by the property test at the bottom: fmt output must always be
/// accepted by the real parser.  (No runtime/formatting dependency.)
const parser = @import("parser.zig");
const zui = @import("zui.zig");
const fmt_cfg = @import("fmt_cfg.zig");

/// §11.1.2 / §3.1: forced wrap threshold (UTF-8 code points).
pub const max_line_width: usize = 100;

pub fn isUiPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zui");
}

pub fn isThemePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ztheme");
}

pub fn isManifestPath(path: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(path), "z.pkg");
}

pub fn isConfigPath(path: []const u8) bool {
    return isThemePath(path) or isManifestPath(path);
}

/// Format a `.z` source file (or, for `.ztheme`/`z.pkg`, the canonical config
/// formatter). Returns a newly allocated buffer.
pub fn formatSource(alloc: Allocator, path: []const u8, source: []const u8) ![]u8 {
    if (isThemePath(path)) return fmt_cfg.formatTheme(alloc, source);
    if (isManifestPath(path)) return fmt_cfg.formatManifest(alloc, source);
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

const max_inline_stack = 32;

/// What kind of `{ ... }` a brace frame is.
const BraceKind = enum {
    /// Statements live here: `;`-terminated statements, block-like statements.
    stmt_block,
    /// `struct`/`class`/`enum`/`interface`/`impl` member list: one member per
    /// line, no `;` except for body-less `fn` signatures.
    decl_body,
    /// `match { ... }` arm list: one arm per line, comma-separated.
    match_body,
    /// Multi-line struct initializer: comma separated fields (a *newline* in
    /// the source is also a field separator, so fmt materialises the comma).
    struct_init,
    /// Multi-line typed array literal: comma separated elements.
    array_literal,
};

const BraceFrame = struct {
    kind: BraceKind,
    /// True for the body of an `error Set { ... }` declaration: payload
    /// variants (`variant: Type`) are type annotations, not expressions.
    error_set: bool = false,
    /// Closing this frame ends a statement/declaration (block-like statements
    /// and declarations) instead of continuing an expression.
    is_stmt: bool,
    /// `pending` stack length to truncate back to when a statement ends.
    pending_floor: usize,
    /// Bracket depths at the opening `{`: a newline is only a field separator
    /// when no `()`/`[]`/`<>` was opened since (otherwise it is trivia).
    paren_at_open: u32 = 0,
    bracket_at_open: u32 = 0,
    angle_at_open: u32 = 0,
};

const CtorKind = enum {
    if_,
    while_,
    for_,
    match_,
    unsafe_,
    try_,
    else_,
    catch_,
    defer_,
    fn_,
    decl,
    /// `comptime { ... }` is an *expression* block (RFC-0004), never a
    /// statement block: it must not swallow a following `;` like `if {}`.
    comptime_,
};

const PendingCtor = struct {
    kind: CtorKind,
    is_stmt: bool,
};

const Formatter = struct {
    alloc: Allocator,
    toks: []const token.Token,

    out: std.ArrayList(u8),
    line: std.ArrayList(u8),
    line_width: usize = 0,
    line_first_tag: ?token.Tag = null,

    brace_stack: std.ArrayList(BraceFrame),
    /// Block-like constructs whose opening `{` has not been seen yet. Used to
    /// classify braces (statement block vs declaration body vs match body) and
    /// to know whether a closing `}` ends a statement.
    pending: std.ArrayList(PendingCtor),

    paren_depth: u32 = 0,
    bracket_depth: u32 = 0,
    angle_depth: u32 = 0,

    inline_depth: u32 = 0,
    inline_pad: [max_inline_stack]bool = [_]bool{false} ** max_inline_stack,
    /// `true` when the inline brace group is a struct initializer (newlines
    /// between fields must become `, `), `false` for array literals.
    inline_is_struct: [max_inline_stack]bool = [_]bool{false} ** max_inline_stack,
    inline_paren: [max_inline_stack]u32 = [_]u32{0} ** max_inline_stack,
    inline_bracket: [max_inline_stack]u32 = [_]u32{0} ** max_inline_stack,
    inline_angle: [max_inline_stack]u32 = [_]u32{0} ** max_inline_stack,
    pending_inline_pad: bool = false,

    pending_newlines: u32 = 0,
    at_start: bool = true,
    last_line_opens_block: bool = false,

    prev: ?token.Tag = null,
    prev_prev: ?token.Tag = null,
    /// Inside an error-set variant payload (`variant: Type ...`): `<` is a
    /// type argument opener and a newline right after `:` is trivia.
    in_member_type: bool = false,
    prev_unary: bool = false,
    /// The previous token was a *type prefix* sigil (`?T`, `!T`) rather than an
    /// expression unary operator: those hug whatever follows (`?*T`, `![]u8`).
    prev_unary_soft: bool = false,
    capture_open: bool = false,
    /// Set right before emitting an array-literal `{` so spacing skips it.
    brace_no_space: bool = false,

    /// True when the next significant token begins a statement (after `;`,
    /// after a block-like `}`, at block/member/arm start, at file start).
    at_stmt_start: bool = true,
    /// `else` / `catch` blocks of an if/try chain are statement-like when the
    /// chain itself began a statement.
    pending_else_stmt: bool = false,
    pending_catch_stmt: bool = false,
    /// A `;` was emitted and a trailing comment follows on the same line; the
    /// statement is finished after the comment line ends.
    pend_finish_after_comment: bool = false,

    fn init(alloc: Allocator, toks: []const token.Token) Formatter {
        return .{
            .alloc = alloc,
            .toks = toks,
            .out = std.ArrayList(u8).init(alloc),
            .line = std.ArrayList(u8).init(alloc),
            .brace_stack = std.ArrayList(BraceFrame).init(alloc),
            .pending = std.ArrayList(PendingCtor).init(alloc),
        };
    }

    // ---- main loop ---------------------------------------------------------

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
                    i = try self.handleSemicolon(i);
                },
                .comma => {
                    try self.handleComma(t, i);
                    i += 1;
                },
                .l_brace => {
                    i = try self.handleOpenBrace(i);
                },
                .r_brace => {
                    i = try self.handleCloseBrace(i);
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

    // ---- low-level line handling ------------------------------------------

    fn depth(self: *Formatter) u32 {
        return @intCast(self.brace_stack.items.len);
    }

    fn topKind(self: *Formatter) ?BraceKind {
        if (self.brace_stack.items.len == 0) return null;
        return self.brace_stack.items[self.brace_stack.items.len - 1].kind;
    }

    fn topFrame(self: *Formatter) ?BraceFrame {
        if (self.brace_stack.items.len == 0) return null;
        return self.brace_stack.items[self.brace_stack.items.len - 1];
    }

    /// Is the cursor directly inside `frame` (no `()`/`[]`/`<>` opened since)?
    fn directlyInside(self: *Formatter, frame: BraceFrame) bool {
        return self.paren_depth == frame.paren_at_open and
            self.bracket_depth == frame.bracket_at_open and
            self.angle_depth == frame.angle_at_open;
    }

    fn writeSpaces(self: *Formatter, n: u32) !void {
        var k: u32 = 0;
        while (k < n) : (k += 1) try self.out.append(' ');
    }

    fn continuationLevel(self: *Formatter) u32 {
        return self.depth() + @as(u32, if (self.paren_depth + self.bracket_depth + self.angle_depth > 0) 1 else 0);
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
        try self.writeSpaces(self.depth() * 4);
    }

    fn setPrev(self: *Formatter, tag: token.Tag, unary: bool) void {
        self.prev_prev = self.prev;
        self.prev = tag;
        self.prev_unary = unary;
        self.prev_unary_soft = false;
    }

    fn appendText(self: *Formatter, text: []const u8) !void {
        if (self.line.items.len == 0) try self.ensureLineStart();
        try self.line.appendSlice(text);
        self.line_width += widthOf(text);
    }

    fn appendPunct(self: *Formatter, c: u8) !void {
        if (self.line.items.len == 0) try self.ensureLineStart();
        try self.line.append(c);
        self.line_width += 1;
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

    /// Called for every significant token: clears `at_stmt_start` unless the
    /// token is a transparent prefix (`#`, `pub`) or part of `#[...]`.
    fn noteToken(self: *Formatter, tag: token.Tag) void {
        if (!self.at_stmt_start) return;
        if (tag == .hash or tag == .kw_pub) return;
        // M3-35: `shared` before `class`/`struct` is a transparent modifier like
        // `pub`; it must not clear at_stmt_start (otherwise the following
        // aggregate keyword never opens a decl body).
        if (tag == .kw_shared) return;
        if (self.line_first_tag) |first| {
            if (first == .hash) return;
        }
        self.at_stmt_start = false;
    }

    // ---- statement bookkeeping -------------------------------------------

    fn pendingFloor(self: *Formatter) usize {
        if (self.brace_stack.items.len == 0) return 0;
        return self.brace_stack.items[self.brace_stack.items.len - 1].pending_floor;
    }

    fn truncatePending(self: *Formatter) void {
        const floor = self.pendingFloor();
        if (self.pending.items.len > floor) self.pending.shrinkRetainingCapacity(floor);
    }

    fn finishStatement(self: *Formatter) void {
        self.truncatePending();
        self.at_stmt_start = true;
        self.pending_else_stmt = false;
        self.pending_catch_stmt = false;
        self.in_member_type = false;
    }

    fn resetForNextMatchArm(self: *Formatter) void {
        self.truncatePending();
        self.at_stmt_start = true;
        self.pending_else_stmt = false;
        self.pending_catch_stmt = false;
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

        // Array-literal inline groups are unpadded: `[3]i32{1, 2, 3}`-ish.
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
            .comma, .semicolon, .r_paren, .r_bracket, .dot_question, .dot_dot, .colon, .r_brace => return false,
            else => {},
        }

        // Prefix tokens never have a space after them.
        switch (prev) {
            .l_paren, .l_bracket, .dot, .dot_dot, .dot_question, .at, .hash => return false,
            else => {},
        }
        if (self.angle_depth > 0 and prev == .lt) return false;
        if (self.prev_unary) {
            if (self.prev_unary_soft) return false;
            if (!isBinaryLike(cur)) return false;
        }

        // Type suffixes: `[]T`, `[N]T`, `[*]T`, `[]const u8`.
        if (prev == .r_bracket) {
            switch (cur) {
                .ident, .kw_self_type, .kw_mut, .kw_const, .l_bracket => return false,
                else => {},
            }
        }

        if (cur == .l_paren) {
            return switch (prev) {
                .ident, .r_paren, .r_bracket, .kw_self, .dot_question, .gt, .gt_gt => false,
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
        // Concrete error-set union `Set!T` (RFC-0002): the `!` hugs the set name.
        if (cur == .bang and prev == .ident) return false;
        if (cur == .question or cur == .bang) {
            return switch (prev) {
                .amp, .star, .question, .bang => false,
                else => true,
            };
        }
        if (prev == .gt and cur == .l_paren) return false;
        return true;
    }

    /// Never wrap inside an adjacent type-prefix pair such as `*mut T`,
    /// `*const T`, `&mut T` or `*(...)`: the formatter only breaks at token
    /// boundaries, and breaking between `*`/`&` and `mut`/`const`/a pointee
    /// type produces code that reads (and in the case reported by stdlib,
    /// compiles) incorrectly.
    fn noBreakTypeAdjacency(self: *Formatter, tag: token.Tag) bool {
        const prev = self.prev orelse return false;
        if ((prev == .star or prev == .amp) and (tag == .kw_mut or tag == .kw_const)) return true;
        // Keep the pointee type attached: `*mut u8`, `*const T`, `&mut [u8]`.
        if (prev == .kw_mut or prev == .kw_const) {
            const pp = self.prev_prev orelse return false;
            if (pp == .star or pp == .amp) {
                return tag == .ident or tag == .kw_fn or tag == .l_bracket;
            }
            return false;
        }
        // Keep the return type attached to `->` (same class of bug as `*mut T`).
        if (prev == .arrow) {
            return switch (tag) {
                .ident, .kw_self_type, .kw_fn, .l_paren, .l_bracket, .star, .amp, .kw_mut, .kw_const, .question, .bang => true,
                else => false,
            };
        }
        if (prev != .star) return false;
        const pp = self.prev_prev orelse return false;
        const type_position = switch (pp) {
            .kw_as, .colon, .comma, .l_paren, .l_bracket, .arrow, .eq, .kw_orelse, .kw_catch => true,
            else => false,
        };
        if (!type_position) return false;
        return tag == .ident or tag == .kw_fn or tag == .l_bracket;
    }

    fn emitToken(self: *Formatter, t: token.Token, unary: bool) !void {
        const direct_struct_field = if (self.topFrame()) |f|
            f.kind == .struct_init and self.directlyInside(f)
        else
            false;
        if (self.line.items.len != 0 and
            self.inline_depth == 0 and
            !direct_struct_field and
            self.paren_depth + self.bracket_depth + self.angle_depth > 0 and
            !isCloser(t.tag) and !noWrapBefore(t.tag) and !self.noBreakTypeAdjacency(t.tag))
        {
            const need_sep = self.needsSpace(t.tag);
            const projected = self.continuationLevel() * 4 + self.line_width +
                @as(usize, if (need_sep) 1 else 0) + widthOf(t.text);
            if (projected > max_line_width) try self.endLine();
        }
        self.noteToken(t.tag);
        if (self.line.items.len == 0) {
            try self.ensureLineStart();
            self.line_first_tag = t.tag;
        } else {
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
        const stmt_start = self.at_stmt_start;
        switch (t.tag) {
            .colon => {
                try self.emitToken(t, false);
                if (self.topKind() == .decl_body) {
                    if (self.topFrame()) |frame| {
                        if (frame.error_set) self.in_member_type = true;
                    }
                }
            },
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
                const generic = self.angle_depth > 0 or angleRole(self.toks, i) == .generic or self.in_member_type;
                if (generic) self.angle_depth += 1;
                try self.emitToken(t, false);
            },
            .gt => {
                const generic = self.angle_depth > 0;
                try self.emitToken(t, false);
                if (generic and self.angle_depth > 0) self.angle_depth -= 1;
            },
            .gt_gt => {
                try self.emitToken(t, false);
                if (self.angle_depth > 0) self.angle_depth -|= 2;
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
                self.prev_unary_soft = true;
            },
            // ---- block-like constructs: remember how to classify their `{` --
            .kw_if => {
                const st = if (self.prev != null and self.prev.? == .kw_else) self.pending_else_stmt else stmt_start;
                try self.pending.append(.{ .kind = .if_, .is_stmt = st });
                try self.emitToken(t, false);
            },
            .kw_while => {
                try self.pending.append(.{ .kind = .while_, .is_stmt = stmt_start });
                try self.emitToken(t, false);
            },
            .kw_for => {
                try self.pending.append(.{ .kind = .for_, .is_stmt = stmt_start });
                try self.emitToken(t, false);
            },
            .kw_match => {
                try self.pending.append(.{ .kind = .match_, .is_stmt = stmt_start });
                try self.emitToken(t, false);
            },
            .kw_unsafe => {
                try self.pending.append(.{ .kind = .unsafe_, .is_stmt = stmt_start });
                try self.emitToken(t, false);
            },
            .kw_try => {
                try self.pending.append(.{ .kind = .try_, .is_stmt = stmt_start });
                try self.emitToken(t, false);
            },
            .kw_else => {
                // `else =>` in a match is an arm pattern, not an else block.
                const next_idx = self.nextSigIndex(i + 1, true);
                const is_arm = next_idx != null and self.toks[next_idx.?].tag == .fat_arrow;
                if (!is_arm) try self.pending.append(.{ .kind = .else_, .is_stmt = self.pending_else_stmt });
                try self.emitToken(t, false);
            },
            .kw_catch => {
                try self.pending.append(.{ .kind = .catch_, .is_stmt = self.pending_catch_stmt });
                try self.emitToken(t, false);
            },
            .kw_defer => {
                const next_idx = self.nextSigIndex(i + 1, true);
                if (next_idx != null and self.toks[next_idx.?].tag == .l_brace) {
                    try self.pending.append(.{ .kind = .defer_, .is_stmt = true });
                }
                try self.emitToken(t, false);
            },
            .kw_fn => {
                if (stmt_start) try self.pending.append(.{ .kind = .fn_, .is_stmt = true });
                try self.emitToken(t, false);
            },
            .kw_struct, .kw_class, .kw_enum, .kw_interface, .kw_impl => {
                if (stmt_start) try self.pending.append(.{ .kind = .decl, .is_stmt = true });
                try self.emitToken(t, false);
            },
            .kw_shared => {
                // M3-35: `shared class C` / `shared struct S` — the `shared`
                // modifier must not hide the following aggregate keyword from
                // decl detection; it is itself a decl start when followed by
                // `class`/`struct` (statement-start, next significant token).
                if (stmt_start) {
                    var is_agg = false;
                    if (self.nextSigIndex(i + 1, true)) |ni| {
                        const nt = self.toks[ni].tag;
                        if (nt == .kw_class or nt == .kw_struct) is_agg = true;
                    }
                    if (is_agg) try self.pending.append(.{ .kind = .decl, .is_stmt = true });
                }
                try self.emitToken(t, false);
            },
            .ident => {
                // `error Name { ... }` / `pub error Name { ... }` (RFC-0002):
                // `error` is not a keyword (token.zig is frozen), so recognise
                // the declaration by shape: ident("error") + ident + `{`.
                if (stmt_start and std.mem.eql(u8, t.text, "error")) {
                    if (self.nextSigIndex(i + 1, true)) |name_idx| {
                        if (self.toks[name_idx].tag == .ident) {
                            if (self.nextSigIndex(name_idx + 1, true)) |brace_idx| {
                                if (self.toks[brace_idx].tag == .l_brace) {
                                    try self.pending.append(.{ .kind = .decl, .is_stmt = true });
                                }
                            }
                        }
                    }
                }
                try self.emitToken(t, false);
            },
            else => try self.emitToken(t, false),
        }
    }

    fn nextSigIndex(self: *Formatter, from: usize, skip_comments: bool) ?usize {
        var j = from;
        while (j < self.toks.len) : (j += 1) {
            const t = self.toks[j].tag;
            if (t == .newline) continue;
            if (skip_comments and isComment(t)) continue;
            return j;
        }
        return null;
    }

    fn peekTagSkippingNewlines(self: *Formatter, from: usize) ?token.Tag {
        var j = from;
        while (j < self.toks.len and self.toks[j].tag == .newline) : (j += 1) {}
        if (j >= self.toks.len) return null;
        return self.toks[j].tag;
    }

    fn skipNewlines(self: *Formatter, from: usize) usize {
        var j = from;
        while (j < self.toks.len and self.toks[j].tag == .newline) : (j += 1) {}
        return j;
    }

    fn maybeSwallowSemicolon(self: *Formatter, from: usize) usize {
        var j = from;
        while (j < self.toks.len and self.toks[j].tag == .newline) : (j += 1) {}
        if (j < self.toks.len and self.toks[j].tag == .semicolon) return j + 1;
        return from;
    }

    fn exprContinues(self: *Formatter, from: usize) bool {
        const tag = self.peekTagSkippingNewlines(from) orelse return false;
        return isExprContinuation(tag);
    }

    // ---- newlines / comments ----------------------------------------------

    fn handleNewline(self: *Formatter, i: usize) !void {
        if (self.line.items.len == 0) {
            self.pending_newlines += 1;
            return;
        }
        if (self.topFrame()) |frame| {
            // Parser rule (parseStructInit): inside a struct initializer a
            // newline at field level separates fields, exactly like a comma.
            // fmt is comma-separated, so materialise the `,` instead of
            // dropping the separator (otherwise the next field would be glued
            // onto the previous one -> E0104).
            if (frame.kind == .struct_init and self.directlyInside(frame)) {
                if (self.prev != null and self.prev.? != .l_brace and self.prev.? != .comma) {
                    if (self.nextSigIndex(i + 1, true)) |ni| {
                        if (self.toks[ni].tag == .ident) {
                            if (self.nextSigIndex(ni + 1, true)) |ci| {
                                if (self.toks[ci].tag == .colon) try self.appendPunct(',');
                            }
                        }
                    }
                }
                try self.endLine();
                self.pending_newlines = 1;
                return;
            }
        }
        // Newlines are pure layout trivia inside `()`, `[]`, `<>`.
        if (self.paren_depth + self.bracket_depth + self.angle_depth > 0) return;
        const top = self.topKind();
        // `variant:\n    Type` in an error-set payload: the newline is trivia
        // between the colon and its payload type, not a member separator.
        if (top != null and top.? == .decl_body and self.in_member_type and
            self.prev != null and self.prev.? == .colon)
        {
            return;
        }
        // Declaration members and match arms are separated by newlines.
        if (top != null and (top.? == .decl_body or top.? == .match_body)) {
            try self.endLine();
            self.pending_newlines = 1;
            if (top.? == .decl_body) self.finishStatement() else self.resetForNextMatchArm();
            return;
        }
        // Otherwise the newline is trivia inside a statement: ignored.
    }

    fn handleLineComment(self: *Formatter, t: token.Token) !void {
        if (self.line.items.len != 0) {
            try self.line.append(' ');
            self.line_width += 1;
            try self.line.appendSlice(t.text);
        } else {
            try self.ensureLineStart();
            self.line_first_tag = t.tag;
            try self.line.appendSlice(t.text);
        }
        try self.endLine();
        if (self.pend_finish_after_comment) {
            self.pend_finish_after_comment = false;
            self.finishStatement();
        }
        const top = self.topKind();
        if (top != null) {
            if (top.? == .decl_body) {
                self.finishStatement();
            } else if (top.? == .match_body) {
                self.resetForNextMatchArm();
            }
        }
    }

    fn handleBlockComment(self: *Formatter, t: token.Token) !void {
        const multiline = std.mem.indexOfScalar(u8, t.text, '\n') != null;
        if (!multiline and self.line.items.len != 0) {
            try self.line.append(' ');
            self.line_width += 1;
            try self.line.appendSlice(t.text);
            if (self.pend_finish_after_comment) {
                self.pend_finish_after_comment = false;
                try self.endLine();
                self.finishStatement();
            }
            return;
        }
        if (self.line.items.len != 0) try self.endLine();
        try self.ensureLineStart();
        try self.out.appendSlice(t.text);
        try self.out.append('\n');
        self.at_start = false;
        self.pending_newlines = 0;
        self.last_line_opens_block = false;
        self.line_first_tag = null;
        if (self.pend_finish_after_comment) {
            self.pend_finish_after_comment = false;
            self.finishStatement();
        }
    }

    // ---- `;` and `,` -------------------------------------------------------

    fn hasTrailingComment(self: *Formatter, from: usize) bool {
        if (from >= self.toks.len) return false;
        const t = self.toks[from];
        return switch (t.tag) {
            .line_comment, .doc_comment => true,
            .block_comment => std.mem.indexOfScalar(u8, t.text, '\n') == null,
            else => false,
        };
    }

    fn handleSemicolon(self: *Formatter, i: usize) !usize {
        // Invalid `;` inside brackets: emit it verbatim (no layout change).
        if (self.paren_depth + self.bracket_depth + self.angle_depth > 0) {
            try self.emitToken(self.toks[i], false);
            return i + 1;
        }
        // Empty statement / stray `;`: swallow (block-like statements may be
        // followed by one optional `;`, which fmt removes).
        if (self.line.items.len == 0) return i + 1;

        const top = self.topKind();
        if (top != null and top.? == .decl_body) {
            // Body-less fn signatures keep `;`; stray `;` on a field/variant
            // line is dropped.
            const keep = blk: {
                const first = self.line_first_tag orelse break :blk false;
                break :blk first == .kw_fn or first == .kw_extern or first == .kw_pub;
            };
            if (keep) try self.appendPunct(';');
            if (keep and self.hasTrailingComment(i + 1)) {
                self.pend_finish_after_comment = true;
                return i + 1;
            }
            try self.endLine();
            self.finishStatement();
            return i + 1;
        }

        try self.appendPunct(';');
        if (self.hasTrailingComment(i + 1)) {
            self.pend_finish_after_comment = true;
            return i + 1;
        }
        try self.endLine();
        self.finishStatement();
        return i + 1;
    }

    fn handleComma(self: *Formatter, t: token.Token, i: usize) !void {
        // Inside a struct initializer / array literal a comma always ends the
        // current field/element line, even when the literal is nested in call
        // arguments. (`parseStructInit` also accepts newline separators, but
        // fmt emits the comma form.)
        if (self.topFrame()) |frame| {
            if ((frame.kind == .struct_init or frame.kind == .array_literal) and self.directlyInside(frame)) {
                const trailing = self.hasTrailingComment(i + 1);
                try self.appendPunct(',');
                if (!trailing) try self.endLine();
                return;
            }
        }
        const simple = self.paren_depth + self.bracket_depth + self.angle_depth == 0;
        if (simple) {
            const top = self.topKind();
            const trailing = self.hasTrailingComment(i + 1);
            if (top != null) {
                switch (top.?) {
                    .decl_body => {
                        // §RFC-0001: fields/variants are one per line, no comma;
                        // a trailing comment stays on the member line.
                        if (self.line.items.len != 0 and !trailing) {
                            try self.endLine();
                            self.finishStatement();
                        }
                        return;
                    },
                    .match_body => {
                        // Match arms are comma separated; one arm per line.
                        if (self.line.items.len != 0) {
                            try self.appendPunct(',');
                            if (!trailing) {
                                try self.endLine();
                                self.resetForNextMatchArm();
                            }
                        } else {
                            try self.appendPunct(',');
                        }
                        return;
                    },
                    .stmt_block, .struct_init, .array_literal => {},
                }
            }
        }
        try self.emitToken(t, false);
    }

    // ---- braces ------------------------------------------------------------

    fn isTypedArrayLiteralBrace(self: *Formatter, open_i: usize) bool {
        if (open_i == 0) return false;
        var j = open_i - 1;
        while (j > 0 and isComment(self.toks[j].tag)) : (j -= 1) {}
        switch (self.toks[j].tag) {
            .ident, .kw_self_type, .gt => {},
            else => return false,
        }
        if (j == 0) return false;
        j -= 1;
        while (j > 0 and isComment(self.toks[j].tag)) : (j -= 1) {}
        if (self.toks[j].tag != .r_bracket) return false;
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
        if (prev != .ident and prev != .gt and prev != .gt_gt and prev != .kw_self_type) return false;
        if (self.prev_prev) |pp| {
            switch (pp) {
                .kw_if, .kw_while, .kw_for, .kw_match, .kw_else => return false,
                .kw_struct, .kw_class, .kw_enum, .kw_interface, .kw_impl => return false,
                .kw_fn, .kw_unsafe, .kw_try, .kw_catch, .kw_defer, .kw_comptime => return false,
                .kw_in, .kw_module, .kw_import => return false,
                else => {},
            }
        }
        return self.startsFieldList(open_i);
    }

    fn scanInlineFit(self: *Formatter, open_i: usize, is_struct: bool) ?usize {
        var nest: i32 = 0;
        var paren: i32 = 0;
        var bracket: i32 = 0;
        var angle: i32 = 0;
        var width: usize = self.continuationLevel() * 4 + self.line_width;
        var j = open_i;
        while (j < self.toks.len) : (j += 1) {
            const t = self.toks[j];
            switch (t.tag) {
                .eof => return null,
                .line_comment, .doc_comment, .block_comment => return null,
                .newline => {
                    // A field separator becomes `, ` when expanded inline.
                    if (is_struct and nest == 1 and paren == 0 and bracket == 0 and angle == 0) width += 2;
                    continue;
                },
                .l_brace => {
                    nest += 1;
                    width += 2;
                },
                .r_brace => {
                    nest -= 1;
                    width += 2;
                    if (nest == 0) return if (width <= max_line_width) j else null;
                },
                .l_paren => {
                    paren += 1;
                    width += 1;
                },
                .r_paren => {
                    paren -= 1;
                    width += 1;
                },
                .l_bracket => {
                    bracket += 1;
                    width += 1;
                },
                .r_bracket => {
                    bracket -= 1;
                    width += 1;
                },
                .lt => {
                    angle += 1;
                    width += 1;
                },
                .gt => {
                    angle -= 1;
                    width += 1;
                },
                .gt_gt => {
                    angle -= 2;
                    width += 2;
                },
                .comma => width += 2,
                else => width += widthOf(t.text) + 1,
            }
            if (width > max_line_width + 30) return null;
        }
        return null;
    }

    fn takeConstructFrame(self: *Formatter) BraceFrame {
        var kind: BraceKind = .stmt_block;
        var is_stmt = self.at_stmt_start;
        if (self.pending.pop()) |p| {
            is_stmt = p.is_stmt;
            kind = switch (p.kind) {
                .match_ => .match_body,
                .decl => .decl_body,
                .comptime_ => .stmt_block, // expression-valued block: is_stmt stays false
                else => .stmt_block,
            };
        }
        return .{
            .kind = kind,
            .is_stmt = is_stmt,
            .pending_floor = self.pending.items.len,
            .paren_at_open = self.paren_depth,
            .bracket_at_open = self.bracket_depth,
            .angle_at_open = self.angle_depth,
        };
    }

    /// Previous non-trivia token index before `from` (newlines/comments skipped).
    fn prevSigIndexBack(toks: []const token.Token, from: usize) ?usize {
        var j = from;
        while (j > 0) {
            j -= 1;
            switch (toks[j].tag) {
                .newline, .line_comment, .doc_comment, .block_comment => continue,
                else => return j,
            }
        }
        return null;
    }

    /// True when the `{` at token `i` opens an `error Set { ... }` body.
    fn isErrorSetBrace(self: *Formatter, i: usize) bool {
        const set_idx = prevSigIndexBack(self.toks, i) orelse return false;
        if (self.toks[set_idx].tag != .ident or set_idx == 0) return false;
        const err_idx = prevSigIndexBack(self.toks, set_idx) orelse return false;
        return self.toks[err_idx].tag == .ident and std.mem.eql(u8, self.toks[err_idx].text, "error");
    }

    fn handleOpenBrace(self: *Formatter, i: usize) !usize {
        const top_ctor: ?CtorKind = if (self.pending.items.len > 0)
            self.pending.items[self.pending.items.len - 1].kind
        else
            null;
        const body_of_decl = top_ctor != null and (top_ctor.? == .decl or top_ctor.? == .fn_);
        const is_array = !body_of_decl and self.isTypedArrayLiteralBrace(i);
        const is_struct_init = !body_of_decl and !is_array and self.isStructInitBrace(i);

        // Empty braces: `{}`.
        if (i + 1 < self.toks.len and self.toks[i + 1].tag == .r_brace) {
            if (is_array) {
                try self.appendText("{}");
                self.setPrev(.r_brace, false);
                return i + 2;
            }
            if (is_struct_init) {
                self.brace_no_space = false;
                try self.emitToken(self.toks[i], false);
                try self.line.append('}');
                self.line_width += 1;
                self.setPrev(.r_brace, false);
                return i + 2;
            }
            // Empty construct / bare block.
            const frame = self.takeConstructFrame();
            self.brace_no_space = false;
            try self.emitToken(self.toks[i], false);
            try self.line.append('}');
            self.line_width += 1;
            self.setPrev(.r_brace, false);
            return self.postCloseBlock(frame, i + 2);
        }

        if (is_array) {
            if (self.scanInlineFit(i, false) != null) {
                try self.appendText("{");
                self.line_first_tag = self.line_first_tag orelse .l_brace;
                self.inline_depth = 1;
                self.inline_pad[0] = true;
                self.inline_is_struct[0] = false;
                self.inline_paren[0] = self.paren_depth;
                self.inline_bracket[0] = self.bracket_depth;
                self.inline_angle[0] = self.angle_depth;
                self.pending_inline_pad = true;
                self.setPrev(.l_brace, false);
                return i + 1;
            }
            self.brace_no_space = true;
            try self.emitToken(self.toks[i], false);
            try self.endLine();
            try self.brace_stack.append(.{
                .kind = .array_literal,
                .is_stmt = false,
                .pending_floor = self.pending.items.len,
                .paren_at_open = self.paren_depth,
                .bracket_at_open = self.bracket_depth,
                .angle_at_open = self.angle_depth,
            });
            return i + 1;
        }

        if (is_struct_init) {
            if (self.scanInlineFit(i, true) != null) {
                self.brace_no_space = false;
                try self.emitToken(self.toks[i], false);
                self.inline_depth = 1;
                self.inline_pad[0] = true;
                self.inline_is_struct[0] = true;
                self.inline_paren[0] = self.paren_depth;
                self.inline_bracket[0] = self.bracket_depth;
                self.inline_angle[0] = self.angle_depth;
                self.pending_inline_pad = true;
                return i + 1;
            }
            self.brace_no_space = false;
            try self.emitToken(self.toks[i], false);
            try self.endLine();
            try self.brace_stack.append(.{
                .kind = .struct_init,
                .is_stmt = false,
                .pending_floor = self.pending.items.len,
                .paren_at_open = self.paren_depth,
                .bracket_at_open = self.bracket_depth,
                .angle_at_open = self.angle_depth,
            });
            return i + 1;
        }

        // Ordinary block / declaration body / match body.
        var frame = self.takeConstructFrame();
        if (frame.kind == .decl_body and self.isErrorSetBrace(i)) frame.error_set = true;
        self.brace_no_space = false;
        try self.emitToken(self.toks[i], false);
        try self.endLine();
        try self.brace_stack.append(frame);
        self.at_stmt_start = true;
        return i + 1;
    }

    fn handleCloseBrace(self: *Formatter, i: usize) !usize {
        if (self.line.items.len != 0) try self.endLine();
        if (self.brace_stack.items.len == 0) {
            // Unbalanced `}`: emit it defensively.
            try self.forceLineStart();
            try self.appendPunct('}');
            self.line_first_tag = .r_brace;
            self.setPrev(.r_brace, false);
            try self.endLine();
            return i + 1;
        }
        const frame = self.brace_stack.pop().?;
        try self.forceLineStart();
        try self.line.append('}');
        self.line_width = 1;
        self.line_first_tag = .r_brace;
        self.setPrev(.r_brace, false);
        return self.postCloseBlock(frame, i + 1);
    }

    fn postCloseBlock(self: *Formatter, frame: BraceFrame, next_i: usize) !usize {
        const parent_match = if (self.brace_stack.items.len > 0)
            self.brace_stack.items[self.brace_stack.items.len - 1].kind == .match_body
        else
            false;

        switch (frame.kind) {
            .decl_body => {
                try self.endLine();
                self.finishStatement();
                return self.maybeSwallowSemicolon(next_i);
            },
            .match_body => {
                if (frame.is_stmt) {
                    try self.endLine();
                    self.finishStatement();
                    return self.maybeSwallowSemicolon(next_i);
                }
                if (parent_match) {
                    if (self.peekTagSkippingNewlines(next_i) == .comma) return next_i;
                    try self.endLine();
                    self.resetForNextMatchArm();
                    return next_i;
                }
                if (self.exprContinues(next_i)) return next_i;
                try self.endLine();
                return next_i;
            },
            .struct_init, .array_literal => {
                if (parent_match) {
                    if (self.peekTagSkippingNewlines(next_i) == .comma) return next_i;
                    try self.endLine();
                    self.resetForNextMatchArm();
                    return next_i;
                }
                if (self.exprContinues(next_i)) return next_i;
                try self.endLine();
                return next_i;
            },
            .stmt_block => {
                if (frame.is_stmt) {
                    const next = self.peekTagSkippingNewlines(next_i);
                    if (next == .kw_else) {
                        self.pending_else_stmt = true;
                        self.pending_newlines = 0;
                        return self.skipNewlines(next_i);
                    }
                    if (next == .kw_catch) {
                        self.pending_catch_stmt = true;
                        self.pending_newlines = 0;
                        return self.skipNewlines(next_i);
                    }
                    try self.endLine();
                    self.finishStatement();
                    return self.maybeSwallowSemicolon(next_i);
                }
                if (parent_match) {
                    if (self.peekTagSkippingNewlines(next_i) == .comma) return next_i;
                    try self.endLine();
                    self.resetForNextMatchArm();
                    return next_i;
                }
                if (self.exprContinues(next_i)) return next_i;
                try self.endLine();
                return next_i;
            },
        }
    }

    // ---- inline `{ x: 1 }` / `{ 1, 2, 3 }` layout -------------------------

    fn stepInline(self: *Formatter, t: token.Token, i: *usize) !void {
        switch (t.tag) {
            .newline => {
                // A newline at field level of an inline struct initializer is
                // a field separator in the source grammar; materialise `, `.
                if (self.inline_depth > 0) {
                    const d = self.inline_depth - 1;
                    if (self.inline_is_struct[d] and
                        self.paren_depth == self.inline_paren[d] and
                        self.bracket_depth == self.inline_bracket[d] and
                        self.angle_depth == self.inline_angle[d])
                    {
                        if (self.prev != null and self.prev.? != .l_brace and self.prev.? != .comma) {
                            if (self.nextSigIndex(i.* + 1, true)) |ni| {
                                if (self.toks[ni].tag == .ident) {
                                    if (self.nextSigIndex(ni + 1, true)) |ci| {
                                        if (self.toks[ci].tag == .colon) {
                                            try self.appendPunct(',');
                                            self.setPrev(.comma, false);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                i.* += 1;
            },
            .line_comment, .doc_comment, .block_comment => {
                try self.handleLineComment(t);
                i.* += 1;
            },
            .l_brace => {
                const nested_is_array = self.isTypedArrayLiteralBrace(i.*);
                self.brace_no_space = nested_is_array;
                try self.emitToken(t, false);
                self.brace_no_space = false;
                if (self.inline_depth >= max_inline_stack - 1) {
                    self.inline_depth += 1;
                    i.* += 1;
                    return;
                }
                self.inline_depth += 1;
                self.inline_pad[self.inline_depth - 1] = true;
                self.inline_is_struct[self.inline_depth - 1] = !nested_is_array;
                self.inline_paren[self.inline_depth - 1] = self.paren_depth;
                self.inline_bracket[self.inline_depth - 1] = self.bracket_depth;
                self.inline_angle[self.inline_depth - 1] = self.angle_depth;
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

const AngleRole = enum { comparison, generic };

/// RFC-0007 turbofish / explicit struct-init classification, identical to
/// `parser.zig`'s `turbofishKind`:
///   1. `<` is byte-adjacent to the previous token,
///   2. a `<`/`>` balanced scan (splitting `>>`) reaches depth 0,
///   3. the closing `>` is followed (after layout newlines) by `(` or `{`.
const TurbofishKind = enum { none, call, init };

fn turbofishKind(toks: []const token.Token, i: usize) TurbofishKind {
    if (i == 0) return .none;
    const prev = toks[i - 1];
    if (@as(usize, prev.offset) + prev.text.len != @as(usize, toks[i].offset)) return .none;
    var depth: i32 = 1;
    var j: usize = i + 1;
    const limit = @min(toks.len, i + 512);
    while (j < limit) : (j += 1) {
        switch (toks[j].tag) {
            .newline => continue,
            .lt => depth += 1,
            .gt => depth -= 1,
            .gt_gt => depth -= 2,
            .lt_lt, .lt_lt_eq, .gt_eq, .gt_gt_eq, .l_brace, .r_brace, .semicolon, .eof => return .none,
            else => {},
        }
        if (depth <= 0) {
            if (depth != 0) return .none;
            var k = j + 1;
            while (k < toks.len and toks[k].tag == .newline) k += 1;
            if (k >= toks.len) return .none;
            return switch (toks[k].tag) {
                .l_paren => .call,
                .l_brace => .init,
                else => .none,
            };
        }
    }
    return .none;
}

/// Type-context generic argument list (annotations, return types, nested type
/// arguments, `@sizeOf(Type)`).  `(`/`{` after the closing `>` are deliberately
/// *not* accepted here: those require the RFC-0007 adjacency rule above, so a
/// spaced `a < b > (c)` is never mistaken for a type-argument list.
fn isTypeArgsOpen(toks: []const token.Token, i: usize) bool {
    if (i == 0) return false;
    switch (toks[i - 1].tag) {
        .ident, .kw_self_type, .gt, .gt_gt, .r_bracket => {},
        else => return false,
    }
    var depth: i32 = 0;
    var j: usize = i;
    const limit = @min(toks.len, i + 512);
    while (j < limit) : (j += 1) {
        switch (toks[j].tag) {
            .newline => continue,
            .lt => depth += 1,
            .gt => {
                depth -= 1;
                if (depth == 0) return typeArgsCloseFollows(toks, j + 1);
            },
            .gt_gt => {
                depth -= 2;
                if (depth == 0) return typeArgsCloseFollows(toks, j + 1);
                if (depth < 0) return false;
            },
            .ident, .kw_self_type, .kw_self, .kw_mut, .kw_const, .kw_dyn, .kw_fn => {},
            .comma, .dot, .colon, .arrow, .question, .bang, .amp, .star, .int_lit => {},
            .l_bracket, .r_bracket, .l_paren, .r_paren => {},
            else => return false,
        }
    }
    return false;
}

fn typeArgsCloseFollows(toks: []const token.Token, from: usize) bool {
    var j = from;
    while (j < toks.len and (toks[j].tag == .newline or isComment(toks[j].tag))) : (j += 1) {}
    if (j >= toks.len) return true;
    return switch (toks[j].tag) {
        .arrow, .eq, .colon, .comma, .r_paren, .r_bracket, .r_brace => true,
        .question, .bang, .dot, .lt, .gt, .gt_gt => true,
        .semicolon, .eof, .kw_as => true,
        else => false,
    };
}

fn angleRole(toks: []const token.Token, i: usize) AngleRole {
    if (turbofishKind(toks, i) != .none) return .generic;
    if (isTypeArgsOpen(toks, i)) return .generic;
    return .comparison;
}

/// Line breaks before these tokens would change how the code parses
/// (`callee<T>(`, `Type<T> {`, and `<` type arguments must stay adjacent).
fn noWrapBefore(t: token.Tag) bool {
    return switch (t) {
        .lt, .l_paren, .l_brace => true,
        // A function-type return arrow must stay with the parameter list; the
        // parser (like readers) expects `fn (...) -> T` to be one unit.
        .arrow => true,
        else => false,
    };
}

/// Operators that need a space before them even right after a prefix operator
/// (`p.* = 1`, not `p.*= 1`).
fn isBinaryLike(t: token.Tag) bool {
    return switch (t) {
        .plus, .minus, .star, .slash, .percent => true,
        .amp, .pipe, .caret, .tilde => true,
        .eq, .eq_eq, .bang_eq, .lt, .lt_eq, .gt, .gt_eq => true,
        .lt_lt, .gt_gt => true,
        .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq => true,
        .amp_eq, .pipe_eq, .caret_eq => true,
        .arrow, .fat_arrow => true,
        .kw_and, .kw_or, .kw_in, .kw_orelse, .kw_catch, .kw_as => true,
        else => false,
    };
}

fn isExprContinuation(t: token.Tag) bool {
    return switch (t) {
        .semicolon, .comma, .r_paren, .r_bracket, .dot, .dot_question, .l_paren, .l_bracket => true,
        .kw_as, .kw_orelse, .kw_catch, .kw_else => true,
        .plus, .minus, .star, .slash, .percent => true,
        .amp, .pipe, .caret => true,
        .eq, .eq_eq, .bang_eq, .lt, .lt_eq, .gt, .gt_eq => true,
        .lt_lt, .gt_gt => true,
        .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq => true,
        .amp_eq, .pipe_eq, .caret_eq => true,
        .fat_arrow, .arrow => true,
        .kw_and, .kw_or, .kw_in => true,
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
        \\fn add(a: i32,b: i32)->i32{return a+b;}
        \\
    , "fn add(a: i32, b: i32) -> i32 {\n    return a + b;\n}\n");
}

test "fmt: module + imports + blank line separation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "module main;\n\n\n\n" ++
        \\import std.io;
        \\import std.text   as   txt;
        \\
        \\fn main() -> !void {
        \\    io.println("hello");
        \\}
        \\
    );
    try testing.expect(std.mem.startsWith(u8, out, "module main;\n\nimport std.io;\nimport std.text as txt;\n\nfn main() -> !void {\n"));
    try testing.expect(std.mem.indexOf(u8, out, "\n\n\n") == null);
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
        "struct Point {\n    x: f64\n    y: f64\n}\nenum Op {\n    add\n    sub\n    number(i32)\n}\nstruct Empty {}\n",
        out,
    );
}

test "fmt: struct initializer stays inline when short, breaks when long" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short = try expectStable(a, "fn f() -> void { let p = Point { x: 1.0, y: 2.0 }; }\n");
    try testing.expect(std.mem.indexOf(u8, short, "let p = Point { x: 1.0, y: 2.0 };\n") != null);
    const long_src =
        "fn f() -> void { let p = Point { x: 1000000.0, y: 2000000.0, z: 3000000.0, w: 4000000.0, v: 5000000.0, u: 6000000.0 }; }\n";
    const long = try expectStable(a, long_src);
    try testing.expect(std.mem.indexOf(u8, long, "let p = Point {\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "        x: 1000000.0,\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "    };\n") != null);
}

test "fmt: typed array literals short and long" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short = try expectStable(a, "fn f() -> void { let a = [3]i32{1,2,3}; }\n");
    try testing.expect(std.mem.indexOf(u8, short, "let a = [3]i32{ 1, 2, 3 };\n") != null);
    const short2 = try expectStable(a, "fn f() -> void { let a = [_]i32{ 1, 2, 3 }; }\n");
    try testing.expect(std.mem.indexOf(u8, short2, "let a = [_]i32{ 1, 2, 3 };\n") != null);
    const long_src = "fn f() -> void { let a = [6]i32{111111111111, 222222222222, 333333333333, 444444444444, 555555555555, 666666666666}; }\n";
    const long = try expectStable(a, long_src);
    try testing.expect(std.mem.indexOf(u8, long, "let a = [6]i32{\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "        111111111111,\n") != null);
}

test "fmt: array literal of struct initializers nests inline correctly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(
        a,
        "fn f() -> void { let ps = [2]Point{Point{x:1.0,y:2.0},Point{x:3.0,y:4.0}}; }\n",
    );
    try testing.expect(std.mem.indexOf(u8, out, "let ps = [2]Point{ Point { x: 1.0, y: 2.0 }, Point { x: 3.0, y: 4.0 } };\n") != null);
}

test "fmt: generic angles vs comparison operators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn find_max<T: Ordered>(items: []T) -> ?T {
        \\    if (a<b) { return null; }
        \\    if (a <= b) { return null; }
        \\    let m = Map<str, i32> {};
        \\    return null;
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
        \\    let y = -x + 2 * 3;
        \\    let z = a & b | c ^ ~d;
        \\    let p: &mut Point = &mut x;
        \\    let q: ?*T = null;
        \\    let n = not true and false;
        \\    let deref = p.* = 3;
        \\    return error.nope;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let y = -x + 2 * 3;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let z = a & b | c ^ ~d;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let p: &mut Point = &mut x;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let q: ?*T = null;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let n = not true and false;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let deref = p.* = 3;") != null);
}

test "fmt: if/else/while/for/match/capture" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f(items: []i32) -> void {
        \\    for item in items { if (item == 0) { break; } else { continue; } }
        \\    while (x < 10) { x += 1; }
        \\    if (maybe) |v| { use(v); } else { other(); }
        \\    match value {
        \\        .add => { return 1; }
        \\        .number(n) => { return n; }
        \\        else => { return 0; }
        \\    }
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "for item in items {\n        if (item == 0) {\n            break;\n        } else {\n            continue;\n        }\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "while (x < 10) {\n        x += 1;\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (maybe) |v| {\n        use(v);\n    } else {\n        other();\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "match value {\n        .add => {\n            return 1;\n        }") != null);
}

test "fmt: try / catch / orelse / defer / unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f() -> !void {
        \\    let r = safe_div(10, 2) catch |e| { return e; };
        \\    let v = r orelse 0;
        \\    try { risky(); }
        \\    let x = maybe.?;
        \\    defer buf.drop();
        \\    unsafe { let p = *raw; }
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let r = safe_div(10, 2) catch |e| {\n        return e;\n    };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let v = r orelse 0;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "try {\n        risky();\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let x = maybe.?;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "defer buf.drop();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "unsafe {\n        let p = *raw;\n    }") != null);
}

test "fmt: pointer/slice types before a block brace are not array literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn alloc(n: usize) -> ![*]u8 {
        \\    return @alloc(n);
        \\}
        \\fn bytes(s: []u8) -> []const u8 {
        \\    return s[0..1];
        \\}
        \\fn grid(g: [4][4]u8) -> void {
        \\    return;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "fn alloc(n: usize) -> ![*]u8 {\n    return @alloc(n);\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn bytes(s: []u8) -> []const u8 {\n    return s[0..1];\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn grid(g: [4][4]u8) -> void {\n    return;\n}") != null);
}

test "fmt: slices and ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "fn f(a: []i32) -> []i32 { return a[1..3]; }\n");
    try testing.expect(std.mem.indexOf(u8, out, "return a[1..3];") != null);
}

test "fmt: comments are preserved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\// header
        \\/// doc for f
        \\fn f() -> void {
        \\    let x = 1; // trailing note
        \\    /* block */
        \\    let y = 2;
        \\}
        \\
    );
    try testing.expect(std.mem.startsWith(u8, out, "// header\n/// doc for f\nfn f() -> void {\n"));
    try testing.expect(std.mem.indexOf(u8, out, "let x = 1; // trailing note\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    /* block */\n    let y = 2;\n") != null);
}

test "fmt: blank lines collapse to one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn a() -> void {
        \\    let x = 1;
        \\
        \\
        \\
        \\    let y = 2;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let x = 1;\n\n    let y = 2;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\n\n\n") == null);
}

test "fmt: long argument lists wrap at commas under 100 columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "fn f() -> void { call_with_many_arguments(first_argument_value, second_argument_value, third_argument_value, fourth_argument_value, fifth_argument_value); }\n";
    const out = try expectStable(a, src);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(widthOf(line) <= max_line_width);
    }
    try testing.expect(std.mem.indexOf(u8, out, "call_with_many_arguments(first_argument_value,") != null);
    try testing.expect(std.mem.endsWith(u8, out, "fifth_argument_value);\n}\n"));
}

test "fmt: attributes on their own line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "#[test] fn t() -> void { assert(true); }\n");
    try testing.expect(std.mem.indexOf(u8, out, "#[test]\nfn t() -> void {\n    assert(true);\n}\n") != null);
}

test "fmt: builtins, enum literals, struct init fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f() -> void {
        \\    let n = @sizeOf(Point) + @len(items);
        \\    let o = .number(3);
        \\    let p = Point{x:1.0,y:2.0};
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "@sizeOf(Point)") != null);
    try testing.expect(std.mem.indexOf(u8, out, ".number(3);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let p = Point { x: 1.0, y: 2.0 };") != null);
}

test "fmt: declaration headers keep semicolons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\module main;
        \\import std.io;
        \\const MAX: usize = 1024;
        \\extern fn strlen(s: str) -> usize;
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "module main;\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "import std.io;\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const MAX: usize = 1024;\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "extern fn strlen(s: str) -> usize;\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    fn area(self: &Self) -> f64;\n") != null);
}

test "fmt: block-like statements drop an optional trailing semicolon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn g() -> void {
        \\    if (a) { b(); };
        \\    while (c) { d(); };
        \\    for i in xs { e(); };
        \\    { f(); };
        \\    match x { .a => { g(); } };
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "    }\n    while (c) {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    }\n    for i in xs {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    }\n    {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "}^") == null);
    try testing.expect(std.mem.indexOf(u8, out, "};\n") == null);
}

test "fmt: missing semicolon is not auto-inserted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // fmt is not a syntax fixer: the missing `;` is preserved as-is and the
    // output stays idempotent (RFC-0001: parser reports E0104, not fmt).
    const out = try expectStable(a,
        \\fn h() -> void {
        \\    let x = 1
        \\}
        \\
    );
    try testing.expectEqualStrings("fn h() -> void {\n    let x = 1\n}\n", out);
}

test "fmt: one-line multiple statements are split" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "fn f() -> void { a(); b(); c(); }\n");
    try testing.expectEqualStrings("fn f() -> void {\n    a();\n    b();\n    c();\n}\n", out);
}

test "fmt: tail expressions keep no semicolon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn one() -> i32 { 1 }
        \\fn sign(x: i32) -> i32 {
        \\    if (x > 0) {
        \\        1
        \\    } else if (x < 0) {
        \\        -1
        \\    } else {
        \\        0
        \\    }
        \\}
        \\fn tail_match(op: Op) -> i32 {
        \\    match op {
        \\        .a => 1,
        \\        .b => 2,
        \\    }
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "fn one() -> i32 {\n    1\n}\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (x > 0) {\n        1\n    } else if (x < 0) {\n        -1\n    } else {\n        0\n    }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "match op {\n        .a => 1,\n        .b => 2,\n    }\n}") != null);
}

test "fmt: statements separated by `;` keep canonical spacing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "fn f() -> void { let   x=1;  x+=2;  return; }\n");
    try testing.expectEqualStrings("fn f() -> void {\n    let x = 1;\n    x += 2;\n    return;\n}\n", out);
}

test "fmt: trailing comment after a statement stays trailing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a, "fn f() -> void { let x = 1; // note\n}\n");
    try testing.expectEqualStrings("fn f() -> void {\n    let x = 1; // note\n}\n", out);
}

test "fmt: larger program is idempotent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\module main;
        \\
        \\import std.io;
        \\import std.text;
        \\
        \\struct Counter {
        \\    value: i32
        \\    fn add(self: &mut Counter,n: i32)->void { self.value=self.value+n; }
        \\}
        \\
        \\fn safe_div(a: i32,b: i32)->!i32 {
        \\    if (b==0){return error.divide_by_zero;}
        \\    return a/b;
        \\}
        \\
        \\fn main() -> !void {
        \\    var c = Counter{value:0};
        \\    c.add(1);c.add(2);
        \\    io.print_int(c.value as i64);
        \\    let r = safe_div(10, 2) catch |e| { io.println("division failed"); return; };
        \\    io.print_int(r as i64);
        \\    let maybe = text.find("hello world","wor");
        \\    if (maybe) |idx| { io.print("found at "); io.print_int(idx as i64); } else { io.println("not found"); }
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expect(std.mem.indexOf(u8, out, "struct Counter {\n    value: i32\n    fn add(self: &mut Counter, n: i32) -> void {\n        self.value = self.value + n;\n    }\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn safe_div(a: i32, b: i32) -> !i32 {\n    if (b == 0) {\n        return error.divide_by_zero;\n    }\n    return a / b;\n}") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let r = safe_div(10, 2) catch |e| {\n        io.println(\"division failed\");\n        return;\n    };") != null);
}

test "fmt: format is idempotent on statement/expression blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\fn k() -> void {
        \\    let v = if (c) { 1; } else { 2; };
        \\    let w = match op {
        \\        .a => 1,
        \\        .b => 2,
        \\    };
        \\    let z = { let t = 3; t };
        \\    let u = try { load(); } catch |e| { fallback(e); };
        \\    let q = unsafe { raw };
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expect(std.mem.indexOf(u8, out, "let v = if (c) {\n        1;\n    } else {\n        2;\n    };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let w = match op {\n        .a => 1,\n        .b => 2,\n    };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let z = {\n        let t = 3;\n        t\n    };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "} catch |e| {\n        fallback(e);\n    };") != null);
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

test "fmt: error set declarations (RFC-0002)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\error FileError { not_found, permission_denied }
        \\pub error ParseError { bad_syntax,
        \\    eof }
        \\error Empty {}
        \\
    );
    try testing.expectEqualStrings(
        "error FileError {\n    not_found\n    permission_denied\n}\npub error ParseError {\n    bad_syntax\n    eof\n}\nerror Empty {}\n",
        out,
    );
}

test "fmt: concrete error set types keep Set!T tight" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\error FileError { not_found, permission_denied }
        \\fn read(path: str) -> FileError![]u8 {
        \\    return error.not_found;
        \\}
        \\fn opt() -> FileError!?usize { return null; }
        \\fn ptr() -> FileError!&i32 { return 0; }
        \\fn grid() -> FileError![3]i32 { return 0; }
        \\fn many() -> FileError![*]u8 { return 0; }
        \\fn raw() -> FileError!*mut u8 { return 0; }
        \\fn map(x: FileError!Map<str, i32>) -> FileError!void { return; }
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "fn read(path: str) -> FileError![]u8 {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn opt() -> FileError!?usize {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn ptr() -> FileError!&i32 {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn grid() -> FileError![3]i32 {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn many() -> FileError![*]u8 {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn raw() -> FileError!*mut u8 {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "x: FileError!Map<str, i32>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "return error.not_found;") != null);
}

test "fmt: declaration bodies are not mistaken for literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Empty bodies and `[N]T` / `Set!T` return types must not be parsed as
    // struct/array literals by the formatter's layout heuristics.
    const out = try expectStable(a,
        \\error NoError {}
        \\struct Unit {}
        \\enum None {}
        \\fn empty() -> FileError!void {}
        \\fn grid() -> FileError![3]i32 { return 0; }
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "error NoError {}\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "struct Unit {}\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "enum None {}\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn empty() -> FileError!void {}\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "fn grid() -> FileError![3]i32 {\n    return 0;\n}\n") != null);
}

test "fmt: error sets mix with M1.1 semicolon rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\module main;
        \\error FileError { not_found }
        \\fn read(path: str) -> FileError!i32 {
        \\    if (path.len == 0) { return error.not_found; }
        \\    let v = 1; return v;
        \\}
        \\fn caller() -> FileError!i32 {
        \\    let v = read("a") catch |err| {
        \\        return match err {
        \\            .not_found => error.not_found,
        \\        };
        \\    };
        \\    return v;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "module main;\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "return error.not_found;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let v = 1;\n    return v;") != null);
    try testing.expect(std.mem.indexOf(u8, out, ".not_found => error.not_found,\n        };") != null);
}

// ---------------------------------------------------------------------------
// Property tests: `fmt` output must always be accepted by the real parser.
//
// Regression for task-29: `parseStructInit` also accepts a *newline* between
// struct-initializer fields, but layout rules inside `{}` treat newlines as
// trivia.  Before the fix, expanding such an initializer dropped the field
// separator (and long in-parentheses initializers could be broken mid-field),
// so `formatSource` produced code the parser rejected (E0104 / E0105).
// ---------------------------------------------------------------------------

fn parseErrorCount(alloc: Allocator, src: []const u8) !usize {
    var bag = diag.DiagBag.init(alloc);
    if (parser.parseFile(alloc, src, &bag)) |_| {} else |_| {}
    return bag.error_count;
}

const ShapeCtx = enum {
    let_plain,
    let_typed,
    ret,
    call_arg,
    if_branch,
    match_arm,
    nested_block,
    tail_expr,
    trailing_comment,
    nested_init,
};

const FieldSep = enum { commas, newlines, mixed, trailing_comma };

fn buildStructInit(alloc: Allocator, fields: usize, target: usize, sep: FieldSep, nested: bool) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    try buf.appendSlice("Rec { ");
    var idx: usize = 0;
    while (idx < fields) : (idx += 1) {
        if (idx != 0) {
            switch (sep) {
                .commas, .trailing_comma => try buf.appendSlice(", "),
                .newlines => try buf.append('\n'),
                .mixed => {
                    if (idx % 2 == 0) try buf.appendSlice(", ") else try buf.append('\n');
                },
            }
        }
        if (idx == fields - 1 and nested) {
            try buf.appendSlice("inner: Inner { a: 1.0, b: 2.0 } ");
        } else {
            try buf.appendSlice("f0: 1");
            const cur = buf.items.len;
            var pad: usize = if (target > cur + 8) target - (cur + 8) else 0;
            if (pad > 40) pad = 40;
            var k: usize = 0;
            while (k < pad) : (k += 1) try buf.append('0');
            try buf.appendSlice(".0 ");
        }
    }
    if (sep == .trailing_comma) try buf.appendSlice(",");
    try buf.appendSlice("}");
    return buf.toOwnedSlice();
}

fn wrapShapeContext(alloc: Allocator, ctx: ShapeCtx, init: []const u8) ![]const u8 {
    const header =
        \\struct Inner { a: f64, b: f64 }
        \\struct Rec { f0: f64, inner: Inner }
        \\fn id(r: Rec) -> Rec { return r; }
        \\
    ;
    var buf = std.ArrayList(u8).init(alloc);
    try buf.appendSlice(header);
    switch (ctx) {
        .let_plain => {
            try buf.appendSlice("fn make() -> void {\n    let p = ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n    let q = 1;\n}\n");
        },
        .let_typed => {
            try buf.appendSlice("fn make() -> void {\n    let p: Rec = ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n    let q = 1;\n}\n");
        },
        .ret => {
            try buf.appendSlice("fn make() -> Rec {\n    return ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n}\n");
        },
        .call_arg => {
            try buf.appendSlice("fn make() -> Rec {\n    return id(");
            try buf.appendSlice(init);
            try buf.appendSlice(");\n}\n");
        },
        .if_branch => {
            try buf.appendSlice("fn make(c: bool) -> void {\n    if (c) {\n        let p = ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n    } else {\n        let q = 2;\n    }\n}\n");
        },
        .match_arm => {
            try buf.appendSlice("enum Op { add, sub }\nfn make(op: Op) -> Rec {\n    return match op {\n        .add => ");
            try buf.appendSlice(init);
            try buf.appendSlice(",\n        .sub => Rec { f0: 0.0, inner: Inner { a: 0.0, b: 0.0 } },\n    };\n}\n");
        },
        .nested_block => {
            try buf.appendSlice("fn make() -> void {\n    {\n        let p = ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n    }\n}\n");
        },
        .tail_expr => {
            try buf.appendSlice("fn make() -> Rec {\n    ");
            try buf.appendSlice(init);
            try buf.appendSlice("\n}\n");
        },
        .trailing_comment => {
            try buf.appendSlice("fn make() -> void {\n    let p = ");
            try buf.appendSlice(init);
            try buf.appendSlice("; // trailing comment\n    let q = 1;\n}\n");
        },
        .nested_init => {
            try buf.appendSlice("fn make() -> void {\n    let p = ");
            try buf.appendSlice(init);
            try buf.appendSlice(";\n    let q = 1;\n}\n");
        },
    }
    return buf.toOwnedSlice();
}

test "fmt: struct-init layout never breaks parsing (property matrix)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const contexts = [_]ShapeCtx{
        .let_plain, .let_typed,    .ret,       .call_arg,         .if_branch,
        .match_arm, .nested_block, .tail_expr, .trailing_comment, .nested_init,
    };
    const seps = [_]FieldSep{ .commas, .newlines, .mixed, .trailing_comma };
    const targets = [_]usize{ 60, 100, 140 };
    var cases: usize = 0;
    var fields: usize = 1;
    while (fields <= 8) : (fields += 1) {
        for (contexts) |ctx| {
            for (seps) |sep| {
                for (targets) |target| {
                    const init = try buildStructInit(a, fields, target, sep, ctx == .nested_init);
                    const src = try wrapShapeContext(a, ctx, init);
                    if (try parseErrorCount(a, src) != 0) continue; // generator made invalid input
                    cases += 1;
                    const formatted = try fmtForTest(a, src);
                    const diags = try parseErrorCount(a, formatted);
                    if (diags != 0) {
                        std.debug.print(
                            "fmt produced unparseable output (ctx={s} sep={s} fields={d} target={d})\n--- source ---\n{s}\n--- formatted ---\n{s}\n",
                            .{ @tagName(ctx), @tagName(sep), fields, target, src, formatted },
                        );
                    }
                    try testing.expectEqual(@as(usize, 0), diags);
                    const twice = try fmtForTest(a, formatted);
                    try testing.expectEqualStrings(formatted, twice);
                }
            }
        }
    }
    try testing.expect(cases >= 700);
}

test "fmt: newline-separated struct init fields become commas (regression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Minimal repro: `parseStructInit` accepts newline separators; expanding
    // the initializer must materialise `,` and keep the trailing `;`.
    const src =
        \\struct Point {
        \\    x: f64
        \\    y: f64
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point {
        \\        x: 3.0
        \\        y: 4.0
        \\    };
        \\    let q = 1;
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expect(std.mem.indexOf(u8, out, "let p = Point { x: 3.0, y: 4.0 };") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
}

test "fmt: expanded struct init keeps commas, ';' and nesting (regression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long_num = "10000000000000000000000000000000000000000.0";
    const src =
        \\struct Inner {
        \\    a: f64
        \\    b: f64
        \\}
        \\struct Rec {
        \\    f0: f64
        \\    inner: Inner
        \\}
        \\fn make() -> void {
        \\    let p = Rec {
        \\        f0: 10000000000000000000000000000000000000000.0
        \\        inner: Inner {
        \\            a: 1.0
        \\            b: 2.0
        \\        }
        \\    };
        \\    let q = 1;
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expect(std.mem.indexOf(u8, out, long_num) != null);
    try testing.expect(std.mem.indexOf(u8, out, "    };\n    let q = 1;") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
}

test "fmt: struct init in call arguments does not wrap mid-field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\struct Rec {
        \\    f0: f64
        \\    f1: f64
        \\}
        \\fn id(r: Rec) -> Rec { return r; }
        \\fn make() -> Rec {
        \\    return id(Rec { f0: 10000000000000000000000000000000000000000.0, f1: 20000000000000000000000000000000000000000.0 });
        \\}
        \\
    ;
    const out = try expectStable(a, src);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
    try testing.expect(std.mem.indexOf(u8, out, "});") != null);
}

// ---------------------------------------------------------------------------
// RFC-0007: turbofish / explicit struct init / `@sizeOf(Type)` formatting.
// The `<` disambiguation must mirror `parser.zig` exactly: a spaced
// `a < b > (c)` stays a comparison.
// ---------------------------------------------------------------------------

test "fmt: turbofish type arguments are tight" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn main() -> !void {
        \\    let a = make<i32>();
        \\    let b = make<Box<i32>, str>();
        \\    let c = nested<Box<Box<i32>>>(x);
        \\    let d = pair< A, B >(1, 2);
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let a = make<i32>();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let b = make<Box<i32>, str>();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let c = nested<Box<Box<i32>>>(x);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let d = pair<A, B>(1, 2);") != null);
}

test "fmt: explicit struct init with type arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn main() -> !void {
        \\    let b = Box<i32> { value: 7 };
        \\    let p = Pair<str, i32>{first:"x",second:1};
        \\    let q = Nested<Box<str>> { inner: Box<str> { value: "y" } };
        \\    let r: Box<i32> = Box<i32>{value:7};
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let b = Box<i32> { value: 7 };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let p = Pair<str, i32> { first: \"x\", second: 1 };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let q = Nested<Box<str>> { inner: Box<str> { value: \"y\" } };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let r: Box<i32> = Box<i32> { value: 7 };") != null);
    // Long explicit init expands like any struct initializer, keeping `,`/`;`.
    const long = try expectStable(a,
        \\fn main() -> !void {
        \\    let p = Pair<str, List<i32>> { first: "a very long first field value for wrapping", second: 2000000000, third: 3000000000 };
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, long, "let p = Pair<str, List<i32>> {\n") != null);
    try testing.expect(std.mem.indexOf(u8, long, "    };\n") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, long));
}

test "fmt: @sizeOf type arguments format like types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn main() -> !void {
        \\    let n = @sizeOf(i32);
        \\    let d = @sizeOf(dyn Shape);
        \\    let p = @sizeOf(Point);
        \\    let s = @sizeOf([16]i32);
        \\    let m = @sizeOf(Map<str, List<i32>>);
        \\    let q = @sizeOf(?T);
        \\    let x = @sizeOf(v);
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let n = @sizeOf(i32);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let d = @sizeOf(dyn Shape);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let p = @sizeOf(Point);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let s = @sizeOf([16]i32);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let m = @sizeOf(Map<str, List<i32>>);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let q = @sizeOf(?T);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let x = @sizeOf(v);") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
}

test "fmt: '<' comparison is not misjudged as type arguments (RFC-0007)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn main() -> !void {
        \\    let a = 1<2;
        \\    let b = 3 < 4;
        \\    let c = x<y and z>w;
        \\    let d = f < T > (x);
        \\    let e = a<b;
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let a = 1 < 2;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let b = 3 < 4;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let c = x < y and z > w;") != null);
    // Spaced `< T > (` is a comparison chain for the parser; fmt must not
    // rewrite it into turbofish.
    try testing.expect(std.mem.indexOf(u8, out, "let d = f < T >(x);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "f<T>") == null);
    try testing.expect(std.mem.indexOf(u8, out, "let e = a < b;") != null);
}

test "fmt: type arguments in annotations/return types stay tight" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn f(x: List<i32>, y: Map<str, List<T>>) -> Pair<str, i32> {
        \\    return Pair<str, i32>{first:"x",second:1};
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "(x: List<i32>, y: Map<str, List<T>>) -> Pair<str, i32> {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "return Pair<str, i32> { first: \"x\", second: 1 };") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
}

test "fmt: generic method turbofish" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try expectStable(a,
        \\fn main() -> !void {
        \\    let b = Box<i32> { value: 1 };
        \\    let s = b.with<str>("x");
        \\    let t = b.with("y");
        \\}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, out, "let s = b.with<str>(\"x\");") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let t = b.with(\"y\");") != null);
    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, out));
}

// -- RFC-0007 property matrix ------------------------------------------------

fn buildTypeArgList(alloc: Allocator, count: usize, depth: usize, wide: bool) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    try buf.appendSlice("<");
    var idx: usize = 0;
    while (idx < count) : (idx += 1) {
        if (idx != 0) try buf.appendSlice(", ");
        const base = if (wide) "VeryLongGenericTypeNameForFmtMatrix" else switch (idx % 4) {
            0 => "i32",
            1 => "str",
            2 => "Point",
            else => "bool",
        };
        var d: usize = 0;
        while (d < depth) : (d += 1) {
            try buf.appendSlice("Box<");
        }
        try buf.appendSlice(base);
        d = 0;
        while (d < depth) : (d += 1) try buf.append('>');
    }
    try buf.appendSlice(">");
    return buf.toOwnedSlice();
}

const RfcCtx = enum { let_plain, let_typed, ret, call_arg, if_branch, match_arm, nested_block, tail_expr, trailing_comment };

fn wrapRfcContext(alloc: Allocator, ctx: RfcCtx, expr: []const u8) ![]const u8 {
    const header =
        \\struct Box<T> { value: T }
        \\struct Pair<A, B> { first: A, second: B }
        \\struct Point { x: f64, y: f64 }
        \\fn make<T>() -> T { return 0; }
        \\fn id<T>(x: T) -> T { return x; }
        \\
    ;
    var buf = std.ArrayList(u8).init(alloc);
    try buf.appendSlice(header);
    switch (ctx) {
        .let_plain => {
            try buf.appendSlice("fn run() -> void {\n    let v = ");
            try buf.appendSlice(expr);
            try buf.appendSlice(";\n    let q = 1;\n}\n");
        },
        .let_typed => {
            try buf.appendSlice("fn run() -> void {\n    let v: i32 = ");
            try buf.appendSlice(expr);
            try buf.appendSlice(";\n}\n");
        },
        .ret => {
            try buf.appendSlice("fn run() -> i32 {\n    return ");
            try buf.appendSlice(expr);
            try buf.appendSlice(";\n}\n");
        },
        .call_arg => {
            try buf.appendSlice("fn take<T>(x: T) -> T { return x; }\nfn run() -> void {\n    let v = take(");
            try buf.appendSlice(expr);
            try buf.appendSlice(");\n}\n");
        },
        .if_branch => {
            try buf.appendSlice("fn run(c: bool) -> void {\n    if (c) {\n        let v = ");
            try buf.appendSlice(expr);
            try buf.appendSlice(";\n    } else {\n        let q = 2;\n    }\n}\n");
        },
        .match_arm => {
            try buf.appendSlice("enum Op { add, sub }\nfn run(op: Op) -> i32 {\n    return match op {\n        .add => ");
            try buf.appendSlice(expr);
            try buf.appendSlice(",\n        .sub => 0,\n    };\n}\n");
        },
        .nested_block => {
            try buf.appendSlice("fn run() -> void {\n    {\n        let v = ");
            try buf.appendSlice(expr);
            try buf.appendSlice(";\n    }\n}\n");
        },
        .tail_expr => {
            try buf.appendSlice("fn run() -> i32 {\n    ");
            try buf.appendSlice(expr);
            try buf.appendSlice("\n}\n");
        },
        .trailing_comment => {
            try buf.appendSlice("fn run() -> void {\n    let v = ");
            try buf.appendSlice(expr);
            try buf.appendSlice("; // trailing comment\n}\n");
        },
    }
    return buf.toOwnedSlice();
}

fn buildExplicitInit(alloc: Allocator, type_args: []const u8, fields: usize, sep: FieldSep, wide: bool) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    try buf.appendSlice("Pair");
    try buf.appendSlice(type_args);
    try buf.appendSlice(" { ");
    var idx: usize = 0;
    while (idx < fields) : (idx += 1) {
        if (idx != 0) {
            switch (sep) {
                .commas, .trailing_comma => try buf.appendSlice(", "),
                .newlines => try buf.append('\n'),
                .mixed => {
                    if (idx % 2 == 0) try buf.appendSlice(", ") else try buf.append('\n');
                },
            }
        }
        if (idx % 2 == 0) {
            try buf.appendSlice("first: ");
            try buf.appendSlice(if (wide) "\"a very long first field value to force layout wrapping in the matrix\"" else "\"x\"");
            try buf.append(' ');
        } else {
            try buf.appendSlice("second: ");
            if (wide) try buf.appendSlice("2000000000000000000 ") else try buf.appendSlice("1 ");
        }
    }
    if (sep == .trailing_comma) try buf.appendSlice(",");
    try buf.appendSlice("}");
    return buf.toOwnedSlice();
}

fn buildSizeOfType(variant: usize) []const u8 {
    return switch (variant % 7) {
        0 => "i32",
        1 => "dyn Shape",
        2 => "Point",
        3 => "[16]i32",
        4 => "Map<str, List<i32>>",
        5 => "?T",
        else => "*mut u8",
    };
}

test "fmt: RFC-0007 explicit type args never break parsing (property matrix)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const contexts = [_]RfcCtx{
        .let_plain, .let_typed,    .ret,       .call_arg,         .if_branch,
        .match_arm, .nested_block, .tail_expr, .trailing_comment,
    };
    var cases: usize = 0;

    // 1) turbofish calls: type-arg count x nesting depth x width x context.
    var count: usize = 1;
    while (count <= 4) : (count += 1) {
        var depth: usize = 0;
        while (depth <= 2) : (depth += 1) {
            for ([_]bool{ false, true }) |wide| {
                for (contexts) |ctx| {
                    const targs = try buildTypeArgList(a, count, depth, wide);
                    const expr = try std.fmt.allocPrint(a, "make{s}()", .{targs});
                    const src = try wrapRfcContext(a, ctx, expr);
                    if (try parseErrorCount(a, src) != 0) continue;
                    cases += 1;
                    const formatted = try fmtForTest(a, src);
                    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, formatted));
                    try testing.expectEqualStrings(formatted, try fmtForTest(a, formatted));
                }
            }
        }
    }

    // 2) explicit struct init: field count x separator style x wide x context.
    var fields: usize = 1;
    while (fields <= 6) : (fields += 1) {
        for ([_]FieldSep{ .commas, .newlines, .mixed, .trailing_comma }) |sep| {
            for ([_]bool{ false, true }) |wide| {
                for (contexts) |ctx| {
                    const targs = try buildTypeArgList(a, 2, 1, false);
                    const init = try buildExplicitInit(a, targs, fields, sep, wide);
                    const src = try wrapRfcContext(a, ctx, init);
                    if (try parseErrorCount(a, src) != 0) continue;
                    cases += 1;
                    const formatted = try fmtForTest(a, src);
                    try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, formatted));
                    try testing.expectEqualStrings(formatted, try fmtForTest(a, formatted));
                }
            }
        }
    }

    // 3) `@sizeOf(Type)` variants in the same contexts.
    var variant: usize = 0;
    while (variant < 7) : (variant += 1) {
        for (contexts) |ctx| {
            const ty = buildSizeOfType(variant);
            const expr = try std.fmt.allocPrint(a, "@sizeOf({s})", .{ty});
            const src = try wrapRfcContext(a, ctx, expr);
            if (try parseErrorCount(a, src) != 0) continue;
            cases += 1;
            const formatted = try fmtForTest(a, src);
            try testing.expectEqual(@as(usize, 0), try parseErrorCount(a, formatted));
            try testing.expectEqualStrings(formatted, try fmtForTest(a, formatted));
        }
    }

    try testing.expect(cases >= 400);
}

test "fmt: cast to *mut T is never split between '*' and 'mut' (regression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src = std.ArrayList(u8).init(a);
    try src.appendSlice("fn main() -> !void {\n    let p = ((&mut b");
    for (0..65) |_| try src.append('x');
    try src.appendSlice("[0]) as *mut u8);\n}\n");
    const out = try formatSource(a, "cast_regression.z", src.items);
    // The pointer type must stay on one line even though the source line is
    // over `max_line_width` (stdlib reported `as *\n mut u8`, which broke the
    // build). Wrapping before the `*` is fine; wrapping between them is not.
    try testing.expect(std.mem.indexOf(u8, out, "*mut u8") != null);
    try testing.expect(std.mem.indexOf(u8, out, "as *\n") == null);
    try testing.expect(std.mem.indexOf(u8, out, "*\n        mut") == null);
    // Idempotent (a second pass sees the same layout).
    const out2 = try formatSource(a, "cast_regression.z", out);
    try testing.expectEqualStrings(out, out2);
}

test "fmt: &mut T and *const T adjacency is never split either" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src = std.ArrayList(u8).init(a);
    try src.appendSlice("fn f() -> void {\n    let p = ((&mut b");
    for (0..70) |_| try src.append('y');
    try src.appendSlice("[0]) as *const u8);\n    let q = (&mut b");
    for (0..70) |_| try src.append('z');
    try src.appendSlice("[0]);\n}\n");
    const out = try formatSource(a, "adjacency.z", src.items);
    try testing.expect(std.mem.indexOf(u8, out, "*const u8") != null);
    try testing.expect(std.mem.indexOf(u8, out, "as *\n") == null);
    try testing.expect(std.mem.indexOf(u8, out, "&\n        mut") == null);
}

test "fmt: fn-type return arrow stays attached to ')' and return type (regression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // std/http.z has a >100 column fn-pointer parameter: the formatter used to
    // break either between `&mut` and `Response` or before `->`, both of which
    // must not happen (`z check` rejected a break before `->`).
    const src =
        \\pub fn add(self: &mut Router, method: str, pattern: str, handler: fn (&Request, &mut Response) -> void) -> bool {
        \\    return true;
        \\}
        \\
    ;
    const out = try formatSource(a, "arrow_regression.z", src);
    try testing.expect(std.mem.indexOf(u8, out, "Response) -> void) -> bool") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\n        ->") == null);
    try testing.expect(std.mem.indexOf(u8, out, "-> \n") == null);
    const out2 = try formatSource(a, "arrow_regression.z", out);
    try testing.expectEqualStrings(out, out2);
}

// ---------------------------------------------------------------------------
// .ztheme / z.pkg formatters (M3-3)
// ---------------------------------------------------------------------------

test "fmt: config path classification" {
    try testing.expect(isThemePath("theme/default.ztheme"));
    try testing.expect(!isThemePath("a.z"));
    try testing.expect(isManifestPath("z.pkg"));
    try testing.expect(isManifestPath("tests/registry/fixtures/app/z.pkg"));
    try testing.expect(!isManifestPath("pkg.toml"));
    try testing.expect(isConfigPath("a.ztheme"));
    try testing.expect(isConfigPath("z.pkg"));
    try testing.expect(!isConfigPath("a.z"));
}

test "fmt: .ztheme canonical layout, comments, blank-line and trailing-space normalisation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\# header comment
        \\theme  default {
        \\    light {
        \\        color.background=#FFFFFF   
        \\        color.text =   #1A1A1A
        \\
        \\
        \\        radius.sm = 4
        \\        # inner comment
        \\        font.body=14
        \\    }
        \\}
        \\
    ;
    const out = try formatSource(a, "t.ztheme", src);
    const expected =
        \\# header comment
        \\theme default {
        \\    light {
        \\        color.background = #FFFFFF
        \\        color.text = #1A1A1A
        \\        radius.sm = 4
        \\        # inner comment
        \\        font.body = 14
        \\    }
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    // Idempotent.
    const again = try formatSource(a, "t.ztheme", out);
    try testing.expectEqualStrings(out, again);
    // Comments and all semantic key/value pairs survive.
    try testing.expect(std.mem.indexOf(u8, out, "# inner comment") != null);
    for ([_][]const u8{ "color.background = #FFFFFF", "color.text = #1A1A1A", "radius.sm = 4", "font.body = 14" }) |pair| {
        try testing.expect(std.mem.indexOf(u8, out, pair) != null);
    }
    try testing.expect(std.mem.endsWith(u8, out, "}\n"));
}

test "fmt: .ztheme preserves key order and rejects malformed input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\theme t {
        \\    dark {
        \\        z = 1
        \\        a = 2
        \\    }
        \\    light {
        \\        b = 3
        \\    }
        \\}
        \\
    ;
    const out = try formatSource(a, "order.ztheme", src);
    // Key/block order is preserved (documented policy), not sorted.
    try testing.expect(std.mem.indexOf(u8, out, "z = 1\n        a = 2") != null);
    try testing.expect(std.mem.indexOf(u8, out, "dark {").? < std.mem.indexOf(u8, out, "light {").?);
    // Unbalanced braces / invalid keys / root entries are rejected.
    try testing.expectError(error.FormatFailed, formatSource(a, "bad.ztheme", "theme t {\n    light {\n        a = 1\n"));
    try testing.expectError(error.FormatFailed, formatSource(a, "bad.ztheme", "theme t {\n    bad key = 1\n}"));
    try testing.expectError(error.FormatFailed, formatSource(a, "bad.ztheme", "a = 1\n"));
}

test "fmt: z.pkg canonical TOML subset layout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\# header comment
        \\[dependencies]
        \\lib={path="../lib", version = "^0.1.0"}   # trailing
        \\[package]
        \\name  =  "demo"
        \\version="0.1.0"
        \\edition = "z2026"
        \\[trust]
        \\keys=["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]
        \\[build]
        \\compiler = "src/main.z"
        \\
    ;
    const out = try formatSource(a, "z.pkg", src);
    const expected =
        \\# header comment
        \\
        \\[package]
        \\name = "demo"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
        \\[build]
        \\compiler = "src/main.z"
        \\
        \\[dependencies]
        \\lib = { path = "../lib", version = "^0.1.0" } # trailing
        \\
        \\[trust]
        \\keys = ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    const again = try formatSource(a, "z.pkg", out);
    try testing.expectEqualStrings(out, again);
}

test "fmt: z.pkg keeps semantics, rejects duplicates and non-subset roots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Unknown tables follow known tables in original order; key order inside a
    // table is preserved; comments inside a table survive.
    const src =
        \\[zzz]
        \\b = 2
        \\a = 1
        \\[package]
        \\name = "demo"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\[aaa]
        \\x = true
        \\
    ;
    const out = try formatSource(a, "z.pkg", src);
    try testing.expect(std.mem.indexOf(u8, out, "[package]").? < std.mem.indexOf(u8, out, "[zzz]").?);
    try testing.expect(std.mem.indexOf(u8, out, "[zzz]").? < std.mem.indexOf(u8, out, "[aaa]").?);
    try testing.expect(std.mem.indexOf(u8, out, "b = 2\n        a = 1") == null); // canonical has no indent
    try testing.expect(std.mem.indexOf(u8, out, "b = 2\na = 1") != null);
    try testing.expect(std.mem.endsWith(u8, out, "\n"));
    // Duplicate tables / duplicate inline-table keys are rejected.
    try testing.expectError(error.FormatFailed, formatSource(a, "z.pkg",
        \\[package]
        \\name = "a"
        \\[package]
        \\name = "b"
        \\
    ));
    try testing.expectError(error.FormatFailed, formatSource(a, "z.pkg",
        \\[dependencies]
        \\x = { path = "../x", path = "../y" }
        \\
    ));
    // Root key-values are outside the manifest subset.
    try testing.expectError(error.FormatFailed, formatSource(a, "z.pkg", "root = 1\n"));
}

test "fmt: repository theme/default.ztheme and z.pkg are canonical" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // These repository files are kept canonical; `zig build test` runs from the
    // repository root (same as the fmt_check gate).
    const theme_src = try std.fs.cwd().readFileAlloc(a, "theme/default.ztheme", 4 * 1024 * 1024);
    const theme_out = try formatSource(a, "theme/default.ztheme", theme_src);
    try testing.expectEqualStrings(theme_src, theme_out);
    const pkg_src = try std.fs.cwd().readFileAlloc(a, "z.pkg", 4 * 1024 * 1024);
    const pkg_out = try formatSource(a, "z.pkg", pkg_src);
    try testing.expectEqualStrings(pkg_src, pkg_out);
}

// ---------------------------------------------------------------------------
// RFC-0003 error payload formatting (M3-11)
// ---------------------------------------------------------------------------

test "fmt: error-set payload colon gets one space and joins multi-line payloads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\error FileError {
        \\    not_found:i32
        \\    invalid_path :
        \\        str
        \\    huge:   u64
        \\}
        \\
    ;
    const out = try formatSource(a, "payload.z", src);
    const expected =
        \\error FileError {
        \\    not_found: i32
        \\    invalid_path: str
        \\    huge: u64
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "payload.z", out));
}

test "fmt: error-set payload pointer/array/optional/function types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\error E {
        \\    a:*mut u8
        \\    b:  [4]i32
        \\    c :?i32
        \\    d:fn (i32)->i32
        \\}
        \\
    ;
    const out = try formatSource(a, "payload2.z", src);
    const expected =
        \\error E {
        \\    a: *mut u8
        \\    b: [4]i32
        \\    c: ?i32
        \\    d: fn (i32) -> i32
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "payload2.z", out));
}

test "fmt: error-set generic payload keeps type-argument adjacency" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\error E {
        \\    values: Vec < Json >
        \\    pair: Pair<i32,   i64>
        \\    last: Box<Json>
        \\}
        \\
    ;
    const out = try formatSource(a, "payload3.z", src);
    const expected =
        \\error E {
        \\    values: Vec<Json>
        \\    pair: Pair<i32, i64>
        \\    last: Box<Json>
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "payload3.z", out));
}

test "fmt: error-set payload comments and mixed variants are preserved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\pub error ConfigError {
        \\    missing_key
        \\    bad_value: i32 // payload comment
        \\    // standalone comment
        \\    other: bool
        \\}
        \\
    ;
    const out = try formatSource(a, "payload4.z", src);
    const expected =
        \\pub error ConfigError {
        \\    missing_key
        \\    bad_value: i32 // payload comment
        \\    // standalone comment
        \\    other: bool
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "payload4.z", out));
}

// ---------------------------------------------------------------------------
// RFC-0004 comptime block expressions (M3-15)
// ---------------------------------------------------------------------------

test "fmt: comptime block const with locals and tail expression" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\const N: usize = comptime {
        \\    let a = 3;
        \\    let b = 4;
        \\    a * a + b * b
        \\};
        \\
    ;
    const out = try formatSource(a, "comptime1.z", src);
    const expected =
        \\const N: usize = comptime {
        \\    let a = 3;
        \\    let b = 4;
        \\    a * a + b * b
        \\};
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "comptime1.z", out));
}

test "fmt: comptime block expression keeps closing adjacency" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\fn main() -> i32 {
        \\    let x: i32 = comptime { 1 + 2 * 3 };
        \\    return x;
        \\}
        \\
    ;
    const out = try formatSource(a, "comptime2.z", src);
    const expected =
        \\fn main() -> i32 {
        \\    let x: i32 = comptime {
        \\        1 + 2 * 3
        \\    };
        \\    return x;
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expectEqualStrings(out, try formatSource(a, "comptime2.z", out));
}

test "fmt: comptime block is an expression, not a semicolon-eating statement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\fn f() -> void {
        \\    comptime { 1 };
        \\    let v = comptime {
        \\        let mut i = 0;
        \\        while (i < 3) {
        \\            i = i + 1;
        \\        }
        \\        i
        \\    };
        \\}
        \\
    ;
    const out = try formatSource(a, "comptime3.z", src);
    try testing.expect(std.mem.indexOf(u8, out, "    comptime {\n        1\n    };\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    let v = comptime {\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "        while (i < 3) {\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "        i\n    };\n") != null);
    try testing.expectEqualStrings(out, try formatSource(a, "comptime3.z", out));
}

test "fmt: comptime generic value parameter is not a block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\fn first<T, comptime N: usize>(b: Buf<T, N>) -> T {
        \\    return b.data[0];
        \\}
        \\
    ;
    const out = try formatSource(a, "comptime4.z", src);
    const expected =
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\fn first<T, comptime N: usize>(b: Buf<T, N>) -> T {
        \\    return b.data[0];
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, out);
    try testing.expect(std.mem.indexOf(u8, out, "comptime {\n") == null);
    try testing.expectEqualStrings(out, try formatSource(a, "comptime4.z", out));
}
