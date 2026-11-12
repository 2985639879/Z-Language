//! Z parser — recursive descent with error recovery (§8.3(2)).
//!
//! Produces `ast.File` from the token stream of `lexer.zig`. Design (M1.1,
//! RFC-0001 / ADR-0004 — **statements are `;`-terminated**):
//!
//!  * **`;` terminates statements.** `let`/`var`/expression statements/
//!    assignments/`return`/`break`/`continue`/`defer expr`, plus `module`/
//!    `import`/`const` and body-less `fn` signatures (extern / interface) MUST
//!    end with `;`; a missing `;` is `E0104` with the note "Z statements must
//!    end with ';'".
//!  * **Block-like statements take no `;`.** `if`/`while`/`for`/`match`/bare
//!    block/`unsafe {}`/`try {}`/`defer {}` end at their `}`; one optional `;`
//!    after them is accepted and produces no statement node.
//!  * **Newlines are pure layout trivia** (`nl_trivia`, default). They never
//!    terminate statements and are skipped everywhere — no automatic semicolon
//!    insertion. The only exception is member lists where the grammar allows a
//!    newline as a *separator*: struct/class fields, enum variants,
//!    interface/impl methods, `match` arms and struct-literal fields.
//!  * **Comments are removed up front.** A block comment containing a newline
//!    becomes a synthetic `newline` token; that is layout trivia except inside
//!    member lists, where it separates members.
//!  * **Block tail expression.** A block's value is its last *expression
//!    statement* when it was not terminated by an explicit `;` (a trailing
//!    block-like expression statement qualifies too). An expression statement
//!    immediately before `}` is a tail expression and needs no `;`.
//!  * **Error recovery.** Statements sync on `;` / `}` / EOF, members on
//!    `,` / newline / `;` / `}` / EOF, items on `;` / `}` / EOF at brace depth
//!    0. At least one diagnostic is emitted per malformed construct and every
//!    loop guarantees forward progress (no infinite loops).
//!
//! Representation decisions (agreed with Lead / broadcast to the team):
//!  * `@print(...)`  → `ast.Expr.builtin{ .name = "@print" }` (name includes `@`).
//!  * `error.NAME`   → `ast.Expr.ident{ .name = "error.NAME" }` (checker uses
//!    the `"error."` prefix).
//!  * `match` `else` and `_` patterns → `ast.Pattern.wildcard`.
//!  * `Self` → `TypeRef.named{ .name = "Self" }`; `dyn Shape` →
//!    `TypeRef.named{ .name = "dyn Shape" }`; `dyn Container<i32>` keeps the
//!    `"dyn "` prefix in the name and stores the arguments in `named.args`:
//!    `TypeRef.named{ .name = "dyn Container", .args = [i32] }` (RFC-0019).
//!  * `.variant(bind)` → `Pattern.variant{ .binding = "bind" }`.
//!  * `unsafe { ... }` → `ast.Expr.unsafe_block`; top-level `#![unsafe]` sets
//!    `ast.File.is_unsafe`. Other `#![...]` file attributes are ignored.
//!  * Array literals (M3-22): typed `[3]i32{...}` / `[_]i32{...}` /
//!    `[N]i32{...}` and untyped `[e1, e2, ...]` all become
//!    `ast.Expr.array_lit`; the untyped form has `ty = null`. An empty `[]` is
//!    E0104 (empty arrays need a typed form). Indexing/slicing (`a[i]`,
//!    `a[l..r]`) is unaffected: `[` at *primary* position is an array literal,
//!    `[` after an expression is postfix index/slice.
//!    `[N]T` type → `TypeRef.array`, `[_]T` → `TypeRef.inferred_array`.
//!  * Turbofish `f<T1, T2>(...)` fills `Expr.call.type_args`; explicit struct
//!    init `Type<T> { ... }` fills `Expr.struct_init.type_args` (RFC-0007).
//!    Disambiguation: the `<` must be **lexically adjacent** to the callee,
//!    a paren-balanced scan across `<`/`>` must close at depth 0, and the `>`
//!    must be followed by `(` (call) or `{` (struct init); otherwise the `<`
//!    stays a comparison operator (so `a<b`, `x < y and z > w` are unaffected).
//!  * Structured concurrency (RFC-0009, M2-9a): `scope { ... }` is parsed as the
//!    block-like expression `Expr.scope_block` (nested scopes allowed; no `;`
//!    required after `}`; usable in expression position, checker reports E0714
//!    when used as a value). `spawn call;` / `detach call;` are statement-level
//!    constructs (`Stmt.spawn_stmt{ .detach = false/true }`); the callee is
//!    stored as the full call expression (`callee.call` holds args/type_args).
//!    Per contract v1.9 a non-call target is not a parse error — the checker
//!    reports E0713. Both are ordinary statements and require a terminating
//!    `;` (block-like rules do not apply); ownership / scope rules
//!    (E0710–E0712) are checker-side.
//!  * M3-35 `shared`: a type prefix `shared Foo` marks the named type via
//!    `TypeRef.Named.shared = true` (only consumed when a named-type start
//!    follows; otherwise `shared` is taken as the ordinary type name "shared"
//!    for backward compatibility). A declaration modifier `shared class C { ... }`
//!    / `shared struct S { ... }` sets `StructDecl.is_shared = true`; the
//!    Send/Sync semantics are checker-side.
//!  * RFC-0004 / M3-15 comptime blocks: `comptime { ... }` in expression
//!    position is parsed with the ordinary block parser into
//!    `Expr.comptime_block{ body }` (block-like: it may be a block tail and needs
//!    no `;` as a statement; one optional `;` is swallowed). This is distinct
//!    from the generic-parameter form `comptime N: usize`, which is parsed by
//!    `parseGenericParams`. Inner statements/expressions use the normal grammar;
//!    evaluation (budget E0511, unsupported forms) is checker-side.
//!  * RFC-0015 `comptime` value parameters: `fn f<T, comptime N: usize>` sets
//!    `GenericParam.is_comptime = true` (the `: usize` spelling is kept in
//!    `constraints[0]`; non-`usize` types are accepted syntactically and
//!    rejected by the checker). Integer literals in *type-argument lists*
//!    (`Buf<i32, 4>`, turbofish `make<4>()`, explicit init) become
//!    `TypeRef.int_lit`; `[N]T` with an identifier length becomes
//!    `TypeRef.array_param{ name, elem }` (numeric `[4]T` stays `TypeRef.array`).
//!  * Type-first builtins (RFC-0007 / M3-33): `@sizeOf(T)`, `@alignOf(T)`,
//!    `@fieldCount(T)` and `@typeKind(T)` fill `Expr.builtin.type_arg`. The
//!    parenthesised token sequence is first tried as a `TypeRef`; if that fails
//!    (or does not end at `)`) the parser silently backtracks and parses a
//!    normal expression argument, keeping the expression forms working
//!    (compat fallback). All other builtins still parse expression arguments.
//!  * `Set!T` → `ast.TypeRef.error_set_union{ .set = "Set", .payload = T }`
//!    (RFC-0002). The prefix `!T` form stays `TypeRef.error_union`.
//!  * RFC-0003 (M3-11) error payloads: `error E { variant: Type }` parses the
//!    variant payload with the ordinary type parser and stores it in
//!    `ErrorVariant.payload` (the checker restricts payload types to the ABI
//!    scalar set). Construction `error.variant(expr)` is an ordinary call on
//!    the `error.variant` ident and matching `match err { .variant(b) => ... }`
//!    reuses the existing call/pattern parsers — no special cases are needed.
//!  * Top-level `error Name { variant, ... }` → `ast.Item.error_set_decl`.
//!    `error` is a **contextual keyword**: `token.zig` has no `error` keyword,
//!    so it is recognized only as top-level `ident("error") ident "{"`. It
//!    remains usable as an ordinary identifier elsewhere (`let error = ...;`,
//!    `fn error(...)`, and the `error.NAME` literal form). Variants have no
//!    payload in M2-1 and are comma- or newline-separated (trailing comma
//!    allowed); an **empty** error set is accepted at parse level (the checker
//!    owns duplicate-variant / unused-variant diagnostics E0607/L0006).
//!
//! Diagnostics: E0104 = expected token / malformed construct, including a
//! missing `;`; E0105 = expected expression (and "M1 does not support X" for
//! parsed-but-unsupported syntax). Lexical diagnostics (E0101–E0103) come from
//! `lexer.zig`.
//!
//! Known gaps (documented, no silent acceptance):
//!  * Generic **enums** (`enum Maybe<T> { none, some(T) }`) are parsed into
//!    `EnumDecl.generics` (contract v1.6 / RFC-0005); variant payloads may use
//!    the type parameters. Generic *methods* remain a checker-level E0500.
//!  * Generic **interfaces** are supported since RFC-0019 / contract v2.1:
//!    `interface Container<T> { ... }` populates `InterfaceDecl.generics`
//!    (reusing `parseGenericParams`: type and `comptime` value parameters), and
//!    `impl Container<i32> for Box<i32>` populates `ImplDecl.interface_args` /
//!    `target_args` (old argument-less `impl Shape for Point` is unchanged).
//!  * `#[attr(args)]` arguments are not representable in `FnDecl.attrs`
//!    (`[]const []const u8` holds names only); the arguments are parsed and
//!    dropped. Attributes on non-`fn` items are dropped likewise.
//!  * `[N]T` requires a literal integer length (`ast.TypeRef.Array.len = u64`).
//!  * Struct-literal syntax is not attempted where it is ambiguous with a block:
//!    the iterable of `for x in <expr> {` and the subject of `match <expr> {`
//!    (parenthesise to use a struct literal there).
//!
//! OWNER: frontend teammate.

const std = @import("std");
const token = @import("token.zig");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");

// ---------------------------------------------------------------------------
// Public entry points
// ---------------------------------------------------------------------------

/// Tokenize + parse `source`. On syntax errors the returned `ast.File` is a
/// best-effort partial tree; callers must check `diags.hasErrors()`.
pub const ParseError = error{ ParseError, OutOfMemory };

pub fn parseFile(alloc: std.mem.Allocator, source: []const u8, diags: *diag.DiagBag) ParseError!ast.File {
    const toks = try lexer.tokenize(alloc, source, diags);
    return parseTokens(alloc, toks, diags);
}

/// Parse an existing token stream (contract used by the pipeline/tests).
pub fn parseTokens(alloc: std.mem.Allocator, toks: []const token.Token, diags: *diag.DiagBag) ParseError!ast.File {
    const filtered = try filterTokens(alloc, toks);
    var p = Parser{ .alloc = alloc, .toks = filtered, .diags = diags };
    return p.parseUnit();
}

/// Drop comment tokens; turn a multi-line block comment into a synthetic
/// newline token (comments are otherwise pure trivia). Ensures a trailing EOF.
fn filterTokens(alloc: std.mem.Allocator, toks: []const token.Token) ParseError![]token.Token {
    var list = std.ArrayList(token.Token).init(alloc);
    var saw_eof = false;
    for (toks) |t| {
        switch (t.tag) {
            .line_comment, .doc_comment => {},
            .block_comment => {
                if (std.mem.indexOfScalar(u8, t.text, '\n')) |idx| {
                    var nl_line = t.line;
                    var k: usize = 0;
                    while (k < idx) : (k += 1) {
                        if (t.text[k] == '\n') nl_line += 1;
                    }
                    try list.append(.{
                        .tag = .newline,
                        .text = t.text[idx .. idx + 1],
                        .line = nl_line,
                        .col = 1,
                        .offset = t.offset +| @as(u32, @intCast(idx)),
                    });
                }
            },
            .eof => {
                try list.append(t);
                saw_eof = true;
                break;
            },
            else => try list.append(t),
        }
    }
    if (!saw_eof) {
        const last = if (list.items.len > 0) list.items[list.items.len - 1] else token.Token{
            .tag = .eof,
            .text = "",
            .line = 1,
            .col = 1,
            .offset = 0,
        };
        try list.append(.{ .tag = .eof, .text = "", .line = last.line, .col = last.col, .offset = last.offset });
    }
    return list.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn spanOf(t: token.Token) diag.Span {
    return .{ .line = t.line, .col = t.col, .len = @intCast(@max(t.text.len, 1)) };
}

fn describe(t: token.Token) []const u8 {
    return switch (t.tag) {
        .eof => "end of file",
        .newline => "newline",
        .string_lit => "string literal",
        .char_lit => "char literal",
        .int_lit => "integer literal",
        .float_lit => "float literal",
        .ident => "identifier",
        else => if (t.text.len > 0) t.text else @tagName(t.tag),
    };
}

fn tagDesc(tag: token.Tag) []const u8 {
    return switch (tag) {
        .l_paren => "'('",
        .r_paren => "')'",
        .l_brace => "'{'",
        .r_brace => "'}'",
        .l_bracket => "'['",
        .r_bracket => "']'",
        .comma => "','",
        .colon => "':'",
        .semicolon => "';'",
        .dot => "'.'",
        .pipe => "'|'",
        .eq => "'='",
        .arrow => "'->'",
        .fat_arrow => "'=>'",
        .lt => "'<'",
        .gt => "'>'",
        .kw_in => "'in'",
        .kw_for => "'for'",
        .kw_fn => "'fn'",
        .kw_as => "'as'",
        else => @tagName(tag),
    };
}

fn assignOpOf(t: token.Token) ?ast.AssignOp {
    return switch (t.tag) {
        .eq => .assign,
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .percent_eq => .mod,
        .amp_eq => .bit_and,
        .pipe_eq => .bit_or,
        .caret_eq => .bit_xor,
        .lt_lt_eq => .shl,
        .gt_gt_eq => .shr,
        else => null,
    };
}

fn visOf(pub_: bool) ast.Visibility {
    return if (pub_) .public else .private;
}

/// Builtins whose sole argument is a **type** and is parsed type-first into
/// `Expr.builtin.type_arg` (RFC-0007 `@sizeOf`; M3-33 adds the comptime
/// reflection primitives). On failure the parser silently falls back to an
/// ordinary expression argument, so runtime/old spellings keep working.
fn builtinTakesTypeArg(name: []const u8) bool {
    return std.mem.eql(u8, name, "@sizeOf") or
        std.mem.eql(u8, name, "@alignOf") or
        std.mem.eql(u8, name, "@fieldCount") or
        std.mem.eql(u8, name, "@typeKind") or
        std.mem.eql(u8, name, "@typeName") or
        std.mem.eql(u8, name, "@fieldName") or
        std.mem.eql(u8, name, "@variantName") or
        std.mem.eql(u8, name, "@fieldTypeName") or
        std.mem.eql(u8, name, "@fieldTypeKind");
}

/// True for expressions that end a statement/operand by themselves (block-like):
/// `if`/`while`/`for`/`match`/`unsafe {}`/`try {}`/`scope {}`/`comptime {}`/bare block.
/// The binary-operator loops stop after one of these so that
/// `if (c) { }\n*(p+0) = v;` is two statements, not `(if ...) * (p + 0)`.
fn isBlockLikeExpr(e: *const ast.Expr) bool {
    return switch (e.*) {
        .if_expr, .match_expr, .unsafe_block, .try_block, .scope_block, .comptime_block, .block => true,
        else => false,
    };
}

/// True for top-level declarations that must be terminated by `;`.
fn itemNeedsSemicolon(item: ast.Item) bool {
    return switch (item) {
        .const_decl => true,
        // Body-less function declarations are signatures (`extern fn ...;`).
        .fn_decl => |f| f.body == null,
        // `error Name { ... }` ends with `}` (RFC-0002), no `;` needed.
        .error_set_decl => false,
        else => false,
    };
}

/// Human-readable declaration kind used in the "expected ';' after ..." message.
fn itemTerminatorName(item: ast.Item) []const u8 {
    return switch (item) {
        .const_decl => "const declaration",
        .fn_decl => |f| if (f.body == null) "function signature" else "function declaration",
        .struct_decl => "struct declaration",
        .enum_decl => "enum declaration",
        .interface_decl => "interface declaration",
        .impl_decl => "impl declaration",
        .error_set_decl => "error set declaration",
    };
}

/// Block-like statements end at their `}` and do not require a `;` (RFC-0001).
/// They may be followed by one optional `;`, which is swallowed.
fn isBlockLikeStmt(s: *const ast.Stmt) bool {
    return switch (s.*) {
        .while_stmt, .for_stmt, .block_stmt => true,
        .defer_stmt => |d| d.body.* == .block_stmt,
        .expr_stmt => |e| switch (e.expr.*) {
            .if_expr, .match_expr, .block, .unsafe_block, .try_block, .scope_block, .comptime_block => true,
            else => false,
        },
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const Parser = struct {
    alloc: std.mem.Allocator,
    toks: []const token.Token,
    i: usize = 0,
    diags: *diag.DiagBag,
    /// True when newlines are pure layout trivia (the default). Member-list
    /// contexts (struct/class/enum/interface/impl bodies, `match` arms and
    /// struct-literal fields) set this to false so that a newline acts as a
    /// member separator, exactly like a comma.
    nl_trivia: bool = true,
    /// Set right after a block-like expression (`if`/`while`/`for`/`match`/`unsafe`/
    /// `scope`/`comptime`/block) is produced, so the binary-operator loops do not
    /// continue across the following statement (e.g. `if (c) { }\n*(p+0) = v;`
    /// must not parse as `(if ...) * (p + 0)`).
    block_expr_just_parsed: bool = false,
    /// Extra `>` logically available from a split `>>` type-argument closer.
    pending_gt: u8 = 0,
    /// One-token pushback used to split `>=` / `>>=` in type-argument lists.
    pushback: ?token.Token = null,
    /// False while parsing a `for` iterable / `match` subject, where `ident {`
    /// must be a block, not a struct literal.
    allow_struct_init: bool = true,

    // ---- token access ------------------------------------------------------

    fn cur(self: *const Parser) token.Token {
        if (self.pushback) |t| return t;
        return self.toks[self.i];
    }

    fn peekRaw(self: *const Parser, n: usize) token.Token {
        if (self.pushback != null) {
            if (n == 0) return self.pushback.?;
            const j = @min(self.i + n - 1, self.toks.len - 1);
            return self.toks[j];
        }
        const j = @min(self.i + n, self.toks.len - 1);
        return self.toks[j];
    }

    fn at(self: *const Parser, tag: token.Tag) bool {
        return self.cur().tag == tag;
    }

    fn bump(self: *Parser) void {
        if (self.pushback != null) {
            self.pushback = null;
            return;
        }
        if (self.i < self.toks.len and self.toks[self.i].tag != .eof) self.i += 1;
    }

    fn advance(self: *Parser) token.Token {
        const t = self.cur();
        self.bump();
        return t;
    }

    fn eat(self: *Parser, tag: token.Tag) bool {
        if (!self.at(tag)) return false;
        self.bump();
        return true;
    }

    /// Skip newlines when they are layout trivia (the default). In member-list
    /// contexts (`nl_trivia == false`) a newline is a separator and is left for
    /// the caller to consume.
    fn skipNl(self: *Parser) void {
        if (!self.nl_trivia) return;
        while (self.at(.newline)) self.bump();
    }

    fn skipNewlines(self: *Parser) void {
        while (self.at(.newline)) self.bump();
    }

    /// Skip statement separators: newlines and stray semicolons.
    fn skipSeparators(self: *Parser) void {
        while (true) {
            switch (self.cur().tag) {
                .newline, .semicolon => self.bump(),
                else => return,
            }
        }
    }

    // ---- backtracking checkpoints (silent trial parses) --------------------

    const Checkpoint = struct {
        i: usize,
        pushback: ?token.Token,
        nl_trivia: bool,
        pending_gt: u8,
        diag_len: usize,
        errors: usize,
        warnings: usize,
    };

    fn checkpoint(self: *const Parser) Checkpoint {
        return .{
            .i = self.i,
            .pushback = self.pushback,
            .nl_trivia = self.nl_trivia,
            .pending_gt = self.pending_gt,
            .diag_len = self.diags.items.items.len,
            .errors = self.diags.error_count,
            .warnings = self.diags.warning_count,
        };
    }

    /// Restore parser state. When `drop_diagnostics` is true, diagnostics emitted
    /// between the checkpoint and now are discarded too (silent trial parse).
    fn restore(self: *Parser, cp: Checkpoint, drop_diagnostics: bool) void {
        self.i = cp.i;
        self.pushback = cp.pushback;
        self.nl_trivia = cp.nl_trivia;
        self.pending_gt = cp.pending_gt;
        if (drop_diagnostics) {
            self.diags.items.shrinkRetainingCapacity(cp.diag_len);
            self.diags.error_count = cp.errors;
            self.diags.warning_count = cp.warnings;
        }
    }

    /// Restore only the position (keep diagnostics) — used by the turbofish
    /// failure fallback, where the emitted E0104 must be reported (RFC-0007).
    fn restorePos(self: *Parser, cp: Checkpoint) void {
        self.restore(cp, false);
    }

    // ---- turbofish disambiguation (RFC-0007) ------------------------------

    const TurbofishKind = enum { none, call, init };

    /// True when the current token starts exactly where the previous token ends
    /// (no whitespace / newline / comment in between).
    fn adjacentToPrevious(self: *const Parser) bool {
        if (self.pushback != null) return false;
        if (self.i == 0) return false;
        const prev = self.toks[self.i - 1];
        const cur_tok = self.toks[self.i];
        return @as(usize, prev.offset) + prev.text.len == @as(usize, cur_tok.offset);
    }

    /// Classify a `<` as turbofish start using the RFC-0007 rules:
    ///  1. adjacent to the previous token;
    ///  2. paren-angle-balanced scan reaches `>` at depth 0 (splitting `>>`);
    ///  3. the `>` is followed by `(` (call) or `{` (struct init).
    /// Anything else is a comparison operator.
    fn turbofishKind(self: *const Parser) TurbofishKind {
        if (!self.at(.lt)) return .none;
        if (!self.adjacentToPrevious()) return .none;
        var depth: i32 = 1;
        var j: usize = self.i + 1;
        const limit = @min(self.toks.len, self.i + 512);
        while (j < limit) : (j += 1) {
            const t = self.toks[j];
            switch (t.tag) {
                .newline => continue, // layout trivia inside `<>`
                .lt => depth += 1,
                .gt => depth -= 1,
                .gt_gt => depth -= 2,
                // Tokens that cannot legally occur in a type-argument list, or
                // that would make the scan cross an expression boundary.
                .lt_lt, .lt_lt_eq, .gt_eq, .gt_gt_eq, .l_brace, .r_brace, .semicolon, .eof => return .none,
                else => {},
            }
            if (depth <= 0) {
                if (depth != 0) return .none; // `>>` overshot: not a turbofish
                var k = j + 1;
                while (k < self.toks.len and self.toks[k].tag == .newline) k += 1;
                if (k >= self.toks.len) return .none;
                return switch (self.toks[k].tag) {
                    .l_paren => .call,
                    .l_brace => .init,
                    else => .none,
                };
            }
        }
        return .none;
    }

    // ---- diagnostics / spans ----------------------------------------------

    fn errf(self: *Parser, code: []const u8, span: diag.Span, comptime fmt: []const u8, args: anytype) ParseError!void {
        try self.diags.errf(code, span, fmt, args);
    }

    /// Span from `start` to the last consumed token.
    fn sp(self: *const Parser, start: token.Token) diag.Span {
        const last = blk: {
            if (self.pushback != null) {
                break :blk if (self.i > 0) self.toks[self.i - 1] else start;
            }
            break :blk if (self.i > 0) self.toks[self.i - 1] else start;
        };
        return diag.Span.merge(spanOf(start), spanOf(last));
    }

    fn expect(self: *Parser, tag: token.Tag) ParseError!token.Token {
        self.skipNl();
        if (self.at(tag)) return self.advance();
        try self.errf("E0104", spanOf(self.cur()), "expected {s}, found '{s}'", .{ tagDesc(tag), describe(self.cur()) });
        return error.ParseError;
    }

    fn expectIdent(self: *Parser, what: []const u8) ParseError![]const u8 {
        self.skipNl();
        const t = self.cur();
        if (t.tag == .ident) {
            self.bump();
            return t.text;
        }
        try self.errf("E0104", spanOf(t), "expected {s}, found '{s}'", .{ what, describe(t) });
        return error.ParseError;
    }

    fn expectLt(self: *Parser) ParseError!void {
        self.skipNl();
        if (self.at(.lt)) {
            self.bump();
            return;
        }
        try self.errf("E0104", spanOf(self.cur()), "expected '<', found '{s}'", .{describe(self.cur())});
        return error.ParseError;
    }

    /// Consume one `>` of a type-argument list, splitting `>>`, `>=`, `>>=` as
    /// needed (nested generics such as `Map<str, List<i32>>`).
    fn expectTypeGt(self: *Parser) ParseError!void {
        self.skipNl();
        if (self.pending_gt > 0) {
            self.pending_gt -= 1;
            return;
        }
        const t = self.cur();
        switch (t.tag) {
            .gt => self.bump(),
            .gt_gt => {
                self.bump();
                self.pending_gt = 1;
            },
            .gt_eq => {
                self.bump();
                self.pushback = .{ .tag = .eq, .text = t.text[1..2], .line = t.line, .col = t.col + 1, .offset = t.offset + 1 };
            },
            .gt_gt_eq => {
                self.bump();
                self.pending_gt = 1;
                self.pushback = .{ .tag = .eq, .text = t.text[2..3], .line = t.line, .col = t.col + 2, .offset = t.offset + 2 };
            },
            else => {
                try self.errf("E0104", spanOf(t), "expected '>', found '{s}'", .{describe(t)});
                return error.ParseError;
            },
        }
    }

    // ---- node constructors -------------------------------------------------

    fn mkExpr(self: *Parser, node: ast.Expr) ParseError!*ast.Expr {
        const p = try self.alloc.create(ast.Expr);
        p.* = node;
        return p;
    }

    fn mkStmt(self: *Parser, node: ast.Stmt) ParseError!*ast.Stmt {
        const p = try self.alloc.create(ast.Stmt);
        p.* = node;
        return p;
    }

    fn mkType(self: *Parser, node: ast.TypeRef) ParseError!*ast.TypeRef {
        const p = try self.alloc.create(ast.TypeRef);
        p.* = node;
        return p;
    }

    // -----------------------------------------------------------------------
    // Compilation unit
    // -----------------------------------------------------------------------

    fn parseUnit(self: *Parser) ParseError!ast.File {
        const start = self.cur();
        var imports = std.ArrayList(ast.ImportDecl).init(self.alloc);
        var items = std.ArrayList(ast.Item).init(self.alloc);
        var module_name: []const u8 = "";
        var is_unsafe = false;

        // `#![attr]` file attributes (only at the top).
        while (self.at(.hash)) {
            const save = self.i;
            self.bump(); // '#'
            if (!self.at(.bang)) {
                self.i = save;
                break;
            }
            self.bump(); // '!'
            if (!self.at(.l_bracket)) {
                try self.errf("E0104", spanOf(self.cur()), "expected '[' after '#!' in file attribute", .{});
                self.recoverToItemBoundary();
                continue;
            }
            self.bump(); // '['
            if (self.at(.kw_unsafe) or (self.at(.ident) and std.mem.eql(u8, self.cur().text, "unsafe"))) {
                is_unsafe = true;
            }
            var depth: usize = 1;
            while (!self.at(.eof)) {
                if (self.at(.l_bracket)) depth += 1;
                if (self.at(.r_bracket)) {
                    depth -= 1;
                    self.bump();
                    if (depth == 0) break;
                    continue;
                }
                self.bump();
            }
            self.skipNl();
        }

        // Preamble: `module` and `import` declarations.
        while (!self.at(.eof)) {
            self.skipNl();
            if (self.at(.eof)) break;
            if (self.at(.kw_module)) {
                const save = self.i;
                self.bump();
                module_name = self.parseDottedName() catch {
                    self.recoverToItemBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try self.endTopLevel(true, "module declaration");
                continue;
            }
            if (self.at(.kw_import)) {
                const save = self.i;
                const imp = self.parseImport() catch {
                    self.recoverToItemBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try imports.append(imp);
                try self.endTopLevel(true, "import declaration");
                continue;
            }
            break;
        }

        // Items.
        while (!self.at(.eof)) {
            self.skipNl();
            if (self.at(.eof)) break;
            if (self.at(.kw_import)) {
                const save = self.i;
                const imp = self.parseImport() catch {
                    self.recoverToItemBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try imports.append(imp);
                try self.endTopLevel(true, "import declaration");
                continue;
            }
            const save = self.i;
            const item = self.parseItem() catch {
                self.recoverToItemBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            try items.append(item);
            try self.endTopLevel(itemNeedsSemicolon(item), itemTerminatorName(item));
        }

        return ast.File{
            .module = module_name,
            .is_unsafe = is_unsafe,
            .imports = try imports.toOwnedSlice(),
            .items = try items.toOwnedSlice(),
            .span = self.sp(start),
        };
    }

    /// Terminator after a top-level declaration. `;` is mandatory for
    /// statement-like declarations (`module`/`import`/`const` and body-less
    /// `fn` signatures); items ending in `}` take one optional `;`, which is
    /// accepted and ignored. On a missing `;` the next token is *not* consumed
    /// so the following declaration can still be parsed.
    fn endTopLevel(self: *Parser, require_semi: bool, what: []const u8) ParseError!void {
        self.skipNl();
        if (self.at(.semicolon)) {
            self.bump();
            return;
        }
        if (!require_semi) return;
        try self.errf("E0104", spanOf(self.cur()), "expected ';' after {s}", .{what});
        try self.diags.noteHere(spanOf(self.cur()), "Z declarations must end with ';' (RFC-0001 / ADR-0004)", .{});
    }

    fn parseDottedName(self: *Parser) ParseError![]const u8 {
        self.skipNl();
        if (self.cur().tag != .ident) {
            try self.errf("E0104", spanOf(self.cur()), "expected name, found '{s}'", .{describe(self.cur())});
            return error.ParseError;
        }
        var buf = std.ArrayList(u8).init(self.alloc);
        try buf.appendSlice(self.advance().text);
        while (self.at(.dot) and self.peekRaw(1).tag == .ident) {
            self.bump();
            try buf.append('.');
            try buf.appendSlice(self.advance().text);
        }
        return buf.toOwnedSlice();
    }

    fn parseImport(self: *Parser) ParseError!ast.ImportDecl {
        const start = self.advance(); // `import`
        const module = try self.parseDottedName();
        var alias: ?[]const u8 = null;
        if (self.eat(.kw_as)) alias = try self.expectIdent("import alias");
        return .{ .module = module, .alias = alias, .span = self.sp(start) };
    }

    // -----------------------------------------------------------------------
    // Items
    // -----------------------------------------------------------------------

    fn parseAttrs(self: *Parser) ParseError![]const []const u8 {
        var list = std.ArrayList([]const u8).init(self.alloc);
        while (self.at(.hash)) {
            const save = self.i;
            self.bump(); // '#'
            if (!self.at(.l_bracket)) {
                self.i = save;
                break;
            }
            self.bump(); // '['
            self.skipNl();
            var name: []const u8 = "";
            const t = self.cur();
            if (t.tag == .ident or t.tag.isKeyword()) {
                name = t.text;
                self.bump();
            } else {
                try self.errf("E0104", spanOf(t), "expected attribute name, found '{s}'", .{describe(t)});
            }
            // Skip attribute arguments up to the matching `]`.
            var depth: usize = 1;
            while (depth > 0 and !self.at(.eof)) {
                if (self.at(.l_bracket)) depth += 1;
                if (self.at(.r_bracket)) {
                    depth -= 1;
                    self.bump();
                    continue;
                }
                self.bump();
            }
            try list.append(name);
            self.skipNl();
        }
        return list.toOwnedSlice();
    }

    fn parseItem(self: *Parser) ParseError!ast.Item {
        const start = self.cur();
        const attrs = try self.parseAttrs();
        var pub_ = false;
        if (self.eat(.kw_pub)) pub_ = true;
        const visibility = visOf(pub_);
        if (self.at(.kw_extern)) {
            self.bump();
            if (!self.at(.kw_fn)) {
                try self.errf("E0104", spanOf(self.cur()), "expected 'fn' after 'extern', found '{s}'", .{describe(self.cur())});
                return error.ParseError;
            }
            return .{ .fn_decl = try self.parseFnDecl(start, visibility, true, attrs, false) };
        }
        // Contextual keyword `error` (not in token.zig): a top-level
        // `error Name {` introduces a concrete error set (RFC-0002).
        if (self.isErrorSetDeclStart()) {
            return .{ .error_set_decl = try self.parseErrorSetDecl(start, visibility) };
        }
        // M3-35: `shared class C` / `shared struct S` declaration modifier.
        // Only consume `shared` when an aggregate declaration actually follows.
        var is_shared = false;
        if (self.at(.kw_shared) and
            (self.peekRaw(1).tag == .kw_class or self.peekRaw(1).tag == .kw_struct))
        {
            is_shared = true;
            self.bump(); // `shared`
        }
        switch (self.cur().tag) {
            .kw_fn => return .{ .fn_decl = try self.parseFnDecl(start, visibility, false, attrs, true) },
            .kw_struct, .kw_class => return .{ .struct_decl = try self.parseStructDecl(start, visibility, is_shared) },
            .kw_enum => return .{ .enum_decl = try self.parseEnumDecl(start, visibility) },
            .kw_interface => return .{ .interface_decl = try self.parseInterfaceDecl(start, visibility) },
            .kw_impl => return .{ .impl_decl = try self.parseImplDecl(start) },
            .kw_const => return .{ .const_decl = try self.parseConstDecl(start, visibility) },
            else => {
                try self.errf("E0104", spanOf(self.cur()), "expected top-level declaration (fn/struct/class/enum/interface/impl/const), found '{s}'", .{describe(self.cur())});
                return error.ParseError;
            },
        }
    }

    fn parseFnDecl(
        self: *Parser,
        start: token.Token,
        visibility: ast.Visibility,
        is_extern: bool,
        attrs: []const []const u8,
        body_required: bool,
    ) ParseError!*ast.FnDecl {
        _ = try self.expect(.kw_fn);
        const name = try self.expectIdent("function name");
        var generics: []const ast.GenericParam = &.{};
        if (self.at(.lt)) generics = try self.parseGenericParams();
        const params = try self.parseParams();
        var ret: ?*ast.TypeRef = null;
        if (self.eat(.arrow)) ret = try self.parseType();
        var body: ?*ast.Block = null;
        self.skipNl(); // newlines are trivia at top level / in blocks
        if (self.at(.l_brace)) {
            body = try self.parseBlock();
        } else if (body_required) {
            try self.errf("E0104", spanOf(self.cur()), "expected function body '{{', found '{s}'", .{describe(self.cur())});
            return error.ParseError;
        }
        const decl = try self.alloc.create(ast.FnDecl);
        decl.* = .{
            .name = name,
            .params = params,
            .ret = ret,
            .body = body,
            .visibility = visibility,
            .generics = generics,
            .is_extern = is_extern,
            .attrs = attrs,
            .span = self.sp(start),
        };
        return decl;
    }

    fn parseGenericParams(self: *Parser) ParseError![]const ast.GenericParam {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        try self.expectLt();
        var list = std.ArrayList(ast.GenericParam).init(self.alloc);
        while (true) {
            self.skipNl();
            // RFC-0015: `comptime N: usize` marks a value parameter.
            const is_comptime = self.eat(.kw_comptime);
            const name = try self.expectIdent(if (is_comptime) "comptime parameter name" else "generic parameter name");
            var constraints = std.ArrayList([]const u8).init(self.alloc);
            if (self.eat(.colon)) {
                // For `comptime N: usize` the value type (`usize`) is stored in
                // `constraints[0]`; the checker validates it is `usize`.
                try constraints.append(try self.expectIdent("generic constraint name"));
                while (self.eat(.plus)) try constraints.append(try self.expectIdent("generic constraint name"));
            }
            try list.append(.{
                .name = name,
                .constraints = try constraints.toOwnedSlice(),
                .is_comptime = is_comptime,
            });
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        try self.expectTypeGt();
        return list.toOwnedSlice();
    }

    fn parseParams(self: *Parser) ParseError![]const ast.Param {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        _ = try self.expect(.l_paren);
        var list = std.ArrayList(ast.Param).init(self.alloc);
        while (true) {
            self.skipNl();
            if (self.at(.r_paren)) break;
            const start = self.cur();
            const is_mut = self.eat(.kw_mut);
            var name: []const u8 = "";
            var is_self = false;
            if (self.at(.kw_self)) {
                is_self = true;
                name = "self";
                self.bump();
            } else {
                name = try self.expectIdent("parameter name");
            }
            _ = try self.expect(.colon);
            const ty = try self.parseType();
            try list.append(.{
                .name = name,
                .ty = ty,
                .is_mut = is_mut,
                .is_self = is_self,
                .span = self.sp(start),
            });
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        _ = try self.expect(.r_paren);
        return list.toOwnedSlice();
    }

    fn parseStructDecl(
        self: *Parser,
        start: token.Token,
        visibility: ast.Visibility,
        is_shared: bool,
    ) ParseError!*ast.StructDecl {
        const kind_tok = self.advance(); // `struct` / `class`
        const kind: ast.AggregateKind = if (kind_tok.tag == .kw_class) .class else .struct_;
        const name = try self.expectIdent("struct/class name");
        var generics: []const ast.GenericParam = &.{};
        if (self.at(.lt)) generics = try self.parseGenericParams();
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        var fields = std.ArrayList(ast.FieldDecl).init(self.alloc);
        var methods = std.ArrayList(*ast.FnDecl).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const member_start = self.cur();
            const member_vis = if (self.eat(.kw_pub)) ast.Visibility.public else ast.Visibility.private;
            if (self.at(.kw_fn)) {
                const f = self.parseFnDecl(member_start, member_vis, false, &.{}, true) catch {
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try methods.append(f);
            } else if (self.at(.ident)) {
                const fname = self.advance().text;
                if (!self.at(.colon)) {
                    try self.errf("E0104", spanOf(self.cur()), "expected ':' after field name '{s}'", .{fname});
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                }
                self.bump(); // ':'
                const ty = self.parseType() catch {
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try fields.append(.{ .name = fname, .ty = ty, .visibility = member_vis, .span = self.sp(member_start) });
            } else {
                try self.errf("E0104", spanOf(self.cur()), "expected field or method in struct body, found '{s}'", .{describe(self.cur())});
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            }
            self.finishMember();
            if (self.i == save) self.bump();
        }
        _ = try self.expect(.r_brace);
        const decl = try self.alloc.create(ast.StructDecl);
        decl.* = .{
            .kind = kind,
            .name = name,
            .visibility = visibility,
            .generics = generics,
            .fields = try fields.toOwnedSlice(),
            .methods = try methods.toOwnedSlice(),
            .span = self.sp(start),
            .is_shared = is_shared,
        };
        return decl;
    }

    fn parseEnumDecl(self: *Parser, start: token.Token, visibility: ast.Visibility) ParseError!*ast.EnumDecl {
        self.bump(); // `enum`
        const name = try self.expectIdent("enum name");
        // Generic enums (`enum Maybe<T> { none, some(T) }`) are supported since
        // contract v1.6 / RFC-0005; variant payloads may reference the params.
        var generics: []const ast.GenericParam = &.{};
        if (self.at(.lt)) generics = try self.parseGenericParams();
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        var variants = std.ArrayList(ast.EnumVariant).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const vstart = self.cur();
            const vname = self.expectIdent("enum variant name") catch {
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            var payload: ?*ast.TypeRef = null;
            if (self.at(.l_paren)) {
                self.bump();
                payload = self.parseType() catch {
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                _ = try self.expect(.r_paren);
            }
            try variants.append(.{ .name = vname, .payload = payload, .span = self.sp(vstart) });
            self.finishMember();
            if (self.i == save) self.bump();
        }
        _ = try self.expect(.r_brace);
        const decl = try self.alloc.create(ast.EnumDecl);
        decl.* = .{
            .name = name,
            .visibility = visibility,
            .generics = generics,
            .variants = try variants.toOwnedSlice(),
            .span = self.sp(start),
        };
        return decl;
    }

    fn parseInterfaceDecl(self: *Parser, start: token.Token, visibility: ast.Visibility) ParseError!*ast.InterfaceDecl {
        self.bump(); // `interface`
        const name = try self.expectIdent("interface name");
        // RFC-0019 / contract v2.1: `interface Container<T, comptime N: usize>`.
        var generics: []const ast.GenericParam = &.{};
        if (self.at(.lt)) generics = try self.parseGenericParams();
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        var methods = std.ArrayList(*ast.FnDecl).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const member_start = self.cur();
            _ = self.eat(.kw_pub);
            if (self.at(.kw_fn)) {
                const f = self.parseFnDecl(member_start, .public, false, &.{}, false) catch {
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try methods.append(f);
                if (f.body == null) {
                    // Interface method signatures are `;`-terminated (RFC-0001).
                    self.skipNl();
                    if (!self.eat(.semicolon)) {
                        try self.errf("E0104", spanOf(self.cur()), "expected ';' after interface method signature", .{});
                        try self.diags.noteHere(spanOf(self.cur()), "Z interface method signatures must end with ';' (RFC-0001 / ADR-0004)", .{});
                        self.recoverToMemberBoundary();
                    }
                    if (self.i == save) self.bump();
                    continue;
                }
            } else {
                try self.errf("E0104", spanOf(self.cur()), "expected 'fn' in interface body, found '{s}'", .{describe(self.cur())});
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            }
            self.finishMember();
            if (self.i == save) self.bump();
        }
        _ = try self.expect(.r_brace);
        const decl = try self.alloc.create(ast.InterfaceDecl);
        decl.* = .{
            .name = name,
            .visibility = visibility,
            .generics = generics,
            .methods = try methods.toOwnedSlice(),
            .span = self.sp(start),
        };
        return decl;
    }

    fn parseImplDecl(self: *Parser, start: token.Token) ParseError!*ast.ImplDecl {
        self.bump(); // `impl`
        const iface = try self.expectIdent("interface name");
        // RFC-0019: optional type arguments on both the interface and target
        // (`impl Container<i32> for Box<i32>`); the old argument-less form stays
        // valid (`impl Shape for Point`).
        var interface_args: []const *ast.TypeRef = &.{};
        if (self.at(.lt)) interface_args = try self.parseTypeArgs();
        _ = try self.expect(.kw_for);
        const target = try self.expectIdent("target type name");
        var target_args: []const *ast.TypeRef = &.{};
        if (self.at(.lt)) target_args = try self.parseTypeArgs();
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        var methods = std.ArrayList(*ast.FnDecl).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const member_start = self.cur();
            _ = self.eat(.kw_pub);
            if (self.at(.kw_fn)) {
                const f = self.parseFnDecl(member_start, .public, false, &.{}, true) catch {
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
                try methods.append(f);
            } else {
                try self.errf("E0104", spanOf(self.cur()), "expected 'fn' in impl body, found '{s}'", .{describe(self.cur())});
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            }
            self.finishMember();
            if (self.i == save) self.bump();
        }
        _ = try self.expect(.r_brace);
        const decl = try self.alloc.create(ast.ImplDecl);
        decl.* = .{
            .interface = iface,
            .interface_args = interface_args,
            .target = target,
            .target_args = target_args,
            .methods = try methods.toOwnedSlice(),
            .span = self.sp(start),
        };
        return decl;
    }

    fn parseConstDecl(self: *Parser, start: token.Token, visibility: ast.Visibility) ParseError!*ast.ConstDecl {
        self.bump(); // `const`
        const name = try self.expectIdent("constant name");
        var ty: ?*ast.TypeRef = null;
        if (self.eat(.colon)) ty = try self.parseType();
        _ = try self.expect(.eq);
        const value = try self.parseExpr();
        const decl = try self.alloc.create(ast.ConstDecl);
        decl.* = .{
            .name = name,
            .ty = ty,
            .value = value,
            .visibility = visibility,
            .span = self.sp(start),
        };
        return decl;
    }

    /// True when the cursor is on a top-level `error Name {` (RFC-0002).
    /// `error` is deliberately not a token keyword: it keeps working as an
    /// ordinary identifier everywhere else.
    fn isErrorSetDeclStart(self: *const Parser) bool {
        if (self.cur().tag != .ident or !std.mem.eql(u8, self.cur().text, "error")) return false;
        var n: usize = 1;
        while (self.peekRaw(n).tag == .newline) n += 1; // layout trivia
        if (self.peekRaw(n).tag != .ident) return false;
        n += 1;
        while (self.peekRaw(n).tag == .newline) n += 1;
        return self.peekRaw(n).tag == .l_brace;
    }

    /// `error Name { variant, ... }` — concrete error set (RFC-0002).
    /// Variants are comma- or newline-separated (trailing comma allowed) and
    /// carry no payload in M2-1. An empty set is accepted at parse level.
    fn parseErrorSetDecl(self: *Parser, start: token.Token, visibility: ast.Visibility) ParseError!*ast.ErrorSetDecl {
        self.bump(); // contextual `error`
        const name = try self.expectIdent("error set name");
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false; // newlines separate variants (like `enum`)
        defer self.nl_trivia = old;
        var variants = std.ArrayList(ast.ErrorVariant).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const vstart = self.cur();
            const vname = self.expectIdent("error variant name") catch {
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            // RFC-0003: optional payload type (`not_found: i32`).
            var payload: ?*ast.TypeRef = null;
            if (self.eat(.colon)) {
                payload = self.parseType() catch {
                    try self.errf("E0104", spanOf(self.cur()), "expected payload type after ':' for error variant '{s}'", .{vname});
                    self.recoverToMemberBoundary();
                    if (self.i == save) self.bump();
                    continue;
                };
            }
            try variants.append(.{ .name = vname, .payload = payload, .span = self.sp(vstart) });
            self.finishMember();
            if (self.i == save) self.bump();
        }
        _ = try self.expect(.r_brace);
        const decl = try self.alloc.create(ast.ErrorSetDecl);
        decl.* = .{
            .name = name,
            .variants = try variants.toOwnedSlice(),
            .visibility = visibility,
            .span = self.sp(start),
        };
        return decl;
    }

    // -----------------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------------

    fn parseType(self: *Parser) ParseError!*ast.TypeRef {
        self.skipNl();
        const t = self.cur();
        switch (t.tag) {
            .l_bracket => {
                const old = self.nl_trivia;
                self.nl_trivia = true;
                defer self.nl_trivia = old;
                self.bump(); // '['
                self.skipNl();
                if (self.at(.star)) {
                    self.bump();
                    _ = try self.expect(.r_bracket);
                    const elem = try self.parseType();
                    return self.mkType(.{ .many_ptr = elem });
                }
                if (self.at(.r_bracket)) {
                    self.bump();
                    const elem = try self.parseType();
                    return self.mkType(.{ .slice = elem });
                }
                if (self.at(.ident) and std.mem.eql(u8, self.cur().text, "_")) {
                    self.bump();
                    _ = try self.expect(.r_bracket);
                    const elem = try self.parseType();
                    return self.mkType(.{ .inferred_array = elem });
                }
                if (self.at(.int_lit)) {
                    const len_tok = self.advance();
                    const len = try self.parseUIntLiteral(len_tok, "array length");
                    _ = try self.expect(.r_bracket);
                    const elem = try self.parseType();
                    return self.mkType(.{ .array = .{ .len = len, .elem = elem } });
                }
                if (self.at(.ident)) {
                    // RFC-0015: `[N]T` where N is a `comptime` value parameter.
                    const name = self.advance().text;
                    _ = try self.expect(.r_bracket);
                    const elem = try self.parseType();
                    return self.mkType(.{ .array_param = .{ .name = name, .elem = elem } });
                }
                try self.errf("E0104", spanOf(self.cur()), "expected array length, '_', '*', or ']' in type, found '{s}'", .{describe(self.cur())});
                return error.ParseError;
            },
            .question => {
                self.bump();
                const child = try self.parseType();
                return self.mkType(.{ .optional = child });
            },
            .bang => {
                self.bump();
                const child = try self.parseType();
                return self.mkType(.{ .error_union = child });
            },
            .amp => {
                self.bump();
                const mutable = self.eat(.kw_mut);
                const child = try self.parseType();
                return self.mkType(.{ .ptr = .{ .child = child, .mutable = mutable } });
            },
            .star => {
                self.bump();
                const mutable = self.eat(.kw_mut);
                const child = try self.parseType();
                return self.mkType(.{ .raw_ptr = .{ .child = child, .mutable = mutable } });
            },
            .kw_fn => {
                self.bump();
                const old = self.nl_trivia;
                self.nl_trivia = true;
                defer self.nl_trivia = old;
                _ = try self.expect(.l_paren);
                var params = std.ArrayList(*ast.TypeRef).init(self.alloc);
                while (true) {
                    self.skipNl();
                    if (self.at(.r_paren)) break;
                    try params.append(try self.parseType());
                    self.skipNl();
                    if (self.eat(.comma)) continue;
                    break;
                }
                _ = try self.expect(.r_paren);
                var ret: ?*ast.TypeRef = null;
                if (self.eat(.arrow)) ret = try self.parseType();
                return self.mkType(.{ .func = .{ .params = try params.toOwnedSlice(), .ret = ret } });
            },
            .kw_shared => {
                // M3-35 `shared Foo`: consume the modifier only when a named
                // type start follows; otherwise fall back to the ordinary type
                // name "shared" (backward compatibility).
                const nxt = self.peekRaw(1);
                const starts_named = nxt.tag == .ident or nxt.tag == .kw_self_type or nxt.tag == .kw_dyn;
                if (!starts_named) {
                    self.bump();
                    return self.mkType(.{ .named = .{ .name = "shared" } });
                }
                self.bump(); // `shared`
                const child = try self.parseType();
                return switch (child.*) {
                    .named => |n| self.mkType(.{
                        .named = .{ .name = n.name, .args = n.args, .shared = true },
                    }),
                    else => child, // defensive; named-type starts above always yield `.named`
                };
            },
            .kw_self_type => {
                self.bump();
                return self.mkType(.{ .named = .{ .name = "Self" } });
            },
            .kw_dyn => {
                // `dyn Shape` / `dyn Container<i32>` (RFC-0019): keep the
                // `"dyn "` prefix in the name, carry any type arguments in
                // `named.args` so instantiation substitutes them normally.
                self.bump();
                const inner = try self.parseType();
                const inner_name: []const u8 = switch (inner.*) {
                    .named => |n| n.name,
                    else => "<type>",
                };
                const inner_args: []const *ast.TypeRef = switch (inner.*) {
                    .named => |n| n.args,
                    else => &.{},
                };
                const full = try std.fmt.allocPrint(self.alloc, "dyn {s}", .{inner_name});
                return self.mkType(.{ .named = .{ .name = full, .args = inner_args } });
            },
            .ident => {
                var name = self.advance().text;
                while (self.at(.dot) and self.peekRaw(1).tag == .ident) {
                    self.bump();
                    const part = self.advance().text;
                    name = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ name, part });
                }
                // `Set!T` — concrete error-set union (RFC-0002). The bare
                // prefix form `!T` is handled by the `.bang` branch above and
                // stays `.error_union` (inferred error set). When newlines are
                // layout trivia, `Set` and `!` may be split across lines; only
                // consume such newlines when a `!` really follows, so that a
                // newline acting as a member-list separator is left intact.
                var is_set_union = self.at(.bang);
                if (!is_set_union and self.nl_trivia and self.at(.newline)) {
                    var n: usize = 1;
                    while (self.peekRaw(n).tag == .newline) n += 1;
                    if (self.peekRaw(n).tag == .bang) {
                        while (self.at(.newline)) self.bump();
                        is_set_union = true;
                    }
                }
                if (is_set_union) {
                    self.bump(); // '!'
                    const payload = try self.parseType();
                    return self.mkType(.{ .error_set_union = .{ .set = name, .payload = payload } });
                }
                var args: []const *ast.TypeRef = &.{};
                if (self.at(.lt)) args = try self.parseTypeArgs();
                return self.mkType(.{ .named = .{ .name = name, .args = args } });
            },
            else => {
                try self.errf("E0104", spanOf(t), "expected type, found '{s}'", .{describe(t)});
                return error.ParseError;
            },
        }
    }

    fn parseTypeArgs(self: *Parser) ParseError![]const *ast.TypeRef {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        try self.expectLt();
        var args = std.ArrayList(*ast.TypeRef).init(self.alloc);
        while (true) {
            self.skipNl();
            if (self.pending_gt > 0 or self.at(.gt) or self.at(.gt_gt) or self.at(.gt_eq) or self.at(.gt_gt_eq)) break;
            if (self.at(.int_lit)) {
                // RFC-0015: integer literal value argument (`Buf<i32, 4>`).
                const lit_tok = self.advance();
                const value = try self.parseUIntLiteral(lit_tok, "type argument");
                try args.append(try self.mkType(.{ .int_lit = value }));
            } else {
                try args.append(try self.parseType());
            }
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        try self.expectTypeGt();
        return args.toOwnedSlice();
    }

    fn parseUIntLiteral(self: *Parser, t: token.Token, comptime what: []const u8) ParseError!u64 {
        var buf: [72]u8 = undefined;
        const nt = try self.numericText(t, &buf);
        return std.fmt.parseInt(u64, nt.digits, nt.base) catch {
            try self.errf("E0103", spanOf(t), "{s} literal is out of range or malformed", .{what});
            return error.ParseError;
        };
    }

    const NumText = struct { digits: []const u8, base: u8 };

    fn numericText(self: *Parser, t: token.Token, buf: *[72]u8) ParseError!NumText {
        var n: usize = 0;
        for (t.text) |c| {
            if (c == '_') continue;
            if (n >= buf.len) {
                try self.errf("E0103", spanOf(t), "numeric literal is too long", .{});
                return error.ParseError;
            }
            buf[n] = c;
            n += 1;
        }
        var s: []const u8 = buf[0..n];
        var base: u8 = 10;
        if (s.len >= 2 and s[0] == '0') {
            switch (s[1]) {
                'x', 'X' => {
                    base = 16;
                    s = s[2..];
                },
                'b', 'B' => {
                    base = 2;
                    s = s[2..];
                },
                'o', 'O' => {
                    base = 8;
                    s = s[2..];
                },
                else => {},
            }
        }
        return .{ .digits = s, .base = base };
    }

    // -----------------------------------------------------------------------
    // Statements & blocks
    // -----------------------------------------------------------------------

    fn parseBlock(self: *Parser) ParseError!*ast.Block {
        const start = self.cur();
        // Inside a block statements are `;`-terminated, so newlines are trivia.
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        _ = try self.expect(.l_brace);
        var stmts = std.ArrayList(*ast.Stmt).init(self.alloc);
        var tail: ?*ast.Expr = null;
        var last_is_tail_candidate = false;
        while (true) {
            // Newlines are trivia; stray `;` are empty statements (no AST node).
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const stmt = self.parseStatement() catch {
                self.recoverToStmtBoundary();
                last_is_tail_candidate = false;
                if (self.i == save) self.bump();
                continue;
            };
            const had_semicolon = try self.finishStatement(stmt);
            try stmts.append(stmt);
            last_is_tail_candidate = !had_semicolon;
            if (self.i == save) self.bump();
        }
        // Block tail: last expression statement that was not terminated by `;`.
        if (last_is_tail_candidate and stmts.items.len > 0) {
            const last = stmts.items[stmts.items.len - 1];
            if (last.* == .expr_stmt) {
                tail = last.expr_stmt.expr;
                _ = stmts.pop();
            }
        }
        const block_span = self.sp(start);
        _ = try self.expect(.r_brace);
        const p = try self.alloc.create(ast.Block);
        p.* = .{ .stmts = try stmts.toOwnedSlice(), .tail = tail, .span = block_span };
        return p;
    }

    /// End-of-statement validation (strict M1.1, RFC-0001 / ADR-0004):
    ///  * statement-like statements (`let`/`var`/expr/assign/`return`/`break`/
    ///    `continue`/`defer expr`) must be followed by `;`, else `E0104`;
    ///  * block-like statements end at `}` and need no `;` (one optional `;`
    ///    is swallowed);
    ///  * a trailing expression statement directly before `}` is a tail
    ///    expression and needs no `;`.
    /// Returns true when a `;` was consumed, i.e. when the statement is *not* a
    /// tail-expression candidate.
    fn finishStatement(self: *Parser, stmt: *ast.Stmt) ParseError!bool {
        self.skipNl();
        if (isBlockLikeStmt(stmt)) {
            if (self.at(.semicolon)) {
                self.bump();
                return true;
            }
            return false;
        }
        // Trailing expression directly before the closing brace: tail expression.
        if (stmt.* == .expr_stmt and (self.at(.r_brace) or self.at(.eof))) return false;
        if (self.at(.semicolon)) {
            self.bump();
            return true;
        }
        try self.errf("E0104", spanOf(self.cur()), "expected ';' after statement", .{});
        try self.diags.noteHere(spanOf(self.cur()), "Z statements must end with ';' (RFC-0001 / ADR-0004)", .{});
        self.recoverToStmtBoundary();
        return true;
    }

    fn finishMember(self: *Parser) void {
        if (self.eat(.comma)) return;
        if (self.eat(.semicolon)) return;
        if (self.at(.newline)) {
            self.bump();
            return;
        }
        if (self.at(.r_brace) or self.at(.eof)) return;
        self.errf("E0104", spanOf(self.cur()), "expected newline, ',' or '}}' after member, found '{s}'", .{describe(self.cur())}) catch {};
        self.recoverToMemberBoundary();
    }

    fn parseStatement(self: *Parser) ParseError!*ast.Stmt {
        self.skipNl();
        const t = self.cur();
        switch (t.tag) {
            .kw_let, .kw_var => return self.parseLetStmt(),
            .kw_return => {
                self.bump();
                self.skipNl();
                var value: ?*ast.Expr = null;
                if (!self.atStatementEnd()) value = try self.parseExpr();
                return self.mkStmt(.{ .return_stmt = .{ .value = value, .span = self.sp(t) } });
            },
            .kw_break => {
                self.bump();
                return self.mkStmt(.{ .break_stmt = .{ .span = spanOf(t) } });
            },
            .kw_continue => {
                self.bump();
                return self.mkStmt(.{ .continue_stmt = .{ .span = spanOf(t) } });
            },
            .kw_defer => {
                self.bump();
                const inner = try self.parseStatement();
                return self.mkStmt(.{ .defer_stmt = .{ .body = inner, .span = self.sp(t) } });
            },
            .kw_spawn, .kw_detach => return self.parseSpawnStmt(),
            .kw_while => return self.parseWhileStmt(),
            .kw_for => return self.parseForStmt(),
            .l_brace => {
                const blk = try self.parseBlock();
                return self.mkStmt(.{ .block_stmt = .{ .block = blk, .span = blk.span } });
            },
            else => {
                const expr = try self.parseExpr();
                if (assignOpOf(self.cur())) |op| {
                    self.bump();
                    const value = try self.parseExpr();
                    return self.mkStmt(.{
                        .assign = .{
                            .target = expr,
                            .op = op,
                            .value = value,
                            .span = diag.Span.merge(ast.exprSpan(expr), ast.exprSpan(value)),
                        },
                    });
                }
                return self.mkStmt(.{ .expr_stmt = .{ .expr = expr, .span = ast.exprSpan(expr) } });
            },
        }
    }

    fn atStatementEnd(self: *const Parser) bool {
        return switch (self.cur().tag) {
            .semicolon, .r_brace, .eof => true,
            else => false,
        };
    }

    fn parseLetStmt(self: *Parser) ParseError!*ast.Stmt {
        const start = self.advance(); // `let` / `var`
        const is_var = start.tag == .kw_var;
        const name = try self.expectIdent(if (is_var) "variable name" else "binding name");
        var ty: ?*ast.TypeRef = null;
        if (self.eat(.colon)) ty = try self.parseType();
        var init: ?*ast.Expr = null;
        if (self.eat(.eq)) {
            self.skipNl();
            init = try self.parseExpr();
        }
        return self.mkStmt(.{
            .let_decl = .{
                .name = name,
                .ty = ty,
                .init = init,
                .is_var = is_var,
                .span = self.sp(start),
            },
        });
    }

    /// `spawn f(args);` / `detach f(args);` — structured concurrency v1
    /// (RFC-0009, M2-9a). The callee is the full call expression; a non-call
    /// target is *not* a parse error (checker reports E0713, contract v1.9).
    /// Both forms are ordinary statements and therefore require a `;`.
    fn parseSpawnStmt(self: *Parser) ParseError!*ast.Stmt {
        const start = self.advance(); // `spawn` / `detach`
        const detach = start.tag == .kw_detach;
        self.skipNl();
        if (self.atStatementEnd()) {
            try self.errf("E0104", spanOf(self.cur()), "expected a call expression after '{s}', found '{s}'", .{ start.text, describe(self.cur()) });
            return error.ParseError;
        }
        const callee = try self.parseExpr();
        return self.mkStmt(.{ .spawn_stmt = .{ .callee = callee, .detach = detach, .span = self.sp(start) } });
    }

    fn parseWhileStmt(self: *Parser) ParseError!*ast.Stmt {
        const start = self.advance(); // `while`
        var cond: *ast.Expr = undefined;
        {
            const old = self.nl_trivia;
            self.nl_trivia = true;
            defer self.nl_trivia = old;
            const old_struct = self.allow_struct_init;
            self.allow_struct_init = true;
            defer self.allow_struct_init = old_struct;
            _ = try self.expect(.l_paren);
            cond = try self.parseExpr();
            self.skipNl();
            _ = try self.expect(.r_paren);
        }
        const body = try self.parseBlock();
        return self.mkStmt(.{ .while_stmt = .{ .cond = cond, .body = body, .span = self.sp(start) } });
    }

    fn parseForStmt(self: *Parser) ParseError!*ast.Stmt {
        const start = self.advance(); // `for`
        const binding = try self.expectIdent("loop binding name");
        _ = try self.expect(.kw_in);
        const old_struct = self.allow_struct_init;
        self.allow_struct_init = false;
        const iter = self.parseExpr() catch |e| {
            self.allow_struct_init = old_struct;
            return e;
        };
        self.allow_struct_init = old_struct;
        const body = try self.parseBlock();
        return self.mkStmt(.{
            .for_stmt = .{ .binding = binding, .iter = iter, .body = body, .span = self.sp(start) },
        });
    }

    // -----------------------------------------------------------------------
    // Expressions (precedence climbing, lowest to highest per docs §6)
    // -----------------------------------------------------------------------

    fn parseExpr(self: *Parser) ParseError!*ast.Expr {
        self.skipNl();
        self.block_expr_just_parsed = false;
        return self.parseCatch();
    }

    fn parseCatch(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseOrelse();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.kw_catch)) break;
            self.bump();
            var binding: ?[]const u8 = null;
            if (self.eat(.pipe)) {
                binding = try self.expectIdent("catch error binding");
                _ = try self.expect(.pipe);
            }
            self.skipNl();
            const handler = if (self.at(.l_brace)) blk: {
                const b = try self.parseBlock();
                break :blk try self.mkExpr(.{ .block = b });
            } else try self.parseCatch();
            e = try self.mkExpr(.{
                .catch_expr = .{
                    .operand = e,
                    .binding = binding,
                    .handler = handler,
                    .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(handler)),
                },
            });
        }
        return e;
    }

    fn parseOrelse(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseOr();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.kw_orelse)) break;
            self.bump();
            const rhs = try self.parseOr();
            e = try self.mkExpr(.{
                .orelse_expr = .{ .operand = e, .fallback = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseOr(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseAnd();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.kw_or)) break;
            self.bump();
            const rhs = try self.parseAnd();
            e = try self.mkExpr(.{
                .binary = .{ .op = .or_, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseAnd(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseComparison();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.kw_and)) break;
            self.bump();
            const rhs = try self.parseComparison();
            e = try self.mkExpr(.{
                .binary = .{ .op = .and_, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseComparison(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseBitOr();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            const op: ast.BinaryOp = switch (self.cur().tag) {
                .eq_eq => .eq,
                .bang_eq => .ne,
                .lt => .lt,
                .lt_eq => .le,
                .gt => .gt,
                .gt_eq => .ge,
                else => break,
            };
            self.bump();
            const rhs = try self.parseBitOr();
            e = try self.mkExpr(.{
                .binary = .{ .op = op, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseBitOr(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseBitXor();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.pipe)) break;
            self.bump();
            const rhs = try self.parseBitXor();
            e = try self.mkExpr(.{
                .binary = .{ .op = .bit_or, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseBitXor(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseBitAnd();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.caret)) break;
            self.bump();
            const rhs = try self.parseBitAnd();
            e = try self.mkExpr(.{
                .binary = .{ .op = .bit_xor, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseBitAnd(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseShift();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            if (!self.at(.amp)) break;
            self.bump();
            const rhs = try self.parseShift();
            e = try self.mkExpr(.{
                .binary = .{ .op = .bit_and, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseShift(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseAdd();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            const op: ast.BinaryOp = switch (self.cur().tag) {
                .lt_lt => .shl,
                .gt_gt => .shr,
                else => break,
            };
            self.bump();
            const rhs = try self.parseAdd();
            e = try self.mkExpr(.{
                .binary = .{ .op = op, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseAdd(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseMul();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            const op: ast.BinaryOp = switch (self.cur().tag) {
                .plus => .add,
                .minus => .sub,
                else => break,
            };
            self.bump();
            const rhs = try self.parseMul();
            e = try self.mkExpr(.{
                .binary = .{ .op = op, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseMul(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parseUnary();
        while (true) {
            if (self.block_expr_just_parsed) break;
            self.skipNl();
            const op: ast.BinaryOp = switch (self.cur().tag) {
                .star => .mul,
                .slash => .div,
                .percent => .mod,
                else => break,
            };
            self.bump();
            const rhs = try self.parseUnary();
            e = try self.mkExpr(.{
                .binary = .{ .op = op, .lhs = e, .rhs = rhs, .span = diag.Span.merge(ast.exprSpan(e), ast.exprSpan(rhs)) },
            });
        }
        return e;
    }

    fn parseUnary(self: *Parser) ParseError!*ast.Expr {
        self.skipNl();
        const t = self.cur();
        switch (t.tag) {
            .minus => {
                self.bump();
                const operand = try self.parseUnary();
                return self.mkExpr(.{ .unary = .{ .op = .neg, .operand = operand, .span = diag.Span.merge(spanOf(t), ast.exprSpan(operand)) } });
            },
            .kw_not => {
                self.bump();
                const operand = try self.parseUnary();
                return self.mkExpr(.{ .unary = .{ .op = .not, .operand = operand, .span = diag.Span.merge(spanOf(t), ast.exprSpan(operand)) } });
            },
            .tilde => {
                self.bump();
                const operand = try self.parseUnary();
                return self.mkExpr(.{ .unary = .{ .op = .bit_not, .operand = operand, .span = diag.Span.merge(spanOf(t), ast.exprSpan(operand)) } });
            },
            .amp => {
                self.bump();
                const op: ast.UnaryOp = if (self.eat(.kw_mut)) .addr_of_mut else .addr_of;
                const operand = try self.parseUnary();
                return self.mkExpr(.{ .unary = .{ .op = op, .operand = operand, .span = diag.Span.merge(spanOf(t), ast.exprSpan(operand)) } });
            },
            .star => {
                self.bump();
                const operand = try self.parseUnary();
                return self.mkExpr(.{ .unary = .{ .op = .deref, .operand = operand, .span = diag.Span.merge(spanOf(t), ast.exprSpan(operand)) } });
            },
            .kw_try => return self.parseTryExpr(),
            .kw_async, .kw_await, .kw_detach => {
                try self.errf("E0105", spanOf(t), "'{s}' is not supported in M1", .{t.text});
                self.bump();
                return self.parseUnary();
            },
            else => {},
        }
        const e = try self.parsePostfix();
        if (isBlockLikeExpr(e)) self.block_expr_just_parsed = true;
        return e;
    }

    fn parseTryExpr(self: *Parser) ParseError!*ast.Expr {
        const start = self.advance(); // `try`
        self.skipNl();
        if (self.at(.l_brace)) {
            const blk = try self.parseBlock();
            return self.mkExpr(.{ .try_block = .{ .block = blk, .error_set = null, .span = self.sp(start) } });
        }
        // `try ErrSet { ... }` (error-set form: parsed, semantics deferred to M2)
        if (self.cur().tag == .ident and self.peekRaw(1).tag == .l_brace) {
            const err_set = self.advance().text;
            const blk = try self.parseBlock();
            return self.mkExpr(.{ .try_block = .{ .block = blk, .error_set = err_set, .span = self.sp(start) } });
        }
        const operand = try self.parseUnary();
        return self.mkExpr(.{
            .try_expr = .{ .operand = operand, .span = diag.Span.merge(spanOf(start), ast.exprSpan(operand)) },
        });
    }

    fn parsePostfix(self: *Parser) ParseError!*ast.Expr {
        var e = try self.parsePrimary();
        while (true) {
            // Block-like expressions are self-contained: a following `(`/`[`/`.`
            // starts a new statement, not a call/index/field on the block value.
            // (e.g. `if (c) { }\n(*p).x = 1;` must be two statements.)
            if (isBlockLikeExpr(e)) break;
            self.skipNl();
            switch (self.cur().tag) {
                .dot_question => {
                    const q = self.cur();
                    self.bump();
                    e = try self.mkExpr(.{ .unwrap = .{ .operand = e, .span = diag.Span.merge(ast.exprSpan(e), spanOf(q)) } });
                },
                .dot => {
                    self.bump();
                    const name = try self.expectIdent("field name");
                    e = try self.mkExpr(.{
                        .field = .{ .obj = e, .name = name, .span = diag.Span.merge(ast.exprSpan(e), self.sp(self.toks[self.i - 1])) },
                    });
                },
                .l_paren => {
                    e = try self.finishCall(e, &.{});
                },
                .lt => {
                    // Turbofish / explicit type arguments (RFC-0007).
                    const kind = self.turbofishKind();
                    if (kind == .none) break; // `<` is a comparison operator
                    // Explicit struct init needs a plain type name on the left.
                    if (kind == .init and e.* != .ident) break;
                    const cp = self.checkpoint();
                    const type_args = self.parseTypeArgs() catch {
                        // Malformed type-argument list (RFC-0007 disambiguation
                        // rule 3): keep the reported E0104, restore the position
                        // and fall back to a comparison expression.
                        self.restorePos(cp);
                        break;
                    };
                    if (kind == .init) {
                        e = try self.parseStructInit(ast.exprSpan(e), e.ident.name, type_args);
                        continue;
                    }
                    e = try self.finishCall(e, type_args);
                },
                .l_bracket => {
                    e = try self.parseIndexOrSlice(e);
                },
                .kw_as => {
                    self.bump();
                    const ty = try self.parseType();
                    e = try self.mkExpr(.{
                        .cast = .{ .operand = e, .ty = ty, .span = diag.Span.merge(ast.exprSpan(e), self.sp(self.toks[self.i - 1])) },
                    });
                },
                else => break,
            }
        }
        return e;
    }

    /// Parse `(<args>)` after a callee and build the `call` node (with optional
    /// turbofish `type_args`, RFC-0007).
    fn finishCall(self: *Parser, callee: *ast.Expr, type_args: []const *ast.TypeRef) ParseError!*ast.Expr {
        const args = try self.parseCallArgs();
        var span = ast.exprSpan(callee);
        if (args.len > 0) span = diag.Span.merge(span, ast.exprSpan(args[args.len - 1]));
        return self.mkExpr(.{ .call = .{
            .callee = callee,
            .args = args,
            .type_args = type_args,
            .span = span,
        } });
    }

    fn parseCallArgs(self: *Parser) ParseError![]const *ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        const old_struct = self.allow_struct_init;
        self.allow_struct_init = true;
        defer self.allow_struct_init = old_struct;
        _ = try self.expect(.l_paren);
        var args = std.ArrayList(*ast.Expr).init(self.alloc);
        while (true) {
            self.skipNl();
            if (self.at(.r_paren) or self.at(.eof)) break;
            try args.append(try self.parseExpr());
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        _ = try self.expect(.r_paren);
        return args.toOwnedSlice();
    }

    fn parseIndexOrSlice(self: *Parser, obj: *ast.Expr) ParseError!*ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        const old_struct = self.allow_struct_init;
        self.allow_struct_init = true;
        defer self.allow_struct_init = old_struct;
        _ = try self.expect(.l_bracket);
        self.skipNl();
        if (self.at(.dot_dot)) {
            self.bump();
            var end: ?*ast.Expr = null;
            if (!self.at(.r_bracket)) end = try self.parseExpr();
            _ = try self.expect(.r_bracket);
            return self.mkExpr(.{
                .slice_expr = .{
                    .obj = obj,
                    .start = null,
                    .end = end,
                    .span = diag.Span.merge(ast.exprSpan(obj), self.sp(self.toks[self.i - 1])),
                },
            });
        }
        const start = try self.parseExpr();
        self.skipNl();
        if (self.at(.dot_dot)) {
            self.bump();
            var end: ?*ast.Expr = null;
            if (!self.at(.r_bracket)) end = try self.parseExpr();
            _ = try self.expect(.r_bracket);
            return self.mkExpr(.{
                .slice_expr = .{
                    .obj = obj,
                    .start = start,
                    .end = end,
                    .span = diag.Span.merge(ast.exprSpan(obj), self.sp(self.toks[self.i - 1])),
                },
            });
        }
        _ = try self.expect(.r_bracket);
        return self.mkExpr(.{
            .index = .{
                .obj = obj,
                .index = start,
                .span = diag.Span.merge(ast.exprSpan(obj), self.sp(self.toks[self.i - 1])),
            },
        });
    }

    /// Block-like expressions terminate their statement (RFC-0001): once one of them is
    /// produced the binary loops stop, so a statement like `*(p + 0) = v;` following an
    /// `if (c) { }` cannot be swallowed into the previous expression.
    fn parsePrimary(self: *Parser) ParseError!*ast.Expr {
        self.skipNl();
        const t = self.cur();
        switch (t.tag) {
            .int_lit => {
                self.bump();
                return self.mkExpr(.{ .int_lit = .{ .text = t.text, .span = spanOf(t) } });
            },
            .float_lit => {
                self.bump();
                return self.mkExpr(.{ .float_lit = .{ .text = t.text, .span = spanOf(t) } });
            },
            .string_lit => {
                self.bump();
                const decoded = try lexer.decodeStringLiteral(self.alloc, t.text);
                return self.mkExpr(.{ .string_lit = .{ .text = decoded, .span = spanOf(t) } });
            },
            .char_lit => {
                self.bump();
                return self.mkExpr(.{ .char_lit = .{ .value = lexer.decodeCharLiteral(t.text), .span = spanOf(t) } });
            },
            .kw_true, .kw_false => {
                self.bump();
                return self.mkExpr(.{ .bool_lit = .{ .value = t.tag == .kw_true, .span = spanOf(t) } });
            },
            .kw_null => {
                self.bump();
                return self.mkExpr(.{ .null_lit = .{ .span = spanOf(t) } });
            },
            .kw_self => {
                self.bump();
                return self.mkExpr(.{ .self_ref = .{ .span = spanOf(t) } });
            },
            .ident => return self.parseIdentPrimary(),
            .l_paren => return self.parseParenExpr(),
            .l_brace => {
                const blk = try self.parseBlock();
                return self.mkExpr(.{ .block = blk });
            },
            .l_bracket => return self.parseArrayLiteral(),
            .dot => return self.parseEnumLit(),
            .at => return self.parseBuiltin(),
            .kw_if => return self.parseIfExpr(),
            .kw_match => return self.parseMatchExpr(),
            .kw_unsafe => {
                self.bump();
                const blk = try self.parseBlock();
                return self.mkExpr(.{ .unsafe_block = .{ .block = blk, .span = diag.Span.merge(spanOf(t), blk.span) } });
            },
            .kw_scope => {
                // `scope { ... }` — structured concurrency block (RFC-0009).
                self.bump();
                const blk = try self.parseBlock();
                return self.mkExpr(.{ .scope_block = .{ .body = blk, .span = diag.Span.merge(spanOf(t), blk.span) } });
            },
            .kw_comptime => {
                // `comptime { ... }` — compile-time block expression (RFC-0004,
                // M3-15). The generic-parameter spelling `comptime N: usize` is
                // consumed by parseGenericParams and never reaches this point.
                self.bump();
                self.skipNl();
                if (!self.at(.l_brace)) {
                    try self.errf("E0104", spanOf(self.cur()), "expected '{{' after 'comptime', found '{s}'", .{describe(self.cur())});
                    return error.ParseError;
                }
                const blk = try self.parseBlock();
                return self.mkExpr(.{ .comptime_block = .{ .block = blk, .span = diag.Span.merge(spanOf(t), blk.span) } });
            },
            .kw_try => return self.parseTryExpr(),
            else => {
                try self.errf("E0105", spanOf(t), "expected expression, found '{s}'", .{describe(t)});
                return error.ParseError;
            },
        }
    }

    fn parseParenExpr(self: *Parser) ParseError!*ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        const old_struct = self.allow_struct_init;
        self.allow_struct_init = true;
        defer self.allow_struct_init = old_struct;
        _ = try self.expect(.l_paren);
        const inner = try self.parseExpr();
        self.skipNl();
        _ = try self.expect(.r_paren);
        return inner;
    }

    fn parseIdentPrimary(self: *Parser) ParseError!*ast.Expr {
        const t = self.advance();
        const name = t.text;
        // `error.NAME` — represented as ident "error.NAME" (team convention).
        if (std.mem.eql(u8, name, "error") and self.at(.dot)) {
            self.bump(); // '.'
            const err_name = try self.expectIdent("error name");
            const joined = try std.fmt.allocPrint(self.alloc, "error.{s}", .{err_name});
            return self.mkExpr(.{
                .ident = .{ .name = joined, .span = self.sp(t) },
            });
        }
        if (self.allow_struct_init and self.at(.l_brace) and self.looksLikeStructInit()) {
            return self.parseStructInit(spanOf(t), name, &.{});
        }
        // `alias.Type { ... }` — struct literal whose type lives in another
        // module (RFC-0008 imports). Restricted by `allow_struct_init`, exactly
        // like the unqualified form above.
        if (self.allow_struct_init and self.at(.dot)) {
            if (try self.parseQualifiedStructInit(name, spanOf(t))) |lit| return lit;
        }
        return self.mkExpr(.{ .ident = .{ .name = name, .span = spanOf(t) } });
    }

    /// Try `alias.Type { ... }` / `alias.Type<T> { ... }`, with the `.` right
    /// after the just-consumed module alias current.
    ///
    /// Returns null and rewinds when this is not a struct literal (an ordinary
    /// `alias.member` field access), so the caller builds the plain ident and
    /// `parsePostfix` handles the `.` as usual.
    fn parseQualifiedStructInit(self: *Parser, alias: []const u8, start: diag.Span) ParseError!?*ast.Expr {
        if (self.peekRaw(1).tag != .ident) return null;
        const cp = self.checkpoint();
        self.bump(); // '.'
        const type_part = self.advance().text;
        if (self.at(.l_brace) and self.looksLikeStructInit()) {
            const dotted = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ alias, type_part });
            return try self.parseStructInit(start, dotted, &.{});
        }
        if (self.at(.lt) and self.turbofishKind() == .init) {
            const type_args = self.parseTypeArgs() catch {
                self.restorePos(cp);
                return null;
            };
            if (self.at(.l_brace) and self.looksLikeStructInit()) {
                const dotted = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ alias, type_part });
                return try self.parseStructInit(start, dotted, type_args);
            }
        }
        self.restorePos(cp);
        return null;
    }

    /// `{` is already current. Distinguish `Type { field: ... }` from a block.
    fn looksLikeStructInit(self: *const Parser) bool {
        var k: usize = 1;
        while (k < 16) : (k += 1) {
            const p = self.peekRaw(k);
            switch (p.tag) {
                .newline => continue,
                .r_brace => return true,
                .ident => {
                    var k2 = k + 1;
                    while (k2 < k + 16) : (k2 += 1) {
                        const q = self.peekRaw(k2);
                        if (q.tag == .newline) continue;
                        return q.tag == .colon;
                    }
                    return false;
                },
                .eof => return false,
                else => return false,
            }
        }
        return false;
    }

    fn parseStructInit(
        self: *Parser,
        start_span: diag.Span,
        type_name: []const u8,
        type_args: []const *ast.TypeRef,
    ) ParseError!*ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        _ = try self.expect(.l_brace);
        var fields = std.ArrayList(ast.FieldInit).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const fstart = self.cur();
            const fname = self.expectIdent("field name") catch {
                self.recoverToMemberBoundary();
                continue;
            };
            _ = try self.expect(.colon);
            const value = self.parseExpr() catch {
                self.recoverToMemberBoundary();
                continue;
            };
            try fields.append(.{ .name = fname, .value = value, .span = self.sp(fstart) });
            if (self.eat(.comma)) continue;
            if (self.at(.newline)) {
                self.bump();
                continue;
            }
            if (self.at(.r_brace) or self.at(.eof)) break;
            try self.errf("E0104", spanOf(self.cur()), "expected ',' or newline between struct fields, found '{s}'", .{describe(self.cur())});
            self.recoverToMemberBoundary();
        }
        const span_end = if (self.i > 0)
            diag.Span.merge(start_span, spanOf(self.toks[self.i - 1]))
        else
            start_span;
        _ = try self.expect(.r_brace);
        return self.mkExpr(.{ .struct_init = .{
            .type_name = type_name,
            .type_args = type_args,
            .fields = try fields.toOwnedSlice(),
            .span = span_end,
        } });
    }

    fn parseEnumLit(self: *Parser) ParseError!*ast.Expr {
        const dot = self.advance(); // '.'
        const variant_name = try self.expectIdent("variant name");
        var payload: ?*ast.Expr = null;
        var span = self.sp(dot);
        if (self.at(.l_paren)) {
            const old = self.nl_trivia;
            self.nl_trivia = true;
            defer self.nl_trivia = old;
            self.bump(); // '('
            payload = try self.parseExpr();
            self.skipNl();
            _ = try self.expect(.r_paren);
            span = diag.Span.merge(span, ast.exprSpan(payload.?));
        }
        return self.mkExpr(.{ .enum_lit = .{ .name = variant_name, .payload = payload, .span = span } });
    }

    fn parseBuiltin(self: *Parser) ParseError!*ast.Expr {
        const at_tok = self.advance(); // '@'
        self.skipNl();
        if (self.cur().tag != .ident) {
            try self.errf("E0104", spanOf(self.cur()), "expected builtin name after '@', found '{s}'", .{describe(self.cur())});
            return error.ParseError;
        }
        const name_tok = self.advance();
        const name = try std.fmt.allocPrint(self.alloc, "@{s}", .{name_tok.text});
        if (!self.at(.l_paren)) {
            try self.errf("E0104", spanOf(self.cur()), "expected '(' after builtin name '{s}', found '{s}'", .{ name, describe(self.cur()) });
            return error.ParseError;
        }
        // Type-first builtins (`@sizeOf` since RFC-0007; `@alignOf`,
        // `@fieldCount`, `@typeKind` since M3-33): prefer a TypeRef argument.
        // On success the builtin carries `type_arg`; otherwise we silently
        // backtrack and parse a normal expression argument (compat fallback).
        if (builtinTakesTypeArg(name)) {
            const cp = self.checkpoint();
            {
                const old = self.nl_trivia;
                self.nl_trivia = true;
                defer self.nl_trivia = old;
                self.bump(); // '('
                self.skipNl();
                if (self.parseType() catch null) |ty| {
                    self.skipNl();
                    if (self.at(.r_paren)) {
                        self.bump();
                        return self.mkExpr(.{ .builtin = .{
                            .name = name,
                            .args = &.{},
                            .type_arg = ty,
                            .span = diag.Span.merge(spanOf(at_tok), spanOf(self.toks[self.i - 1])),
                        } });
                    }
                    // M3-36: `@fieldName(T, i)` / `@variantName(T, i)` — the type
                    // argument is followed by `,` and a normal expression index.
                    if (self.at(.comma)) {
                        self.bump();
                        self.skipNl();
                        const idx_expr = self.parseExpr() catch null;
                        if (idx_expr != null) {
                            self.skipNl();
                            if (self.at(.r_paren)) {
                                self.bump();
                                const args = try self.alloc.alloc(*ast.Expr, 1);
                                args[0] = idx_expr.?;
                                return self.mkExpr(.{ .builtin = .{
                                    .name = name,
                                    .args = args,
                                    .type_arg = ty,
                                    .span = diag.Span.merge(spanOf(at_tok), spanOf(self.toks[self.i - 1])),
                                } });
                            }
                        }
                    }
                }
            }
            self.restore(cp, true); // drop diagnostics of the failed trial
        }
        const args = try self.parseCallArgs();
        return self.mkExpr(.{
            .builtin = .{
                .name = name,
                .args = args,
                .type_arg = null,
                .span = diag.Span.merge(spanOf(at_tok), self.sp(self.toks[self.i - 1])),
            },
        });
    }

    fn parseIfExpr(self: *Parser) ParseError!*ast.Expr {
        const start = self.advance(); // `if`
        var branches = std.ArrayList(ast.IfExpr.Branch).init(self.alloc);
        var else_block: ?*ast.Block = null;
        var first = true;
        while (true) {
            if (!first) {
                if (!self.eat(.kw_if)) {
                    try self.errf("E0104", spanOf(self.cur()), "expected 'if' after 'else', found '{s}'", .{describe(self.cur())});
                    return error.ParseError;
                }
            }
            first = false;
            var cond: *ast.Expr = undefined;
            {
                const old = self.nl_trivia;
                self.nl_trivia = true;
                defer self.nl_trivia = old;
                const old_struct = self.allow_struct_init;
                self.allow_struct_init = true;
                defer self.allow_struct_init = old_struct;
                _ = try self.expect(.l_paren);
                cond = try self.parseExpr();
                self.skipNl();
                _ = try self.expect(.r_paren);
            }
            var capture: ?[]const u8 = null;
            if (self.eat(.pipe)) {
                capture = try self.expectIdent("optional capture binding");
                _ = try self.expect(.pipe);
            }
            const then_block = try self.parseBlock();
            try branches.append(.{ .cond = cond, .capture = capture, .then = then_block });
            // Newlines are layout trivia (except in member lists), so `else`
            // may follow on a later line.
            self.skipNl();
            if (!self.at(.kw_else)) break;
            self.bump(); // `else`
            if (self.at(.kw_if)) continue;
            else_block = try self.parseBlock();
            break;
        }
        const if_expr = try self.alloc.create(ast.IfExpr);
        if_expr.* = .{
            .branches = try branches.toOwnedSlice(),
            .else_block = else_block,
            .span = self.sp(start),
        };
        return self.mkExpr(.{ .if_expr = if_expr });
    }

    fn parseMatchExpr(self: *Parser) ParseError!*ast.Expr {
        const start = self.advance(); // `match`
        const old_struct = self.allow_struct_init;
        self.allow_struct_init = false;
        const subject = self.parseExpr() catch |e| {
            self.allow_struct_init = old_struct;
            return e;
        };
        self.allow_struct_init = old_struct;
        _ = try self.expect(.l_brace);
        const old = self.nl_trivia;
        self.nl_trivia = false;
        defer self.nl_trivia = old;
        var arms = std.ArrayList(ast.MatchExpr.Arm).init(self.alloc);
        while (true) {
            self.skipSeparators();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const save = self.i;
            const pat = self.parsePattern() catch {
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            _ = self.expect(.fat_arrow) catch {
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            const body = self.parseBlock() catch {
                self.recoverToMemberBoundary();
                if (self.i == save) self.bump();
                continue;
            };
            try arms.append(.{ .pattern = pat, .body = body });
            _ = self.eat(.comma);
            if (self.i == save) self.bump();
        }
        const match_span = self.sp(start);
        _ = try self.expect(.r_brace);
        const m = try self.alloc.create(ast.MatchExpr);
        m.* = .{ .subject = subject, .arms = try arms.toOwnedSlice(), .span = match_span };
        return self.mkExpr(.{ .match_expr = m });
    }

    fn parsePattern(self: *Parser) ParseError!ast.Pattern {
        self.skipNl();
        const t = self.cur();
        switch (t.tag) {
            .dot => {
                self.bump();
                const name = try self.expectIdent("variant pattern name");
                var binding: ?[]const u8 = null;
                if (self.at(.l_paren)) {
                    const old = self.nl_trivia;
                    self.nl_trivia = true;
                    defer self.nl_trivia = old;
                    self.bump();
                    self.skipNl();
                    if (self.cur().tag == .ident) {
                        binding = self.cur().text;
                        self.bump();
                    } else if (self.at(.kw_mut)) {
                        self.bump();
                        if (self.cur().tag == .ident) {
                            binding = self.cur().text;
                            self.bump();
                        }
                    }
                    self.skipNl();
                    _ = try self.expect(.r_paren);
                }
                return .{ .variant = .{ .name = name, .binding = binding, .span = self.sp(t) } };
            },
            .kw_else => {
                self.bump();
                return .{ .wildcard = .{ .span = spanOf(t) } };
            },
            .ident => {
                if (std.mem.eql(u8, t.text, "_")) {
                    self.bump();
                    return .{ .wildcard = .{ .span = spanOf(t) } };
                }
                self.bump();
                return .{ .bind = .{ .name = t.text, .span = spanOf(t) } };
            },
            .kw_true, .kw_false => {
                self.bump();
                return .{ .bool_lit = .{ .value = t.tag == .kw_true, .span = spanOf(t) } };
            },
            .int_lit => {
                self.bump();
                var buf: [72]u8 = undefined;
                const nt = try self.numericText(t, &buf);
                const v = std.fmt.parseInt(i64, nt.digits, nt.base) catch {
                    try self.errf("E0103", spanOf(t), "integer pattern is out of range", .{});
                    return error.ParseError;
                };
                return .{ .int_lit = .{ .value = v, .span = spanOf(t) } };
            },
            .minus => {
                self.bump();
                self.skipNl();
                const nt_tok = self.cur();
                if (nt_tok.tag != .int_lit) {
                    try self.errf("E0105", spanOf(nt_tok), "expected integer literal after '-' in pattern, found '{s}'", .{describe(nt_tok)});
                    return error.ParseError;
                }
                self.bump();
                var buf: [72]u8 = undefined;
                const nt = try self.numericText(nt_tok, &buf);
                const v = std.fmt.parseInt(i64, nt.digits, nt.base) catch {
                    try self.errf("E0103", spanOf(nt_tok), "integer pattern is out of range", .{});
                    return error.ParseError;
                };
                return .{ .int_lit = .{ .value = -v, .span = diag.Span.merge(spanOf(t), spanOf(nt_tok)) } };
            },
            .string_lit => {
                self.bump();
                const decoded = try lexer.decodeStringLiteral(self.alloc, t.text);
                return .{ .string_lit = .{ .text = decoded, .span = spanOf(t) } };
            },
            .l_brace => {
                // Block-arm syntax `{ pattern }` is not part of M1.
                try self.errf("E0105", spanOf(t), "expected match pattern, found '{{'", .{});
                return error.ParseError;
            },
            else => {
                try self.errf("E0105", spanOf(t), "expected match pattern, found '{s}'", .{describe(t)});
                return error.ParseError;
            },
        }
    }

    // -----------------------------------------------------------------------
    // Array literals `[N]T{...}` / `[_]T{...}` (contract v1.2)
    // -----------------------------------------------------------------------

    /// Array literal at primary position: typed `[N]T{...}` / `[_]T{...}` /
    /// `[N_param]T{...}`, or untyped `[e1, e2, ...]` (M3-22, `ty = null`).
    ///
    /// The typed form is tried first with a silent checkpoint: it either parses
    /// a complete typed literal or we roll back (dropping trial diagnostics) and
    /// parse the untyped form. This keeps `a[i]` (postfix) and typed forms
    /// unchanged while making `[1, 2, 3]` work.
    fn parseArrayLiteral(self: *Parser) ParseError!*ast.Expr {
        const start = self.cur(); // '['
        const cp = self.checkpoint();
        if (self.parseTypedArrayLiteral(start)) |typed| {
            return typed;
        } else |_| {
            self.restore(cp, true); // silent trial: drop diagnostics, rewind
        }
        return self.parseUntypedArrayLiteral(start);
    }

    fn parseTypedArrayLiteral(self: *Parser, start: token.Token) ParseError!*ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        self.bump(); // '['
        self.skipNl();
        var ty: ?*ast.TypeRef = null;
        if (self.at(.ident) and std.mem.eql(u8, self.cur().text, "_")) {
            self.bump();
            _ = try self.expect(.r_bracket);
            const elem = self.parseType() catch {
                try self.errf("E0105", spanOf(self.cur()), "expected element type after '[_]' in array literal", .{});
                return error.ParseError;
            };
            ty = try self.mkType(.{ .inferred_array = elem });
        } else if (self.at(.int_lit)) {
            const len_tok = self.advance();
            const len = try self.parseUIntLiteral(len_tok, "array length");
            _ = try self.expect(.r_bracket);
            const elem = self.parseType() catch {
                try self.errf("E0105", spanOf(self.cur()), "expected element type after '[{d}]' in array literal", .{len});
                return error.ParseError;
            };
            ty = try self.mkType(.{ .array = .{ .len = len, .elem = elem } });
        } else if (self.at(.ident)) {
            // RFC-0015: `[N]T{...}` where N is a `comptime` value parameter.
            const name = self.advance().text;
            _ = try self.expect(.r_bracket);
            const elem = self.parseType() catch {
                try self.errf("E0105", spanOf(self.cur()), "expected element type after '[{s}]' in array literal", .{name});
                return error.ParseError;
            };
            ty = try self.mkType(.{ .array_param = .{ .name = name, .elem = elem } });
        } else {
            // Not the typed shape; the caller falls back to the untyped form.
            return error.ParseError;
        }
        _ = try self.expect(.l_brace);
        var elems = std.ArrayList(*ast.Expr).init(self.alloc);
        while (true) {
            self.skipNl();
            if (self.at(.r_brace) or self.at(.eof)) break;
            const elem = self.parseExpr() catch {
                self.recoverToMemberBoundary();
                break;
            };
            try elems.append(elem);
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        self.skipNl();
        const lit_span = self.sp(start);
        _ = try self.expect(.r_brace);
        return self.mkExpr(.{
            .array_lit = .{ .ty = ty, .elems = try elems.toOwnedSlice(), .span = lit_span },
        });
    }

    fn parseUntypedArrayLiteral(self: *Parser, start: token.Token) ParseError!*ast.Expr {
        const old = self.nl_trivia;
        self.nl_trivia = true;
        defer self.nl_trivia = old;
        self.bump(); // '['
        self.skipNl();
        if (self.at(.r_bracket)) {
            try self.errf("E0104", spanOf(start), "empty array literal '[]' needs an explicit type (use a typed array literal or annotate the binding)", .{});
            self.bump(); // consume ']' for recovery
            return error.ParseError;
        }
        var elems = std.ArrayList(*ast.Expr).init(self.alloc);
        while (true) {
            self.skipNl();
            if (self.at(.r_bracket) or self.at(.eof)) break;
            if (self.at(.semicolon) or self.at(.r_brace)) {
                try self.errf("E0104", spanOf(self.cur()), "expected array element or ']' in array literal, found '{s}'", .{describe(self.cur())});
                return error.ParseError;
            }
            try elems.append(try self.parseExpr());
            self.skipNl();
            if (self.eat(.comma)) continue;
            break;
        }
        self.skipNl();
        const lit_span = self.sp(start);
        _ = try self.expect(.r_bracket);
        return self.mkExpr(.{
            .array_lit = .{ .ty = null, .elems = try elems.toOwnedSlice(), .span = lit_span },
        });
    }

    // -----------------------------------------------------------------------
    // Recovery
    // -----------------------------------------------------------------------

    /// Statement-level recovery (RFC-0001 sync set): `;` / `}` / EOF.
    fn recoverToStmtBoundary(self: *Parser) void {
        while (!self.at(.eof)) {
            switch (self.cur().tag) {
                .semicolon => {
                    self.bump();
                    return;
                },
                .r_brace, .eof => return,
                else => self.bump(), // newlines are layout trivia
            }
        }
    }

    /// Member-list recovery: sync on `,` / newline / `;` / `}` / EOF.
    fn recoverToMemberBoundary(self: *Parser) void {
        if (self.at(.newline) or self.at(.comma) or self.at(.semicolon)) {
            self.bump();
            return;
        }
        if (self.at(.r_brace) or self.at(.eof)) return;
        while (!self.at(.newline) and !self.at(.comma) and !self.at(.semicolon) and
            !self.at(.r_brace) and !self.at(.eof)) self.bump();
        if (self.at(.newline) or self.at(.comma) or self.at(.semicolon)) self.bump();
    }

    /// Top-level recovery: sync on `;` / `}` / EOF at brace depth 0.
    fn recoverToItemBoundary(self: *Parser) void {
        var depth: usize = 0;
        while (!self.at(.eof)) {
            switch (self.cur().tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    if (depth == 0) {
                        self.bump();
                        return;
                    }
                    depth -= 1;
                },
                .semicolon => {
                    if (depth == 0) {
                        self.bump();
                        return;
                    }
                },
                else => {},
            }
            self.bump();
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectCodes(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    _ = try parseFile(arena.allocator(), src, &bag);
    var got = std.ArrayList([]const u8).init(testing.allocator);
    defer got.deinit();
    for (bag.items.items) |d| try got.append(d.code);
    try testing.expectEqualSlices([]const u8, expected, got.items);
}

fn exprKind(e: *ast.Expr) []const u8 {
    return switch (e.*) {
        .int_lit => "int_lit",
        .float_lit => "float_lit",
        .string_lit => "string_lit",
        .char_lit => "char_lit",
        .bool_lit => "bool_lit",
        .null_lit => "null_lit",
        .ident => "ident",
        .self_ref => "self_ref",
        .field => "field",
        .index => "index",
        .slice_expr => "slice_expr",
        .call => "call",
        .unary => "unary",
        .binary => "binary",
        .struct_init => "struct_init",
        .array_lit => "array_lit",
        .enum_lit => "enum_lit",
        .cast => "cast",
        .try_expr => "try_expr",
        .try_block => "try_block",
        .catch_expr => "catch_expr",
        .orelse_expr => "orelse_expr",
        .unwrap => "unwrap",
        .builtin => "builtin",
        .if_expr => "if_expr",
        .match_expr => "match_expr",
        .block => "block",
        .unsafe_block => "unsafe_block",
        .scope_block => "scope_block",
    };
}

fn firstFn(file: ast.File) *ast.FnDecl {
    for (file.items) |it| {
        if (it == .fn_decl) return it.fn_decl;
    }
    unreachable;
}

// ---- §12 acceptance example -------------------------------------------------

const example_program =
    \\module main;
    \\
    \\import std.io;
    \\import std.text;
    \\
    \\struct Counter {
    \\    value: i32
    \\    fn add(self: &mut Counter, n: i32) -> void { self.value = self.value + n; }
    \\}
    \\
    \\fn safe_div(a: i32, b: i32) -> !i32 {
    \\    if (b == 0) {
    \\        return error.divide_by_zero;
    \\    }
    \\    return a / b;
    \\}
    \\
    \\fn main() -> !void {
    \\    var c = Counter { value: 0 };
    \\    c.add(1);
    \\    c.add(2);
    \\    io.print_int(c.value as i64);
    \\    io.newline();
    \\
    \\    let r = safe_div(10, 2) catch |e| {
    \\        io.println("division failed");
    \\        return;
    \\    };
    \\    io.print_int(r as i64);
    \\    io.newline();
    \\
    \\    let maybe = text.find("hello world", "wor");
    \\    if (maybe) |idx| {
    \\        io.print("found at ");
    \\        io.print_int(idx as i64);
    \\        io.newline();
    \\    } else {
    \\        io.println("not found");
    \\    }
    \\}
    \\
;

test "parser: §12 acceptance example parses cleanly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), example_program, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqualStrings("main", file.module);
    try testing.expectEqual(@as(usize, 2), file.imports.len);
    try testing.expectEqualStrings("std.io", file.imports[0].module);
    try testing.expectEqualStrings("std.text", file.imports[1].module);
    try testing.expectEqual(@as(usize, 3), file.items.len);
    try testing.expect(file.items[0] == .struct_decl);
    const counter = file.items[0].struct_decl;
    try testing.expectEqualStrings("Counter", counter.name);
    try testing.expectEqual(@as(usize, 1), counter.fields.len);
    try testing.expectEqual(@as(usize, 1), counter.methods.len);
    try testing.expectEqualStrings("add", counter.methods[0].name);
    try testing.expectEqual(@as(usize, 2), counter.methods[0].params.len);
    try testing.expect(counter.methods[0].params[0].is_self);
    try testing.expect(counter.methods[0].params[0].ty.* == .ptr);
    try testing.expect(counter.methods[0].params[0].ty.ptr.mutable);
    const safe_div = file.items[1].fn_decl;
    try testing.expectEqualStrings("safe_div", safe_div.name);
    try testing.expect(safe_div.ret != null and safe_div.ret.?.* == .error_union);
    const main_fn = file.items[2].fn_decl;
    try testing.expectEqualStrings("main", main_fn.name);
    try testing.expectEqual(@as(usize, 9), main_fn.body.?.stmts.len);
    // `let r = safe_div(...) catch |e| {...}`
    const let_r = main_fn.body.?.stmts[5];
    try testing.expect(let_r.* == .let_decl);
    const init_expr = let_r.let_decl.init.?;
    try testing.expect(init_expr.* == .catch_expr);
    try testing.expectEqualStrings("e", init_expr.catch_expr.binding.?);
    // last expression statement is the block tail: if-capture
    try testing.expect(main_fn.body.?.tail != null);
    try testing.expect(main_fn.body.?.tail.?.* == .if_expr);
    const ife = main_fn.body.?.tail.?.if_expr;
    try testing.expect(ife.branches.len == 1);
    try testing.expectEqualStrings("idx", ife.branches[0].capture.?);
    try testing.expect(ife.else_block != null);
    // First statement: var c = Counter { value: 0 }
    const var_c = main_fn.body.?.stmts[0];
    try testing.expect(var_c.* == .let_decl and var_c.let_decl.is_var);
    try testing.expect(var_c.let_decl.init.?.* == .struct_init);
}

test "parser: dump §12 example (10-line structural dump)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), example_program, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    var out = std.ArrayList(u8).init(arena.allocator());
    const w = out.writer();
    try w.print("File module={s} imports={d} items={d}\n", .{ file.module, file.imports.len, file.items.len });
    for (file.items) |it| {
        switch (it) {
            .fn_decl => |f| {
                try w.print("  fn {s} params={d} ret={s} stmts={d}\n", .{
                    f.name,                                                                   f.params.len,
                    if (f.ret) |r| @tagName(@as(std.meta.Tag(ast.TypeRef), r.*)) else "void", if (f.body) |b| b.stmts.len else 0,
                });
                if (f.body) |b| {
                    for (b.stmts) |s| {
                        try w.print("    stmt {s}\n", .{@tagName(s.*)});
                    }
                }
            },
            .struct_decl => |s| try w.print("  struct {s} fields={d} methods={d}\n", .{ s.name, s.fields.len, s.methods.len }),
            else => {},
        }
    }
    if (file.items.len > 0 and file.items[0] == .struct_decl) {
        for (file.items[0].struct_decl.methods) |m| {
            try w.print("    method {s} self={any}\n", .{ m.name, m.params.len > 0 and m.params[0].is_self });
        }
    }
    std.debug.print("\n--- AST dump (§12 example) ---\n{s}--- end dump ---\n", .{out.items});
    try testing.expect(out.items.len > 100);
}

test "parser: empty file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 0), file.items.len);
    try testing.expectEqualStrings("", file.module);
}

test "parser: module and imports with alias" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(),
        \\module my.app;
        \\
        \\import std.io;
        \\import std.text as txt;
        \\
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqualStrings("my.app", file.module);
    try testing.expectEqual(@as(usize, 2), file.imports.len);
    try testing.expectEqualStrings("std.io", file.imports[0].module);
    try testing.expect(file.imports[0].alias == null);
    try testing.expectEqualStrings("txt", file.imports[1].alias.?);
}

test "parser: function declaration with return type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn add(a: i32, b: i32) -> i32 { return a + b; }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = firstFn(file);
    try testing.expectEqualStrings("add", f.name);
    try testing.expectEqual(@as(usize, 2), f.params.len);
    try testing.expectEqual(@as(usize, 1), f.body.?.stmts.len);
    try testing.expect(f.body.?.stmts[0].* == .return_stmt);
    try testing.expect(f.body.?.stmts[0].return_stmt.value.?.* == .binary);
}

test "parser: pub + generics + doc comment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\/// 返回最大值
        \\pub fn find_max<T: Ordered, U>(items: []T) -> ?T { return null; }
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = firstFn(file);
    try testing.expectEqualStrings("find_max", f.name);
    try testing.expectEqual(ast.Visibility.public, f.visibility);
    try testing.expectEqual(@as(usize, 2), f.generics.len);
    try testing.expectEqualStrings("T", f.generics[0].name);
    try testing.expectEqualStrings("Ordered", f.generics[0].constraints[0]);
    try testing.expect(f.ret.?.* == .optional);
}

test "parser: attrs #[test] and extern fn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\#[test]
        \\fn t() -> void { }
        \\
        \\extern fn strlen(s: str) -> usize;
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    const t = file.items[0].fn_decl;
    try testing.expect(t.isTest());
    const strlen = file.items[1].fn_decl;
    try testing.expect(strlen.is_extern);
    try testing.expect(strlen.body == null);
}

test "parser: struct fields + methods + pub visibility" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub struct Point {
        \\    x: f64
        \\    pub y: f64,
        \\    fn norm(self: &Point) -> f64 { return self.x * self.x + self.y * self.y; }
        \\    fn move_by(self: &mut Point, dx: f64, dy: f64) -> void { self.x = self.x + dx; }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const s = file.items[0].struct_decl;
    try testing.expectEqual(ast.AggregateKind.struct_, s.kind);
    try testing.expectEqual(ast.Visibility.public, s.visibility);
    try testing.expectEqual(@as(usize, 2), s.fields.len);
    try testing.expectEqual(ast.Visibility.private, s.fields[0].visibility);
    try testing.expectEqual(ast.Visibility.public, s.fields[1].visibility);
    try testing.expectEqual(@as(usize, 2), s.methods.len);
    try testing.expectEqualStrings("norm", s.methods[0].name);
    try testing.expectEqualStrings("move_by", s.methods[1].name);
}

test "parser: class with drop method" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\class Buffer {
        \\    ptr: [*]u8
        \\    len: usize
        \\    fn drop(self: &mut Buffer) -> void { }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const s = file.items[0].struct_decl;
    try testing.expectEqual(ast.AggregateKind.class, s.kind);
    try testing.expectEqual(@as(usize, 2), s.fields.len);
    try testing.expect(s.fields[0].ty.* == .many_ptr);
}

test "parser: enum variants and payloads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub enum Op {
        \\    add,
        \\    sub
        \\    number(i32),
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const e = file.items[0].enum_decl;
    try testing.expectEqualStrings("Op", e.name);
    try testing.expectEqual(ast.Visibility.public, e.visibility);
    try testing.expectEqual(@as(usize, 3), e.variants.len);
    try testing.expect(e.variants[2].payload != null);
    try testing.expect(e.variants[2].payload.?.* == .named);
}

test "parser: interface + impl" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 { return 0.0; }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    const iface = file.items[0].interface_decl;
    try testing.expectEqual(@as(usize, 1), iface.methods.len);
    try testing.expect(iface.methods[0].body == null);
    const im = file.items[1].impl_decl;
    try testing.expectEqualStrings("Shape", im.interface);
    try testing.expectEqualStrings("Point", im.target);
    try testing.expectEqual(@as(usize, 1), im.methods.len);
    try testing.expect(im.methods[0].body != null);
}

test "parser: const declaration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(),
        \\const MAX: usize = 1024;
        \\pub const NAME = "z";
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    try testing.expect(file.items[0].const_decl.ty != null);
    try testing.expectEqual(ast.Visibility.public, file.items[1].const_decl.visibility);
    try testing.expect(file.items[1].const_decl.value.* == .string_lit);
}

test "parser: all type forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn types(
        \\    a: i32, b: []u8, c: [4]u8, d: [*]u8,
        \\    e: &i32, f: &mut i32, g: *i32, h: *mut i32,
        \\    i: ?i32, j: !i32, k: !void, l: List<i32>,
        \\    m: fn (i32, bool) -> void, n: [_]u8
        \\) -> void { }
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = firstFn(file);
    try testing.expectEqual(@as(usize, 14), f.params.len);
    const tys = f.params;
    try testing.expectEqualStrings("i32", tys[0].ty.named.name);
    try testing.expect(tys[1].ty.* == .slice);
    try testing.expect(tys[2].ty.* == .array and tys[2].ty.array.len == 4);
    try testing.expect(tys[3].ty.* == .many_ptr);
    try testing.expect(tys[4].ty.* == .ptr and !tys[4].ty.ptr.mutable);
    try testing.expect(tys[5].ty.* == .ptr and tys[5].ty.ptr.mutable);
    try testing.expect(tys[6].ty.* == .raw_ptr and !tys[6].ty.raw_ptr.mutable);
    try testing.expect(tys[7].ty.* == .raw_ptr and tys[7].ty.raw_ptr.mutable);
    try testing.expect(tys[8].ty.* == .optional);
    try testing.expect(tys[9].ty.* == .error_union);
    try testing.expect(tys[10].ty.* == .error_union and tys[10].ty.error_union.* == .named);
    try testing.expect(tys[11].ty.* == .named and tys[11].ty.named.args.len == 1);
    try testing.expect(tys[12].ty.* == .func and tys[12].ty.func.params.len == 2);
    try testing.expect(tys[13].ty.* == .inferred_array);
}

test "parser: nested generic type args with >> split" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src = "fn f(a: Map<str, List<i32>>) -> void { }";
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const ty = firstFn(file).params[0].ty;
    try testing.expect(ty.* == .named);
    try testing.expectEqualStrings("Map", ty.named.name);
    try testing.expectEqual(@as(usize, 2), ty.named.args.len);
    const inner = ty.named.args[1];
    try testing.expect(inner.* == .named);
    try testing.expectEqualStrings("List", inner.named.name);
    try testing.expectEqual(@as(usize, 1), inner.named.args.len);
}

test "parser: statements let/var/assign/compound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let x = 1;
        \\    var y: i32 = 2;
        \\    x = 3;
        \\    y += 1;
        \\    y -= 1;
        \\    y *= 2;
        \\    y /= 2;
        \\    y %= 2;
        \\    y &= 1;
        \\    y |= 1;
        \\    y ^= 1;
        \\    y <<= 1;
        \\    y >>= 1;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 13), b.stmts.len);
    try testing.expect(b.stmts[0].* == .let_decl and !b.stmts[0].let_decl.is_var);
    try testing.expect(b.stmts[1].* == .let_decl and b.stmts[1].let_decl.is_var);
    try testing.expect(b.stmts[2].* == .assign and b.stmts[2].assign.op == .assign);
    const ops = [_]ast.AssignOp{ .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shl, .shr };
    for (ops, 0..) |op, k| {
        try testing.expect(b.stmts[3 + k].* == .assign);
        try testing.expectEqual(op, b.stmts[3 + k].assign.op);
    }
}

test "parser: return/break/continue/defer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    defer cleanup();
        \\    while (true) {
        \\        break;
        \\        continue;
        \\    }
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .defer_stmt);
    try testing.expect(b.stmts[0].defer_stmt.body.* == .expr_stmt);
    try testing.expect(b.stmts[1].* == .while_stmt);
    try testing.expect(b.stmts[1].while_stmt.body.stmts[0].* == .break_stmt);
    try testing.expect(b.stmts[1].while_stmt.body.stmts[1].* == .continue_stmt);
    try testing.expect(b.stmts[2].* == .return_stmt and b.stmts[2].return_stmt.value == null);
}

test "parser: while/for/if-else-if/capture/block statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(x: ?i32, items: []i32) -> void {
        \\    while (true) { }
        \\    for item in items { }
        \\    if (true) { } else if (false) { } else { }
        \\    if (x) |v| { } else { }
        \\    { }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .while_stmt);
    try testing.expect(b.stmts[1].* == .for_stmt);
    try testing.expectEqualStrings("item", b.stmts[1].for_stmt.binding);
    try testing.expect(b.stmts[2].* == .expr_stmt and b.stmts[2].expr_stmt.expr.* == .if_expr);
    const ife = b.stmts[2].expr_stmt.expr.if_expr;
    try testing.expectEqual(@as(usize, 2), ife.branches.len);
    try testing.expect(ife.else_block != null);
    const cap_if = b.stmts[3].expr_stmt.expr.if_expr;
    try testing.expectEqualStrings("v", cap_if.branches[0].capture.?);
    try testing.expect(b.stmts[4].* == .block_stmt);
}

test "parser: precedence and associativity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(),
        \\fn f() -> i32 {
        \\    let a = 1 + 2 * 3;
        \\    let b = (1 + 2) * 3;
        \\    let c = true or false and true;
        \\    let d = 1 | 2 ^ 3 & 4;
        \\    let e = 1 << 2 + 3;
        \\    let g = 1 == 2 or 3 != 4;
        \\    let h = not true and false;
        \\    return -a * 2;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    // 1 + (2 * 3)
    const a = b.stmts[0].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.add, a.op);
    try testing.expect(a.rhs.* == .binary and a.rhs.binary.op == .mul);
    // (1+2)*3
    const bb = b.stmts[1].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.mul, bb.op);
    try testing.expect(bb.lhs.* == .binary and bb.lhs.binary.op == .add);
    // or binds looser than and
    const c = b.stmts[2].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.or_, c.op);
    try testing.expect(c.rhs.* == .binary and c.rhs.binary.op == .and_);
    // | is outside ^ outside &
    const d = b.stmts[3].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.bit_or, d.op);
    try testing.expect(d.rhs.* == .binary and d.rhs.binary.op == .bit_xor);
    try testing.expect(d.rhs.binary.rhs.* == .binary and d.rhs.binary.rhs.binary.op == .bit_and);
    // shift binds looser than +
    const e = b.stmts[4].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.shl, e.op);
    try testing.expect(e.rhs.* == .binary and e.rhs.binary.op == .add);
    // comparison binds tighter than or
    const g = b.stmts[5].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.or_, g.op);
    try testing.expect(g.lhs.* == .binary and g.lhs.binary.op == .eq);
    // not binds to `true`, then and
    const h = b.stmts[6].let_decl.init.?.binary;
    try testing.expectEqual(ast.BinaryOp.and_, h.op);
    try testing.expect(h.lhs.* == .unary and h.lhs.unary.op == .not);
    // unary binds tighter than *
    const ret = b.stmts[7].return_stmt.value.?.binary;
    try testing.expectEqual(ast.BinaryOp.mul, ret.op);
    try testing.expect(ret.lhs.* == .unary and ret.lhs.unary.op == .neg);
}

test "parser: orelse and catch precedence" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> i32 {
        \\    let a = x orelse y catch 0;
        \\    let b = f() catch |e| { return 0; };
        \\    let c = f() catch 1;
        \\    let d = a or b;
        \\    let e = try f() + 1;
        \\    return a;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    // catch is lowest precedence: (x orelse y) catch 0
    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .catch_expr);
    try testing.expect(a.catch_expr.operand.* == .orelse_expr);
    try testing.expect(a.catch_expr.binding == null);
    const bb = b.stmts[1].let_decl.init.?;
    try testing.expect(bb.* == .catch_expr and bb.catch_expr.binding != null);
    try testing.expectEqualStrings("e", bb.catch_expr.binding.?);
    try testing.expect(bb.catch_expr.handler.* == .block);
    // `try f() + 1` = (try f()) + 1
    const e = b.stmts[4].let_decl.init.?;
    try testing.expect(e.* == .binary and e.binary.op == .add);
    try testing.expect(e.binary.lhs.* == .try_expr);
    try testing.expectEqualStrings("f", e.binary.lhs.try_expr.operand.call.callee.ident.name);
}

test "parser: postfix chain call/index/slice/field/unwrap/cast" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(a: []i32) -> i32 {
        \\    let x = g(1, 2)[0].field.?;
        \\    let y = a[1..3];
        \\    let z = a[..3];
        \\    let w = a[1..];
        \\    let v = a[..];
        \\    return x as i32;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].let_decl.init.?.* == .unwrap);
    const call = b.stmts[0].let_decl.init.?.unwrap.operand;
    try testing.expect(call.* == .field);
    try testing.expect(call.field.obj.* == .index);
    try testing.expect(call.field.obj.index.obj.* == .call);
    try testing.expectEqual(@as(usize, 2), call.field.obj.index.obj.call.args.len);
    const y = b.stmts[1].let_decl.init.?;
    try testing.expect(y.* == .slice_expr and y.slice_expr.start != null and y.slice_expr.end != null);
    const z = b.stmts[2].let_decl.init.?;
    try testing.expect(z.* == .slice_expr and z.slice_expr.start == null and z.slice_expr.end != null);
    const w = b.stmts[3].let_decl.init.?;
    try testing.expect(w.* == .slice_expr and w.slice_expr.start != null and w.slice_expr.end == null);
    const v = b.stmts[4].let_decl.init.?;
    try testing.expect(v.* == .slice_expr and v.slice_expr.start == null and v.slice_expr.end == null);
    try testing.expect(b.stmts[5].return_stmt.value.?.* == .cast);
}

test "parser: try expression / try block / try ErrSet block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> !i32 {
        \\    let a = try g();
        \\    let b = try { g() };
        \\    let c = try FileError { g() };
        \\    return try g();
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].let_decl.init.?.* == .try_expr);
    try testing.expect(b.stmts[1].let_decl.init.?.* == .try_block);
    try testing.expect(b.stmts[1].let_decl.init.?.try_block.error_set == null);
    try testing.expect(b.stmts[2].let_decl.init.?.* == .try_block);
    try testing.expectEqualStrings("FileError", b.stmts[2].let_decl.init.?.try_block.error_set.?);
}

test "parser: match patterns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(op: Op) -> i32 {
        \\    match op {
        \\        .add => { return 1; }
        \\        .number(n) => { return n; }
        \\        else => { return 0; }
        \\    }
        \\    match 1 {
        \\        x => { return 1; }
        \\        _ => { return 2; }
        \\        2 => { return 3; }
        \\        true => { return 4; }
        \\        "s" => { return 5; }
        \\    }
        \\    return 0;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    const m1 = b.stmts[0].expr_stmt.expr.match_expr;
    try testing.expectEqual(@as(usize, 3), m1.arms.len);
    try testing.expect(m1.arms[0].pattern == .variant);
    try testing.expectEqualStrings("add", m1.arms[0].pattern.variant.name);
    try testing.expect(m1.arms[0].pattern.variant.binding == null);
    try testing.expectEqualStrings("n", m1.arms[1].pattern.variant.binding.?);
    try testing.expect(m1.arms[2].pattern == .wildcard);
    const m2 = b.stmts[1].expr_stmt.expr.match_expr;
    try testing.expectEqual(@as(usize, 5), m2.arms.len);
    try testing.expect(m2.arms[0].pattern == .bind);
    try testing.expectEqualStrings("x", m2.arms[0].pattern.bind.name);
    try testing.expect(m2.arms[1].pattern == .wildcard);
    try testing.expect(m2.arms[2].pattern == .int_lit and m2.arms[2].pattern.int_lit.value == 2);
    try testing.expect(m2.arms[3].pattern == .bool_lit);
    try testing.expect(m2.arms[4].pattern == .string_lit);
}

test "parser: struct init single-line, multiline, empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = Point { x: 1.0, y: 2.0 };
        \\    let b = Point {
        \\        x: 1.0
        \\        y: 2.0,
        \\    };
        \\    let c = Point {};
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .struct_init);
    try testing.expectEqualStrings("Point", a.struct_init.type_name);
    try testing.expectEqual(@as(usize, 2), a.struct_init.fields.len);
    const bb = b.stmts[1].let_decl.init.?;
    try testing.expect(bb.* == .struct_init and bb.struct_init.fields.len == 2);
    const c = b.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .struct_init and c.struct_init.fields.len == 0);
}

test "parser: builtins and enum literals and error values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> !i32 {
        \\    @print("hi");
        \\    @println("x");
        \\    let a = @len(xs);
        \\    let b = .add;
        \\    let c = .number(3);
        \\    return error.divide_by_zero;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .expr_stmt and b.stmts[0].expr_stmt.expr.* == .builtin);
    try testing.expectEqualStrings("@print", b.stmts[0].expr_stmt.expr.builtin.name);
    try testing.expectEqualStrings("@println", b.stmts[1].expr_stmt.expr.builtin.name);
    try testing.expectEqualStrings("@len", b.stmts[2].let_decl.init.?.builtin.name);
    try testing.expect(b.stmts[3].let_decl.init.?.* == .enum_lit);
    try testing.expect(b.stmts[4].let_decl.init.?.enum_lit.payload != null);
    const ret = b.stmts[5].return_stmt.value.?;
    try testing.expect(ret.* == .ident);
    try testing.expectEqualStrings("error.divide_by_zero", ret.ident.name);
}

test "parser: unsafe block and #![unsafe] file attribute" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\#![unsafe]
        \\
        \\fn f(p: *u8) -> void {
        \\    unsafe {
        \\        let x = *p;
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(file.is_unsafe);
    const b = firstFn(file).body.?;
    // `unsafe { ... }` is the last expression statement, so it is the block tail.
    try testing.expect(b.tail != null);
    try testing.expect(b.tail.?.* == .unsafe_block);
    try testing.expectEqual(@as(usize, 1), b.tail.?.unsafe_block.block.stmts.len);
}

test "parser: array literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = [3]i32{1, 2, 3};
        \\    let b = [_]u8{
        \\        1,
        \\        2,
        \\    };
        \\    let c = [2]Point{Point { x: 1 }, Point { x: 2 }};
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .array_lit);
    try testing.expect(a.array_lit.ty.?.* == .array and a.array_lit.ty.?.array.len == 3);
    try testing.expectEqual(@as(usize, 3), a.array_lit.elems.len);
    const bb = b.stmts[1].let_decl.init.?;
    try testing.expect(bb.* == .array_lit);
    try testing.expect(bb.array_lit.ty.?.* == .inferred_array);
    try testing.expectEqual(@as(usize, 2), bb.array_lit.elems.len);
    const c = b.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .array_lit and c.array_lit.elems.len == 2);
    try testing.expect(c.array_lit.elems[0].* == .struct_init);
}

test "parser: newlines are trivia inside parens/brackets/type args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> i32 {
        \\    let x = g(
        \\        1,
        \\        2,
        \\    );
        \\    let y = xs[
        \\        0
        \\    ];
        \\    let z = g(1 +
        \\        2);
        \\    return f(
        \\        x,
        \\    );
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 2), b.stmts[0].let_decl.init.?.call.args.len);
    try testing.expect(b.stmts[1].let_decl.init.?.* == .index);
    const z_call = b.stmts[2].let_decl.init.?;
    try testing.expect(z_call.* == .call);
    try testing.expect(z_call.call.args[0].* == .binary);
    try testing.expectEqual(@as(usize, 1), b.stmts[3].return_stmt.value.?.call.args.len);
}

test "parser: semicolons accepted as terminators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn f() -> void { let x = 1; let y = 2; }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 2), b.stmts.len);
    try testing.expect(b.tail == null);
}

test "parser: block tail expression rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> i32 {
        \\    let a = { 1 + 2 };
        \\    let b = {
        \\        1
        \\    };
        \\    let c = { let q = 1; q };
        \\    let d = { 5; };
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    const a = b.stmts[0].let_decl.init.?.block;
    try testing.expect(a.tail != null and a.stmts.len == 0);
    const bb = b.stmts[1].let_decl.init.?.block;
    try testing.expect(bb.tail != null and bb.stmts.len == 0);
    const c = b.stmts[2].let_decl.init.?.block;
    try testing.expect(c.tail != null and c.stmts.len == 1);
    const d = b.stmts[3].let_decl.init.?.block;
    try testing.expect(d.tail == null and d.stmts.len == 1);
}

test "parser: multiline block comment is trivia between statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let x = 1 /* comment
        \\    spanning lines */;
        \\    let y = 2;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 2), b.stmts.len);
}

test "parser: M1.1 E0104 missing ';' after let (message + note)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let x = 1
        \\    return;
        \\}
    ;
    _ = try parseFile(arena.allocator(), src, &bag);
    var saw = false;
    for (bag.items.items) |d| {
        if (!std.mem.eql(u8, d.code, "E0104")) continue;
        if (std.mem.indexOf(u8, d.message, "expected ';' after statement") == null) continue;
        saw = true;
        try testing.expect(d.note != null);
        try testing.expect(std.mem.indexOf(u8, d.note.?, "Z statements must end with ';'") != null);
    }
    try testing.expect(saw);
}

test "parser: M1.1 E0104 missing ';' after return" {
    try expectCodes("fn f() -> i32 {\n    return 1\n}", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after expression statement" {
    try expectCodes("fn f() -> void {\n    foo()\n    bar();\n}", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after module declaration" {
    try expectCodes("module main\n", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after import" {
    try expectCodes("import std.io\n", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after const" {
    try expectCodes("const X: i32 = 1\n", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after break/continue" {
    try expectCodes("fn f() -> void {\n    while (true) {\n        break\n    }\n}", &.{"E0104"});
}

test "parser: M1.1 E0104 missing ';' after defer expr" {
    try expectCodes("fn f() -> void {\n    defer cleanup()\n}", &.{"E0104"});
}

test "parser: M1.1 E0105 expected expression" {
    try expectCodes("fn f() -> i32 { let x = 1 +; }", &.{"E0105"});
}

test "parser: M1.1 block-like statements need no ';' (tail if expression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn sign(x: i32) -> i32 {
        \\    if (x > 0) {
        \\        1
        \\    } else if (x < 0) {
        \\        -1
        \\    } else {
        \\        0
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 0), b.stmts.len);
    try testing.expect(b.tail != null and b.tail.?.* == .if_expr);
}

test "parser: M1.1 tail expression `fn f() -> i32 { 1 }`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn f() -> i32 { 1 }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 0), b.stmts.len);
    try testing.expect(b.tail != null and b.tail.?.* == .int_lit);
}

test "parser: M1.1 tail expression `{ let x = 1; x }`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> i32 {
        \\    let a = { let x = 1; x };
        \\    return a;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 2), b.stmts.len);
    const inner = b.stmts[0].let_decl.init.?.block;
    try testing.expectEqual(@as(usize, 1), inner.stmts.len);
    try testing.expect(inner.tail != null and inner.tail.?.* == .ident);
}

test "parser: M1.1 optional ';' after block-like statements yields no empty stmt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(c: bool) -> void {
        \\    if (c) { }
        \\    ;
        \\    ;
        \\    while (false) { };
        \\    {
        \\    };
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    // if, while, block, return — the swallowed `;` produce no statement nodes.
    try testing.expectEqual(@as(usize, 4), b.stmts.len);
    try testing.expect(b.tail == null);
}

test "parser: E0104 malformed declaration recovers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn ( { }
        \\let x = 1;
        \\fn ok() -> void { }
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expect(bag.error_count >= 1);
    // Recovery must still find the valid trailing declaration.
    var found_ok = false;
    for (file.items) |it| {
        if (it == .fn_decl and std.mem.eql(u8, it.fn_decl.name, "ok")) found_ok = true;
    }
    try testing.expect(found_ok);
}

test "parser: recovery handles stray closing brace at top level" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "}\nfn f() -> void { }\n", &bag);
    try testing.expect(bag.error_count >= 1);
    try testing.expectEqual(@as(usize, 1), file.items.len);
}

test "parser: garbage input cannot hang and reports diagnostics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src = "fn fn fn { { { } } ) ] @ # $ let var = \n struct\n enum\n";
    _ = try parseFile(arena.allocator(), src, &bag);
    try testing.expect(bag.error_count >= 1);
}

test "parser: unsupported async reports E0105 (not silently ignored)" {
    try expectCodes("fn f() -> void { async { } }", &.{"E0105"});
}

test "parser: interface method signature with semicolon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\    fn name(self: &Self) -> str;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items[0].interface_decl.methods.len);
}

// ---- additional hardening tests -------------------------------------------

test "parser: else on its own line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(c: bool) -> i32 {
        \\    if (c) {
        \\        return 1;
        \\    }
        \\    else {
        \\        return 2;
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    // The if/else is the last expression statement, so it becomes the tail.
    try testing.expect(b.tail != null and b.tail.?.* == .if_expr);
    try testing.expect(b.tail.?.if_expr.else_block != null);
}

test "parser: nested generic annotation followed by assignment (>>= split)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(m: Map<str, List<i32>>) -> void {
        \\    let x: Map<str, List<i32>>= m;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .let_decl);
    try testing.expect(b.stmts[0].let_decl.ty != null);
}

test "parser: generic struct declaration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src = "struct List<T> {\n    items: []T\n}\n";
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const s = file.items[0].struct_decl;
    try testing.expectEqual(@as(usize, 1), s.generics.len);
    try testing.expectEqualStrings("T", s.generics[0].name);
    try testing.expect(s.fields[0].ty.* == .slice);
}

test "parser: dyn type is represented as named \"dyn Shape\"" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn f(s: dyn Shape) -> void { }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const ty = firstFn(file).params[0].ty;
    try testing.expect(ty.* == .named);
    try testing.expectEqualStrings("dyn Shape", ty.named.name);
}

test "parser: file attributes other than unsafe are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\#![allow(dead_code)]
        \\#![unsafe]
        \\
        \\fn f() -> void { }
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(file.is_unsafe);
}

test "parser: allow(unsafe) does not mark the file unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "#![allow(unsafe)]\nfn f() -> void { }\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(!file.is_unsafe);
}

test "parser: defer block and for over a call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    defer {
        \\        cleanup();
        \\    }
        \\    for item in get_items() {
        \\        use(item);
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .defer_stmt);
    try testing.expect(b.stmts[0].defer_stmt.body.* == .block_stmt);
    try testing.expect(b.stmts[1].* == .for_stmt);
    try testing.expect(b.stmts[1].for_stmt.iter.* == .call);
}

test "parser: attribute before pub fn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "#[test] pub fn t() -> void { }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = firstFn(file);
    try testing.expect(f.isTest());
    try testing.expectEqual(ast.Visibility.public, f.visibility);
}

test "parser: block-level try containing an inner catch (parsed; E0602 is checker work)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> !void {
        \\    try {
        \\        let x = g() catch 0;
        \\        h(x)
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.tail.?.* == .try_block);
    const inner = b.tail.?.try_block.block;
    try testing.expectEqual(@as(usize, 1), inner.stmts.len); // `let x = ...`
    try testing.expect(inner.tail != null and inner.tail.?.* == .call); // `h(x)` is the tail
}

test "parser: struct literal as call argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn f() -> void { g(Point { x: 1 }, 2) }", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const call = firstFn(file).body.?.tail.?;
    try testing.expect(call.* == .call);
    try testing.expect(call.call.args[0].* == .struct_init);
}

test "parser: const with struct literal initializer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "const ORIGIN: Point = Point { x: 0.0, y: 0.0 };\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(file.items[0].const_decl.value.* == .struct_init);
}

test "parser: CRLF line endings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src = "fn f() -> i32 {\r\n    let x = 1;\r\n    return x;\r\n}\r\n";
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), firstFn(file).body.?.stmts.len);
}

test "parser: comment-only file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "// only a comment\n/// doc\n/* block */\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 0), file.items.len);
}

test "parser: nested block comment across lines is trivia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = 1 /* outer /* inner
        \\    */ still outer */;
        \\    let b = 2;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), firstFn(file).body.?.stmts.len);
}

test "parser: match on call subject" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> i32 {
        \\    match get_op() {
        \\        .add => { return 1; }
        \\        else => { return 0; }
        \\    }
        \\    return 0;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const m = firstFn(file).body.?.stmts[0].expr_stmt.expr.match_expr;
    try testing.expect(m.subject.* == .call);
}

test "parser: struct literal inside for body (allow_struct_init restore)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(items: []i32) -> void {
        \\    for item in items {
        \\        let p = Point { x: item };
        \\        use(p);
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?.stmts[0].for_stmt.body;
    try testing.expect(body.stmts[0].* == .let_decl);
    try testing.expect(body.stmts[0].let_decl.init.?.* == .struct_init);
}

// ---------------------------------------------------------------------------
// M1.1 strict semicolon tests (RFC-0001 / ADR-0004)
// ---------------------------------------------------------------------------
// In strict mode a `;` is mandatory for statement-like constructs; block-like
// statements take one optional `;`; a trailing expression before `}` is a tail
// expression without `;`. Newlines are pure layout trivia (except in member
// lists, where they separate members).

test "parser: semicolons after module/import/const (M1.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\module main;
        \\
        \\import std.io;
        \\import std.text as txt;
        \\
        \\const MAX: usize = 1024;
        \\pub const NAME = "z";
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqualStrings("main", file.module);
    try testing.expectEqual(@as(usize, 2), file.imports.len);
    try testing.expectEqualStrings("txt", file.imports[1].alias.?);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    try testing.expect(file.items[0].const_decl.ty != null);
    try testing.expectEqual(ast.Visibility.public, file.items[1].const_decl.visibility);
}

test "parser: semicolons after extern fn and interface signatures (M1.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\extern fn strlen(s: str) -> usize;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\    fn name(self: &Self) -> str;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    const strlen = file.items[0].fn_decl;
    try testing.expect(strlen.is_extern and strlen.body == null);
    const iface = file.items[1].interface_decl;
    try testing.expectEqual(@as(usize, 2), iface.methods.len);
    try testing.expect(iface.methods[0].body == null);
    try testing.expect(iface.methods[1].body == null);
}

test "parser: statement semicolons, one-line statements, optional block-like ';' (M1.1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(c: bool, xs: []i32) -> void {
        \\    let x = 1;
        \\    var y: i32 = 2; var z = 3;
        \\    y = 4;
        \\    y += 1;
        \\    if (c) { };
        \\    while (false) { }
        \\    for i in xs { }
        \\    {
        \\    };
        \\    ;
        \\    defer cleanup();
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    // let, var, var, assign, compound, if, while, for, block, defer, return
    try testing.expectEqual(@as(usize, 11), b.stmts.len);
    try testing.expect(b.tail == null);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
}

// ---------------------------------------------------------------------------
// M2-1 concrete error sets (RFC-0002)
// ---------------------------------------------------------------------------

test "parser: M2.1 error set declaration (newline-separated variants)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error FileError {
        \\    not_found
        \\    permission_denied
        \\    is_a_directory
        \\}
        \\
        \\fn f() -> void {
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    try testing.expect(file.items[0] == .error_set_decl);
    const es = file.items[0].error_set_decl;
    try testing.expectEqualStrings("FileError", es.name);
    try testing.expectEqual(ast.Visibility.private, es.visibility);
    try testing.expectEqual(@as(usize, 3), es.variants.len);
    try testing.expectEqualStrings("not_found", es.variants[0].name);
    try testing.expectEqualStrings("permission_denied", es.variants[1].name);
    try testing.expectEqualStrings("is_a_directory", es.variants[2].name);
}

test "parser: M2.1 pub error set with comma-separated variants and trailing comma" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub error IOError { read, write, }
        \\
        \\const BUF: usize = 8;
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const es = file.items[0].error_set_decl;
    try testing.expectEqualStrings("IOError", es.name);
    try testing.expectEqual(ast.Visibility.public, es.visibility);
    try testing.expectEqual(@as(usize, 2), es.variants.len);
    try testing.expectEqualStrings("read", es.variants[0].name);
    try testing.expectEqualStrings("write", es.variants[1].name);
}

test "parser: M2.1 empty error set is accepted (checker owns diagnostics)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "error Empty { }\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(file.items[0] == .error_set_decl);
    try testing.expectEqual(@as(usize, 0), file.items[0].error_set_decl.variants.len);
}

test "parser: M2.1 ';' after error set declaration is optional and swallowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "error E { a };\nfn f() -> void { return; }\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
}

test "parser: M2.1 Set!T return type (concrete error set union)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error FileError { not_found, permission_denied }
        \\
        \\fn read(path: str) -> FileError![]u8 {
        \\    return error.not_found;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = file.items[1].fn_decl;
    const ret = f.ret.?;
    try testing.expect(ret.* == .error_set_union);
    try testing.expectEqualStrings("FileError", ret.error_set_union.set);
    try testing.expect(ret.error_set_union.payload.* == .slice);
}

test "parser: M2.1 Set!T mixed with inferred !T and nested payloads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error E { io }
        \\
        \\fn any_err() -> !i32 {
        \\    return 0;
        \\}
        \\
        \\fn concrete() -> E!i32 {
        \\    return error.io;
        \\}
        \\
        \\fn opt_payload() -> E!?i32 {
        \\    return 0;
        \\}
        \\
        \\fn void_payload() -> E!void {
        \\    return;
        \\}
        \\
        \\fn slice_payload(xs: []u8) -> E![]u8 {
        \\    return xs;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 6), file.items.len);
    const any_ret = file.items[1].fn_decl.ret.?;
    try testing.expect(any_ret.* == .error_union);
    const concrete = file.items[2].fn_decl.ret.?;
    try testing.expect(concrete.* == .error_set_union);
    try testing.expectEqualStrings("E", concrete.error_set_union.set);
    try testing.expect(concrete.error_set_union.payload.* == .named);
    const opt = file.items[3].fn_decl.ret.?;
    try testing.expect(opt.* == .error_set_union and opt.error_set_union.payload.* == .optional);
    const void_ret = file.items[4].fn_decl.ret.?;
    try testing.expect(void_ret.* == .error_set_union);
    try testing.expectEqualStrings("void", void_ret.error_set_union.payload.named.name);
    const slice_ret = file.items[5].fn_decl.ret.?;
    try testing.expect(slice_ret.* == .error_set_union and slice_ret.error_set_union.payload.* == .slice);
}

test "parser: M2.1 Set!T in params, fields and function types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error E { io }
        \\
        \\struct Holder {
        \\    cb: fn (i32) -> E!i32
        \\}
        \\
        \\fn use(cb: fn (i32) -> E!i32, x: E!i32) -> void {
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const holder = file.items[1].struct_decl;
    const cb_ty = holder.fields[0].ty;
    try testing.expect(cb_ty.* == .func);
    try testing.expect(cb_ty.func.ret.?.* == .error_set_union);
    const use_f = file.items[2].fn_decl;
    try testing.expect(use_f.params[1].ty.* == .error_set_union);
}

test "parser: M2.1 contextual 'error' still works as an identifier" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error E { io }
        \\
        \\fn f() -> void {
        \\    let error = 1;
        \\    return;
        \\}
        \\
        \\fn error_name() -> E!i32 {
        \\    return error.io;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 3), file.items.len);
    const body = file.items[1].fn_decl.body.?;
    try testing.expectEqualStrings("error", body.stmts[0].let_decl.name);
    // `error.io` still becomes the error-literal ident form.
    const ret = file.items[2].fn_decl.body.?.stmts[0].return_stmt.value.?;
    try testing.expect(ret.* == .ident);
    try testing.expectEqualStrings("error.io", ret.ident.name);
}

test "parser: M2.1 error set recovery - missing '}' reports E0104" {
    try expectCodes("error E {\n    a\n", &.{"E0104"});
}

test "parser: M2.1 error set recovery - missing variant name reports E0104" {
    try expectCodes("error E {, a }\n", &.{"E0104"});
}

test "parser: M2.1 error set item mixed with other declarations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\module main;
        \\
        \\import std.io;
        \\
        \\pub error AppError { bad_input }
        \\
        \\enum Mode { fast, slow }
        \\
        \\const LIMIT: i32 = 3;
        \\
        \\pub fn run() -> AppError!void {
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 4), file.items.len);
    try testing.expect(file.items[0] == .error_set_decl);
    try testing.expect(file.items[1] == .enum_decl);
    try testing.expect(file.items[2] == .const_decl);
    try testing.expect(file.items[3] == .fn_decl);
    try testing.expect(file.items[3].fn_decl.ret.?.* == .error_set_union);
}

test "parser: M2.1 error set declaration tolerates layout newlines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error
        \\E
        \\{
        \\    a
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(file.items[0] == .error_set_decl);
    try testing.expectEqualStrings("E", file.items[0].error_set_decl.name);
    try testing.expectEqual(@as(usize, 1), file.items[0].error_set_decl.variants.len);
}

test "parser: M2.1 Set!T tolerates a layout newline before '!'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error E { io }
        \\
        \\fn f() -> E
        \\!i32 {
        \\    return 0;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const ret = file.items[1].fn_decl.ret.?;
    try testing.expect(ret.* == .error_set_union);
    try testing.expectEqualStrings("E", ret.error_set_union.set);
}

// ---------------------------------------------------------------------------
// M2-3 generic enum declarations (contract v1.6 / RFC-0005)
// ---------------------------------------------------------------------------

test "parser: M2.3 generic enum declaration with payload referencing T" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\enum Maybe<T> {
        \\    none,
        \\    some(T),
        \\}
        \\
        \\fn f() -> void {
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);
    try testing.expect(file.items[0] == .enum_decl);
    const e = file.items[0].enum_decl;
    try testing.expectEqualStrings("Maybe", e.name);
    try testing.expectEqual(ast.Visibility.private, e.visibility);
    try testing.expectEqual(@as(usize, 1), e.generics.len);
    try testing.expectEqualStrings("T", e.generics[0].name);
    try testing.expectEqual(@as(usize, 2), e.variants.len);
    try testing.expect(e.variants[0].payload == null);
    try testing.expect(e.variants[1].payload != null);
    try testing.expectEqualStrings("T", e.variants[1].payload.?.named.name);
}

test "parser: M2.3 pub generic enum with constraint and multiple params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub enum Result<T: Ordered, E> {
        \\    ok(T)
        \\    err(E)
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const e = file.items[0].enum_decl;
    try testing.expectEqualStrings("Result", e.name);
    try testing.expectEqual(ast.Visibility.public, e.visibility);
    try testing.expectEqual(@as(usize, 2), e.generics.len);
    try testing.expectEqualStrings("T", e.generics[0].name);
    try testing.expectEqual(@as(usize, 1), e.generics[0].constraints.len);
    try testing.expectEqualStrings("Ordered", e.generics[0].constraints[0]);
    try testing.expectEqualStrings("E", e.generics[1].name);
    try testing.expectEqual(@as(usize, 2), e.variants.len);
    try testing.expectEqualStrings("T", e.variants[0].payload.?.named.name);
    try testing.expectEqualStrings("E", e.variants[1].payload.?.named.name);
}

test "parser: M2.3 non-generic enum still has empty generics (no regression)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "enum Op { add, sub, number(i32) }\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const e = file.items[0].enum_decl;
    try testing.expectEqual(@as(usize, 0), e.generics.len);
    try testing.expectEqual(@as(usize, 3), e.variants.len);
}

test "parser: M2.3 generic enum payload with composite type and nesting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\enum Tree<T> {
        \\    leaf(T)
        \\    branch([]Tree<T>)
        \\    empty
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const e = file.items[0].enum_decl;
    try testing.expectEqual(@as(usize, 1), e.generics.len);
    try testing.expectEqual(@as(usize, 3), e.variants.len);
    const branch_payload = e.variants[1].payload.?;
    try testing.expect(branch_payload.* == .slice);
    const inner = branch_payload.slice;
    try testing.expectEqualStrings("Tree", inner.named.name);
    try testing.expectEqual(@as(usize, 1), inner.named.args.len);
    try testing.expectEqualStrings("T", inner.named.args[0].named.name);
}

test "parser: M2.3 generic interface declaration parses (RFC-0019)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "interface Foo<T> { fn f(self: &Self) -> T; }\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const iface = file.items[0].interface_decl;
    try testing.expectEqual(@as(usize, 1), iface.generics.len);
    try testing.expectEqualStrings("T", iface.generics[0].name);
}

// ---------------------------------------------------------------------------
// M2-6 explicit type arguments (RFC-0007): turbofish, explicit init, @sizeOf(T)
// ---------------------------------------------------------------------------

test "parser: M2.6 turbofish calls (single/multi/nested/method)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = make<i32>();
        \\    let b = find_max<i32>(items);
        \\    let c = Box<Box<i32>>(x);
        \\    let d = b.with<str>("x");
        \\    let e = make<Pair<i32, str>>(y);
        \\    let u = make<i32>().?;
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;

    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .call);
    try testing.expectEqual(@as(usize, 1), a.call.type_args.len);
    try testing.expectEqualStrings("i32", a.call.type_args[0].named.name);
    try testing.expectEqual(@as(usize, 0), a.call.args.len);
    try testing.expectEqualStrings("make", a.call.callee.ident.name);

    const bcall = b.stmts[1].let_decl.init.?;
    try testing.expect(bcall.* == .call);
    try testing.expectEqual(@as(usize, 1), bcall.call.type_args.len);
    try testing.expectEqual(@as(usize, 1), bcall.call.args.len);

    const c = b.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .call);
    // `Box<Box<i32>>(x)` — callee `Box`, explicit type arg `Box<i32>`.
    const c_arg = c.call.type_args[0];
    try testing.expectEqualStrings("Box", c_arg.named.name);
    try testing.expectEqual(@as(usize, 1), c_arg.named.args.len);
    try testing.expectEqualStrings("i32", c_arg.named.args[0].named.name);

    // Turbofish on a method call: callee is a field access.
    const d = b.stmts[3].let_decl.init.?;
    try testing.expect(d.* == .call);
    try testing.expect(d.call.callee.* == .field);
    try testing.expectEqualStrings("with", d.call.callee.field.name);
    try testing.expectEqual(@as(usize, 1), d.call.type_args.len);
    try testing.expectEqualStrings("str", d.call.type_args[0].named.name);
    try testing.expectEqual(@as(usize, 1), d.call.args.len);

    const e = b.stmts[4].let_decl.init.?;
    try testing.expectEqualStrings("Pair", e.call.type_args[0].named.name);
    try testing.expectEqual(@as(usize, 2), e.call.type_args[0].named.args.len);

    // Postfix continues after a turbofish call.
    const u = b.stmts[5].let_decl.init.?;
    try testing.expect(u.* == .unwrap);
    try testing.expect(u.unwrap.operand.* == .call);
    try testing.expectEqual(@as(usize, 1), u.unwrap.operand.call.type_args.len);
}

test "parser: M2.6 explicit struct init type args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let b = Box<i32> { value: 7 };
        \\    let p = Pair<str, i32> { first: "x", second: 1 };
        \\    let n = Box<i32>{ value: 7 };
        \\    let nested = Box<Box<i32>> { value: n };
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;

    const box = b.stmts[0].let_decl.init.?;
    try testing.expect(box.* == .struct_init);
    try testing.expectEqualStrings("Box", box.struct_init.type_name);
    try testing.expectEqual(@as(usize, 1), box.struct_init.type_args.len);
    try testing.expectEqualStrings("i32", box.struct_init.type_args[0].named.name);
    try testing.expectEqual(@as(usize, 1), box.struct_init.fields.len);

    const pair = b.stmts[1].let_decl.init.?;
    try testing.expect(pair.* == .struct_init);
    try testing.expectEqual(@as(usize, 2), pair.struct_init.type_args.len);
    try testing.expectEqualStrings("str", pair.struct_init.type_args[0].named.name);
    try testing.expectEqualStrings("i32", pair.struct_init.type_args[1].named.name);
    try testing.expectEqual(@as(usize, 2), pair.struct_init.fields.len);

    const no_space = b.stmts[2].let_decl.init.?;
    try testing.expect(no_space.* == .struct_init);
    try testing.expectEqual(@as(usize, 1), no_space.struct_init.type_args.len);

    const nested = b.stmts[3].let_decl.init.?;
    try testing.expect(nested.* == .struct_init);
    const nested_arg = nested.struct_init.type_args[0];
    try testing.expectEqualStrings("Box", nested_arg.named.name);
    try testing.expectEqualStrings("i32", nested_arg.named.args[0].named.name);
}

test "parser: M2.6 '<' disambiguation - comparisons are not turbofish" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = 1 < 2;
        \\    let b = x<y;
        \\    let c = x < y and z > w;
        \\    let d = f < T > (x);
        \\    let g = 1 < 2;
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;

    // `1 < 2` and `x<y` stay comparisons (`<` not followed by a balanced `>`).
    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .binary and a.binary.op == .lt);
    const bx = b.stmts[1].let_decl.init.?;
    try testing.expect(bx.* == .binary and bx.binary.op == .lt);
    // `x < y and z > w`
    const c = b.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .binary and c.binary.op == .and_);
    try testing.expect(c.binary.lhs.* == .binary and c.binary.lhs.binary.op == .lt);
    try testing.expect(c.binary.rhs.* == .binary and c.binary.rhs.binary.op == .gt);
    // `f < T > (x)` — whitespace before `<` disables turbofish: comparisons.
    const d = b.stmts[3].let_decl.init.?;
    try testing.expect(d.* == .binary and d.binary.op == .gt);
    try testing.expect(d.binary.lhs.* == .binary and d.binary.lhs.binary.op == .lt);
    // Adjacent `a<b>(c)` is a turbofish call by the RFC rule.
    const file2 = try parseFile(arena.allocator(), "fn h() -> void {\n    let q = a<b>(c);\n    return;\n}\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const q = firstFn(file2).body.?.stmts[0].let_decl.init.?;
    try testing.expect(q.* == .call);
    try testing.expectEqual(@as(usize, 1), q.call.type_args.len);
    try testing.expectEqualStrings("b", q.call.type_args[0].named.name);
}

test "parser: M2.6 @sizeOf(Type) parses a TypeRef" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\const A: usize = @sizeOf(i32);
        \\const B: usize = @sizeOf(Point);
        \\const C: usize = @sizeOf(dyn Shape);
        \\const D: usize = @sizeOf([16]i32);
        \\const E: usize = @sizeOf([]u8);
        \\const F: usize = @sizeOf(?i32);
        \\const G: usize = @sizeOf(E!i32);
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 7), file.items.len);

    const a = file.items[0].const_decl.value;
    try testing.expect(a.* == .builtin);
    try testing.expectEqualStrings("@sizeOf", a.builtin.name);
    try testing.expectEqual(@as(usize, 0), a.builtin.args.len);
    try testing.expectEqualStrings("i32", a.builtin.type_arg.?.named.name);

    const b = file.items[1].const_decl.value;
    try testing.expectEqualStrings("Point", b.builtin.type_arg.?.named.name);

    const c = file.items[2].const_decl.value;
    try testing.expectEqualStrings("dyn Shape", c.builtin.type_arg.?.named.name);

    const d = file.items[3].const_decl.value;
    try testing.expect(d.builtin.type_arg.?.* == .array);
    try testing.expectEqual(@as(u64, 16), d.builtin.type_arg.?.array.len);
    try testing.expectEqualStrings("i32", d.builtin.type_arg.?.array.elem.named.name);

    const e = file.items[4].const_decl.value;
    try testing.expect(e.builtin.type_arg.?.* == .slice);
    const f = file.items[5].const_decl.value;
    try testing.expect(f.builtin.type_arg.?.* == .optional);
    const g = file.items[6].const_decl.value;
    try testing.expect(g.builtin.type_arg.?.* == .error_set_union);
    try testing.expectEqualStrings("E", g.builtin.type_arg.?.error_set_union.set);
}

test "parser: M2.6 @sizeOf(expr) fallback and other builtins unaffected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(x: i32) -> void {
        \\    let a = @sizeOf(1 + 2);
        \\    let b = @print("hi");
        \\    let c = @sizeOf(get_n());
        \\    let d = @sizeOf(x);
        \\    let e = @sizeOf(Point { x: 1 });
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;

    // Non-type expression: silent fallback to an expression argument.
    const a = b.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .builtin and a.builtin.type_arg == null);
    try testing.expectEqual(@as(usize, 1), a.builtin.args.len);
    try testing.expect(a.builtin.args[0].* == .binary);

    // Other builtins keep expression arguments.
    const pb = b.stmts[1].let_decl.init.?;
    try testing.expectEqualStrings("@print", pb.builtin.name);
    try testing.expect(pb.builtin.type_arg == null);
    try testing.expectEqual(@as(usize, 1), pb.builtin.args.len);

    const c = b.stmts[2].let_decl.init.?;
    try testing.expect(c.builtin.type_arg == null);
    try testing.expectEqual(@as(usize, 1), c.builtin.args.len);
    try testing.expect(c.builtin.args[0].* == .call);

    // A bare identifier is treated as a *type* by the type-first rule.
    const d = b.stmts[3].let_decl.init.?;
    try testing.expect(d.builtin.type_arg != null);
    try testing.expectEqualStrings("x", d.builtin.type_arg.?.named.name);

    // Struct literal is not a type: fallback to expression.
    const e = b.stmts[4].let_decl.init.?;
    try testing.expect(e.builtin.type_arg == null);
    try testing.expectEqual(@as(usize, 1), e.builtin.args.len);
    try testing.expect(e.builtin.args[0].* == .struct_init);
}

test "parser: M2.6 malformed turbofish reports E0104 and recovers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let x = g<,>(1);
        \\    return;
        \\}
    ;
    _ = try parseFile(arena.allocator(), src, &bag);
    try testing.expect(bag.error_count >= 1);
    var saw_e0104 = false;
    for (bag.items.items) |d| {
        if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
    }
    try testing.expect(saw_e0104);
}

// ---------------------------------------------------------------------------
// M2-9a structured concurrency (RFC-0009): scope / spawn / detach
// ---------------------------------------------------------------------------

test "parser: M2.9a scope block empty/nested/expression position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    scope {
        \\    }
        \\    scope {
        \\        scope {
        \\            helper();
        \\        }
        \\        spawn worker(&counter, 100);
        \\    }
        \\    let s = scope { helper(); };
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 4), b.stmts.len);

    // Empty scope as a statement (block-like: no `;` required).
    const outer = b.stmts[0].expr_stmt.expr;
    try testing.expect(outer.* == .scope_block);
    try testing.expectEqual(@as(usize, 0), outer.scope_block.body.stmts.len);

    // Nested scope + spawn inside.
    const second = b.stmts[1].expr_stmt.expr;
    try testing.expect(second.* == .scope_block);
    try testing.expectEqual(@as(usize, 2), second.scope_block.body.stmts.len);
    const nested = second.scope_block.body.stmts[0].expr_stmt.expr;
    try testing.expect(nested.* == .scope_block);
    try testing.expect(second.scope_block.body.stmts[1].* == .spawn_stmt);

    // Scope in expression position (let initializer); checker reports E0714.
    const s_init = b.stmts[2].let_decl.init.?;
    try testing.expect(s_init.* == .scope_block);
    try testing.expectEqual(@as(usize, 1), s_init.scope_block.body.stmts.len);
}

test "parser: M2.9a scope as block tail and optional ';'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    // Block-like scope as the block tail (no ';').
    const src_tail =
        \\fn g() -> void {
        \\    scope {
        \\        helper();
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src_tail, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const g = firstFn(file).body.?;
    try testing.expectEqual(@as(usize, 0), g.stmts.len);
    try testing.expect(g.tail != null and g.tail.?.* == .scope_block);

    // Optional ';' after a block-like scope is swallowed (no empty stmt node).
    var bag2 = diag.DiagBag.init(arena.allocator());
    const src_semi =
        \\fn h() -> void {
        \\    scope { };
        \\    ;
        \\    return;
        \\}
    ;
    const file2 = try parseFile(arena.allocator(), src_semi, &bag2);
    try testing.expectEqual(@as(usize, 0), bag2.error_count);
    const h = firstFn(file2).body.?;
    try testing.expectEqual(@as(usize, 2), h.stmts.len); // scope stmt + return
    try testing.expect(h.stmts[0].* == .expr_stmt);
    try testing.expect(h.stmts[0].expr_stmt.expr.* == .scope_block);
}

test "parser: M2.9a spawn/detach statements (top-level/method/generic)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    scope {
        \\        spawn worker(&counter, 100);
        \\        spawn obj.run();
        \\        spawn make<i32>();
        \\        detach background(&cfg);
        \\        detach spawn_like();
        \\    }
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?.stmts[0].expr_stmt.expr.scope_block.body;
    try testing.expectEqual(@as(usize, 5), body.stmts.len);

    const s0 = body.stmts[0];
    try testing.expect(s0.* == .spawn_stmt);
    try testing.expect(!s0.spawn_stmt.detach);
    try testing.expect(s0.spawn_stmt.callee.* == .call);
    try testing.expectEqual(@as(usize, 2), s0.spawn_stmt.callee.call.args.len);

    // Method call: callee is a field access inside the call expression.
    const s1 = body.stmts[1];
    try testing.expect(s1.* == .spawn_stmt);
    try testing.expect(s1.spawn_stmt.callee.* == .call);
    try testing.expect(s1.spawn_stmt.callee.call.callee.* == .field);
    try testing.expectEqualStrings("run", s1.spawn_stmt.callee.call.callee.field.name);

    // Generic instance call (turbofish) inside spawn.
    const s2 = body.stmts[2];
    try testing.expect(s2.* == .spawn_stmt);
    try testing.expectEqual(@as(usize, 1), s2.spawn_stmt.callee.call.type_args.len);
    try testing.expectEqualStrings("i32", s2.spawn_stmt.callee.call.type_args[0].named.name);

    const s3 = body.stmts[3];
    try testing.expect(s3.* == .spawn_stmt and s3.spawn_stmt.detach);
    try testing.expect(s3.spawn_stmt.callee.* == .call);
    try testing.expectEqual(@as(usize, 1), s3.spawn_stmt.callee.call.args.len);

    const s4 = body.stmts[4];
    try testing.expect(s4.* == .spawn_stmt and s4.spawn_stmt.detach);
    try testing.expect(s4.spawn_stmt.callee.* == .call);

    // spawn/detach outside a scope parse fine (checker reports E0710).
    var bag2 = diag.DiagBag.init(arena.allocator());
    const file2 = try parseFile(arena.allocator(),
        \\fn outside() -> void {
        \\    spawn worker();
        \\    detach background();
        \\    return;
        \\}
    , &bag2);
    try testing.expectEqual(@as(usize, 0), bag2.error_count);
    try testing.expectEqual(@as(usize, 3), firstFn(file2).body.?.stmts.len);
}

test "parser: M2.9a spawn/detach require ';'" {
    try expectCodes("fn f() -> void {\n    scope {\n        spawn worker()\n    }\n}", &.{"E0104"});
    try expectCodes("fn f() -> void {\n    detach background()\n}", &.{"E0104"});
}

test "parser: M2.9a non-call spawn target is accepted (checker E0713)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(),
        \\fn f() -> void {
        \\    spawn 1;
        \\    detach not_a_call;
        \\    return;
        \\}
    , &bag);
    // Contract v1.9: the parser stores the expression; checker diagnoses E0713.
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const b = firstFn(file).body.?;
    try testing.expect(b.stmts[0].* == .spawn_stmt);
    try testing.expect(b.stmts[0].spawn_stmt.callee.* == .int_lit);
    try testing.expect(b.stmts[1].* == .spawn_stmt);
    try testing.expect(b.stmts[1].spawn_stmt.callee.* == .ident);
}

test "parser: M2.9a empty spawn reports E0104" {
    try expectCodes("fn f() -> void {\n    spawn;\n    return;\n}", &.{"E0104"});
}

// ---------------------------------------------------------------------------
// M2-19 comptime value parameters (RFC-0015)
// ---------------------------------------------------------------------------

test "parser: M2.19 comptime params on fn/struct/class/enum" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn make<T, comptime N: usize>(n: i32) -> void {
        \\    return;
        \\}
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\class C<comptime N: usize> {
        \\    n: usize
        \\}
        \\
        \\enum E<T, comptime N: usize> {
        \\    none,
        \\    some([N]T),
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 4), file.items.len);

    const fn_decl = file.items[0].fn_decl;
    try testing.expectEqual(@as(usize, 2), fn_decl.generics.len);
    try testing.expect(!fn_decl.generics[0].is_comptime);
    try testing.expectEqualStrings("T", fn_decl.generics[0].name);
    try testing.expect(fn_decl.generics[1].is_comptime);
    try testing.expectEqualStrings("N", fn_decl.generics[1].name);
    try testing.expectEqualStrings("usize", fn_decl.generics[1].constraints[0]);

    const buf = file.items[1].struct_decl;
    try testing.expectEqual(@as(usize, 2), buf.generics.len);
    try testing.expect(buf.generics[1].is_comptime);
    try testing.expect(buf.fields[0].ty.* == .array_param);
    try testing.expectEqualStrings("N", buf.fields[0].ty.array_param.name);
    try testing.expectEqualStrings("T", buf.fields[0].ty.array_param.elem.named.name);

    const cls = file.items[2].struct_decl;
    try testing.expectEqual(ast.AggregateKind.class, cls.kind);
    try testing.expectEqual(@as(usize, 1), cls.generics.len);
    try testing.expect(cls.generics[0].is_comptime);

    const en = file.items[3].enum_decl;
    try testing.expectEqual(@as(usize, 2), en.generics.len);
    try testing.expect(en.generics[1].is_comptime);
    try testing.expect(en.variants[1].payload.?.* == .array_param);
    try testing.expectEqualStrings("N", en.variants[1].payload.?.array_param.name);
}

test "parser: M2.19 integer value type args + [N]T in all positions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn make<comptime N: usize>() -> void {
        \\    return;
        \\}
        \\
        \\fn f() -> void {
        \\    let a: Buf<i32, 4>;
        \\    let b = make<4>();
        \\    let c = Buf<i32, 4> { data: [4]i32{1, 2, 3, 4} };
        \\    let d: [N]i32 = arr;
        \\    let e: [4]i32 = arr;
        \\    let g: [N][M]i32 = arr;
        \\    let h = [N]i32{1, 2};
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = file.items[1].fn_decl;
    const b = f.body.?;

    // Type position: `Buf<i32, 4>` -> named args [i32, int_lit 4].
    const a_ty = b.stmts[0].let_decl.ty.?;
    try testing.expect(a_ty.* == .named);
    try testing.expectEqualStrings("Buf", a_ty.named.name);
    try testing.expectEqual(@as(usize, 2), a_ty.named.args.len);
    try testing.expectEqualStrings("i32", a_ty.named.args[0].named.name);
    try testing.expect(a_ty.named.args[1].* == .int_lit);
    try testing.expectEqual(@as(u64, 4), a_ty.named.args[1].int_lit);

    // Turbofish value arg: `make<4>()`.
    const b_call = b.stmts[1].let_decl.init.?;
    try testing.expect(b_call.* == .call);
    try testing.expectEqual(@as(usize, 1), b_call.call.type_args.len);
    try testing.expect(b_call.call.type_args[0].* == .int_lit);
    try testing.expectEqual(@as(u64, 4), b_call.call.type_args[0].int_lit);

    // Explicit struct init with mixed type + value args.
    const c_init = b.stmts[2].let_decl.init.?;
    try testing.expect(c_init.* == .struct_init);
    try testing.expectEqual(@as(usize, 2), c_init.struct_init.type_args.len);
    try testing.expectEqualStrings("i32", c_init.struct_init.type_args[0].named.name);
    try testing.expectEqual(@as(u64, 4), c_init.struct_init.type_args[1].int_lit);

    // `[N]T` (identifier) -> array_param; numeric stays array.
    const d_ty = b.stmts[3].let_decl.ty.?;
    try testing.expect(d_ty.* == .array_param);
    try testing.expectEqualStrings("N", d_ty.array_param.name);
    try testing.expectEqualStrings("i32", d_ty.array_param.elem.named.name);
    const e_ty = b.stmts[4].let_decl.ty.?;
    try testing.expect(e_ty.* == .array and e_ty.array.len == 4);
    const g_ty = b.stmts[5].let_decl.ty.?;
    try testing.expect(g_ty.* == .array_param);
    try testing.expect(g_ty.array_param.elem.* == .array_param);
    try testing.expectEqualStrings("M", g_ty.array_param.elem.array_param.name);

    // Array literal with a comptime length parameter.
    const h_init = b.stmts[6].let_decl.init.?;
    try testing.expect(h_init.* == .array_lit);
    try testing.expect(h_init.array_lit.ty.?.* == .array_param);
    try testing.expectEqualStrings("N", h_init.array_lit.ty.?.array_param.name);
}

test "parser: M2.19 comptime syntax error forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    // `comptime` must be followed by an identifier.
    _ = try parseFile(arena.allocator(), "fn f<comptime 4: usize>() -> void {\n    return;\n}\n", &bag);
    try testing.expect(bag.error_count >= 1);
    var saw_e0104 = false;
    for (bag.items.items) |d| {
        if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
    }
    try testing.expect(saw_e0104);

    // Negative / expression value arguments are not valid type arguments.
    var bag2 = diag.DiagBag.init(arena.allocator());
    _ = try parseFile(arena.allocator(), "fn f() -> void {\n    let x: Buf<i32, -1>;\n    return;\n}\n", &bag2);
    var saw2 = false;
    for (bag2.items.items) |d| {
        if (std.mem.eql(u8, d.code, "E0104")) saw2 = true;
    }
    try testing.expect(saw2);
}

test "parser: M2.19 non-usize comptime type is accepted syntactically (checker E0500)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const file = try parseFile(arena.allocator(), "fn f<comptime N: i32>() -> void {\n    return;\n}\n", &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = firstFn(file);
    try testing.expect(f.generics[0].is_comptime);
    try testing.expectEqualStrings("i32", f.generics[0].constraints[0]);
}

// ---------------------------------------------------------------------------
// M2-25 generic interfaces / impl arguments / dyn arguments (RFC-0019)
// ---------------------------------------------------------------------------

test "parser: M2.25 generic interface declaration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\interface Container<T> {
        \\    fn get(self: &Self) -> T;
        \\    fn put(self: &Self, v: T) -> void;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const iface = file.items[0].interface_decl;
    try testing.expectEqualStrings("Container", iface.name);
    try testing.expectEqual(@as(usize, 1), iface.generics.len);
    try testing.expectEqualStrings("T", iface.generics[0].name);
    try testing.expect(!iface.generics[0].is_comptime);
    try testing.expectEqual(@as(usize, 2), iface.methods.len);
    try testing.expectEqualStrings("get", iface.methods[0].name);
    try testing.expect(iface.methods[0].body == null);
}

test "parser: M2.25 generic interface with multiple + comptime params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub interface Fixed<T, comptime N: usize> {
        \\    fn len(self: &Self) -> usize;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const iface = file.items[0].interface_decl;
    try testing.expectEqual(ast.Visibility.public, iface.visibility);
    try testing.expectEqual(@as(usize, 2), iface.generics.len);
    try testing.expectEqualStrings("T", iface.generics[0].name);
    try testing.expect(iface.generics[1].is_comptime);
    try testing.expectEqualStrings("N", iface.generics[1].name);
    try testing.expectEqualStrings("usize", iface.generics[1].constraints[0]);
}

test "parser: M2.25 impl with interface/target type arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\impl Container<i32> for Box<i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return 0;
        \\    }
        \\}
        \\
        \\impl Fixed<i32, 4> for Buf<i32, 4> {
        \\    fn len(self: &Buf<i32, 4>) -> usize {
        \\        return 4;
        \\    }
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return 0.0;
        \\    }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 3), file.items.len);

    const im = file.items[0].impl_decl;
    try testing.expectEqualStrings("Container", im.interface);
    try testing.expectEqual(@as(usize, 1), im.interface_args.len);
    try testing.expectEqualStrings("i32", im.interface_args[0].named.name);
    try testing.expectEqualStrings("Box", im.target);
    try testing.expectEqual(@as(usize, 1), im.target_args.len);
    try testing.expectEqualStrings("i32", im.target_args[0].named.name);
    try testing.expectEqual(@as(usize, 1), im.methods.len);

    // Mixed type + comptime value arguments on both sides.
    const im2 = file.items[1].impl_decl;
    try testing.expectEqual(@as(usize, 2), im2.interface_args.len);
    try testing.expectEqualStrings("i32", im2.interface_args[0].named.name);
    try testing.expect(im2.interface_args[1].* == .int_lit);
    try testing.expectEqual(@as(u64, 4), im2.interface_args[1].int_lit);
    try testing.expectEqual(@as(usize, 2), im2.target_args.len);
    try testing.expectEqual(@as(u64, 4), im2.target_args[1].int_lit);

    // Old argument-less syntax keeps empty args.
    const im3 = file.items[2].impl_decl;
    try testing.expectEqualStrings("Shape", im3.interface);
    try testing.expectEqual(@as(usize, 0), im3.interface_args.len);
    try testing.expectEqualStrings("Point", im3.target);
    try testing.expectEqual(@as(usize, 0), im3.target_args.len);
}

test "parser: M2.25 dyn with type arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(a: dyn Shape, b: dyn Container<i32>, c: ?dyn Container<T>) -> void {
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const params = firstFn(file).params;

    // `dyn Shape` unchanged: "dyn " prefix, no args.
    try testing.expect(params[0].ty.* == .named);
    try testing.expectEqualStrings("dyn Shape", params[0].ty.named.name);
    try testing.expectEqual(@as(usize, 0), params[0].ty.named.args.len);

    // `dyn Container<i32>`: prefix kept, args carried in named.args.
    const b = params[1].ty;
    try testing.expect(b.* == .named);
    try testing.expectEqualStrings("dyn Container", b.named.name);
    try testing.expectEqual(@as(usize, 1), b.named.args.len);
    try testing.expectEqualStrings("i32", b.named.args[0].named.name);

    // Nested inside other type forms.
    const c = params[2].ty;
    try testing.expect(c.* == .optional);
    try testing.expect(c.optional.* == .named);
    try testing.expectEqualStrings("dyn Container", c.optional.named.name);
    try testing.expectEqualStrings("T", c.optional.named.args[0].named.name);
}

test "parser: M2.25 generic interface/impl error forms (E0104)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bad_sources = [_][]const u8{
        // missing `>` after interface generic params
        "interface Foo<T { fn f(self: &Self) -> T; }\n",
        // missing `>` in impl interface args
        "impl Foo<i32 for Bar {\n    fn f(self: &Bar) -> i32 { return 0; }\n}\n",
        // missing target name
        "impl Foo for {\n}\n",
    };
    for (bad_sources) |src| {
        var bag = diag.DiagBag.init(arena.allocator());
        _ = try parseFile(arena.allocator(), src, &bag);
        try testing.expect(bag.error_count >= 1);
        var saw_e0104 = false;
        for (bag.items.items) |d| {
            if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
        }
        try testing.expect(saw_e0104);
    }
}

// ---------------------------------------------------------------------------
// M3-11 error payloads (RFC-0003)
// ---------------------------------------------------------------------------

test "parser: M3.11 error set variants with optional payload types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error FileError {
        \\    not_found: i32
        \\    permission_denied
        \\    invalid_path: str
        \\}
        \\
        \\error Legacy {
        \\    a,
        \\    b,
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), file.items.len);

    const es = file.items[0].error_set_decl;
    try testing.expectEqual(@as(usize, 3), es.variants.len);
    try testing.expect(es.variants[0].payload != null);
    try testing.expectEqualStrings("i32", es.variants[0].payload.?.named.name);
    try testing.expect(es.variants[1].payload == null);
    try testing.expect(es.variants[2].payload != null);
    try testing.expectEqualStrings("str", es.variants[2].payload.?.named.name);

    // Variants without payloads keep the M2 shape (no regression).
    const legacy = file.items[1].error_set_decl;
    try testing.expectEqual(@as(usize, 2), legacy.variants.len);
    try testing.expect(legacy.variants[0].payload == null);
    try testing.expect(legacy.variants[1].payload == null);
}

test "parser: M3.11 pub error payload across composite type forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\pub error ParseError {
        \\    code: [4]u8
        \\    id: u64
        \\    flag: bool
        \\    buf: []u8
        \\    boxed: Box<i32>
        \\    maybe: ?i32
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const es = file.items[0].error_set_decl;
    try testing.expectEqual(ast.Visibility.public, es.visibility);
    try testing.expectEqual(@as(usize, 6), es.variants.len);
    try testing.expect(es.variants[0].payload.?.* == .array);
    try testing.expectEqual(@as(u64, 4), es.variants[0].payload.?.array.len);
    try testing.expectEqualStrings("u8", es.variants[0].payload.?.array.elem.named.name);
    try testing.expectEqualStrings("u64", es.variants[1].payload.?.named.name);
    try testing.expectEqualStrings("bool", es.variants[2].payload.?.named.name);
    try testing.expect(es.variants[3].payload.?.* == .slice);
    try testing.expectEqualStrings("Box", es.variants[4].payload.?.named.name);
    try testing.expectEqual(@as(usize, 1), es.variants[4].payload.?.named.args.len);
    try testing.expect(es.variants[5].payload.?.* == .optional);
}

test "parser: M3.11 error.variant(expr) construction is an ordinary call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\error FileError {
        \\    not_found: i32
        \\    permission_denied
        \\}
        \\
        \\fn open(which: i32) -> FileError!i32 {
        \\    if (which == 1) {
        \\        return error.not_found(42);
        \\    }
        \\    return error.permission_denied;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const f = file.items[1].fn_decl;
    const body = f.body.?;
    // `return error.not_found(42);` is a return of a call expression whose
    // callee is the `error.not_found` ident (no special parser support needed).
    const if_stmt = body.stmts[0];
    try testing.expect(if_stmt.* == .expr_stmt);
    const then_block = if_stmt.expr_stmt.expr.if_expr.branches[0].then;
    const ret_call = then_block.stmts[0].return_stmt.value.?;
    try testing.expect(ret_call.* == .call);
    try testing.expect(ret_call.call.callee.* == .ident);
    try testing.expectEqualStrings("error.not_found", ret_call.call.callee.ident.name);
    try testing.expectEqual(@as(usize, 1), ret_call.call.args.len);
    try testing.expect(ret_call.call.args[0].* == .int_lit);
    // Payload-less construction stays a bare ident.
    const ret_plain = body.stmts[1].return_stmt.value.?;
    try testing.expect(ret_plain.* == .ident);
    try testing.expectEqualStrings("error.permission_denied", ret_plain.ident.name);
}

test "parser: M3.11 payload match binding .variant(code) and enum payload literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn h(err: FileError) -> i32 {
        \\    match err {
        \\        .not_found(code) => { return code; }
        \\        .permission_denied => { return -2; }
        \\    }
        \\    let e = .number(3);
        \\    return 0;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    const m = body.stmts[0].expr_stmt.expr.match_expr;
    try testing.expectEqual(@as(usize, 2), m.arms.len);
    try testing.expect(m.arms[0].pattern == .variant);
    try testing.expectEqualStrings("not_found", m.arms[0].pattern.variant.name);
    try testing.expectEqualStrings("code", m.arms[0].pattern.variant.binding.?);
    try testing.expectEqualStrings("permission_denied", m.arms[1].pattern.variant.name);
    try testing.expect(m.arms[1].pattern.variant.binding == null);

    // Enum literal payload (`.number(3)`) still parses as before.
    const e_lit = body.stmts[1].let_decl.init.?;
    try testing.expect(e_lit.* == .enum_lit);
    try testing.expectEqualStrings("number", e_lit.enum_lit.name);
    try testing.expect(e_lit.enum_lit.payload != null);
    try testing.expect(e_lit.enum_lit.payload.?.* == .int_lit);
}

test "parser: M3.11 bad payload types recover with E0104" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bad_sources = [_][]const u8{
        // missing payload type after ':'
        "error E {\n    a:\n}\n",
        // payload type then another variant without a separator
        "error E {\n    a: i32 i32\n}\n",
    };
    for (bad_sources) |src| {
        var bag = diag.DiagBag.init(arena.allocator());
        _ = try parseFile(arena.allocator(), src, &bag);
        try testing.expect(bag.error_count >= 1);
        var saw_e0104 = false;
        for (bag.items.items) |d| {
            if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
        }
        try testing.expect(saw_e0104);
    }
}

// ---------------------------------------------------------------------------
// M3-15 comptime blocks (RFC-0004)
// ---------------------------------------------------------------------------

test "parser: M3.15 comptime block as let initializer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let x = comptime { 1 + 2 };
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const init = firstFn(file).body.?.stmts[0].let_decl.init.?;
    try testing.expect(init.* == .comptime_block);
    try testing.expectEqual(@as(usize, 0), init.comptime_block.block.stmts.len);
    try testing.expect(init.comptime_block.block.tail != null);
    try testing.expect(init.comptime_block.block.tail.?.* == .binary);
    try testing.expectEqual(ast.BinaryOp.add, init.comptime_block.block.tail.?.binary.op);
}

test "parser: M3.15 comptime block in const with let + tail expression" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\const N: usize = comptime {
        \\    let a = 3;
        \\    a * a
        \\};
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const value = file.items[0].const_decl.value;
    try testing.expect(value.* == .comptime_block);
    const block = value.comptime_block.block;
    try testing.expectEqual(@as(usize, 1), block.stmts.len);
    try testing.expect(block.stmts[0].* == .let_decl);
    try testing.expectEqualStrings("a", block.stmts[0].let_decl.name);
    try testing.expect(block.tail != null and block.tail.?.* == .binary);
    try testing.expectEqual(ast.BinaryOp.mul, block.tail.?.binary.op);
}

test "parser: M3.15 comptime block containing if (also as a block tail statement)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let y = comptime { if (true) { 1 } else { 2 } };
        \\    comptime { 1 + 1 }
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;
    const init = body.stmts[0].let_decl.init.?;
    try testing.expect(init.* == .comptime_block);
    const tail = init.comptime_block.block.tail.?;
    try testing.expect(tail.* == .if_expr);
    try testing.expectEqual(@as(usize, 1), tail.if_expr.branches.len);
    try testing.expect(tail.if_expr.else_block != null);

    // Comptime block is block-like: as the last statement it becomes the block
    // tail without a required `;`.
    try testing.expectEqual(@as(usize, 1), body.stmts.len);
    try testing.expect(body.tail != null and body.tail.?.* == .comptime_block);
}

test "parser: M3.15 comptime block with while + mutable local assignment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let z = comptime {
        \\        var i = 0;
        \\        while (i < 3) {
        \\            i = i + 1;
        \\        }
        \\        i
        \\    };
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const init = firstFn(file).body.?.stmts[0].let_decl.init.?;
    try testing.expect(init.* == .comptime_block);
    const block = init.comptime_block.block;
    try testing.expectEqual(@as(usize, 2), block.stmts.len);
    try testing.expect(block.stmts[0].* == .let_decl and block.stmts[0].let_decl.is_var);
    try testing.expect(block.stmts[1].* == .while_stmt);
    const while_body = block.stmts[1].while_stmt.body;
    try testing.expectEqual(@as(usize, 1), while_body.stmts.len);
    try testing.expect(while_body.stmts[0].* == .assign);
    try testing.expect(block.tail != null and block.tail.?.* == .ident);
    try testing.expectEqualStrings("i", block.tail.?.ident.name);
}

test "parser: M3.15 comptime block coexists with generic comptime params; bad form E0104" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn g<comptime N: usize>(x: i32) -> i32 {
        \\    let y = comptime { N };
        \\    return y;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const g = firstFn(file);
    try testing.expect(g.generics[0].is_comptime);
    try testing.expectEqualStrings("N", g.generics[0].name);
    const init = g.body.?.stmts[0].let_decl.init.?;
    try testing.expect(init.* == .comptime_block);
    try testing.expect(init.comptime_block.block.tail.?.* == .ident);
    try testing.expectEqualStrings("N", init.comptime_block.block.tail.?.ident.name);

    // `comptime` without a block is E0104.
    var bag2 = diag.DiagBag.init(arena.allocator());
    _ = try parseFile(arena.allocator(), "fn f() -> void {\n    let x = comptime 1;\n    return;\n}\n", &bag2);
    try testing.expect(bag2.error_count >= 1);
    var saw_e0104 = false;
    for (bag2.items.items) |d| {
        if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
    }
    try testing.expect(saw_e0104);
}

// ---------------------------------------------------------------------------
// M3-22 untyped array literals (`[1, 2, 3]`)
// ---------------------------------------------------------------------------

test "parser: M3.22 untyped array literal [1, 2, 3]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = [1, 2, 3];
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const init = firstFn(file).body.?.stmts[0].let_decl.init.?;
    try testing.expect(init.* == .array_lit);
    try testing.expect(init.array_lit.ty == null);
    try testing.expectEqual(@as(usize, 3), init.array_lit.elems.len);
    for (init.array_lit.elems) |e| {
        try testing.expect(e.* == .int_lit);
    }
}

test "parser: M3.22 untyped array literal with trailing comma, newlines, nesting, expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = [
        \\        1,
        \\        2,
        \\    ];
        \\    let b = [[1, 2], [3, 4]];
        \\    let c = [x, g(1), Point { px: 1 }];
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    const a = body.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .array_lit and a.array_lit.ty == null);
    try testing.expectEqual(@as(usize, 2), a.array_lit.elems.len);

    const b = body.stmts[1].let_decl.init.?;
    try testing.expect(b.* == .array_lit and b.array_lit.ty == null);
    try testing.expectEqual(@as(usize, 2), b.array_lit.elems.len);
    for (b.array_lit.elems) |inner| {
        try testing.expect(inner.* == .array_lit);
        try testing.expect(inner.array_lit.ty == null);
        try testing.expectEqual(@as(usize, 2), inner.array_lit.elems.len);
    }

    const c = body.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .array_lit and c.array_lit.ty == null);
    try testing.expectEqual(@as(usize, 3), c.array_lit.elems.len);
    try testing.expect(c.array_lit.elems[0].* == .ident);
    try testing.expect(c.array_lit.elems[1].* == .call);
    try testing.expect(c.array_lit.elems[2].* == .struct_init);
}

test "parser: M3.22 typed array literals and index/slice unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(xs: []i32) -> void {
        \\    let a = [4]i32{1, 2, 3, 4};
        \\    let b = [_]u8{1, 2};
        \\    let c = [N]i32{1, 2};
        \\    let d = [3];
        \\    let e = xs[0];
        \\    let g = xs[0..1];
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    const a = body.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .array_lit);
    try testing.expect(a.array_lit.ty.?.* == .array);
    try testing.expectEqual(@as(u64, 4), a.array_lit.ty.?.array.len);
    try testing.expectEqual(@as(usize, 4), a.array_lit.elems.len);

    const b = body.stmts[1].let_decl.init.?;
    try testing.expect(b.array_lit.ty.?.* == .inferred_array);

    const c = body.stmts[2].let_decl.init.?;
    try testing.expect(c.array_lit.ty.?.* == .array_param);
    try testing.expectEqualStrings("N", c.array_lit.ty.?.array_param.name);

    // `[3]` (no element type / braces) is an untyped one-element literal, not
    // the typed `[3]T{...}` form.
    const d = body.stmts[3].let_decl.init.?;
    try testing.expect(d.* == .array_lit and d.array_lit.ty == null);
    try testing.expectEqual(@as(usize, 1), d.array_lit.elems.len);

    // Indexing/slicing is postfix, untouched by the untyped literal change.
    try testing.expect(body.stmts[4].let_decl.init.?.* == .index);
    try testing.expect(body.stmts[5].let_decl.init.?.* == .slice_expr);
}

test "parser: M3.22 bad untyped array literals recover with E0104" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bad_sources = [_][]const u8{
        // empty untyped literal
        "fn f() -> void {\n    let x = [];\n    return;\n}\n",
        // missing closing bracket before ';'
        "fn f() -> void {\n    let y = [1,;\n    return;\n}\n",
        // missing comma between elements
        "fn f() -> void {\n    let z = [1 2];\n    return;\n}\n",
    };
    for (bad_sources) |src| {
        var bag = diag.DiagBag.init(arena.allocator());
        _ = try parseFile(arena.allocator(), src, &bag);
        try testing.expect(bag.error_count >= 1);
        var saw_e0104 = false;
        for (bag.items.items) |d| {
            if (std.mem.eql(u8, d.code, "E0104")) saw_e0104 = true;
        }
        try testing.expect(saw_e0104);
    }
}

// ---------------------------------------------------------------------------
// M3-33 comptime reflection builtins with type arguments
// ---------------------------------------------------------------------------

test "parser: M3.33 @alignOf/@fieldCount/@typeKind parse type arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = @alignOf(Point);
        \\    let b = @fieldCount(Point);
        \\    let c = @typeKind(Point);
        \\    let d = @alignOf([4]u8);
        \\    let e = @fieldCount(dyn Shape);
        \\    let g = @typeKind(?i32);
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    const a = body.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .builtin);
    try testing.expectEqualStrings("@alignOf", a.builtin.name);
    try testing.expect(a.builtin.type_arg != null);
    try testing.expectEqualStrings("Point", a.builtin.type_arg.?.named.name);
    try testing.expectEqual(@as(usize, 0), a.builtin.args.len);

    const b = body.stmts[1].let_decl.init.?;
    try testing.expect(b.* == .builtin and b.builtin.type_arg != null);
    try testing.expectEqualStrings("@fieldCount", b.builtin.name);
    try testing.expectEqualStrings("Point", b.builtin.type_arg.?.named.name);

    const c = body.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .builtin and c.builtin.type_arg != null);
    try testing.expectEqualStrings("@typeKind", c.builtin.name);
    try testing.expectEqualStrings("Point", c.builtin.type_arg.?.named.name);

    // Composite type arguments are handled by the ordinary type parser.
    const d = body.stmts[3].let_decl.init.?;
    try testing.expect(d.builtin.type_arg.?.* == .array);
    try testing.expectEqual(@as(u64, 4), d.builtin.type_arg.?.array.len);
    const e = body.stmts[4].let_decl.init.?;
    try testing.expectEqualStrings("dyn Shape", e.builtin.type_arg.?.named.name);
    const g = body.stmts[5].let_decl.init.?;
    try testing.expect(g.builtin.type_arg.?.* == .optional);
}

test "parser: M3.33 reflection builtins fall back to expression arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f() -> void {
        \\    let a = @alignOf(1 + 1);
        \\    let b = @fieldCount(get_n());
        \\    let c = @typeKind("x");
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    const a = body.stmts[0].let_decl.init.?;
    try testing.expect(a.* == .builtin and a.builtin.type_arg == null);
    try testing.expectEqual(@as(usize, 1), a.builtin.args.len);
    try testing.expect(a.builtin.args[0].* == .binary);

    const b = body.stmts[1].let_decl.init.?;
    try testing.expect(b.* == .builtin and b.builtin.type_arg == null);
    try testing.expect(b.builtin.args[0].* == .call);

    const c = body.stmts[2].let_decl.init.?;
    try testing.expect(c.* == .builtin and c.builtin.type_arg == null);
    try testing.expect(c.builtin.args[0].* == .string_lit);
}

test "parser: M3.33 @sizeOf and other builtins unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bag = diag.DiagBag.init(arena.allocator());
    const src =
        \\fn f(xs: []i32) -> void {
        \\    let s = @sizeOf(Point);
        \\    let e = @sizeOf(1 + 2);
        \\    let l = @len(xs);
        \\    let p = @print("hi");
        \\    return;
        \\}
    ;
    const file = try parseFile(arena.allocator(), src, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    const body = firstFn(file).body.?;

    // @sizeOf keeps its type-first behaviour...
    const s = body.stmts[0].let_decl.init.?;
    try testing.expect(s.* == .builtin and s.builtin.type_arg != null);
    try testing.expectEqualStrings("Point", s.builtin.type_arg.?.named.name);
    // ... and its expression fallback.
    const e = body.stmts[1].let_decl.init.?;
    try testing.expect(e.builtin.type_arg == null and e.builtin.args.len == 1);
    // Other builtins still take expression arguments.
    const l = body.stmts[2].let_decl.init.?;
    try testing.expectEqualStrings("@len", l.builtin.name);
    try testing.expect(l.builtin.type_arg == null and l.builtin.args.len == 1);
    try testing.expect(l.builtin.args[0].* == .ident);
    const p = body.stmts[3].let_decl.init.?;
    try testing.expectEqualStrings("@print", p.builtin.name);
    try testing.expect(p.builtin.type_arg == null and p.builtin.args.len == 1);
}


test "parser: block-like statement ends the statement (no cross-statement binary op)" {
    // 回归：`if (c) { }` 后的 `*(p + 0) = v;` 曾把整个 if 当作乘法左操作数解析。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diag.DiagBag.init(a);
    defer diags.deinit();
    const src =
        \\#![unsafe]
        \\module main;
        \\
        \\pub fn f(flag: bool, v: u8, out: *mut u8) -> i32 {
        \\    if (flag) { }
        \\    *(out + 0) = v;
        \\    return 0;
        \\}
        \\
        \\fn main() -> i32 {
        \\    return 0;
        \\}
    ;
    const file = try parseFile(a, src, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.error_count);
    // 找到 f 的函数体，应为 3 条语句（if / assign / return）
    var found = false;
    for (file.items) |item| switch (item) {
        .fn_decl => |d| {
            if (std.mem.eql(u8, d.name, "f")) {
                const body = d.body orelse return error.TestUnexpectedResult;
                try std.testing.expectEqual(@as(usize, 3), body.stmts.len);
                try std.testing.expect(body.stmts[0].* == .expr_stmt);
                try std.testing.expect(body.stmts[1].* == .assign);
                found = true;
            }
        },
        else => {},
    };
    try std.testing.expect(found);
}

test "parser: block-like expression still allows if/else values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags = diag.DiagBag.init(a);
    defer diags.deinit();
    const src =
        \\module main;
        \\
        \\fn f(c: bool) -> i32 {
        \\    let x = if (c) { 1 } else { 2 };
        \\    return x + 1;
        \\}
        \\
        \\fn main() -> i32 {
        \\    return 0;
        \\}
    ;
    const file = try parseFile(a, src, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.error_count);
    _ = file;
}
