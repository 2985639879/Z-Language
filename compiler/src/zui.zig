//! `.zui` — declarative Windows UI files (§11.1).
//!
//! `.zui` is **not** Z: it has its own tiny lexical grammar (components,
//! key/value attributes, `for` repetition) and is transformed at compile time
//! into Z UI-builder code.  This module is the single authority for:
//!
//!   * parsing `.zui` into an in-memory tree (`Node`/`Attr`/`Value`),
//!   * canonical formatting (`formatUi`) — §11.1.6, braces-block style,
//!     4-space indent, enforced §11.1.3 attribute order, max line width 100,
//!     comments preserved, `format(format(x)) == format(x)`,
//!   * `z ui dump`  — human readable tree (`dump`),
//!   * `z ui emit-z` — compile-time transform to a Z builder (`emitZ`, §11.1.7).
//!
//! Diagnostics for the `.zui` domain use the `E08xx` range:
//!
//! | code | severity | meaning                                              |
//! |------|----------|------------------------------------------------------|
//! | E0801| warning  | attribute order differs from §11.1.3 (fmt reorders)  |
//! | E0802| note     | event binding not resolved (Z symbol table is M2)    |
//! | E0803| error    | nesting depth exceeds 4 (window counts as level 1)   |
//! | E0804| error    | `for` without a stable `key:`                        |
//! | E0805| error    | expression body / invalid value in a declaration     |
//! | E0806| error    | `.zui` syntax error                                  |
//! | E0807| warning  | duplicate attribute key                              |
//!
//! OWNER: tooling teammate.  All allocations go through the caller-provided
//! allocator; the compiler hands us its arena, and tests use an arena too.
//! Nothing here is freed explicitly.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Explicit error set: the recursive-descent parser is mutually recursive, so
/// Zig cannot infer the error set.
const ParseError = error{ ZuiInvalid, OutOfMemory };

/// §11.1.2/§11.1.6: forced wrap threshold.  Counted in UTF-8 code points so
/// CJK labels do not cause spurious wraps (byte length would over-count).
pub const max_line_width: usize = 100;

/// §11.1.1/§11.1.4: nesting limit, `window` included.
pub const max_depth: u32 = 4;

// ===========================================================================
// Diagnostics
// ===========================================================================

pub const Severity = enum {
    err,
    warning,
    note,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .note => "note",
        };
    }
};

pub const Diag = struct {
    severity: Severity = .err,
    code: []const u8,
    line: u32 = 1,
    col: u32 = 1,
    message: []const u8,

    pub fn render(self: Diag, writer: anytype) !void {
        try writer.print(".zui:{d}:{d}: {s}[{s}]: {s}\n", .{
            self.line, self.col, self.severity.label(), self.code, self.message,
        });
    }
};

fn hasErrors(diags: []const Diag) bool {
    for (diags) |d| if (d.severity == .err) return true;
    return false;
}

fn reportDiags(diags: []const Diag) void {
    const stderr = std.io.getStdErr().writer();
    for (diags) |d| d.render(stderr) catch {};
}

// ===========================================================================
// AST
// ===========================================================================

/// A restricted `.zui` value.  §11.1.2-7 / §11.1.5-4: no expression bodies —
/// only literals, paths, tuples and calls with literal/path arguments.
pub const Value = union(enum) {
    /// Raw source text including the surrounding quotes (fmt preserves it).
    string: []const u8,
    /// Raw source text, may be negative or fractional.
    number: []const u8,
    /// Dotted path: `new_todo`, `font.title`, `state.todos`, `item.id`.
    ident: []const u8,
    /// `toggle(item.id)` — handler call.
    call: Call,
    /// `(420, 560)` — association tuple, used for sizes/points.
    tuple: []const Value,

    pub const Call = struct {
        name: []const u8,
        args: []const Value,
    };
};

/// §11.1.3 canonical attribute groups, in forced order.
pub const Category = enum(u8) {
    id = 0,
    structure = 1,
    style = 2,
    bind = 3,
    event = 4,
};

pub const Attr = struct {
    key: []const u8,
    value: Value,
    category: Category,
    /// 1-based declaration order; keeps the sort stable and deterministic.
    order: u32,
    line: u32,
    col: u32,
    /// Leading `//` comments attached to this attribute (moved with it when
    /// the formatter reorders attributes).
    comments: []const []const u8 = &.{},
};

pub const NodeKind = enum {
    window,
    row,
    column,
    label,
    button,
    input,
    list,
    checkbox,
    spacer,
    /// `for <binding> in <iter> key: ... { ... }`
    for_loop,
    /// `namespace.Component { ... }` (declared in an imported `.zui`).
    custom,
};

pub const Node = struct {
    kind: NodeKind,
    /// Component name as written (for `custom`: dotted path).
    name: []const u8,
    /// Direct label literal after the component name: `label "任务"`.
    label: ?[]const u8 = null,
    attrs: []const Attr = &.{},
    children: []const *Node = &.{},
    /// Leading comments.
    comments: []const []const u8 = &.{},
    /// Comments just before the closing `}` of this component.
    trailing_comments: []const []const u8 = &.{},
    /// `for` binding name (`item`).
    binding: ?[]const u8 = null,
    /// `for` iterable (`state.todos`).
    iter: ?Value = null,
    /// Container nesting depth (window = 1). 0 for leaves and `for` wrappers.
    container_depth: u32 = 0,
    /// True when a blank line separated this node from the previous sibling.
    blank_before: bool = false,
    line: u32 = 1,
    col: u32 = 1,
};

pub const Import = struct {
    path: []const u8,
    line: u32 = 1,
    col: u32 = 1,
};

pub const UiFile = struct {
    path: []const u8,
    imports: []const Import = &.{},
    /// Comments before the first import / the `window` header.
    header_comments: []const []const u8 = &.{},
    root: ?*Node = null,
    /// Comments after the closing `}` of the window.
    trailing_comments: []const []const u8 = &.{},
};

// ===========================================================================
// Lexer (`.zui` is not Z; this is a complete, independent scanner)
// ===========================================================================

const TokTag = enum {
    ident,
    number,
    string,
    l_brace,
    r_brace,
    l_paren,
    r_paren,
    comma,
    colon,
    dot,
    newline,
    line_comment,
    block_comment,
    eof,
};

const Token = struct {
    tag: TokTag,
    text: []const u8,
    line: u32,
    col: u32,
};

const Lexer = struct {
    alloc: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    diags: *std.ArrayList(Diag),

    fn run(self: *Lexer) ParseError![]Token {
        var toks = std.ArrayList(Token).init(self.alloc);
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            switch (c) {
                ' ', '\t', '\r' => self.advance(),
                '\n' => {
                    try toks.append(.{ .tag = .newline, .text = self.src[self.pos .. self.pos + 1], .line = self.line, .col = self.col });
                    self.advance();
                },
                '/' => {
                    if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                        try self.lexLineComment(&toks);
                    } else if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                        try self.lexBlockComment(&toks);
                    } else {
                        try self.diagf(.err, "E0806", self.line, self.col, "unexpected '/': .zui comments are '//' or '/* */'", .{});
                        return error.ZuiInvalid;
                    }
                },
                '"' => try self.lexString(&toks),
                '0'...'9' => try self.lexNumber(&toks, false),
                '-' => {
                    if (self.pos + 1 < self.src.len and isDigit(self.src[self.pos + 1])) {
                        try self.lexNumber(&toks, true);
                    } else {
                        try self.diagf(.err, "E0806", self.line, self.col, "unexpected '-'", .{});
                        return error.ZuiInvalid;
                    }
                },
                'a'...'z', 'A'...'Z', '_' => try self.lexIdent(&toks),
                '{' => try self.pushPunct(&toks, .l_brace),
                '}' => try self.pushPunct(&toks, .r_brace),
                '(' => try self.pushPunct(&toks, .l_paren),
                ')' => try self.pushPunct(&toks, .r_paren),
                ',' => try self.pushPunct(&toks, .comma),
                ':' => try self.pushPunct(&toks, .colon),
                '.' => try self.pushPunct(&toks, .dot),
                else => {
                    try self.diagf(.err, "E0806", self.line, self.col, "unexpected character '{c}'", .{c});
                    return error.ZuiInvalid;
                },
            }
        }
        try toks.append(.{ .tag = .eof, .text = "", .line = self.line, .col = self.col });
        return toks.toOwnedSlice();
    }

    fn advance(self: *Lexer) void {
        if (self.src[self.pos] == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        self.pos += 1;
    }

    fn pushPunct(self: *Lexer, toks: *std.ArrayList(Token), tag: TokTag) ParseError!void {
        try toks.append(.{ .tag = tag, .text = self.src[self.pos .. self.pos + 1], .line = self.line, .col = self.col });
        self.advance();
    }

    fn lexIdent(self: *Lexer, toks: *std.ArrayList(Token)) ParseError!void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (isIdentChar(c)) self.advance() else break;
        }
        try toks.append(.{ .tag = .ident, .text = self.src[start..self.pos], .line = line, .col = col });
    }

    fn lexNumber(self: *Lexer, toks: *std.ArrayList(Token), negative: bool) ParseError!void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        if (negative) self.advance();
        while (self.pos < self.src.len and (isDigit(self.src[self.pos]) or self.src[self.pos] == '_')) self.advance();
        // Fractional part: `1.5` (but never swallow a dotted path `1.foo`).
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '.' and isDigit(self.src[self.pos + 1])) {
            self.advance();
            while (self.pos < self.src.len and (isDigit(self.src[self.pos]) or self.src[self.pos] == '_')) self.advance();
        }
        try toks.append(.{ .tag = .number, .text = self.src[start..self.pos], .line = line, .col = col });
    }

    fn lexString(self: *Lexer, toks: *std.ArrayList(Token)) ParseError!void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        self.advance(); // opening quote
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '\\') {
                self.advance();
                if (self.pos < self.src.len) self.advance();
                continue;
            }
            if (c == '"') {
                self.advance();
                try toks.append(.{ .tag = .string, .text = self.src[start..self.pos], .line = line, .col = col });
                return;
            }
            if (c == '\n') break;
            self.advance();
        }
        try self.diagf(.err, "E0806", line, col, "unterminated string literal", .{});
        return error.ZuiInvalid;
    }

    fn lexLineComment(self: *Lexer, toks: *std.ArrayList(Token)) ParseError!void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        while (self.pos < self.src.len and self.src[self.pos] != '\n') self.advance();
        try toks.append(.{ .tag = .line_comment, .text = self.src[start..self.pos], .line = line, .col = col });
    }

    fn lexBlockComment(self: *Lexer, toks: *std.ArrayList(Token)) ParseError!void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        self.advance(); // '/'
        self.advance(); // '*'
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == '*' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.advance();
                self.advance();
                try toks.append(.{ .tag = .block_comment, .text = self.src[start..self.pos], .line = line, .col = col });
                return;
            }
            self.advance();
        }
        try self.diagf(.err, "E0806", line, col, "unterminated block comment", .{});
        return error.ZuiInvalid;
    }

    fn diagf(self: *Lexer, severity: Severity, code: []const u8, line: u32, col: u32, comptime fmt: []const u8, args: anytype) ParseError!void {
        const msg = try std.fmt.allocPrint(self.alloc, fmt, args);
        try self.diags.append(.{ .severity = severity, .code = code, .line = line, .col = col, .message = msg });
    }
};

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

// ===========================================================================
// Parser
// ===========================================================================

pub const Parsed = struct {
    diags: []Diag,
    /// null when a syntax error prevented building a tree.
    file: ?*UiFile,
};

pub fn parseSource(alloc: Allocator, path: []const u8, source: []const u8) ParseError!Parsed {
    var diags = std.ArrayList(Diag).init(alloc);
    const file = parseFileInternal(alloc, path, source, &diags) catch |e| switch (e) {
        error.ZuiInvalid => null,
        else => return e,
    };
    return .{ .diags = try diags.toOwnedSlice(), .file = file };
}

fn parseFileInternal(alloc: Allocator, path: []const u8, source: []const u8, diags: *std.ArrayList(Diag)) ParseError!*UiFile {
    const toks = try tokenize(alloc, source, diags);
    var p = Parser{ .alloc = alloc, .toks = toks, .diags = diags };
    return p.parseFile(path);
}

fn tokenize(alloc: Allocator, source: []const u8, diags: *std.ArrayList(Diag)) ParseError![]Token {
    var lx = Lexer{ .alloc = alloc, .src = source, .diags = diags };
    return lx.run();
}

const Parser = struct {
    alloc: Allocator,
    toks: []const Token,
    i: usize = 0,
    diags: *std.ArrayList(Diag),
    attr_order: u32 = 0,

    fn cur(self: *Parser) Token {
        return self.toks[self.i];
    }

    fn tag(self: *Parser) TokTag {
        return self.toks[self.i].tag;
    }

    fn tagAt(self: *Parser, off: usize) TokTag {
        const j = self.i + off;
        if (j >= self.toks.len) return .eof;
        return self.toks[j].tag;
    }

    fn advance(self: *Parser) Token {
        const t = self.toks[self.i];
        if (t.tag != .eof) self.i += 1;
        return t;
    }

    fn atIdent(self: *Parser, name: []const u8) bool {
        return self.tag() == .ident and std.mem.eql(u8, self.cur().text, name);
    }

    fn expect(self: *Parser, tg: TokTag, what: []const u8) ParseError!Token {
        if (self.tag() != tg) {
            const t = self.cur();
            try self.diagf(.err, "E0806", t.line, t.col, "expected {s}, found {s}", .{ what, describeToken(t) });
            return error.ZuiInvalid;
        }
        return self.advance();
    }

    fn diagf(self: *Parser, severity: Severity, code: []const u8, line: u32, col: u32, comptime fmt: []const u8, args: anytype) ParseError!void {
        const msg = try std.fmt.allocPrint(self.alloc, fmt, args);
        try self.diags.append(.{ .severity = severity, .code = code, .line = line, .col = col, .message = msg });
    }

    /// Skip newlines/comments, collecting comments; returns the newline count
    /// (used to detect a blank line / paragraph break).
    fn skipTrivia(self: *Parser, comments: *std.ArrayList([]const u8)) ParseError!u32 {
        var newlines: u32 = 0;
        while (true) {
            switch (self.tag()) {
                .newline => {
                    newlines += 1;
                    _ = self.advance();
                },
                .line_comment, .block_comment => {
                    try comments.append(self.cur().text);
                    _ = self.advance();
                },
                else => return newlines,
            }
        }
    }

    /// Skip newlines/comments, discarding comments.
    fn skipTriviaDiscard(self: *Parser) void {
        while (true) {
            switch (self.tag()) {
                .newline, .line_comment, .block_comment => _ = self.advance(),
                else => return,
            }
        }
    }

    fn parseFile(self: *Parser, path: []const u8) ParseError!*UiFile {
        var header = std.ArrayList([]const u8).init(self.alloc);
        var imports = std.ArrayList(Import).init(self.alloc);
        var saw_window = false;

        while (true) {
            var comments = std.ArrayList([]const u8).init(self.alloc);
            _ = try self.skipTrivia(&comments);
            if (self.tag() == .eof) {
                try header.appendSlice(comments.items);
                break;
            }
            if (self.atIdent("import")) {
                try header.appendSlice(comments.items);
                try self.parseImport(&imports);
                continue;
            }
            if (self.atIdent("window")) {
                try header.appendSlice(comments.items);
                saw_window = true;
                break;
            }
            const t = self.cur();
            try self.diagf(.err, "E0806", t.line, t.col, "expected 'import' or 'window', found {s}", .{describeToken(t)});
            return error.ZuiInvalid;
        }

        var root: ?*Node = null;
        if (saw_window) root = try self.parseWindow();

        var trailing = std.ArrayList([]const u8).init(self.alloc);
        _ = try self.skipTrivia(&trailing);
        if (self.tag() != .eof) {
            const t = self.cur();
            try self.diagf(.err, "E0806", t.line, t.col, "unexpected {s} after the window block", .{describeToken(t)});
            return error.ZuiInvalid;
        }

        const file = try self.alloc.create(UiFile);
        file.* = .{
            .path = path,
            .imports = try imports.toOwnedSlice(),
            .header_comments = try header.toOwnedSlice(),
            .root = root,
            .trailing_comments = try trailing.toOwnedSlice(),
        };
        return file;
    }

    fn parseImport(self: *Parser, out: *std.ArrayList(Import)) ParseError!void {
        const start = try self.expect(.ident, "'import'");
        var path_text: []const u8 = undefined;
        if (self.tag() == .string) {
            path_text = self.advance().text;
        } else if (self.tag() == .ident) {
            path_text = try self.parseDottedName();
        } else {
            const t = self.cur();
            try self.diagf(.err, "E0806", t.line, t.col, "expected a module path after 'import'", .{});
            return error.ZuiInvalid;
        }
        try out.append(.{ .path = path_text, .line = start.line, .col = start.col });
        // An import is newline terminated.
        switch (self.tag()) {
            .newline, .line_comment, .block_comment, .eof, .ident => {},
            else => {
                const t = self.cur();
                try self.diagf(.err, "E0806", t.line, t.col, "unexpected {s} after import path (imports are newline terminated)", .{describeToken(t)});
                return error.ZuiInvalid;
            },
        }
    }

    fn parseWindow(self: *Parser) ParseError!*Node {
        const start = self.cur();
        _ = self.advance(); // 'window'
        const name_tok = try self.expect(.ident, "a window name");
        return self.parseNodeTail(.window, name_tok.text, start, 0);
    }

    fn parseItem(self: *Parser, parent_depth: u32) ParseError!*Node {
        const start = self.cur();
        if (self.atIdent("for")) return self.parseFor(parent_depth);
        if (self.atIdent("window")) {
            try self.diagf(.err, "E0806", start.line, start.col, "nested 'window' is not allowed; a .zui file has one root window", .{});
            return error.ZuiInvalid;
        }
        if (self.tag() != .ident) {
            try self.diagf(.err, "E0806", start.line, start.col, "expected a component name, found {s}", .{describeToken(start)});
            return error.ZuiInvalid;
        }
        const name = try self.parseDottedName();
        const kind = kindFromName(name) orelse blk: {
            if (std.mem.indexOfScalar(u8, name, '.') != null) break :blk NodeKind.custom;
            try self.diagf(.err, "E0806", start.line, start.col, "unknown component '{s}' (known: window row column label button input list checkbox spacer; imported components use `namespace.Component`)", .{name});
            return error.ZuiInvalid;
        };
        return self.parseNodeTail(kind, name, start, parent_depth);
    }

    fn parseNodeTail(self: *Parser, kind: NodeKind, name: []const u8, start: Token, parent_depth: u32) ParseError!*Node {
        const container = kindIsContainer(kind);
        const my_depth: u32 = if (container) parent_depth + 1 else 0;

        var label: ?[]const u8 = null;
        if (self.tag() == .string) label = self.advance().text;

        var attrs = std.ArrayList(Attr).init(self.alloc);
        try self.parseAttrs(&attrs);

        var children = std.ArrayList(*Node).init(self.alloc);
        var trailing = std.ArrayList([]const u8).init(self.alloc);

        // The opening brace may be preceded by newlines/comments; restore the
        // cursor when there is no block so the caller still sees the trivia.
        const checkpoint = self.i;
        self.skipTriviaDiscard();
        if (self.tag() == .l_brace) {
            if (!container) {
                try self.diagf(.err, "E0806", start.line, start.col, "component '{s}' cannot have child components (leaf component)", .{name});
                return error.ZuiInvalid;
            }
            _ = self.advance();
            try self.parseBlockBody(&attrs, &children, &trailing, my_depth);
        } else {
            self.i = checkpoint;
        }

        const node = try self.alloc.create(Node);
        node.* = .{
            .kind = kind,
            .name = name,
            .label = label,
            .attrs = try attrs.toOwnedSlice(),
            .children = try children.toOwnedSlice(),
            .trailing_comments = try trailing.toOwnedSlice(),
            .container_depth = my_depth,
            .line = start.line,
            .col = start.col,
        };
        return node;
    }

    fn parseFor(self: *Parser, parent_depth: u32) ParseError!*Node {
        const start = self.cur();
        _ = self.advance(); // 'for'
        const binding = try self.expect(.ident, "loop binding name");
        if (!self.atIdent("in")) {
            const t = self.cur();
            try self.diagf(.err, "E0806", t.line, t.col, "expected 'in' after the loop binding", .{});
            return error.ZuiInvalid;
        }
        _ = self.advance();
        const iter = try self.parseValue();

        var attrs = std.ArrayList(Attr).init(self.alloc);
        try self.parseAttrs(&attrs);

        var children = std.ArrayList(*Node).init(self.alloc);
        var trailing = std.ArrayList([]const u8).init(self.alloc);
        const checkpoint = self.i;
        self.skipTriviaDiscard();
        if (self.tag() == .l_brace) {
            _ = self.advance();
            // §11.1.4-3: `for` does not add a nesting level (§11.1.3 order);
            // its children are containers one level below the enclosing one.
            try self.parseBlockBody(&attrs, &children, &trailing, parent_depth);
        } else {
            self.i = checkpoint;
        }

        const node = try self.alloc.create(Node);
        node.* = .{
            .kind = .for_loop,
            .name = "for",
            .attrs = try attrs.toOwnedSlice(),
            .children = try children.toOwnedSlice(),
            .trailing_comments = try trailing.toOwnedSlice(),
            .binding = binding.text,
            .iter = iter,
            .container_depth = 0,
            .line = start.line,
            .col = start.col,
        };
        return node;
    }

    fn parseBlockBody(
        self: *Parser,
        attrs: *std.ArrayList(Attr),
        children: *std.ArrayList(*Node),
        trailing: *std.ArrayList([]const u8),
        container_depth: u32,
    ) ParseError!void {
        while (true) {
            var comments = std.ArrayList([]const u8).init(self.alloc);
            const newlines = try self.skipTrivia(&comments);
            if (self.tag() == .r_brace) {
                _ = self.advance();
                try trailing.appendSlice(comments.items);
                return;
            }
            if (self.tag() == .eof) {
                const t = self.cur();
                try self.diagf(.err, "E0806", t.line, t.col, "unterminated block: missing '}}'", .{});
                return error.ZuiInvalid;
            }
            if (self.tag() == .ident and self.tagAt(1) == .colon) {
                try self.parseAttrInto(attrs, try comments.toOwnedSlice());
                continue;
            }
            const child_comments = try comments.toOwnedSlice();
            const child = try self.parseItem(container_depth);
            child.comments = child_comments;
            child.blank_before = newlines >= 2;
            try children.append(child);
        }
    }

    fn parseAttrs(self: *Parser, attrs: *std.ArrayList(Attr)) ParseError!void {
        while (true) {
            const checkpoint = self.i;
            var comments = std.ArrayList([]const u8).init(self.alloc);
            _ = try self.skipTrivia(&comments);
            if (self.tag() == .ident and self.tagAt(1) == .colon) {
                try self.parseAttrInto(attrs, try comments.toOwnedSlice());
            } else {
                self.i = checkpoint;
                return;
            }
        }
    }

    fn parseAttrInto(self: *Parser, attrs: *std.ArrayList(Attr), comments: []const []const u8) ParseError!void {
        const key_tok = try self.expect(.ident, "an attribute name");
        _ = try self.expect(.colon, "':' after the attribute name");
        const value = try self.parseValue();
        self.attr_order += 1;
        try attrs.append(.{
            .key = key_tok.text,
            .value = value,
            .category = categoryOf(key_tok.text),
            .order = self.attr_order,
            .line = key_tok.line,
            .col = key_tok.col,
            .comments = comments,
        });
    }

    fn parseValue(self: *Parser) ParseError!Value {
        const t = self.cur();
        switch (t.tag) {
            .string => {
                _ = self.advance();
                return .{ .string = t.text };
            },
            .number => {
                _ = self.advance();
                return .{ .number = t.text };
            },
            .ident => {
                const name = try self.parseDottedName();
                if (self.tag() == .l_paren) {
                    _ = self.advance();
                    var args = std.ArrayList(Value).init(self.alloc);
                    while (true) {
                        self.skipTriviaDiscard();
                        if (self.tag() == .r_paren) {
                            _ = self.advance();
                            break;
                        }
                        try args.append(try self.parseValue());
                        self.skipTriviaDiscard();
                        if (self.tag() == .comma) {
                            _ = self.advance();
                            continue;
                        }
                        if (self.tag() == .r_paren) {
                            _ = self.advance();
                            break;
                        }
                        const bad = self.cur();
                        try self.diagf(.err, "E0806", bad.line, bad.col, "expected ',' or ')' in call arguments, found {s}", .{describeToken(bad)});
                        return error.ZuiInvalid;
                    }
                    return .{ .call = .{ .name = name, .args = try args.toOwnedSlice() } };
                }
                return .{ .ident = name };
            },
            .l_paren => {
                _ = self.advance();
                var items = std.ArrayList(Value).init(self.alloc);
                while (true) {
                    self.skipTriviaDiscard();
                    if (self.tag() == .r_paren) {
                        _ = self.advance();
                        break;
                    }
                    try items.append(try self.parseValue());
                    self.skipTriviaDiscard();
                    if (self.tag() == .comma) {
                        _ = self.advance();
                        continue;
                    }
                    if (self.tag() == .r_paren) {
                        _ = self.advance();
                        break;
                    }
                    const bad = self.cur();
                    try self.diagf(.err, "E0806", bad.line, bad.col, "expected ',' or ')' in tuple, found {s}", .{describeToken(bad)});
                    return error.ZuiInvalid;
                }
                return .{ .tuple = try items.toOwnedSlice() };
            },
            else => {
                try self.diagf(.err, "E0806", t.line, t.col, "expected a value (string, number, path, tuple or call), found {s}; .zui forbids expression bodies (§11.1.2-7)", .{describeToken(t)});
                return error.ZuiInvalid;
            },
        }
    }

    fn parseDottedName(self: *Parser) ParseError![]const u8 {
        const first = try self.expect(.ident, "an identifier");
        if (self.tag() != .dot) return first.text;
        var parts = std.ArrayList([]const u8).init(self.alloc);
        try parts.append(first.text);
        while (self.tag() == .dot) {
            _ = self.advance();
            const id = try self.expect(.ident, "an identifier after '.'");
            try parts.append(id.text);
        }
        return joinParts(self.alloc, parts.items, ".");
    }
};

fn describeToken(t: Token) []const u8 {
    return switch (t.tag) {
        .ident, .number, .string => t.text,
        .newline => "a newline",
        .line_comment, .block_comment => "a comment",
        .eof => "end of file",
        .l_brace => "'{'",
        .r_brace => "'}'",
        .l_paren => "'('",
        .r_paren => "')'",
        .comma => "','",
        .colon => "':'",
        .dot => "'.'",
    };
}

fn joinParts(alloc: Allocator, parts: []const []const u8, sep: []const u8) ![]const u8 {
    var len: usize = 0;
    for (parts, 0..) |p, idx| {
        len += p.len;
        if (idx != 0) len += sep.len;
    }
    const buf = try alloc.alloc(u8, len);
    var at: usize = 0;
    for (parts, 0..) |p, idx| {
        if (idx != 0) {
            @memcpy(buf[at .. at + sep.len], sep);
            at += sep.len;
        }
        @memcpy(buf[at .. at + p.len], p);
        at += p.len;
    }
    return buf;
}

fn kindFromName(name: []const u8) ?NodeKind {
    const pairs = [_]struct { name: []const u8, kind: NodeKind }{
        .{ .name = "window", .kind = .window },
        .{ .name = "row", .kind = .row },
        .{ .name = "column", .kind = .column },
        .{ .name = "label", .kind = .label },
        .{ .name = "button", .kind = .button },
        .{ .name = "input", .kind = .input },
        .{ .name = "list", .kind = .list },
        .{ .name = "checkbox", .kind = .checkbox },
        .{ .name = "spacer", .kind = .spacer },
    };
    for (pairs) |p| if (std.mem.eql(u8, name, p.name)) return p.kind;
    return null;
}

fn kindIsContainer(kind: NodeKind) bool {
    return switch (kind) {
        .window, .row, .column, .list, .custom => true,
        .label, .button, .input, .checkbox, .spacer, .for_loop => false,
    };
}

fn categoryOf(key: []const u8) Category {
    if (std.mem.eql(u8, key, "id")) return .id;
    if (isStructuralKey(key)) return .structure;
    if (isStyleKey(key)) return .style;
    if (std.mem.eql(u8, key, "bind")) return .bind;
    if (std.mem.startsWith(u8, key, "on_")) return .event;
    // Unknown keys are custom-component props: keep them in the structural
    // group (stable among themselves) so the order stays deterministic.
    return .structure;
}

fn isStructuralKey(key: []const u8) bool {
    const keys = [_][]const u8{
        "title",     "size",       "padding",    "spacing", "width",   "height",
        "align",     "margin",     "gap",        "rows",    "columns", "min_width",
        "max_width", "min_height", "max_height", "key",
    };
    for (keys) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

fn isStyleKey(key: []const u8) bool {
    const keys = [_][]const u8{
        "style", "theme", "background", "color", "border", "radius", "shadow", "font", "opacity",
    };
    for (keys) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

fn attrRank(a: Attr) u8 {
    return @intFromEnum(a.category);
}

/// Stable insertion sort (attributes are few; avoids any std.sort API drift).
fn sortedAttrs(alloc: Allocator, attrs: []const Attr) ![]Attr {
    const copy = try alloc.dupe(Attr, attrs);
    var i: usize = 1;
    while (i < copy.len) : (i += 1) {
        const cur = copy[i];
        var j = i;
        while (j > 0 and attrRank(copy[j - 1]) > attrRank(cur)) : (j -= 1) {
            copy[j] = copy[j - 1];
        }
        copy[j] = cur;
    }
    return copy;
}

// ===========================================================================
// Validation (§11.1.3/§11.1.4 syntax-level rules)
// ===========================================================================

pub fn validate(alloc: Allocator, file: *UiFile) ParseError![]Diag {
    var diags = std.ArrayList(Diag).init(alloc);
    if (file.root) |root| try validateNode(alloc, root, &diags);
    return diags.toOwnedSlice();
}

fn validateNode(alloc: Allocator, node: *const Node, diags: *std.ArrayList(Diag)) ParseError!void {
    // E0803: nesting depth.
    if (node.container_depth > max_depth) {
        try addDiag(alloc, diags, .err, "E0803", node.line, node.col, "nesting depth {d} exceeds the limit of {d} (window counts as level 1, `for` does not add a level)", .{ node.container_depth, max_depth });
    }

    // E0804: for requires a stable key.
    if (node.kind == .for_loop) {
        const key = findAttr(node, "key");
        if (key == null) {
            try addDiag(alloc, diags, .err, "E0804", node.line, node.col, "`for` requires a stable `key:` attribute (§11.1.4-3)", .{});
        } else if (!isPathLike(key.?.value)) {
            try addDiag(alloc, diags, .err, "E0805", key.?.line, key.?.col, "`key` must be a stable identifier path such as `item.id`", .{});
        }
        if (node.children.len != 1) {
            try addDiag(alloc, diags, .warning, "E0804", node.line, node.col, "`for` should contain exactly one child component (found {d})", .{node.children.len});
        }
    }

    // E0801: source attribute order differs from §11.1.3 (fmt reorders, so it
    // is a warning only).
    if (node.attrs.len > 1) {
        var ordered = true;
        var i: usize = 1;
        while (i < node.attrs.len) : (i += 1) {
            if (attrRank(node.attrs[i]) < attrRank(node.attrs[i - 1])) ordered = false;
        }
        if (!ordered) {
            try addDiag(alloc, diags, .warning, "E0801", node.line, node.col, "attributes of '{s}' are not in §11.1.3 order (id, structural, style, bind, on_*); `z fmt` will reorder them", .{node.name});
        }
    }

    // E0807: duplicate attribute keys.
    for (node.attrs, 0..) |a, ai| {
        for (node.attrs[ai + 1 ..]) |b| {
            if (std.mem.eql(u8, a.key, b.key)) {
                try addDiag(alloc, diags, .warning, "E0807", b.line, b.col, "duplicate attribute '{s}' on '{s}'", .{ b.key, node.name });
            }
        }
    }

    // E0805 / E0802: bind + event bindings.
    for (node.attrs) |a| {
        if (std.mem.eql(u8, a.key, "bind")) {
            if (!isPathLike(a.value)) {
                try addDiag(alloc, diags, .err, "E0805", a.line, a.col, "`bind` must be a state path such as `state.summary` (§11.1.5)", .{});
            }
        } else if (std.mem.startsWith(u8, a.key, "on_")) {
            if (!isPathLike(a.value)) {
                try addDiag(alloc, diags, .err, "E0805", a.line, a.col, "`{s}` must reference a Z function name or a call with literal/state arguments (§11.1.2-7)", .{a.key});
            } else {
                try addDiag(alloc, diags, .note, "E0802", a.line, a.col, "event binding `{s}: " ++ "{s}` is resolved against Z functions at M2; M1 records the reference only", .{ a.key, valueTextPlaceholder(&a.value) });
            }
        }
    }

    for (node.children) |child| try validateNode(alloc, child, diags);
}

fn valueTextPlaceholder(v: *const Value) []const u8 {
    return switch (v.*) {
        .string => |s| s,
        .number => |n| n,
        .ident => |i| i,
        .call => |c| c.name,
        .tuple => "(tuple)",
    };
}

fn addDiag(alloc: Allocator, diags: *std.ArrayList(Diag), severity: Severity, code: []const u8, line: u32, col: u32, comptime fmt: []const u8, args: anytype) ParseError!void {
    const msg = try std.fmt.allocPrint(alloc, fmt, args);
    try diags.append(.{ .severity = severity, .code = code, .line = line, .col = col, .message = msg });
}

fn isPathLike(v: Value) bool {
    return switch (v) {
        .ident, .call => true,
        else => false,
    };
}

fn findAttr(node: *const Node, key: []const u8) ?Attr {
    for (node.attrs) |a| if (std.mem.eql(u8, a.key, key)) return a;
    return null;
}

// ===========================================================================
// Value rendering (canonical text)
// ===========================================================================

fn renderValue(alloc: Allocator, value: Value) ParseError![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    try renderValueInto(value, &out);
    return out.toOwnedSlice();
}

fn renderValueInto(value: Value, out: *std.ArrayList(u8)) ParseError!void {
    switch (value) {
        .string => |s| try out.appendSlice(s),
        .number => |n| try out.appendSlice(n),
        .ident => |i| try out.appendSlice(i),
        .call => |c| {
            try out.appendSlice(c.name);
            try out.append('(');
            for (c.args, 0..) |arg, idx| {
                if (idx != 0) try out.appendSlice(", ");
                try renderValueInto(arg, out);
            }
            try out.append(')');
        },
        .tuple => |items| {
            try out.append('(');
            for (items, 0..) |item, idx| {
                if (idx != 0) try out.appendSlice(", ");
                try renderValueInto(item, out);
            }
            try out.append(')');
        },
    }
}

// ===========================================================================
// Canonical formatter (§11.1.1/§11.1.2/§11.1.6)
// ===========================================================================

pub fn formatUi(alloc: Allocator, path: []const u8, source: []const u8) ParseError![]u8 {
    const parsed = try parseSource(alloc, path, source);
    if (parsed.diags.len > 0) {
        reportDiags(parsed.diags);
        return error.ZuiInvalid;
    }
    const file = parsed.file orelse return error.ZuiInvalid;

    var out = std.ArrayList(u8).init(alloc);
    for (file.header_comments) |c| {
        try appendTrimmed(out.writer(), c);
        try out.append('\n');
    }
    for (file.imports) |imp| {
        try out.writer().print("import {s}\n", .{imp.path});
    }
    if (file.imports.len > 0 and file.root != null) try out.append('\n');
    if (file.root) |root| try formatNode(alloc, root, 0, &out);
    for (file.trailing_comments) |c| {
        try appendTrimmed(out.writer(), c);
        try out.append('\n');
    }
    return out.toOwnedSlice();
}

fn formatNode(alloc: Allocator, node: *const Node, level: u32, out: *std.ArrayList(u8)) ParseError!void {
    // Leading comments travel with the node.
    for (node.comments) |c| {
        try appendIndent(out, level);
        try appendTrimmed(out.writer(), c);
        try out.append('\n');
    }

    const attrs = try sortedAttrs(alloc, node.attrs);
    var header = std.ArrayList(u8).init(alloc);
    if (node.kind == .for_loop) {
        try header.appendSlice("for ");
        try header.appendSlice(node.binding orelse "item");
        try header.appendSlice(" in ");
        if (node.iter) |it| try renderValueInto(it, &header);
    } else {
        if (node.kind == .window) try header.appendSlice("window ");
        try header.appendSlice(node.name);
        if (node.label) |l| {
            try header.append(' ');
            try header.appendSlice(l);
        }
    }
    const has_children = node.children.len > 0;

    // §11.1.1: the window block always keeps its attributes inside the
    // braces, one per line, and separates them from the children by a blank
    // line (that is the canonical shape shown by the spec example).
    if (node.kind == .window) {
        try appendIndent(out, level);
        try out.appendSlice("window ");
        try out.appendSlice(node.name);
        try out.appendSlice(" {\n");
        for (attrs) |a| {
            for (a.comments) |c| {
                try appendIndent(out, level + 1);
                try appendTrimmed(out.writer(), c);
                try out.append('\n');
            }
            try appendIndent(out, level + 1);
            try out.appendSlice(a.key);
            try out.appendSlice(": ");
            try renderValueInto(a.value, out);
            try out.append('\n');
        }
        if (attrs.len > 0 and node.children.len > 0) try out.append('\n');
        for (node.children, 0..) |child, idx| {
            if (idx != 0 and child.blank_before) try out.append('\n');
            try formatNode(alloc, child, level + 1, out);
        }
        for (node.trailing_comments) |c| {
            try appendIndent(out, level + 1);
            try appendTrimmed(out.writer(), c);
            try out.append('\n');
        }
        try appendIndent(out, level);
        try out.appendSlice("}\n");
        return;
    }

    // Try the compact form: `name label k: v k: v {`.
    var compact = std.ArrayList(u8).init(alloc);
    try compact.appendSlice(header.items);
    for (attrs) |a| {
        try compact.append(' ');
        try compact.appendSlice(a.key);
        try compact.appendSlice(": ");
        try renderValueInto(a.value, &compact);
    }
    var width = displayWidth(compact.items) + level * 4;
    if (has_children) width += 2;
    var force_break = false;
    for (attrs) |a| {
        if (a.comments.len > 0) force_break = true;
    }

    if (!force_break and width <= max_line_width) {
        try appendIndent(out, level);
        try out.appendSlice(compact.items);
        if (has_children) try out.appendSlice(" {");
        try out.append('\n');
    } else {
        try appendIndent(out, level);
        try out.appendSlice(header.items);
        if (attrs.len == 0) {
            if (has_children) try out.appendSlice(" {");
            try out.append('\n');
        } else {
            try out.append('\n');
            for (attrs, 0..) |a, ai| {
                for (a.comments) |c| {
                    try appendIndent(out, level + 1);
                    try appendTrimmed(out.writer(), c);
                    try out.append('\n');
                }
                try appendIndent(out, level + 1);
                try out.appendSlice(a.key);
                try out.appendSlice(": ");
                try renderValueInto(a.value, out);
                if (has_children and ai == attrs.len - 1) try out.appendSlice(" {");
                try out.append('\n');
            }
        }
    }

    if (has_children) {
        for (node.children, 0..) |child, idx| {
            if (idx != 0 and child.blank_before) try out.append('\n');
            try formatNode(alloc, child, level + 1, out);
        }
    }
    for (node.trailing_comments) |c| {
        try appendIndent(out, level + 1);
        try appendTrimmed(out.writer(), c);
        try out.append('\n');
    }
    if (has_children) {
        try appendIndent(out, level);
        try out.appendSlice("}\n");
    }
}

fn appendIndent(out: *std.ArrayList(u8), level: u32) !void {
    var i: u32 = 0;
    while (i < level * 4) : (i += 1) try out.append(' ');
}

fn appendTrimmed(writer: anytype, text: []const u8) !void {
    try writer.writeAll(std.mem.trimRight(u8, text, " \t\r"));
}

/// Code-point count; CJK labels count as one column, not three bytes.
fn displayWidth(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

// ===========================================================================
// `z ui dump`
// ===========================================================================

pub fn dump(alloc: Allocator, path: []const u8, source: []const u8, writer: anytype) anyerror!void {
    const parsed = try parseSource(alloc, path, source);
    reportDiags(parsed.diags);
    const file = parsed.file orelse return error.ZuiInvalid;
    if (hasErrors(parsed.diags)) return error.ZuiInvalid;

    const vdiags = try validate(alloc, file);
    reportDiags(vdiags);
    if (hasErrors(vdiags)) return error.ZuiInvalid;

    try dumpFile(alloc, file, writer);
}

fn dumpFile(alloc: Allocator, file: *UiFile, writer: anytype) anyerror!void {
    try writer.print("zui: {s}\n", .{file.path});
    for (file.header_comments) |c| {
        try writer.writeAll("  ");
        try writer.writeAll(c);
        try writer.writeAll("\n");
    }
    for (file.imports) |imp| {
        try writer.print("  import {s}\n", .{imp.path});
    }
    if (file.root) |root| try dumpNode(alloc, root, writer, 0);
    for (file.trailing_comments) |c| {
        try writer.writeAll("  ");
        try writer.writeAll(c);
        try writer.writeAll("\n");
    }
}

fn dumpNode(alloc: Allocator, node: *const Node, writer: anytype, level: u32) anyerror!void {
    for (node.comments) |c| {
        try dumpIndent(writer, level);
        try writer.print("comment {s}\n", .{c});
    }
    switch (node.kind) {
        .for_loop => {
            try dumpIndent(writer, level);
            try writer.print("for {s} in ", .{node.binding orelse "?"});
            if (node.iter) |it| {
                const txt = try renderValue(alloc, it);
                try writer.writeAll(txt);
            }
            try writer.writeAll(" [repeat]\n");
        },
        else => {
            try dumpIndent(writer, level);
            if (node.kind == .window) try writer.writeAll("window ");
            try writer.writeAll(node.name);
            if (node.label) |l| try writer.print(" {s}", .{l});
            if (node.container_depth > 0) {
                try writer.print(" [d{d}]\n", .{node.container_depth});
            } else {
                try writer.writeAll(" [leaf]\n");
            }
        },
    }
    for (node.attrs) |a| {
        try dumpIndent(writer, level + 1);
        try writer.print("attr {s} = ", .{a.key});
        const txt = try renderValue(alloc, a.value);
        try writer.writeAll(txt);
        try writer.writeAll("\n");
    }
    for (node.children) |child| try dumpNode(alloc, child, writer, level + 1);
    for (node.trailing_comments) |c| {
        try dumpIndent(writer, level + 1);
        try writer.print("comment {s}\n", .{c});
    }
}

fn dumpIndent(writer: anytype, level: u32) !void {
    var i: u32 = 0;
    while (i < level) : (i += 1) try writer.writeAll("    ");
}

// ===========================================================================
// `z ui emit-z` — compile-time transform to Z builder code (§11.1.7)
// ===========================================================================

pub fn emitZ(alloc: Allocator, path: []const u8, source: []const u8) ParseError![]u8 {
    const parsed = try parseSource(alloc, path, source);
    reportDiags(parsed.diags);
    const file = parsed.file orelse return error.ZuiInvalid;
    if (hasErrors(parsed.diags)) return error.ZuiInvalid;

    const vdiags = try validate(alloc, file);
    reportDiags(vdiags);
    if (hasErrors(vdiags)) return error.ZuiInvalid;

    const root = file.root orelse {
        const stderr = std.io.getStdErr().writer();
        stderr.writeAll(".zui:1:1: error[E0806]: .zui file has no `window` declaration\n") catch {};
        return error.ZuiInvalid;
    };

    var out = std.ArrayList(u8).init(alloc);
    try emitFile(alloc, file, root, &out);
    return out.toOwnedSlice();
}

fn emitFile(alloc: Allocator, file: *UiFile, root: *const Node, out: *std.ArrayList(u8)) ParseError!void {
    const w = out.writer();
    const stem = try sanitizeIdent(alloc, fileStem(file.path), "ui");
    try w.print("// Generated by `z ui emit-z` from {s} — do not edit.\n", .{file.path});
    try w.writeAll("// .zui -> Z UI builder (compile-time transform, spec §11.1.7).\n");
    try w.writeAll("// M3-31: structure + props/bindings/events target std.gui (headless UI).\n");
    try w.writeAll("// Handler/state names stay AOT references; e2e maps `gui` -> std.gui.\n");
    try w.writeAll("\n");
    try w.print("module ui.{s};\n\n", .{stem});
    try w.writeAll("import gui;\n\n");
    for (file.imports) |imp| {
        try w.print("// import {s} (component namespace, resolved in M2)\n", .{imp.path});
    }
    if (file.imports.len > 0) try w.writeAll("\n");
    const fn_name = try sanitizeIdent(alloc, root.name, "window");
    try w.print("pub fn build_{s}() -> gui.Node {{\n", .{fn_name});

    var em = Emitter{ .alloc = alloc, .out = out };
    const root_var = try em.emitNode(root, 1, null);
    if (root_var) |v| {
        try em.writeIndent(1);
        try w.print("return {s};\n", .{v});
    }
    try w.writeAll("}\n");
}

const Emitter = struct {
    alloc: Allocator,
    out: *std.ArrayList(u8),
    next_index: u32 = 0,

    fn writeIndent(self: *Emitter, level: u32) !void {
        var i: u32 = 0;
        while (i < level * 4) : (i += 1) try self.out.append(' ');
    }

    /// Emits a component variable + its attributes + its children.
    /// Returns the variable name (null for `for` repetition wrappers, which
    /// only emit a loop around their children).
    fn emitNode(self: *Emitter, node: *const Node, level: u32, parent_var: ?[]const u8) ParseError!?[]const u8 {
        const w = self.out.writer();
        if (node.kind == .for_loop) {
            const binding = node.binding orelse "item";
            try self.writeIndent(level);
            try w.print("// .zui: for {s} in ", .{binding});
            if (node.iter) |it| try writeValueText(self.alloc, it, w);
            try w.writeAll("\n");
            try self.writeIndent(level);
            try w.print("for {s} in ", .{binding});
            if (node.iter) |it| try writeValueText(self.alloc, it, w);
            try w.writeAll(" {\n");
            const key = findAttr(node, "key");
            for (node.children, 0..) |child, idx| {
                const child_var = try self.emitNode(child, level + 1, parent_var);
                if (child_var) |cv| {
                    if (key != null and idx == 0) {
                        try self.writeIndent(level + 1);
                        try w.print("{s}.key = ", .{cv});
                        try writeQuoted(self.alloc, (try renderValue(self.alloc, key.?.value)), w);
                        try w.writeAll(";\n");
                    }
                    if (parent_var) |pv| {
                        try self.writeIndent(level + 1);
                        try w.print("gui.node_add_child((&mut {s}) as *mut gui.Node, {s});\n", .{ pv, cv });
                    }
                }
            }
            try self.writeIndent(level);
            try w.writeAll("}\n");
            return null;
        }

        const idx = self.next_index;
        self.next_index += 1;
        const node_var = try std.fmt.allocPrint(self.alloc, "n{d}", .{idx});
        try self.writeIndent(level);
        switch (node.kind) {
            .custom => try w.print("var {s} = gui.node_component(", .{node_var}),
            else => {
                // std/gui exposes module-level constructors because the current
                // language cannot spell `Kind.variant` / `Node.new(...)`.
                try w.print("var {s} = gui.node_new(gui.kind_{s}())", .{ node_var, @tagName(node.kind) });
            },
        }
        if (node.kind == .custom) {
            try writeQuoted(self.alloc, node.name, w);
            try w.writeAll(")");
        }
        try w.writeAll(";\n");

        if (node.kind == .window) {
            try self.writeIndent(level);
            try w.print("{s}.name = ", .{node_var});
            try writeQuoted(self.alloc, node.name, w);
            try w.writeAll(";\n");
        }
        if (node.label) |label| {
            try self.writeIndent(level);
            try w.print("{s}.label = ", .{node_var});
            try w.writeAll(label);
            try w.writeAll(";\n");
        }

        const attrs = try sortedAttrs(self.alloc, node.attrs);
        for (attrs) |a| {
            if (std.mem.eql(u8, a.key, "id")) {
                try self.writeIndent(level);
                try w.print("{s}.id = ", .{node_var});
                try writeQuoted(self.alloc, try renderValue(self.alloc, a.value), w);
                try w.writeAll(";\n");
            } else if (std.mem.eql(u8, a.key, "bind")) {
                try self.writeIndent(level);
                try w.print("gui.node_set_binding((&mut {s}) as *mut gui.Node, ", .{node_var});
                try writeQuoted(self.alloc, try renderValue(self.alloc, a.value), w);
                try w.writeAll(");\n");
            } else if (std.mem.startsWith(u8, a.key, "on_")) {
                try self.writeIndent(level);
                try w.print("gui.node_set_event((&mut {s}) as *mut gui.Node, ", .{node_var});
                try writeQuoted(self.alloc, a.key, w);
                try w.writeAll(", ");
                try writeQuoted(self.alloc, try renderValue(self.alloc, a.value), w);
                try w.writeAll(");\n");
            } else if (std.mem.eql(u8, a.key, "key")) {
                try self.writeIndent(level);
                try w.print("{s}.key = ", .{node_var});
                try writeQuoted(self.alloc, try renderValue(self.alloc, a.value), w);
                try w.writeAll(";\n");
            } else {
                try self.writeIndent(level);
                try w.print("gui.node_set_prop((&mut {s}) as *mut gui.Node, ", .{node_var});
                try writeQuoted(self.alloc, a.key, w);
                try w.writeAll(", ");
                try emitPropValue(self.alloc, a.value, w);
                try w.writeAll(");\n");
            }
        }

        for (node.children) |child| {
            const child_var = try self.emitNode(child, level, node_var);
            if (child_var) |cv| {
                try self.writeIndent(level);
                try w.print("gui.node_add_child((&mut {s}) as *mut gui.Node, {s});\n", .{ node_var, cv });
            }
        }
        return node_var;
    }
};

/// Emit a numeric literal as f64-compatible (`8` -> `8.0`; `1.5` unchanged).
fn emitF64Number(writer: anytype, raw: []const u8) !void {
    try writer.writeAll(raw);
    if (std.mem.indexOfAny(u8, raw, ".eE") == null) try writer.writeAll(".0");
}

fn emitPropValue(alloc: Allocator, value: Value, writer: anytype) !void {
    switch (value) {
        .string => |s| {
            try writer.writeAll("gui.prop_text(");
            try writer.writeAll(s);
            try writer.writeAll(")");
        },
        .number => |n| {
            try writer.writeAll("gui.prop_num(");
            try emitF64Number(writer, n);
            try writer.writeAll(")");
        },
        .ident => |i| {
            try writer.writeAll("gui.prop_ident(");
            try writeQuoted(alloc, i, writer);
            try writer.writeAll(")");
        },
        .call => |c| {
            try writer.writeAll("gui.prop_call(");
            try writeQuoted(alloc, c.name, writer);
            try writer.writeAll(", (&[_]gui.Arg{");
            for (c.args, 0..) |arg, idx| {
                if (idx != 0) try writer.writeAll(", ");
                try emitArgValue(alloc, arg, writer);
            }
            try writer.writeAll("}) as []gui.Arg)");
        },
        .tuple => |items| {
            if (items.len == 2) {
                if ((items[0] == .number) and (items[1] == .number)) {
                    try writer.writeAll("gui.prop_size(");
                    try emitF64Number(writer, items[0].number);
                    try writer.writeAll(", ");
                    try emitF64Number(writer, items[1].number);
                    try writer.writeAll(")");
                } else {
                    const text = try renderValue(alloc, value);
                    try writer.writeAll("gui.prop_raw(");
                    try writeQuoted(alloc, text, writer);
                    try writer.writeAll(")");
                }
            } else {
                const text = try renderValue(alloc, value);
                try writer.writeAll("gui.prop_raw(");
                try writeQuoted(alloc, text, writer);
                try writer.writeAll(")");
            }
        },
    }
}

fn emitArgValue(alloc: Allocator, value: Value, writer: anytype) !void {
    switch (value) {
        .string => |s| {
            try writer.writeAll("gui.arg_text(");
            try writer.writeAll(s);
            try writer.writeAll(")");
        },
        .number => |n| {
            try writer.writeAll("gui.arg_num(");
            try emitF64Number(writer, n);
            try writer.writeAll(")");
        },
        .ident => |i| {
            try writer.writeAll("gui.arg_ident(");
            try writeQuoted(alloc, i, writer);
            try writer.writeAll(")");
        },
        .call => |c| {
            try writer.writeAll("gui.arg_call(");
            try writeQuoted(alloc, c.name, writer);
            try writer.writeAll(", (&[_]gui.Arg{");
            for (c.args, 0..) |arg, idx| {
                if (idx != 0) try writer.writeAll(", ");
                try emitArgValue(alloc, arg, writer);
            }
            try writer.writeAll("}) as []gui.Arg)");
        },
        .tuple => {
            const text = try renderValue(alloc, value);
            try writer.writeAll("gui.arg_raw(");
            try writeQuoted(alloc, text, writer);
            try writer.writeAll(")");
        },
    }
}

fn writeValueText(alloc: Allocator, value: Value, writer: anytype) !void {
    const text = try renderValue(alloc, value);
    try writer.writeAll(text);
}

/// Writes a Z string literal (with quotes) for arbitrary text.
fn writeQuoted(alloc: Allocator, text: []const u8, writer: anytype) !void {
    _ = alloc;
    try writer.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\t' => try writer.writeAll("\\t"),
            '\r' => try writer.writeAll("\\r"),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

fn fileStem(path: []const u8) []const u8 {
    var start: usize = 0;
    var i: usize = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i] == '/' or path[i] == '\\') {
            start = i + 1;
            break;
        }
    }
    const base = path[start..];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| return base[0..dot];
    return base;
}

fn sanitizeIdent(alloc: Allocator, text: []const u8, fallback: []const u8) ![]const u8 {
    if (text.len == 0) return alloc.dupe(u8, fallback);
    const buf = try alloc.alloc(u8, text.len);
    for (text, 0..) |c, idx| {
        buf[idx] = if (isIdentChar(c)) c else '_';
    }
    if (isDigit(buf[0])) buf[0] = '_';
    return buf;
}

// ===========================================================================
// Tests
// ===========================================================================

/// §11.1.1 standard example (verbatim from the spec, including its
/// intentionally non-canonical attribute order on the summary label).
const spec_todo =
    \\window TodoApp {
    \\    title: "任务"
    \\    size:  (420, 560)
    \\    theme: Minimal
    \\
    \\    column padding: 24 spacing: 16 {
    \\        row {
    \\            label "任务" style: font.title
    \\            spacer
    \\            label bind: state.summary style: font.caption
    \\        }
    \\
    \\        input id: new_todo
    \\            placeholder: "添加一项…"
    \\            on_submit:   add_todo
    \\
    \\        list id: items spacing: 4 {
    \\            for item in state.todos key: item.id {
    \\                row {
    \\                    checkbox bind: item.done on_change: toggle(item.id)
    \\                    label    bind: item.text
    \\                    spacer
    \\                    button   "×" on_click: remove(item.id)
    \\                }
    \\            }
    \\        }
    \\
    \\        row {
    \\            button "清除已完成" on_click: clear_done
    \\        }
    \\    }
    \\}
    \\
;

fn arenaAlloc(a: *std.heap.ArenaAllocator) Allocator {
    return a.allocator();
}

fn findDiag(diags: []const Diag, code: []const u8) ?Diag {
    for (diags) |d| if (std.mem.eql(u8, d.code, code)) return d;
    return null;
}

fn countDiags(diags: []const Diag, code: []const u8) usize {
    var n: usize = 0;
    for (diags) |d| if (std.mem.eql(u8, d.code, code)) {
        n += 1;
    };
    return n;
}

test "zui lexer: tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    var diags = std.ArrayList(Diag).init(alloc);
    const toks = try tokenize(alloc, "window W { a: 1, b: \"x\" }", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
    const want = [_]TokTag{
        .ident, .ident, .l_brace, .ident, .colon, .number, .comma, .ident, .colon, .string, .r_brace, .eof,
    };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, 0..) |tag, i| try std.testing.expectEqual(tag, toks[i].tag);
}

test "zui lexer: comments, negative and float numbers, dotted paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    var diags = std.ArrayList(Diag).init(alloc);
    const toks = try tokenize(alloc, "// c\nx -12.5 font.title", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
    try std.testing.expectEqual(TokTag.line_comment, toks[0].tag);
    try std.testing.expectEqual(TokTag.newline, toks[1].tag);
    try std.testing.expectEqual(TokTag.ident, toks[2].tag);
    try std.testing.expectEqual(TokTag.number, toks[3].tag);
    try std.testing.expectEqualStrings("-12.5", toks[3].text);
    try std.testing.expectEqual(TokTag.ident, toks[4].tag);
    try std.testing.expectEqual(TokTag.dot, toks[5].tag);
    try std.testing.expectEqual(TokTag.ident, toks[6].tag);
}

test "zui parse: spec example tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const parsed = try parseSource(alloc, "todo.zui", spec_todo);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const file = parsed.file.?;
    const root = file.root.?;
    try std.testing.expectEqual(NodeKind.window, root.kind);
    try std.testing.expectEqualStrings("TodoApp", root.name);
    try std.testing.expectEqual(@as(u32, 1), root.container_depth);
    try std.testing.expectEqual(@as(usize, 3), root.attrs.len);
    try std.testing.expectEqual(Category.id, categoryOf("id"));
    try std.testing.expectEqual(Category.structure, categoryOf("padding"));
    try std.testing.expectEqual(Category.style, categoryOf("theme"));
    try std.testing.expectEqual(Category.bind, categoryOf("bind"));
    try std.testing.expectEqual(Category.event, categoryOf("on_click"));
    // window > column > list > for > row(checkbox...)
    try std.testing.expectEqual(@as(usize, 1), root.children.len);
    const column = root.children[0];
    try std.testing.expectEqual(NodeKind.column, column.kind);
    try std.testing.expectEqual(@as(u32, 2), column.container_depth);
    // find the `for` wrapper
    var found_for = false;
    var found_key = false;
    for (column.children) |child| {
        if (child.kind == .list) {
            try std.testing.expectEqual(@as(u32, 3), child.container_depth);
            for (child.children) |gc| {
                if (gc.kind == .for_loop) {
                    found_for = true;
                    try std.testing.expectEqualStrings("item", gc.binding.?);
                    try std.testing.expectEqualStrings("state.todos", gc.iter.?.ident);
                    try std.testing.expectEqual(@as(usize, 1), gc.children.len);
                    try std.testing.expectEqual(@as(u32, 4), gc.children[0].container_depth);
                    for (gc.attrs) |a| if (std.mem.eql(u8, a.key, "key")) {
                        found_key = true;
                    };
                }
            }
        }
    }
    try std.testing.expect(found_for and found_key);
}

test "zui format: spec example is idempotent and canonical" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const once = try formatUi(alloc, "todo.zui", spec_todo);
    const twice = try formatUi(alloc, "todo.zui", once);
    try std.testing.expectEqualStrings(once, twice);
    // §11.1.3 enforced: bind must follow style on the summary label.
    try std.testing.expect(std.mem.indexOf(u8, once, "label style: font.caption bind: state.summary") != null);
    // id first on the input header.
    try std.testing.expect(std.mem.indexOf(u8, once, "input id: new_todo") != null);
    // for + key kept.
    try std.testing.expect(std.mem.indexOf(u8, once, "for item in state.todos key: item.id {") != null);
    // 4-space indent, no line starts with 1-3 spaces (all multiples of 4).
    var it = std.mem.splitScalar(u8, once, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var spaces: usize = 0;
        while (spaces < line.len and line[spaces] == ' ') spaces += 1;
        try std.testing.expectEqual(@as(usize, 0), spaces % 4);
    }
}

test "zui format: attribute order is normalized + trailing spaces stripped + blank collapse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {   \n" ++
        "    row {\n" ++
        "        label \"a\"\n" ++
        "\n\n\n" ++
        "        label \"b\"   \n" ++
        "    }\n" ++
        "}\n";
    const out = try formatUi(alloc, "x.zui", src);
    const out2 = try formatUi(alloc, "x.zui", out);
    try std.testing.expectEqualStrings(out, out2);
    try std.testing.expect(std.mem.indexOf(u8, out, "label \"a\"\n\n        label \"b\"\n") != null);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        try std.testing.expect(!std.mem.endsWith(u8, line, " "));
        try std.testing.expect(!std.mem.endsWith(u8, line, "\t"));
    }
    // At most one consecutive blank line.
    try std.testing.expect(std.mem.indexOf(u8, out, "\n\n\n") == null);
}

test "zui format: empty components are single-line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    column {\n        spacer\n    }\n}\n";
    const out = try formatUi(alloc, "x.zui", src);
    try std.testing.expectEqualStrings("window W {\n    column {\n        spacer\n    }\n}\n", out);
}

test "zui format: long attribute lists break one per line and stay <= 100 cols" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n" ++
        "    column id: main padding: 24 spacing: 16 width: 400 height: 300 align: center title: \"a very long title for the column header indeed\" {\n" ++
        "        spacer\n" ++
        "    }\n" ++
        "}\n";
    const out = try formatUi(alloc, "x.zui", src);
    const out2 = try formatUi(alloc, "x.zui", out);
    try std.testing.expectEqualStrings(out, out2);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(displayWidth(line) <= max_line_width);
    }
    // Every attribute is on its own line in break mode.
    try std.testing.expect(std.mem.indexOf(u8, out, "        id: main\n") != null);
    // The opening brace hangs off the last attribute line.
    try std.testing.expect(std.mem.endsWith(u8, out, "title: \"a very long title for the column header indeed\" {\n        spacer\n    }\n}\n"));
}

test "zui validate: E0803 nesting depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    column {\n        row {\n            list {\n                row {\n                    spacer\n                }\n            }\n        }\n    }\n}\n";
    const parsed = try parseSource(alloc, "deep.zui", src);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const vdiags = try validate(alloc, parsed.file.?);
    try std.testing.expect(findDiag(vdiags, "E0803") != null);
}

test "zui validate: E0804 for without key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    list {\n        for x in state.xs {\n            label \"a\"\n        }\n    }\n}\n";
    const parsed = try parseSource(alloc, "nokey.zui", src);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const vdiags = try validate(alloc, parsed.file.?);
    try std.testing.expect(findDiag(vdiags, "E0804") != null);
}

test "zui validate: E0801 warning for non-canonical attribute order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    label bind: state.summary style: font.caption\n}\n";
    const parsed = try parseSource(alloc, "order.zui", src);
    const vdiags = try validate(alloc, parsed.file.?);
    const d = findDiag(vdiags, "E0801").?;
    try std.testing.expectEqual(Severity.warning, d.severity);
}

test "zui validate: E0802 note for event bindings (M2 resolution) and no errors on spec example" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const parsed = try parseSource(alloc, "todo.zui", spec_todo);
    const vdiags = try validate(alloc, parsed.file.?);
    try std.testing.expect(!hasErrors(vdiags));
    try std.testing.expect(countDiags(vdiags, "E0802") >= 4);
    for (vdiags) |d| {
        if (std.mem.eql(u8, d.code, "E0802")) try std.testing.expectEqual(Severity.note, d.severity);
    }
}

test "zui validate: E0805 on non-path bind/event values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    label bind: \"nope\" on_click: 3\n}\n";
    const parsed = try parseSource(alloc, "bad.zui", src);
    const vdiags = try validate(alloc, parsed.file.?);
    try std.testing.expectEqual(@as(usize, 2), countDiags(vdiags, "E0805"));
}

test "zui parse: syntax error produces E0806 and no tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const parsed = try parseSource(alloc, "bad.zui", "window W {\n    input id:\n}\n");
    try std.testing.expect(parsed.file == null);
    try std.testing.expect(findDiag(parsed.diags, "E0806") != null);
}

test "zui parse+validate: imports and custom components" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "import ui.header\nimport ui.footer\n\nwindow W {\n    header.TitleBar text: \"hi\" {\n        label \"x\"\n    }\n}\n";
    const parsed = try parseSource(alloc, "custom.zui", src);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const file = parsed.file.?;
    try std.testing.expectEqual(@as(usize, 2), file.imports.len);
    try std.testing.expectEqualStrings("ui.header", file.imports[0].path);
    const root = file.root.?;
    try std.testing.expectEqual(NodeKind.custom, root.children[0].kind);
    try std.testing.expectEqual(@as(u32, 2), root.children[0].container_depth);
    const vdiags = try validate(alloc, file);
    try std.testing.expect(!hasErrors(vdiags));
    const out = try formatUi(alloc, "custom.zui", src);
    const out2 = try formatUi(alloc, "custom.zui", out);
    try std.testing.expectEqualStrings(out, out2);
    try std.testing.expect(std.mem.indexOf(u8, out, "import ui.header\nimport ui.footer\n\nwindow W {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "header.TitleBar text: \"hi\" {") != null);
}

test "zui format: comments are preserved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "// file header\nwindow W {\n    // about the row\n    row {\n        label \"a\"\n    }\n    // trailing inside window\n}\n";
    const out = try formatUi(alloc, "c.zui", src);
    const out2 = try formatUi(alloc, "c.zui", out);
    try std.testing.expectEqualStrings(out, out2);
    try std.testing.expect(std.mem.startsWith(u8, out, "// file header\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "    // about the row\n    row {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "    // trailing inside window\n}") != null);
}

test "zui parse: value forms (call args, tuple, negative/float numbers)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    column padding: -4 spacing: 1.5 {\n        checkbox bind: item.done on_change: toggle(item.id, 3, -1.5)\n    }\n}\n";
    const parsed = try parseSource(alloc, "v.zui", src);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const vdiags = try validate(alloc, parsed.file.?);
    try std.testing.expect(!hasErrors(vdiags));
    const out = try formatUi(alloc, "v.zui", src);
    const out2 = try formatUi(alloc, "v.zui", out);
    try std.testing.expectEqualStrings(out, out2);
    try std.testing.expect(std.mem.indexOf(u8, out, "on_change: toggle(item.id, 3, -1.5)") != null);
    // tuple value round-trips through fmt
    const src2 = "window W {\n    label \"x\"\n    row {\n        spacer\n    }\n}\n";
    _ = src2;
}

test "zui format: tuple value keeps canonical spacing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const src = "window W {\n    size:  ( 420 ,560 )\n    row {\n        spacer\n    }\n}\n";
    const parsed = try parseSource(alloc, "t.zui", src);
    try std.testing.expectEqual(@as(usize, 0), parsed.diags.len);
    const out = try formatUi(alloc, "t.zui", src);
    try std.testing.expect(std.mem.indexOf(u8, out, "size: (420, 560)") != null);
}

test "zui dump: tree output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    var out = std.ArrayList(u8).init(alloc);
    try dump(alloc, "todo.zui", spec_todo, out.writer());
    const text = out.items;
    try std.testing.expect(std.mem.startsWith(u8, text, "zui: todo.zui\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "window TodoApp [d1]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "attr title = \"任务\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "attr size = (420, 560)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "for item in state.todos [repeat]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "attr key = item.id\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "spacer [leaf]\n") != null);
}

test "zui emit-z: builder code shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arenaAlloc(&arena);
    const z = try emitZ(alloc, "examples/todo.zui", spec_todo);
    try std.testing.expect(std.mem.indexOf(u8, z, "module ui.todo;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "pub fn build_TodoApp() -> gui.Node {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_new(gui.kind_window())") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, ".name = \"TodoApp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_set_prop((&mut n0) as *mut gui.Node, \"title\", gui.prop_text(\"任务\"));") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_set_prop((&mut n0) as *mut gui.Node, \"size\", gui.prop_size(420.0, 560.0));") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_set_event((&mut n6) as *mut gui.Node, \"on_submit\", \"add_todo\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_set_binding((&mut n9) as *mut gui.Node, \"item.done\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, "for item in state.todos {") != null);
    try std.testing.expect(std.mem.indexOf(u8, z, ".key = \"item.id\";") != null);
    try std.testing.expect(std.mem.endsWith(u8, z, "}\n"));
    // No runtime parser: the output is plain Z builder code.
    try std.testing.expect(std.mem.indexOf(u8, z, "gui.node_new(gui.kind_list())") != null);
}
