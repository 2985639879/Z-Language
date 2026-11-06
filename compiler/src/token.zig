//! Z language token definitions — the frozen lexical contract between
//! `lexer.zig`, `parser.zig`, `fmt.zig` and `zui.zig`.
//!
//! Spec references: §3.1 (syntax consistency), §8.3 item 1 (DFA/SIMD lexer).
//!
//! NOTE: this file is OWNED BY THE LEAD. Do not edit it without asking the
//! Lead; the parser/lexer/formatter all depend on it.

const std = @import("std");

pub const Tag = enum {
    // ---- literals & identifiers ----
    int_lit,
    float_lit,
    string_lit,
    char_lit,
    ident,

    // ---- keywords ----
    kw_module,
    kw_import,
    kw_as,
    kw_const,
    kw_fn,
    kw_pub,
    kw_extern,
    kw_struct,
    kw_class,
    kw_interface,
    kw_impl,
    kw_enum,
    kw_let,
    kw_var,
    kw_mut,
    kw_self,
    kw_self_type, // `Self`
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_in,
    kw_match,
    kw_return,
    kw_break,
    kw_continue,
    kw_defer,
    kw_try,
    kw_catch,
    kw_orelse,
    kw_null,
    kw_true,
    kw_false,
    kw_and,
    kw_or,
    kw_not,
    kw_comptime,
    kw_unsafe,
    kw_async,
    kw_await,
    kw_scope,
    kw_spawn,
    kw_dyn,
    kw_shared,
    kw_detach,

    // ---- trivia (meaningful for statement termination / fmt) ----
    newline, // statement terminator inside blocks (Z is newline-terminated)
    line_comment, // // ...  (fmt must preserve)
    doc_comment, // /// ...
    block_comment, // /* ... */

    // ---- punctuation ----
    l_paren,
    r_paren,
    l_brace,
    r_brace,
    l_bracket,
    r_bracket,
    comma,
    colon,
    semicolon,
    dot,
    dot_dot,
    dot_question, // `.?`
    question,
    bang,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    pipe,
    caret,
    tilde,
    eq,
    eq_eq,
    bang_eq,
    lt,
    lt_eq,
    gt,
    gt_eq,
    lt_lt, // `<<`
    gt_gt, // `>>`
    lt_lt_eq, // `<<=`
    gt_gt_eq, // `>>=`
    arrow, // `->`
    fat_arrow, // `=>`
    at, // `@` builtin prefix
    hash, // `#` attribute prefix

    // compound assignments
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    percent_eq,
    amp_eq,
    pipe_eq,
    caret_eq,

    eof,

    pub fn isKeyword(self: Tag) bool {
        return @intFromEnum(self) >= @intFromEnum(Tag.kw_module) and
            @intFromEnum(self) <= @intFromEnum(Tag.kw_detach);
    }

    pub fn isAssignOp(self: Tag) bool {
        return switch (self) {
            .eq, .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq, .amp_eq, .pipe_eq, .caret_eq => true,
            else => false,
        };
    }

    /// Human readable name used in diagnostics.
    pub fn name(self: Tag) []const u8 {
        return @tagName(self);
    }
};

/// A single lexeme. `text` is a slice of the source buffer (no allocation).
pub const Token = struct {
    tag: Tag,
    text: []const u8,
    line: u32, // 1-based
    col: u32, // 1-based
    offset: u32, // byte offset of first byte

    pub fn span(self: Token) struct { line: u32, col: u32, len: u32 } {
        return .{ .line = self.line, .col = self.col, .len = @intCast(self.text.len) };
    }
};

pub const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "module", .kw_module },
    .{ "import", .kw_import },
    .{ "as", .kw_as },
    .{ "const", .kw_const },
    .{ "fn", .kw_fn },
    .{ "pub", .kw_pub },
    .{ "extern", .kw_extern },
    .{ "struct", .kw_struct },
    .{ "class", .kw_class },
    .{ "interface", .kw_interface },
    .{ "impl", .kw_impl },
    .{ "enum", .kw_enum },
    .{ "let", .kw_let },
    .{ "var", .kw_var },
    .{ "mut", .kw_mut },
    .{ "self", .kw_self },
    .{ "Self", .kw_self_type },
    .{ "if", .kw_if },
    .{ "else", .kw_else },
    .{ "while", .kw_while },
    .{ "for", .kw_for },
    .{ "in", .kw_in },
    .{ "match", .kw_match },
    .{ "return", .kw_return },
    .{ "break", .kw_break },
    .{ "continue", .kw_continue },
    .{ "defer", .kw_defer },
    .{ "try", .kw_try },
    .{ "catch", .kw_catch },
    .{ "orelse", .kw_orelse },
    .{ "null", .kw_null },
    .{ "true", .kw_true },
    .{ "false", .kw_false },
    .{ "and", .kw_and },
    .{ "or", .kw_or },
    .{ "not", .kw_not },
    .{ "comptime", .kw_comptime },
    .{ "unsafe", .kw_unsafe },
    .{ "async", .kw_async },
    .{ "await", .kw_await },
    .{ "scope", .kw_scope },
    .{ "spawn", .kw_spawn },
    .{ "dyn", .kw_dyn },
    .{ "shared", .kw_shared },
    .{ "detach", .kw_detach },
});

pub fn lookupIdent(text: []const u8) Tag {
    return keywords.get(text) orelse .ident;
}

test "keyword lookup" {
    try std.testing.expectEqual(Tag.kw_fn, lookupIdent("fn"));
    try std.testing.expectEqual(Tag.kw_self_type, lookupIdent("Self"));
    try std.testing.expectEqual(Tag.ident, lookupIdent("fnord"));
    try std.testing.expect(Tag.kw_let.isKeyword());
    try std.testing.expect(!Tag.ident.isKeyword());
}
