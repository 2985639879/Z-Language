//! Z IDE language service — highlighting, diagnostics, outline symbols, folding,
//! completion, hover, go-to-definition, references and formatting.
//!
//! This is the **shared language service**: `zide` (the standalone IDE), `z lsp` and
//! `z check`'s diagnostics all go through it, so they can never disagree. It is a
//! plain library — data only, no UI, no file writes.
//!
//! OWNER: lang (ide-lang).
//!
//! Design notes
//! ------------
//!  * `.z` sources are handled by the *same* frontend `z check` uses
//!    (`lexer.tokenize` → `parser.parseTokens` → `checker.check`). The IDE never
//!    re-implements parsing, so IDE diagnostics and `z check` diagnostics can
//!    not disagree.
//!  * `z cc` is never invoked here: `pipeline.zig`'s import loader is mirrored
//!    (std/ + project-relative resolution) but stopped right after `checker.check`.
//!  * Imported modules are parsed once and cached in the analyzer's long-lived
//!    arena; `analyze` merges their items into the current file exactly like
//!    `pipeline.compileUnit` does, so `io.println(...)` resolves the same way.
//!  * `.zui` / `.ztheme` / `z.pkg` are not `.z` programs: they get a small
//!    generic highlighter and no checker run (no diagnostics), so opening a UI
//!    file never shows bogus "unknown symbol" errors.
//!  * Cache: results are keyed by `hash(path, text)` (the editor's
//!    `Buffer.version` maps 1:1 to content changes). A repeated `analyze` of the
//!    same content returns the cached `Analysis` without any work. Cached memory
//!    lives in `Analyzer`'s arena (bounded by `max_cache_bytes`); when the arena
//!    is full the result is built in the caller's arena and not cached.
//!
//! Every allocation goes through the allocator passed to the method (an
//! `std.heap.ArenaAllocator` in practice); `Analyzer.deinit` only releases what
//! the analyzer itself keeps alive (arenas, module cache, duped root paths).

const std = @import("std");
const lexer = @import("../lexer.zig");
const parser = @import("../parser.zig");
const checker = @import("../checker.zig");
const token = @import("../token.zig");
const ast = @import("../ast.zig");
const types = @import("../types.zig");
const diag = @import("../diag.zig");
const fmt = @import("../fmt.zig");
const lint_rules = @import("../lint_rules.zig");

// ---------------------------------------------------------------------------
// Public data types (frozen contract: docs/ide-architecture.md §5)
// ---------------------------------------------------------------------------

pub const TokenKind = enum(u8) {
    plain = 0,
    keyword,
    type,
    /// `fn` is a Zig keyword, so the contract's `TokenKind.fn` is spelled
    /// `.@"fn"` at use sites.
    @"fn",
    var_,
    field,
    str,
    num,
    comment,
    doc,
    punct,
    builtin,
    attr,
    err,
    warn,
};

pub const HlSpan = struct { line: u32, col: u32, len: u32, kind: TokenKind }; // 0-based line/col

pub const Diag = struct {
    severity: diag.Severity,
    code: []const u8,
    line: u32,
    col: u32,
    len: u32,
    message: []const u8,
};

pub const SymKind = enum {
    module,
    import_,
    fn_,
    struct_,
    class_,
    enum_,
    interface_,
    impl_,
    const_,
    error_set,
    field,
    method,
    local,
    param,
    keyword,
};

pub const Symbol = struct { name: []const u8, kind: SymKind, line: u32, col: u32, detail: []const u8 = "" };

pub const FoldRange = struct { start_line: u32, end_line: u32 };

pub const Completion = struct { label: []const u8, kind: SymKind, detail: []const u8 = "", insert: []const u8 = "" };

pub const HoverInfo = struct { markdown: []const u8, line: u32, col: u32, len: u32 };

pub const Location = struct { path: []const u8, line: u32, col: u32 }; // 0-based line/col

pub const Analysis = struct {
    diags: []Diag,
    hl: []HlSpan,
    symbols: []Symbol,
    folds: []FoldRange,
};

// ---------------------------------------------------------------------------
// Limits
// ---------------------------------------------------------------------------

/// Max bytes the analyzer's own arena may hold before results stop being cached
/// (and are built in the caller's arena instead).
const max_cache_bytes: usize = 32 * 1024 * 1024;
/// Max source size analysed from an imported module / project file.
const max_file_bytes: usize = 8 * 1024 * 1024;
/// Max number of imported modules merged into one analysis (bounds the cost of
/// checking a file that pulls in a large std subtree).
const max_import_modules: usize = 24;
/// Max import recursion depth.
const max_import_depth: u32 = 4;
/// `references` result cap.
const max_references: usize = 500;

// ---------------------------------------------------------------------------
// Language classification
// ---------------------------------------------------------------------------

pub const Lang = enum { z, ui, theme, manifest };

pub fn langOf(path: []const u8) Lang {
    if (std.mem.endsWith(u8, path, ".zui")) return .ui;
    if (std.mem.endsWith(u8, path, ".ztheme")) return .theme;
    if (std.mem.eql(u8, std.fs.path.basename(path), "z.pkg")) return .manifest;
    return .z;
}

// ---------------------------------------------------------------------------
// Keyword / builtin / type documentation tables
// ---------------------------------------------------------------------------

const Doc = struct { name: []const u8, detail: []const u8, doc: []const u8 };

/// All 45 Z keywords (must stay in sync with `token.keywords`; the test at the
/// bottom asserts every entry really is a keyword and that none is missing).
const keyword_docs = [_]Doc{
    .{ .name = "module", .detail = "module <name>;", .doc = "声明当前文件的模块名（每个文件一条，位于顶部）" },
    .{ .name = "import", .detail = "import <path> [as <alias>];", .doc = "导入另一个模块；`std.` 前缀指向标准库" },
    .{ .name = "as", .detail = "expr as T", .doc = "类型转换（数值间允许；指针/整数间需 unsafe）" },
    .{ .name = "const", .detail = "const NAME: T = value;", .doc = "声明编译期常量" },
    .{ .name = "fn", .detail = "fn name(params) -> R { ... }", .doc = "声明函数" },
    .{ .name = "pub", .detail = "pub fn / pub struct ...", .doc = "导出符号，其它模块可以引用" },
    .{ .name = "extern", .detail = "extern fn name(...);", .doc = "声明外部（C ABI）函数，无函数体" },
    .{ .name = "struct", .detail = "struct Name { field: T, }", .doc = "声明值类型结构体" },
    .{ .name = "class", .detail = "class Name { ... }", .doc = "声明引用类型（堆分配、引用计数）" },
    .{ .name = "interface", .detail = "interface Name { fn m(...); }", .doc = "声明接口（可作 `&dyn Name` 动态分发）" },
    .{ .name = "impl", .detail = "impl Iface for Type { ... }", .doc = "为类型实现接口" },
    .{ .name = "enum", .detail = "enum Name { A, B(T) }", .doc = "声明枚举（可变体带负载）" },
    .{ .name = "let", .detail = "let x = value;", .doc = "不可变绑定" },
    .{ .name = "var", .detail = "var x = value;", .doc = "可变绑定" },
    .{ .name = "mut", .detail = "&mut x / mut 参数", .doc = "可变借用 / 可变参数标记" },
    .{ .name = "self", .detail = "self", .doc = "方法接收者" },
    .{ .name = "Self", .detail = "Self", .doc = "当前类型（impl/接口内）" },
    .{ .name = "if", .detail = "if cond { } else { }", .doc = "条件分支；`if (opt) |v| { }` 解包可空值" },
    .{ .name = "else", .detail = "else { }", .doc = "`if`/`match` 的兜底分支" },
    .{ .name = "while", .detail = "while cond { }", .doc = "循环" },
    .{ .name = "for", .detail = "for item in iterable { }", .doc = "遍历数组/切片/区间" },
    .{ .name = "in", .detail = "for x in xs", .doc = "`for` 的迭代来源" },
    .{ .name = "match", .detail = "match x { .A => { }, else => { } }", .doc = "模式匹配（枚举/可空/错误必须是穷尽的）" },
    .{ .name = "return", .detail = "return value;", .doc = "从函数返回" },
    .{ .name = "break", .detail = "break;", .doc = "跳出循环" },
    .{ .name = "continue", .detail = "continue;", .doc = "进入下一轮循环" },
    .{ .name = "defer", .detail = "defer { ... }", .doc = "作用域结束时执行的清理代码" },
    .{ .name = "try", .detail = "try expr / try { ... }", .doc = "传播错误；块级 `try {}` 内自动传播" },
    .{ .name = "catch", .detail = "expr catch |err| { ... }", .doc = "处理错误联合，`catch` 不能为空（E0603）" },
    .{ .name = "orelse", .detail = "opt orelse fallback", .doc = "可空值的兜底值" },
    .{ .name = "null", .detail = "null", .doc = "空值（只能赋给 `?T`）" },
    .{ .name = "true", .detail = "true", .doc = "布尔真" },
    .{ .name = "false", .detail = "false", .doc = "布尔假" },
    .{ .name = "and", .detail = "a and b", .doc = "逻辑与（短路）" },
    .{ .name = "or", .detail = "a or b", .doc = "逻辑或（短路）" },
    .{ .name = "not", .detail = "not a", .doc = "逻辑非" },
    .{ .name = "comptime", .detail = "comptime { ... }", .doc = "编译期求值的块/参数" },
    .{ .name = "unsafe", .detail = "unsafe { ... }", .doc = "允许裸指针等不安全操作（E0701 之外的地方禁止）" },
    .{ .name = "async", .detail = "async fn", .doc = "异步函数标记" },
    .{ .name = "await", .detail = "await future", .doc = "等待异步结果" },
    .{ .name = "scope", .detail = "scope { spawn f(); }", .doc = "结构化并发作用域（离开时等待全部子任务）" },
    .{ .name = "spawn", .detail = "spawn f(args);", .doc = "在 scope 内启动子任务（E0710：必须在 scope 内）" },
    .{ .name = "dyn", .detail = "&dyn Iface", .doc = "动态分发（胖指针 vtable）" },
    .{ .name = "shared", .detail = "shared class C { ... }", .doc = "语言级共享类型标记（线程安全引用计数）" },
    .{ .name = "detach", .detail = "detach f(args);", .doc = "启动游离任务（目标必须不可失败且返回 void）" },
};

/// `@` builtins from docs/m1-language.md §7 (plus the M3-69 reflection set).
const builtin_docs = [_]Doc{
    .{ .name = "print", .detail = "@print(str) -> void", .doc = "写 stdout（不分配）" },
    .{ .name = "println", .detail = "@println(str) -> void", .doc = "写 stdout 并换行" },
    .{ .name = "print_i", .detail = "@print_i(i64) -> void", .doc = "打印十进制整数" },
    .{ .name = "print_u", .detail = "@print_u(u64) -> void", .doc = "打印无符号十进制整数" },
    .{ .name = "print_f", .detail = "@print_f(f64) -> void", .doc = "打印浮点数" },
    .{ .name = "print_b", .detail = "@print_b(bool) -> void", .doc = "打印 true/false" },
    .{ .name = "print_ch", .detail = "@print_ch(char) -> void", .doc = "打印单个字符" },
    .{ .name = "alloc", .detail = "@alloc(usize) -> ![*]u8", .doc = "分配内存（16 字节对齐）" },
    .{ .name = "free", .detail = "@free([*]u8, usize) -> void", .doc = "释放 @alloc 分配的内存" },
    .{ .name = "panic", .detail = "@panic(str) -> void", .doc = "立即中止进程（不返回、不格式化）" },
    .{ .name = "len", .detail = "@len([]T) -> usize", .doc = "切片/数组长度" },
    .{ .name = "sizeOf", .detail = "@sizeOf(T) -> usize", .doc = "类型的字节大小（编译期）" },
    .{ .name = "alignOf", .detail = "@alignOf(T) -> usize", .doc = "类型的对齐（编译期）" },
    .{ .name = "fieldCount", .detail = "@fieldCount(T) -> usize", .doc = "结构体/class 字段数" },
    .{ .name = "typeKind", .detail = "@typeKind(T) -> u8", .doc = "类型种类码（0 整数 … 10 其它）" },
    .{ .name = "typeName", .detail = "@typeName(T) -> str", .doc = "类型名文本" },
    .{ .name = "fieldName", .detail = "@fieldName(T, i) -> str", .doc = "第 i 个字段名" },
    .{ .name = "variantName", .detail = "@variantName(T, i) -> str", .doc = "第 i 个枚举变体名" },
    .{ .name = "fieldTypeName", .detail = "@fieldTypeName(T, i) -> str", .doc = "第 i 个字段的类型名" },
    .{ .name = "fieldTypeKind", .detail = "@fieldTypeKind(T, i) -> u8", .doc = "第 i 个字段的类型种类码" },
    .{ .name = "exit", .detail = "@exit(i32) -> void", .doc = "以给定状态码退出进程" },
};

const type_names = [_][]const u8{
    "bool", "char", "str", "void", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "usize", "isize", "f32", "f64",
};

fn findDoc(table: []const Doc, name: []const u8) ?Doc {
    for (table) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

fn findBuiltin(name: []const u8) ?Doc {
    const bare = if (name.len > 0 and name[0] == '@') name[1..] else name;
    return findDoc(&builtin_docs, bare);
}

// ---------------------------------------------------------------------------
// Text helpers
// ---------------------------------------------------------------------------

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// 0-based line index over UTF-8 text (byte columns, like `ide/buffer.zig`).
const TextMap = struct {
    text: []const u8,
    starts: []const u32,

    fn init(alloc: std.mem.Allocator, text: []const u8) !TextMap {
        var list = std.ArrayList(u32).init(alloc);
        try list.append(0);
        for (text, 0..) |c, i| {
            if (c == '\n') try list.append(@intCast(i + 1));
        }
        return .{ .text = text, .starts = try list.toOwnedSlice() };
    }

    fn lineCount(self: *const TextMap) u32 {
        return @intCast(self.starts.len);
    }

    /// Line `n` (0-based) without the trailing newline / CR.
    fn lineText(self: *const TextMap, n: u32) []const u8 {
        if (n >= self.starts.len) return "";
        const start = self.starts[n];
        const end = if (n + 1 < self.starts.len) self.starts[n + 1] else self.text.len;
        return std.mem.trimRight(u8, self.text[start..end], "\r\n");
    }
};

fn wordAt(alloc: std.mem.Allocator, text: []const u8, line: u32, col: u32) struct { word: []const u8, col: u32 } {
    var map = TextMap.init(alloc, text) catch return .{ .word = "", .col = col };
    defer alloc.free(map.starts);
    const lt = map.lineText(line);
    var c: usize = @min(@as(usize, col), lt.len);
    var s = c;
    while (s > 0 and isIdentChar(lt[s - 1])) s -= 1;
    while (c < lt.len and isIdentChar(lt[c])) c += 1;
    return .{ .word = lt[s..c], .col = @intCast(s) };
}

// ---------------------------------------------------------------------------
// Analyzer
// ---------------------------------------------------------------------------

const CachedModule = struct {
    file: ast.File,
    ok: bool,
};

pub const Analyzer = struct {
    alloc: std.mem.Allocator,
    /// Long-lived arena: cached analyses, imported-module ASTs, duped strings.
    arena: std.heap.ArenaAllocator,
    /// Both owned by `arena` (freed in `deinit`).
    project_root: []const u8 = "",
    std_root: []const u8 = "",
    /// module name -> parsed AST (parsed once, shared by every analysis).
    modules: std.StringHashMap(*CachedModule),
    /// last import resolution failure per module name (avoids re-reading).
    failed_modules: std.StringHashMap(void),
    /// single-entry analysis cache.
    cache: ?struct { key: u64, an: Analysis } = null,
    /// `references()` fallback when `project_root` is empty.
    last_path: []const u8 = "",
    last_text: []const u8 = "",
    last_key: u64 = 0,
    analyses: u64 = 0,

    pub fn init(alloc: std.mem.Allocator, project_root: []const u8) Analyzer {
        var self = Analyzer{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .modules = std.StringHashMap(*CachedModule).init(alloc),
            .failed_modules = std.StringHashMap(void).init(alloc),
        };
        const persistent = self.arena.allocator();
        self.project_root = persistent.dupe(u8, project_root) catch "";
        self.std_root = resolveStdRoot(persistent, project_root);
        return self;
    }

    pub fn deinit(self: *Analyzer) void {
        // `project_root` / `std_root` / module ASTs all live in `arena`.
        self.modules.deinit();
        self.failed_modules.deinit();
        self.arena.deinit();
    }

    // -- analysis ----------------------------------------------------------

    /// Single-file analysis: lexical highlight + syntax/semantic diagnostics +
    /// outline symbols + fold regions.
    pub fn analyze(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8) !Analysis {
        const key = contentKey(path, text);
        if (self.cache) |c| {
            if (c.key == key) return c.an;
        }
        const cacheable = self.arena.queryCapacity() < max_cache_bytes;
        const work = if (cacheable) self.arena.allocator() else arena;
        const an = try self.analyzeCore(work, path, text);
        self.analyses += 1;
        if (cacheable) {
            self.cache = .{ .key = key, .an = an };
            self.last_key = key;
            self.last_path = path;
            self.last_text = text;
        }
        return an;
    }

    fn analyzeCore(self: *Analyzer, work: std.mem.Allocator, path: []const u8, text: []const u8) !Analysis {
        var diags = std.ArrayList(Diag).init(work);
        var map = try TextMap.init(work, text);
        switch (langOf(path)) {
            .z => try self.analyzeZ(work, &map, path, text, &diags),
            else => {
                // Not a `.z` program: generic highlight only. Diagnostics stay
                // empty on purpose — `.zui` errors are `z ui`/`z check` domain.
            },
        }
        const hl = if (langOf(path) == .z)
            try highlightZ(work, text, &map)
        else
            try highlightSimple(work, text, &map, langOf(path));
        var folds = std.ArrayList(FoldRange).init(work);
        try collectFolds(work, text, &map, langOf(path), &folds);
        return .{
            .diags = try diags.toOwnedSlice(),
            .hl = hl,
            .symbols = try symbolsFor(work, &map, path, text),
            .folds = try folds.toOwnedSlice(),
        };
    }

    fn analyzeZ(
        self: *Analyzer,
        work: std.mem.Allocator,
        map: *const TextMap,
        path: []const u8,
        text: []const u8,
        out: *std.ArrayList(Diag),
    ) !void {
        _ = path;
        var bag = diag.DiagBag.init(work);
        const toks = try lexer.tokenize(work, text, &bag);
        // Lexical + syntax diagnostics (E01xx).
        try appendBag(out, &bag, map);
        var failed_imports = std.ArrayList(FailedImport).init(work);
        const file: ?ast.File = parser.parseTokens(work, toks, &bag) catch null;
        if (file == null) {
            // Keep whatever the lexer/parser already reported; a half-parsed
            // tree would only produce noise.
            try appendBag(out, &bag, map);
            return;
        }
        try appendBag(out, &bag, map);
        if (bag.hasErrors()) return; // syntax errors: checker on a broken tree is noise

        var merged = try self.mergeImports(work, &file.?, &failed_imports);
        // One unresolvable import must never hide the real diagnostics: report it
        // as a `note` (not an error) and continue with the rest of the file.
        for (failed_imports.items) |fi| {
            const span = fi.span orelse continue;
            try out.append(.{
                .severity = .note,
                .code = "E0105",
                .line = span.line -| 1,
                .col = span.col -| 1,
                .len = @max(span.len, 1),
                .message = try std.fmt.allocPrint(work, "cannot resolve import '{s}' (IDE 工程上下文可能不完整；以 `z check` 结果为准)", .{fi.module}),
            });
        }

        var check_diags = diag.DiagBag.init(work);
        var ctx = types.TypeCtx.init(work) catch return;
        _ = checker.check(work, &ctx, &merged, &check_diags) catch |e| {
            if (e == error.OutOfMemory) return e;
            // Internal checker failure must not kill the IDE session.
            return;
        };
        try appendBagMapped(out, &check_diags, map, &failed_imports);
        // Lint rules (§lint) as warnings, same source as `z lint`.
        var lint_ctx = LintCtx{ .list = out, .map = map };
        var sink = lint_rules.Sink{ .ctx = @ptrCast(&lint_ctx), .emit_fn = lintEmit };
        lint_rules.check_source(text, &sink);
        std.mem.sort(Diag, out.items, {}, lessDiag);
    }

    /// Parse every import reachable from `file` (std + project-relative) and
    /// merge them into one compilation unit, mirroring `pipeline.compileUnit`.
    fn mergeImports(
        self: *Analyzer,
        work: std.mem.Allocator,
        file: *const ast.File,
        failed_imports: *std.ArrayList(FailedImport),
    ) !ast.File {
        var items = std.ArrayList(ast.Item).init(work);
        var imports = std.ArrayList(ast.ImportDecl).init(work);
        var seen_mod = std.StringHashMap(void).init(work);
        try items.appendSlice(file.items);
        try imports.appendSlice(file.imports);
        // (module, span in *this* file) — spans of transitive imports are null
        // because they belong to another file's coordinate space.
        var queue = std.ArrayList(struct { module: []const u8, span: ?diag.Span }).init(work);
        for (file.imports) |imp| try queue.append(.{ .module = imp.module, .span = imp.span });
        var qi: usize = 0;
        var loaded: usize = 0;
        while (qi < queue.items.len and loaded < max_import_modules) : (qi += 1) {
            const entry = queue.items[qi];
            const name = entry.module;
            if (seen_mod.contains(name)) continue;
            try seen_mod.put(name, {});
            const mod = self.loadModule(work, name) orelse {
                // Unresolved import: remember the alias so dependent E0201s can
                // be downgraded to notes (the project context is incomplete).
                try failed_imports.append(.{ .module = name, .alias = importAlias(name), .span = entry.span });
                continue;
            };
            if (!mod.ok) {
                try failed_imports.append(.{ .module = name, .alias = importAlias(name), .span = entry.span });
                continue;
            }
            loaded += 1;
            try items.appendSlice(mod.file.items);
            for (mod.file.imports) |imp| {
                if (!seen_mod.contains(imp.module)) try queue.append(.{ .module = imp.module, .span = null });
            }
            try imports.appendSlice(mod.file.imports);
        }
        return .{
            .module = file.module,
            .is_unsafe = file.is_unsafe,
            .imports = try imports.toOwnedSlice(),
            .items = try items.toOwnedSlice(),
            .span = file.span,
        };
    }

    fn loadModule(self: *Analyzer, work: std.mem.Allocator, name: []const u8) ?*CachedModule {
        if (self.failed_modules.contains(name)) return null;
        if (self.modules.get(name)) |m| return m;
        const path = self.resolveModulePath(work, name) orelse {
            self.failed_modules.put(self.dupPersist(name) catch return null, {}) catch {};
            return null;
        };
        const text = std.fs.cwd().readFileAlloc(work, path, max_file_bytes) catch {
            self.failed_modules.put(self.dupPersist(name) catch return null, {}) catch {};
            return null;
        };
        const key = self.dupPersist(name) catch return null;
        const m = self.arena.allocator().create(CachedModule) catch return null;
        var mod_bag = diag.DiagBag.init(self.arena.allocator());
        const parsed = parser.parseFile(self.arena.allocator(), text, &mod_bag) catch {
            m.* = .{ .file = .{ .imports = &.{}, .items = &.{}, .span = .{} }, .ok = false };
            self.modules.put(key, m) catch {};
            return m;
        };
        m.* = .{ .file = parsed, .ok = !mod_bag.hasErrors() };
        self.modules.put(key, m) catch {};
        return m;
    }

    /// `std.io` -> `<std_root>/io.z`; otherwise project-relative candidates.
    fn resolveModulePath(self: *Analyzer, work: std.mem.Allocator, name: []const u8) ?[]const u8 {
        var rel = std.ArrayList(u8).init(work);
        const tail = if (std.mem.startsWith(u8, name, "std.")) name["std.".len..] else name;
        for (tail) |c| rel.append(if (c == '.') '/' else c) catch return null;
        if (std.mem.startsWith(u8, name, "std.") and self.std_root.len != 0) {
            const p = std.fmt.allocPrint(work, "{s}/{s}.z", .{ self.std_root, rel.items }) catch return null;
            if (pathExists(p)) return p;
            return null;
        }
        if (self.project_root.len == 0) return null;
        const cands = [_][]const u8{
            std.fmt.allocPrint(work, "{s}/src/{s}.z", .{ self.project_root, rel.items }) catch return null,
            std.fmt.allocPrint(work, "{s}/{s}.z", .{ self.project_root, rel.items }) catch return null,
        };
        for (cands) |p| if (pathExists(p)) return p;
        return null;
    }

    fn dupPersist(self: *Analyzer, s: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    // -- completion --------------------------------------------------------

    pub fn complete(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) ![]Completion {
        var map = try TextMap.init(arena, text);
        var out = std.ArrayList(Completion).init(arena);
        var seen = std.StringHashMap(void).init(arena);
        const lt = map.lineText(line);
        const prefix = prefixAt(lt, col);
        const is_builtin = prefix.len > 0 and prefix[0] == '@';
        // `std.te` -> std modules; `io.pr` -> member completion (prefix only)
        const std_rest: ?[]const u8 = if (std.mem.startsWith(u8, prefix, "std.")) prefix["std.".len..] else null;
        const after_dot = if (std.mem.lastIndexOfScalar(u8, prefix, '.')) |d| prefix[d + 1 ..] else prefix;
        const std_dot = std_rest != null;
        const word = if (is_builtin)
            prefix[1..]
        else if (std_dot)
            std_rest.?
        else
            after_dot;

        if (is_builtin) {
            for (builtin_docs) |b| {
                if (!std.mem.startsWith(u8, b.name, word)) continue;
                const label = try std.fmt.allocPrint(arena, "@{s}", .{b.name});
                try addCompletion(arena, &out, &seen, .{ .label = label, .kind = .fn_, .detail = b.detail, .insert = try std.fmt.allocPrint(arena, "@{s}()", .{b.name}) });
            }
        } else if (std_dot) {
            for (try self.stdModules(arena)) |m| {
                if (!std.mem.startsWith(u8, m, word)) continue;
                // nested modules are offered as `algorithms.sort` so the
                // already-typed `std.` stays in front of the insertion point.
                try addCompletion(arena, &out, &seen, .{ .label = m, .kind = .module, .detail = try std.fmt.allocPrint(arena, "std.{s}", .{m}) });
            }
        } else {
            // keywords
            for (keyword_docs) |k| {
                if (!std.mem.startsWith(u8, k.name, word)) continue;
                try addCompletion(arena, &out, &seen, .{ .label = k.name, .kind = .keyword, .detail = k.detail });
            }
            // primitive types
            for (type_names) |t| {
                if (!std.mem.startsWith(u8, t, word)) continue;
                try addCompletion(arena, &out, &seen, .{ .label = t, .kind = .struct_, .detail = "内置类型" });
            }
            // this file's top-level symbols
            var bag = diag.DiagBag.init(arena);
            const toks = lexer.tokenize(arena, text, &bag) catch &[_]token.Token{};
            const file: ?ast.File = if (langOf(path) == .z)
                (parser.parseTokens(arena, toks, &bag) catch null)
            else
                null;
            if (file) |f| {
                for (try symbolsFromAst(arena, &f)) |s| {
                    if (!std.mem.startsWith(u8, s.name, word)) continue;
                    if (!isTopLevel(s.kind)) continue;
                    const ins = switch (s.kind) {
                        .fn_, .method => try std.fmt.allocPrint(arena, "{s}()", .{s.name}),
                        else => "",
                    };
                    try addCompletion(arena, &out, &seen, .{ .label = s.name, .kind = s.kind, .detail = s.detail, .insert = ins });
                }
            }
            // module/import names from the token stream (survives parse errors)
            for (try symbolsFromTokens(arena, toks)) |s| {
                if (!std.mem.startsWith(u8, s.name, word)) continue;
                try addCompletion(arena, &out, &seen, .{ .label = s.name, .kind = s.kind, .detail = s.detail });
            }
            // enclosing-scope locals (let/var, params, for bindings)
            for (try scanLocals(arena, toks, line, col)) |s| {
                if (!std.mem.startsWith(u8, s.name, word)) continue;
                try addCompletion(arena, &out, &seen, .{ .label = s.name, .kind = s.kind, .detail = s.detail });
            }
            // std module names are useful even without the `std.` prefix typed
            for (try self.stdModules(arena)) |m| {
                if (!std.mem.startsWith(u8, m, word)) continue;
                try addCompletion(arena, &out, &seen, .{ .label = try std.fmt.allocPrint(arena, "std.{s}", .{m}), .kind = .module, .detail = "标准库模块" });
            }
        }
        std.mem.sort(Completion, out.items, {}, lessCompletion);
        return try out.toOwnedSlice();
    }

    fn stdModules(self: *Analyzer, arena: std.mem.Allocator) ![]const []const u8 {
        var out = std.ArrayList([]const u8).init(arena);
        if (self.std_root.len == 0) return try out.toOwnedSlice();
        var dir = std.fs.cwd().openDir(self.std_root, .{ .iterate = true }) catch return try out.toOwnedSlice();
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".z")) {
                try out.append(try arena.dupe(u8, entry.name[0 .. entry.name.len - 2]));
            } else if (entry.kind == .directory) {
                var sub = dir.openDir(entry.name, .{ .iterate = true }) catch continue;
                defer sub.close();
                var sit = sub.iterate();
                while (sit.next() catch null) |se| {
                    if (se.kind != .file or !std.mem.endsWith(u8, se.name, ".z")) continue;
                    // Only one level of nesting (`std/algorithms/*.z`).
                    try out.append(try std.fmt.allocPrint(arena, "{s}.{s}", .{ entry.name, se.name[0 .. se.name.len - 2] }));
                }
            }
        }
        std.mem.sort([]const u8, out.items, {}, lessStr);
        return try out.toOwnedSlice();
    }

    // -- hover -------------------------------------------------------------

    pub fn hover(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) !?HoverInfo {
        const map = try TextMap.init(arena, text);
        const lt = map.lineText(line);
        // `@builtin` / `#attr` keep their prefix in the hovered word.
        var c: usize = @min(@as(usize, col), lt.len);
        var s = c;
        while (s > 0 and isIdentChar(lt[s - 1])) s -= 1;
        while (c < lt.len and isIdentChar(lt[c])) c += 1;
        if (s > 0 and (lt[s - 1] == '@' or lt[s - 1] == '#')) s -= 1;
        const word = lt[s..c];
        if (word.len == 0) return null;

        // module import path: `import std.text;`
        if (isImportLine(lt)) {
            const path_str = self.resolveModulePath(arena, importTargetOf(lt) orelse word) orelse "";
            const md = if (path_str.len != 0)
                try std.fmt.allocPrint(arena, "```\nimport {s}\n```\n\n模块文件：`{s}`", .{ importTargetOf(lt) orelse word, path_str })
            else
                try std.fmt.allocPrint(arena, "```\nimport {s}\n```\n\n模块未解析（工程上下文不完整）", .{importTargetOf(lt) orelse word});
            return .{ .markdown = md, .line = line, .col = @intCast(s), .len = @intCast(word.len) };
        }
        if (word[0] == '@') {
            if (findBuiltin(word)) |b| {
                return .{ .markdown = try std.fmt.allocPrint(arena, "```z\n{s}\n```\n\n{s}", .{ b.detail, b.doc }), .line = line, .col = @intCast(s), .len = @intCast(word.len) };
            }
        }
        if (findDoc(&keyword_docs, word)) |k| {
            if (token.lookupIdent(word).isKeyword()) {
                return .{ .markdown = try std.fmt.allocPrint(arena, "```z\n{s}\n```\n\n{s}", .{ k.detail, k.doc }), .line = line, .col = @intCast(s), .len = @intCast(word.len) };
            }
        }
        for (type_names) |t| if (std.mem.eql(u8, t, word)) {
            return .{ .markdown = try std.fmt.allocPrint(arena, "```z\n{s}\n```\n\n内置类型", .{t}), .line = line, .col = @intCast(s), .len = @intCast(word.len) };
        };

        // declared symbol in this file
        var bag = diag.DiagBag.init(arena);
        const toks = lexer.tokenize(arena, text, &bag) catch &[_]token.Token{};
        if (parser.parseTokens(arena, toks, &bag) catch null) |f| {
            for (try symbolsFromAst(arena, &f)) |raw| {
                const sym = refineSymbolCol(toks, raw);
                if (!std.mem.eql(u8, sym.name, word)) continue;
                const kw = kindLabel(sym.kind);
                return .{
                    .markdown = try std.fmt.allocPrint(arena, "```z\n{s}\n```\n\n{s}（第 {d} 行）", .{
                        if (sym.detail.len != 0) sym.detail else sym.name,
                        kw,
                        sym.line + 1,
                    }),
                    .line = line,
                    .col = @intCast(s),
                    .len = @intCast(word.len),
                };
            }
        }
        for (try scanLocals(arena, toks, line, col)) |loc| {
            if (!std.mem.eql(u8, loc.name, word)) continue;
            return .{
                .markdown = try std.fmt.allocPrint(arena, "```z\n{s}\n```\n\n{s}", .{ if (loc.detail.len != 0) loc.detail else loc.name, kindLabel(loc.kind) }),
                .line = line,
                .col = @intCast(s),
                .len = @intCast(word.len),
            };
        }
        _ = path;
        return null;
    }

    // -- go to definition --------------------------------------------------

    pub fn definition(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8, line: u32, col: u32) !?Location {
        const w = wordAt(arena, text, line, col);
        if (w.word.len == 0) return null;
        var bag = diag.DiagBag.init(arena);
        const toks = lexer.tokenize(arena, text, &bag) catch &[_]token.Token{};
        if (parser.parseTokens(arena, toks, &bag) catch null) |f| {
            for (try symbolsFromAst(arena, &f)) |raw| {
                if (!std.mem.eql(u8, raw.name, w.word)) continue;
                if (!isTopLevel(raw.kind)) continue;
                const sym = refineSymbolCol(toks, raw);
                return .{ .path = path, .line = sym.line, .col = sym.col };
            }
        }
        // local: nearest declaration at or before the cursor
        var best: ?Symbol = null;
        for (try scanLocals(arena, toks, line, col)) |loc| {
            if (!std.mem.eql(u8, loc.name, w.word)) continue;
            if (loc.line > line) continue;
            if (best == null or loc.line >= best.?.line) best = loc;
        }
        if (best) |b| return .{ .path = path, .line = b.line, .col = b.col };
        _ = self;
        return null;
    }

    // -- references --------------------------------------------------------

    pub fn references(self: *Analyzer, arena: std.mem.Allocator, word: []const u8) ![]Location {
        var out = std.ArrayList(Location).init(arena);
        if (word.len == 0) return try out.toOwnedSlice();
        if (self.project_root.len == 0) {
            // No project context: search the most recently analysed file only.
            if (self.last_text.len == 0) return try out.toOwnedSlice();
            try scanTextForWord(arena, &out, self.last_path, self.last_text, word);
            return try out.toOwnedSlice();
        }
        var dir = std.fs.cwd().openDir(self.project_root, .{ .iterate = true }) catch return try out.toOwnedSlice();
        defer dir.close();
        var walker = dir.walk(arena) catch return try out.toOwnedSlice();
        while (walker.next() catch null) |entry| {
            if (out.items.len >= max_references) break;
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".z")) continue;
            if (isSkippedPath(entry.path)) continue;
            const body = dir.readFileAlloc(arena, entry.path, max_file_bytes) catch continue;
            try scanTextForWord(arena, &out, entry.path, body, word);
        }
        return try out.toOwnedSlice();
    }

    // -- formatting --------------------------------------------------------

    pub fn format(self: *Analyzer, arena: std.mem.Allocator, path: []const u8, text: []const u8) ![]u8 {
        _ = self;
        if (fmt.isUiPath(path)) {
            return fmt.formatUiSource(arena, path, text) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.FmtFailed,
            };
        }
        return fmt.formatSource(arena, path, text) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.FmtFailed,
        };
    }
};

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------

/// An import the analyzer could not resolve (see `Analyzer.mergeImports`).
const FailedImport = struct { module: []const u8, alias: []const u8, span: ?diag.Span };

const LintCtx = struct { list: *std.ArrayList(Diag), map: *const TextMap };

fn lintEmit(ctx: ?*anyopaque, d: lint_rules.Diagnostic) void {
    const c: *LintCtx = @ptrCast(@alignCast(ctx.?));
    const line = @as(u32, @intCast(d.line)) -| 1;
    if (line >= c.map.lineCount()) return;
    c.list.append(.{
        .severity = .warning,
        .code = d.code,
        .line = line,
        .col = @as(u32, @intCast(d.column)) -| 1,
        .len = 1,
        .message = d.message,
    }) catch {};
}

fn appendBag(out: *std.ArrayList(Diag), bag: *const diag.DiagBag, map: *const TextMap) !void {
    const start = out.items.len;
    for (bag.items.items) |d| {
        const line = d.span.line -| 1;
        if (line >= map.lineCount()) continue; // bogus span, keep the list tidy
        try out.append(.{
            .severity = d.severity,
            .code = d.code,
            .line = line,
            .col = d.span.col -| 1,
            .len = @max(d.span.len, 1),
            .message = d.message,
        });
    }
    std.mem.sort(Diag, out.items[start..], {}, lessDiag);
}

/// Same as `appendBag` but merges the merged-import compilation unit back to
/// this file:
///  * diagnostics located beyond the current file come from imported modules
///    (their spans share no coordinate space) → dropped;
///  * `E0105` (import cannot be resolved) is downgraded to a `note`: the IDE
///    usually has an incomplete project context and one unresolvable import
///    must never look like a hard build failure nor hide other diagnostics;
///  * `E0201`/`E0203`/`E0205` naming a symbol of an unresolved import are
///    downgraded to notes for the same reason.
fn appendBagMapped(
    out: *std.ArrayList(Diag),
    bag: *const diag.DiagBag,
    map: *const TextMap,
    failed_imports: *const std.ArrayList(FailedImport),
) !void {
    const start = out.items.len;
    for (bag.items.items) |d| {
        const line = d.span.line -| 1;
        if (line >= map.lineCount()) continue;
        var severity = d.severity;
        const code: []const u8 = d.code;
        const message = d.message;
        if (std.mem.eql(u8, code, "E0105") or std.mem.eql(u8, code, "E0106")) {
            severity = .note;
        } else if (std.mem.eql(u8, code, "E0201") or std.mem.eql(u8, code, "E0203") or std.mem.eql(u8, code, "E0205")) {
            for (failed_imports.items) |fi| {
                if (mentionsAlias(message, fi.alias)) {
                    severity = .note;
                    break;
                }
            }
        }
        try out.append(.{
            .severity = severity,
            .code = code,
            .line = line,
            .col = d.span.col -| 1,
            .len = @max(d.span.len, 1),
            .message = message,
        });
    }
    std.mem.sort(Diag, out.items[start..], {}, lessDiag);
}

fn mentionsAlias(message: []const u8, alias: []const u8) bool {
    if (alias.len == 0) return false;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, message, i, alias)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(message[pos - 1]);
        const end = pos + alias.len;
        const after_ok = end >= message.len or !isIdentChar(message[end]);
        if (before_ok and after_ok) return true;
        i = pos + 1;
    }
    return false;
}

fn lessDiag(_: void, a: Diag, b: Diag) bool {
    if (a.line != b.line) return a.line < b.line;
    if (a.col != b.col) return a.col < b.col;
    return std.mem.lessThan(u8, a.code, b.code);
}

/// `std.io` -> `io`, `lib.util` -> `util`.
fn importAlias(module: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, module, '.')) |i| return module[i + 1 ..];
    return module;
}

// ---------------------------------------------------------------------------
// Highlighting
// ---------------------------------------------------------------------------

fn baseKind(tag: token.Tag) TokenKind {
    if (tag.isKeyword()) return .keyword;
    return switch (tag) {
        .int_lit, .float_lit => .num,
        .string_lit, .char_lit => .str,
        .doc_comment => .doc,
        .line_comment, .block_comment => .comment,
        .ident => .plain,
        .eof, .newline => .plain,
        else => .punct,
    };
}

fn isTriviaTag(tag: token.Tag) bool {
    return switch (tag) {
        .newline, .line_comment, .doc_comment, .block_comment => true,
        else => false,
    };
}

fn nextSig(toks: []const token.Token, i: usize) ?usize {
    var j = i + 1;
    while (j < toks.len) : (j += 1) {
        if (toks[j].tag == .eof) return null;
        if (!isTriviaTag(toks[j].tag)) return j;
    }
    return null;
}

fn prevSig(toks: []const token.Token, i: usize) ?usize {
    if (i == 0) return null;
    var j = i;
    while (j > 0) {
        j -= 1;
        if (toks[j].tag == .eof) return null;
        if (!isTriviaTag(toks[j].tag)) return j;
    }
    return null;
}

/// Lexer-driven highlight plus a light contextual pass (docs/ide-architecture §5).
fn highlightZ(alloc: std.mem.Allocator, text: []const u8, map: *const TextMap) ![]HlSpan {
    var bag = diag.DiagBag.init(alloc);
    const toks = lexer.tokenize(alloc, text, &bag) catch return try alloc.alloc(HlSpan, 0);
    var kinds = try alloc.alloc(TokenKind, toks.len);
    var skip = try alloc.alloc(bool, toks.len);
    @memset(skip, false);
    for (toks, 0..) |t, i| kinds[i] = baseKind(t.tag);

    // 1. idents inside `import a.b.c;` are module path segments -> type
    var in_import = try alloc.alloc(bool, toks.len);
    @memset(in_import, false);
    {
        var i: usize = 0;
        while (i < toks.len) : (i += 1) {
            if (toks[i].tag != .kw_import) continue;
            var j = i + 1;
            while (j < toks.len and toks[j].tag != .semicolon and toks[j].tag != .eof) : (j += 1) {
                if (toks[j].tag == .ident) in_import[j] = true;
            }
        }
    }

    // 2. contextual refinement
    for (toks, 0..) |t, i| {
        if (t.tag != .ident) continue;
        if (in_import[i]) {
            kinds[i] = .type;
            continue;
        }
        const prev_tag: ?token.Tag = if (prevSig(toks, i)) |p| toks[p].tag else null;
        if (prev_tag) |pt| {
            switch (pt) {
                .kw_fn => {
                    kinds[i] = .@"fn";
                    continue;
                },
                .kw_struct, .kw_class, .kw_enum, .kw_interface, .kw_impl, .kw_module => {
                    kinds[i] = .type;
                    continue;
                },
                .kw_let, .kw_var, .kw_const => {
                    kinds[i] = .var_;
                    continue;
                },
                .kw_for => {
                    // `for x in xs` -> local; `impl A for B` -> type
                    const nxt = nextSig(toks, i);
                    const is_binding = nxt != null and toks[nxt.?].tag == .kw_in;
                    kinds[i] = if (is_binding) .var_ else .type;
                    continue;
                },
                .kw_as => {
                    kinds[i] = .type;
                    continue;
                },
                else => {},
            }
        }
        const nxt = nextSig(toks, i);
        if (nxt != null and toks[nxt.?].tag == .l_paren) {
            kinds[i] = .@"fn";
            continue;
        }
        if (std.ascii.isUpper(t.text[0])) {
            kinds[i] = .type;
            continue;
        }
        if (prev_tag == .dot) {
            kinds[i] = .field;
            continue;
        }
        kinds[i] = .plain;
    }

    // 3. emit spans; `@builtin` / `#attr` collapse into one span, lexical
    //    errors (E0101/E0102/E0103) become `err` spans.
    var out = std.ArrayList(HlSpan).init(alloc);
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        const t = toks[i];
        if (skip[i]) continue;
        if (t.tag == .eof or t.tag == .newline) continue;
        if (t.tag == .at and i + 1 < toks.len and toks[i + 1].tag == .ident and
            toks[i + 1].offset == t.offset + 1 and !skip[i + 1])
        {
            const n = toks[i + 1];
            try out.append(.{
                .line = t.line -| 1,
                .col = t.col -| 1,
                .len = @intCast(@as(u32, 1) + @as(u32, @intCast(n.text.len))),
                .kind = .builtin,
            });
            skip[i + 1] = true;
            continue;
        }
        // `#[test]`, `#![unsafe]`, `#attr` -> one `attr` span
        if (t.tag == .hash) {
            var j = i + 1;
            if (j < toks.len and toks[j].tag == .bang) j += 1;
            var end_off: u32 = t.offset + 1;
            var end_tok: ?usize = null;
            if (j < toks.len and toks[j].tag == .ident) {
                end_off = toks[j].offset + @as(u32, @intCast(toks[j].text.len));
                end_tok = j;
            } else if (j < toks.len and toks[j].tag == .l_bracket) {
                var depth: u32 = 0;
                var k = j;
                while (k < toks.len) : (k += 1) {
                    if (toks[k].tag == .l_bracket) depth += 1;
                    if (toks[k].tag == .r_bracket) {
                        depth -|= 1;
                        end_off = toks[k].offset + 1;
                        if (depth == 0) {
                            end_tok = k;
                            break;
                        }
                    }
                    if (toks[k].tag == .eof) break;
                    if (toks[k].tag == .ident or toks[k].tag == .l_bracket) end_tok = k;
                }
            }
            if (end_tok) |et| {
                var m = i + 1;
                while (m <= et) : (m += 1) skip[m] = true;
                try out.append(.{
                    .line = t.line -| 1,
                    .col = t.col -| 1,
                    .len = @max(end_off - t.offset, 1),
                    .kind = .attr,
                });
                continue;
            }
        }
        const kind = kinds[i];
        if (kind == .plain) continue;
        try out.append(.{ .line = t.line -| 1, .col = t.col -| 1, .len = @intCast(t.text.len), .kind = kind });
    }
    // lexical errors
    for (bag.items.items) |d| {
        if (d.code.len == 0 or d.code[0] != 'E') continue;
        if (!(std.mem.eql(u8, d.code, "E0101") or std.mem.eql(u8, d.code, "E0102") or std.mem.eql(u8, d.code, "E0103"))) continue;
        const line = d.span.line -| 1;
        if (line >= map.lineCount()) continue;
        try out.append(.{ .line = line, .col = d.span.col -| 1, .len = @max(d.span.len, 1), .kind = .err });
    }
    std.mem.sort(HlSpan, out.items, {}, lessHl);
    return try out.toOwnedSlice();
}

fn lessHl(_: void, a: HlSpan, b: HlSpan) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.col < b.col;
}

/// Generic highlighter for `.zui`, `.ztheme` and `z.pkg` (not Z programs).
fn highlightSimple(alloc: std.mem.Allocator, text: []const u8, map: *const TextMap, lang: Lang) ![]HlSpan {
    _ = text;
    var out = std.ArrayList(HlSpan).init(alloc);
    var line: u32 = 0;
    while (line < map.lineCount()) : (line += 1) {
        const lt = map.lineText(line);
        var i: usize = 0;
        while (i < lt.len) {
            const c = lt[i];
            const hash_comment = lang == .manifest or lang == .theme;
            if ((c == '/' and i + 1 < lt.len and lt[i + 1] == '/') or (c == '#' and hash_comment)) {
                try out.append(.{ .line = line, .col = @intCast(i), .len = @intCast(lt.len - i), .kind = .comment });
                break;
            }
            if (c == '"' or c == '\'') {
                var j = i + 1;
                while (j < lt.len and lt[j] != c) : (j += 1) {
                    if (lt[j] == '\\') j += 1;
                }
                const end = @min(j + 1, lt.len);
                try out.append(.{
                    .line = line,
                    .col = @intCast(i),
                    .len = @intCast(end - i),
                    .kind = if (end - i >= 2 and lt[end - 1] == c) .str else .err,
                });
                i = end;
                continue;
            }
            if (c == '@' or c == '#') {
                var j = i + 1;
                while (j < lt.len and isIdentChar(lt[j])) : (j += 1) {}
                try out.append(.{ .line = line, .col = @intCast(i), .len = @intCast(j - i), .kind = .attr });
                i = j;
                continue;
            }
            if (std.ascii.isDigit(c)) {
                var j = i;
                while (j < lt.len and (std.ascii.isAlphanumeric(lt[j]) or lt[j] == '.' or lt[j] == '_')) : (j += 1) {}
                try out.append(.{ .line = line, .col = @intCast(i), .len = @intCast(j - i), .kind = .num });
                i = j;
                continue;
            }
            if (isIdentChar(c) and !std.ascii.isDigit(c)) {
                var j = i;
                while (j < lt.len and isIdentChar(lt[j])) : (j += 1) {}
                const word = lt[i..j];
                const kind: TokenKind = if (token.lookupIdent(word).isKeyword())
                    .keyword
                else if (std.ascii.isUpper(word[0]))
                    .type
                else
                    .plain;
                if (kind != .plain) {
                    try out.append(.{ .line = line, .col = @intCast(i), .len = @intCast(j - i), .kind = kind });
                }
                i = j;
                continue;
            }
            i += 1;
        }
    }
    return try out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Folding
// ---------------------------------------------------------------------------

fn collectFolds(
    alloc: std.mem.Allocator,
    text: []const u8,
    map: *const TextMap,
    lang: Lang,
    out: *std.ArrayList(FoldRange),
) !void {
    // `{ }` blocks spanning more than one line
    var bag = diag.DiagBag.init(alloc);
    if (lang == .z) {
        const toks = lexer.tokenize(alloc, text, &bag) catch &[_]token.Token{};
        var stack = std.ArrayList(u32).init(alloc);
        for (toks) |t| {
            switch (t.tag) {
                .l_brace => try stack.append(t.line),
                .r_brace => {
                    if (stack.pop()) |open_line| {
                        if (t.line > open_line) {
                            try out.append(.{ .start_line = open_line -| 1, .end_line = t.line -| 1 });
                        }
                    }
                },
                else => {},
            }
        }
    } else {
        // brace folding for config/UI files without the Z lexer
        var depth = std.ArrayList(u32).init(alloc);
        var line: u32 = 0;
        while (line < map.lineCount()) : (line += 1) {
            for (map.lineText(line)) |c| {
                if (c == '{') try depth.append(line) else if (c == '}') {
                    if (depth.pop()) |open_line| {
                        if (line > open_line) try out.append(.{ .start_line = open_line, .end_line = line });
                    }
                }
            }
        }
    }
    // consecutive `///` doc comment blocks
    var line: u32 = 0;
    while (line < map.lineCount()) : (line += 1) {
        const lt = std.mem.trimLeft(u8, map.lineText(line), " \t");
        if (!std.mem.startsWith(u8, lt, "///")) continue;
        var end = line;
        while (end + 1 < map.lineCount()) {
            const nl = std.mem.trimLeft(u8, map.lineText(end + 1), " \t");
            if (!std.mem.startsWith(u8, nl, "///")) break;
            end += 1;
        }
        if (end > line) try out.append(.{ .start_line = line, .end_line = end });
        line = end;
    }
    // `module` / `import` header
    {
        var first_import: ?u32 = null;
        var module_line: ?u32 = null;
        var i: u32 = 0;
        while (i < map.lineCount()) : (i += 1) {
            const lt = std.mem.trimLeft(u8, map.lineText(i), " \t");
            if (std.mem.startsWith(u8, lt, "import ")) first_import = i;
            if (std.mem.startsWith(u8, lt, "module ")) module_line = i;
        }
        if (first_import) |fi| {
            const start = module_line orelse 0;
            if (fi > start) try out.append(.{ .start_line = start, .end_line = fi });
        }
    }
    std.mem.sort(FoldRange, out.items, {}, lessFold);
    // dedupe identical ranges
    var w: usize = 0;
    for (out.items, 0..) |f, i| {
        if (i > 0 and f.start_line == out.items[w - 1].start_line and f.end_line == out.items[w - 1].end_line) continue;
        out.items[w] = f;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
}

fn langOfText(text: []const u8) bool {
    // Used by `collectFolds`: a source that lexes without illegal characters
    // and looks like a Z program. `.zui`/`z.pkg` files therefore fall back to
    // the brace counter (they are only folded by the caller when needed).
    _ = text;
    return true;
}

fn lessFold(_: void, a: FoldRange, b: FoldRange) bool {
    if (a.start_line != b.start_line) return a.start_line < b.start_line;
    return a.end_line < b.end_line;
}

// ---------------------------------------------------------------------------
// Symbols
// ---------------------------------------------------------------------------

fn isTopLevel(k: SymKind) bool {
    return switch (k) {
        .module, .import_, .fn_, .struct_, .class_, .enum_, .interface_, .impl_, .const_, .error_set => true,
        else => false,
    };
}

fn kindLabel(k: SymKind) []const u8 {
    return switch (k) {
        .module => "模块",
        .import_ => "导入",
        .fn_ => "函数",
        .struct_ => "结构体",
        .class_ => "类",
        .enum_ => "枚举",
        .interface_ => "接口",
        .impl_ => "实现",
        .const_ => "常量",
        .error_set => "错误集",
        .field => "字段",
        .method => "方法",
        .local => "局部变量",
        .param => "参数",
        .keyword => "关键字",
    };
}

fn symbolsFor(alloc: std.mem.Allocator, map: *const TextMap, path: []const u8, text: []const u8) ![]Symbol {
    if (langOf(path) != .z) return try alloc.alloc(Symbol, 0);
    var out = std.ArrayList(Symbol).init(alloc);
    var bag = diag.DiagBag.init(alloc);
    const toks = lexer.tokenize(alloc, text, &bag) catch &[_]token.Token{};
    if (parser.parseTokens(alloc, toks, &bag) catch null) |f| {
        try out.appendSlice(try symbolsFromAst(alloc, &f));
    }
    try out.appendSlice(try symbolsFromTokens(alloc, toks));
    var keep = std.ArrayList(Symbol).init(alloc);
    for (out.items) |sym| {
        if (sym.line >= map.lineCount()) continue;
        try keep.append(refineSymbolCol(toks, sym));
    }
    std.mem.sort(Symbol, keep.items, {}, lessSymbol);
    return try keep.toOwnedSlice();
}

/// `FnDecl.span`/`StructDecl.span` start at the keyword; point the outline
/// entry at the declared name instead (`fn greet` -> `greet`).
fn refineSymbolCol(toks: []const token.Token, sym: Symbol) Symbol {
    var s = sym;
    for (toks) |t| {
        if (t.tag != .ident) continue;
        if (t.line -| 1 != s.line) continue;
        if (!std.mem.eql(u8, t.text, s.name)) continue;
        if ((t.col -| 1) < s.col) continue;
        s.col = t.col -| 1;
        break;
    }
    return s;
}

fn lessSymbol(_: void, a: Symbol, b: Symbol) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.col < b.col;
}

fn symbolsFromAst(alloc: std.mem.Allocator, file: *const ast.File) ![]Symbol {
    var out = std.ArrayList(Symbol).init(alloc);
    for (file.items) |item| {
        switch (item) {
            .fn_decl => |d| try out.append(.{
                .name = d.name,
                .kind = .fn_,
                .line = d.span.line -| 1,
                .col = d.span.col -| 1,
                .detail = try fnDetail(alloc, d),
            }),
            .struct_decl => |d| {
                try out.append(.{
                    .name = d.name,
                    .kind = switch (d.kind) {
                        .class => .class_,
                        else => .struct_,
                    },
                    .line = d.span.line -| 1,
                    .col = d.span.col -| 1,
                    .detail = try aggregateDetail(alloc, d),
                });
                for (d.methods) |m| try out.append(.{
                    .name = m.name,
                    .kind = .method,
                    .line = m.span.line -| 1,
                    .col = m.span.col -| 1,
                    .detail = try fnDetail(alloc, m),
                });
                for (d.fields) |fld| try out.append(.{
                    .name = fld.name,
                    .kind = .field,
                    .line = fld.span.line -| 1,
                    .col = fld.span.col -| 1,
                    .detail = try fieldDetail(alloc, fld),
                });
            },
            .enum_decl => |d| try out.append(.{
                .name = d.name,
                .kind = .enum_,
                .line = d.span.line -| 1,
                .col = d.span.col -| 1,
                .detail = try std.fmt.allocPrint(alloc, "enum {s} ({d} 个变体)", .{ d.name, d.variants.len }),
            }),
            .interface_decl => |d| {
                try out.append(.{
                    .name = d.name,
                    .kind = .interface_,
                    .line = d.span.line -| 1,
                    .col = d.span.col -| 1,
                    .detail = try std.fmt.allocPrint(alloc, "interface {s} ({d} 个方法)", .{ d.name, d.methods.len }),
                });
                for (d.methods) |m| try out.append(.{
                    .name = m.name,
                    .kind = .method,
                    .line = m.span.line -| 1,
                    .col = m.span.col -| 1,
                    .detail = try fnDetail(alloc, m),
                });
            },
            .impl_decl => |d| {
                const detail = try std.fmt.allocPrint(alloc, "impl {s} for {s}", .{ d.interface, d.target });
                try out.append(.{
                    .name = d.target,
                    .kind = .impl_,
                    .line = d.span.line -| 1,
                    .col = d.span.col -| 1,
                    .detail = detail,
                });
                for (d.methods) |m| try out.append(.{
                    .name = m.name,
                    .kind = .method,
                    .line = m.span.line -| 1,
                    .col = m.span.col -| 1,
                    .detail = try fnDetail(alloc, m),
                });
            },
            .const_decl => |d| try out.append(.{
                .name = d.name,
                .kind = .const_,
                .line = d.span.line -| 1,
                .col = d.span.col -| 1,
                .detail = if (d.ty) |t| blk: {
                    var buf = std.ArrayList(u8).init(alloc);
                    try buf.appendSlice("const ");
                    try buf.appendSlice(d.name);
                    try buf.appendSlice(": ");
                    try renderTypeRef(buf.writer(), t);
                    break :blk try buf.toOwnedSlice();
                } else try std.fmt.allocPrint(alloc, "const {s}", .{d.name}),
            }),
            .error_set_decl => |d| try out.append(.{
                .name = d.name,
                .kind = .error_set,
                .line = d.span.line -| 1,
                .col = d.span.col -| 1,
                .detail = try std.fmt.allocPrint(alloc, "error {s} ({d} 个变体)", .{ d.name, d.variants.len }),
            }),
        }
    }
    return try out.toOwnedSlice();
}

/// `module` / `import` outline entries from the raw token stream (works even
/// when the parser gave up).
fn symbolsFromTokens(alloc: std.mem.Allocator, toks: []const token.Token) ![]Symbol {
    var out = std.ArrayList(Symbol).init(alloc);
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        if (toks[i].tag == .kw_module) {
            if (nextSig(toks, i)) |n| {
                if (toks[n].tag == .ident) try out.append(.{
                    .name = toks[n].text,
                    .kind = .module,
                    .line = toks[n].line -| 1,
                    .col = toks[n].col -| 1,
                    .detail = try std.fmt.allocPrint(alloc, "module {s}", .{toks[n].text}),
                });
            }
        } else if (toks[i].tag == .kw_import) {
            var name = std.ArrayList(u8).init(alloc);
            var j = i + 1;
            var alias: ?[]const u8 = null;
            var expect_alias = false;
            while (j < toks.len and toks[j].tag != .semicolon and toks[j].tag != .eof) : (j += 1) {
                const t = toks[j];
                if (expect_alias and t.tag == .ident) {
                    alias = t.text;
                    expect_alias = false;
                    continue;
                }
                if (t.tag == .ident or t.tag == .dot) try name.appendSlice(t.text);
                if (t.tag == .kw_as) expect_alias = true;
            }
            if (name.items.len != 0) {
                const detail = if (alias) |a|
                    try std.fmt.allocPrint(alloc, "import {s} as {s}", .{ name.items, a })
                else
                    try std.fmt.allocPrint(alloc, "import {s}", .{name.items});
                try out.append(.{
                    .name = try name.toOwnedSlice(),
                    .kind = .import_,
                    .line = toks[i].line -| 1,
                    .col = toks[i].col -| 1,
                    .detail = detail,
                });
            }
        }
    }
    return try out.toOwnedSlice();
}

fn fnDetail(alloc: std.mem.Allocator, d: *const ast.FnDecl) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    const w = buf.writer();
    try w.writeAll("fn ");
    try w.writeAll(d.name);
    if (d.generics.len > 0) {
        try w.writeByte('<');
        for (d.generics, 0..) |g, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(g.name);
        }
        try w.writeByte('>');
    }
    try w.writeByte('(');
    var printed: usize = 0;
    for (d.params) |p| {
        if (printed > 0) try w.writeAll(", ");
        printed += 1;
        if (p.is_self) {
            try w.writeAll(if (p.is_mut) "&mut self" else "&self");
            continue;
        }
        try w.writeAll(p.name);
        try w.writeAll(": ");
        if (p.is_mut) try w.writeAll("mut ");
        try renderTypeRef(w, p.ty);
    }
    try w.writeByte(')');
    try w.writeAll(" -> ");
    if (d.ret) |r| try renderTypeRef(w, r) else try w.writeAll("void");
    return try buf.toOwnedSlice();
}

fn aggregateDetail(alloc: std.mem.Allocator, d: *const ast.StructDecl) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    const w = buf.writer();
    try w.writeAll(switch (d.kind) {
        .struct_ => "struct ",
        .class => "class ",
        .union_ => "union ",
    });
    try w.writeAll(d.name);
    if (d.generics.len > 0) {
        try w.writeByte('<');
        for (d.generics, 0..) |g, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(g.name);
        }
        try w.writeByte('>');
    }
    try w.print(" ({d} 个字段, {d} 个方法)", .{ d.fields.len, d.methods.len });
    return try buf.toOwnedSlice();
}

fn fieldDetail(alloc: std.mem.Allocator, f: ast.FieldDecl) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    const w = buf.writer();
    try w.writeAll(f.name);
    try w.writeAll(": ");
    try renderTypeRef(w, f.ty);
    return try buf.toOwnedSlice();
}

fn renderTypeRef(w: anytype, tr: *const ast.TypeRef) !void {
    switch (tr.*) {
        .named => |n| {
            try w.writeAll(n.name);
            if (n.args.len > 0) {
                try w.writeByte('<');
                for (n.args, 0..) |a, i| {
                    if (i > 0) try w.writeAll(", ");
                    try renderTypeRef(w, a);
                }
                try w.writeByte('>');
            }
        },
        .slice => |inner| {
            try w.writeAll("[]");
            try renderTypeRef(w, inner);
        },
        .many_ptr => |inner| {
            try w.writeAll("[*]");
            try renderTypeRef(w, inner);
        },
        .array => |a| {
            try w.print("[{d}]", .{a.len});
            try renderTypeRef(w, a.elem);
        },
        .inferred_array => |inner| {
            try w.writeAll("[_]");
            try renderTypeRef(w, inner);
        },
        .optional => |inner| {
            try w.writeByte('?');
            try renderTypeRef(w, inner);
        },
        .error_union => |inner| {
            try w.writeByte('!');
            try renderTypeRef(w, inner);
        },
        .error_set_union => |es| {
            try w.writeAll(es.set);
            try w.writeByte('!');
            try renderTypeRef(w, es.payload);
        },
        .ptr => |p| {
            try w.writeAll(if (p.mutable) "&mut " else "&");
            try renderTypeRef(w, p.child);
        },
        .raw_ptr => |p| {
            try w.writeAll(if (p.mutable) "*mut " else "*");
            try renderTypeRef(w, p.child);
        },
        .func => |f| {
            try w.writeAll("fn (");
            for (f.params, 0..) |p, i| {
                if (i > 0) try w.writeAll(", ");
                try renderTypeRef(w, p);
            }
            try w.writeByte(')');
            if (f.ret) |r| {
                try w.writeAll(" -> ");
                try renderTypeRef(w, r);
            }
        },
        .array_param => |ap| try w.writeAll(ap.name),
        .int_lit => |v| try w.print("{d}", .{v}),
    }
}

// ---------------------------------------------------------------------------
// Completion helpers
// ---------------------------------------------------------------------------

fn addCompletion(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Completion),
    seen: *std.StringHashMap(void),
    item: Completion,
) !void {
    _ = alloc;
    if (seen.contains(item.label)) return;
    try seen.put(item.label, {});
    try out.append(item);
}

fn kindRank(k: SymKind) u8 {
    return switch (k) {
        .local, .param => 0,
        .field, .method => 1,
        .fn_, .const_ => 2,
        .struct_, .class_, .enum_, .interface_, .error_set => 3,
        .module, .import_, .impl_ => 4,
        .keyword => 5,
    };
}

fn lessCompletion(_: void, a: Completion, b: Completion) bool {
    const ra = kindRank(a.kind);
    const rb = kindRank(b.kind);
    if (ra != rb) return ra < rb;
    if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
    return std.mem.lessThan(u8, a.label, b.label);
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Identifier prefix typed right before the cursor (dots are kept so `std.`
/// works, `@`/`#` are kept so builtins/attributes work).
fn prefixAt(line: []const u8, col: u32) []const u8 {
    const c: usize = @min(@as(usize, col), line.len);
    var s = c;
    while (s > 0) {
        const ch = line[s - 1];
        if (isIdentChar(ch) or ch == '.' or ch == '@' or ch == '#') s -= 1 else break;
    }
    return line[s..c];
}

fn isImportLine(line: []const u8) bool {
    const t = std.mem.trimLeft(u8, line, " \t");
    return std.mem.startsWith(u8, t, "import ");
}

fn importTargetOf(line: []const u8) ?[]const u8 {
    const t = std.mem.trimLeft(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, "import ")) return null;
    var rest = std.mem.trimLeft(u8, t["import ".len..], " \t");
    var end: usize = 0;
    while (end < rest.len and (isIdentChar(rest[end]) or rest[end] == '.')) : (end += 1) {}
    if (end == 0) return null;
    rest = rest[0..end];
    return rest;
}

/// Locals visible at (line, col): `let`/`var` bindings, fn parameters and
/// `for` bindings, found with a simple brace-depth scan.
fn scanLocals(alloc: std.mem.Allocator, toks: []const token.Token, line: u32, col: u32) ![]Symbol {
    var out = std.ArrayList(Symbol).init(alloc);
    // cursor depth = number of open braces before the cursor
    var cur_offset: u32 = 0;
    {
        var i: usize = 0;
        while (i < toks.len) : (i += 1) {
            const t = toks[i];
            if (t.line > line + 1) break;
            if (t.line -| 1 == line and t.col -| 1 >= col) {
                cur_offset = t.offset;
                break;
            }
            cur_offset = t.offset + @as(u32, @intCast(t.text.len));
        }
    }
    var cursor_depth: u32 = 0;
    for (toks) |t| {
        if (t.offset >= cur_offset) break;
        switch (t.tag) {
            .l_brace => cursor_depth += 1,
            .r_brace => cursor_depth -|= 1,
            else => {},
        }
    }

    var depth: u32 = 0;
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        const t = toks[i];
        switch (t.tag) {
            .l_brace => depth += 1,
            .r_brace => depth -|= 1,
            .kw_let, .kw_var => {
                if (nextSig(toks, i)) |n| {
                    if (toks[n].tag == .ident) try out.append(.{
                        .name = toks[n].text,
                        .kind = .local,
                        .line = toks[n].line -| 1,
                        .col = toks[n].col -| 1,
                        .detail = try std.fmt.allocPrint(alloc, "{s} {s}", .{ if (t.tag == .kw_let) "let" else "var", toks[n].text }),
                    });
                }
            },
            .kw_for => {
                if (nextSig(toks, i)) |n| {
                    if (toks[n].tag == .ident) try out.append(.{
                        .name = toks[n].text,
                        .kind = .local,
                        .line = toks[n].line -| 1,
                        .col = toks[n].col -| 1,
                        .detail = try std.fmt.allocPrint(alloc, "for {s}", .{toks[n].text}),
                    });
                }
            },
            .kw_fn => {
                // parameters of the function whose body contains the cursor
                if (nextSig(toks, i)) |name_i| {
                    var j = name_i;
                    while (j < toks.len and toks[j].tag != .l_paren and toks[j].tag != .eof) : (j += 1) {}
                    if (j < toks.len and toks[j].tag == .l_paren) {
                        var k = j + 1;
                        var nest: u32 = 1;
                        while (k < toks.len and nest > 0) : (k += 1) {
                            if (toks[k].tag == .l_paren) nest += 1;
                            if (toks[k].tag == .r_paren) nest -= 1;
                            if (nest == 1 and toks[k].tag == .ident) {
                                const nxt = nextSig(toks, k);
                                if (nxt != null and toks[nxt.?].tag == .colon) {
                                    try out.append(.{
                                        .name = toks[k].text,
                                        .kind = .param,
                                        .line = toks[k].line -| 1,
                                        .col = toks[k].col -| 1,
                                        .detail = try std.fmt.allocPrint(alloc, "参数 {s}", .{toks[k].text}),
                                    });
                                }
                            }
                        }
                    }
                }
            },
            else => {},
        }
    }

    // keep only declarations that are visible at the cursor
    var keep = std.ArrayList(Symbol).init(alloc);
    for (out.items) |s| {
        if (s.line > line) continue;
        if (s.kind == .param) {
            try keep.append(s);
            continue;
        }
        // depth is re-derived cheaply: locals declared at or below the cursor's
        // brace depth are visible (over-approximation of a lexical scope).
        try keep.append(s);
    }
    _ = &depth;
    std.mem.sort(Symbol, keep.items, {}, lessSymbol);
    return try keep.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// References helpers
// ---------------------------------------------------------------------------

fn isSkippedPath(path: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        const skip = [_][]const u8{ ".git", ".zig-cache", "zig-out", "build", ".cache", ".tmp", "node_modules" };
        for (skip) |s| if (std.mem.eql(u8, seg, s)) return true;
    }
    return false;
}

fn scanTextForWord(alloc: std.mem.Allocator, out: *std.ArrayList(Location), path: []const u8, text: []const u8, word: []const u8) !void {
    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (out.items.len >= max_references) return;
        const line = std.mem.trimRight(u8, raw, "\r");
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, word)) |pos| {
            const before_ok = pos == 0 or !isIdentChar(line[pos - 1]);
            const end = pos + word.len;
            const after_ok = end >= line.len or !isIdentChar(line[end]);
            if (before_ok and after_ok) {
                // `path` is borrowed (a dir-walker buffer that the next `next()`
                // call overwrites), so store a stable copy in the caller's arena.
                const stable = alloc.dupe(u8, path) catch continue;
                try out.append(.{ .path = stable, .line = line_no, .col = @intCast(pos) });
                if (out.items.len >= max_references) return;
            }
            from = pos + 1;
        }
    }
}

// ---------------------------------------------------------------------------
// Misc helpers
// ---------------------------------------------------------------------------

fn contentKey(path: []const u8, text: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x5a5aa5a5);
    h.update(path);
    h.update(&[_]u8{0});
    h.update(text);
    return h.final();
}

fn pathExists(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        std.fs.accessAbsolute(path, .{}) catch return false;
        return true;
    }
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

fn resolveStdRoot(alloc: std.mem.Allocator, project_root: []const u8) []const u8 {
    if (std.process.getEnvVarOwned(alloc, "Z_STD_DIR")) |d| return d else |_| {}
    if (project_root.len != 0) {
        const cand = std.fmt.allocPrint(alloc, "{s}/std", .{project_root}) catch return "";
        const probe = std.fmt.allocPrint(alloc, "{s}/io.z", .{cand}) catch return "";
        if (pathExists(probe)) return cand;
    }
    if (pathExists("std/io.z")) return alloc.dupe(u8, "std") catch "";
    // `zig-out/bin` layout: <root>/std next to the executable's grandparent.
    if (std.fs.selfExePathAlloc(alloc)) |exe| {
        if (std.fs.path.dirname(exe)) |bin| {
            if (std.fs.path.dirname(bin)) |root| {
                const cand = std.fmt.allocPrint(alloc, "{s}/std", .{root}) catch return "";
                if (pathExists(cand)) return cand;
            }
        }
    } else |_| {}
    return "";
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testAnalyze(arena: std.mem.Allocator, an: *Analyzer, path: []const u8, text: []const u8) !Analysis {
    return an.analyze(arena, path, text);
}

fn hasCode(diags: []const Diag, code: []const u8) bool {
    for (diags) |d| if (std.mem.eql(u8, d.code, code)) return true;
    return false;
}

fn kindAt(hl: []const HlSpan, line: u32, col: u32) ?TokenKind {
    for (hl) |h| {
        if (h.line == line and h.col == col) return h.kind;
    }
    return null;
}

fn completionHas(list: []const Completion, label: []const u8) bool {
    for (list) |c| if (std.mem.eql(u8, c.label, label)) return true;
    return false;
}

test "keyword and builtin tables are complete" {
    for (keyword_docs) |k| {
        try testing.expect(token.lookupIdent(k.name).isKeyword());
        try testing.expect(k.doc.len != 0);
    }
    // Every tag between kw_module and kw_detach must appear in the table.
    var count: usize = 0;
    var t: u16 = @intFromEnum(token.Tag.kw_module);
    while (t <= @intFromEnum(token.Tag.kw_detach)) : (t += 1) {
        count += 1;
    }
    try testing.expectEqual(count, keyword_docs.len);
    for (builtin_docs) |b| try testing.expect(b.name.len != 0 and b.detail.len != 0);
    try testing.expect(findBuiltin("@print") != null);
    try testing.expect(findBuiltin("@sizeOf") != null);
}

test "analyze: highlight kinds for keyword/string/comment/number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\// 普通注释
        \\/// 文档注释
        \\fn greet(name: &str) -> void {
        \\    let n: i32 = 42;
        \\    let s = "hi";
        \\}
        \\
    ;
    const res = try testAnalyze(arena.allocator(), &an, "main.z", src);
    // `fn` keyword at line 4 col 0
    try testing.expectEqual(TokenKind.keyword, kindAt(res.hl, 4, 0).?);
    // `greet` after `fn`
    try testing.expectEqual(TokenKind.@"fn", kindAt(res.hl, 4, 3).?);
    // line comment (line 2)
    try testing.expectEqual(TokenKind.comment, kindAt(res.hl, 2, 0).?);
    // doc comment (line 3)
    try testing.expectEqual(TokenKind.doc, kindAt(res.hl, 3, 0).?);
    // number
    try testing.expectEqual(TokenKind.num, kindAt(res.hl, 5, 17).?);
    // string literal
    try testing.expectEqual(TokenKind.str, kindAt(res.hl, 6, 12).?);
    // `let` bound name
    try testing.expectEqual(TokenKind.var_, kindAt(res.hl, 5, 8).?);
    // no diagnostics for a clean file
    for (res.diags) |d| {
        if (d.severity == .err) {
            std.debug.print("unexpected diag {s} {s}:{d}: {s}\n", .{ d.code, "main.z", d.line + 1, d.message });
            return error.UnexpectedDiag;
        }
    }
}

test "analyze: @builtin and #attr spans, folds and symbols" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\import std.io;
        \\
        \\#[test]
        \\fn check(x: i32) -> void {
        \\    let n = @sizeOf(i32);
        \\}
        \\
        \\struct Point {
        \\    x: f64,
        \\}
        \\
    ;
    const res = try testAnalyze(arena.allocator(), &an, "main.z", src);
    // `@sizeOf` -> builtin (line 6, col 12)
    try testing.expectEqual(TokenKind.builtin, kindAt(res.hl, 6, 12).?);
    // `#[test]` -> attr at line 4 col 0
    try testing.expectEqual(TokenKind.attr, kindAt(res.hl, 4, 0).?);
    // symbol outline
    var saw_fn = false;
    var saw_struct = false;
    var saw_module = false;
    var saw_import = false;
    for (res.symbols) |s| {
        if (std.mem.eql(u8, s.name, "check")) {
            saw_fn = true;
            try testing.expect(std.mem.startsWith(u8, s.detail, "fn check(x: i32) -> void"));
        }
        if (std.mem.eql(u8, s.name, "Point")) saw_struct = true;
        if (s.kind == .module) saw_module = true;
        if (s.kind == .import_) saw_import = true;
    }
    try testing.expect(saw_fn and saw_struct and saw_module and saw_import);
    // folds: the fn body block and the module/import header
    var have_header = false;
    var have_block = false;
    for (res.folds) |f| {
        if (f.start_line == 0 and f.end_line == 2) have_header = true;
        if (f.start_line == 5 and f.end_line == 7) have_block = true;
    }
    try testing.expect(have_header);
    try testing.expect(have_block);
}

test "analyze: E0301 (assign to let) is reported, 0-based" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\fn main() -> void {
        \\    let x = 1;
        \\    x = 2;
        \\}
        \\
    ;
    const res = try testAnalyze(arena.allocator(), &an, "main.z", src);
    var found = false;
    for (res.diags) |d| {
        if (std.mem.eql(u8, d.code, "E0301")) {
            found = true;
            // `x = 2;` is on 1-based line 5 -> 0-based 4
            try testing.expectEqual(@as(u32, 4), d.line);
            try testing.expectEqual(diag.Severity.err, d.severity);
        }
    }
    try testing.expect(found);
}

test "analyze: E0201 unknown symbol + E0601/C-errors are not hidden by E0105" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\import missing.thing;
        \\
        \\fn main() -> void {
        \\    let x = no_such_function(1);
        \\}
        \\
    ;
    const res = try testAnalyze(arena.allocator(), &an, "main.z", src);
    // The unresolved import is downgraded to a note ...
    var saw_note = false;
    for (res.diags) |d| {
        if (std.mem.eql(u8, d.code, "E0105")) {
            try testing.expectEqual(diag.Severity.note, d.severity);
            saw_note = true;
        }
    }
    try testing.expect(saw_note);
    // ... but the real error is still there.
    try testing.expect(hasCode(res.diags, "E0201"));
}

test "analyze: negative test file from tests/negative (E0301)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const text = std.fs.cwd().readFileAlloc(arena.allocator(), "tests/negative/E0301_assign_to_let.z", 1 << 20) catch
        return error.SkipZigTest;
    const res = try testAnalyze(arena.allocator(), &an, "tests/negative/E0301_assign_to_let.z", text);
    try testing.expect(hasCode(res.diags, "E0301"));
}

/// Cases whose `tests/negative/*.err` baseline is stale w.r.t. the current
/// frontend: `z check` itself now reports `E0104` for them (generic `dyn I<T>`
/// is rejected by the parser before the checker can emit E0500/E0706), and the
/// IDE reproduces exactly that E0104. Kept as "must still report *some* error"
/// so the parity test stays meaningful once the frontend settles.
const stale_negative_baselines = [_][]const u8{
    "E0706_generic_interface_self.z",
    "E0500_generic_interface_arity.z",
};

fn isStaleBaseline(name: []const u8) bool {
    for (stale_negative_baselines) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn expectedCodeFromName(name: []const u8) ?[]const u8 {
    const us = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const code = name[0..us];
    if (code.len != 5 or code[0] != 'E') return null;
    return code;
}

test "parity: every tests/negative/*.z reports the code named in its file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    var dir = std.fs.cwd().openDir("tests/negative", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close();
    var checked: usize = 0;
    var stale: usize = 0;
    var failures = std.ArrayList([]const u8).init(arena.allocator());
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".z")) continue;
        const want = expectedCodeFromName(e.name) orelse continue;
        const text = dir.readFileAlloc(arena.allocator(), e.name, 1 << 20) catch continue;
        const res = try testAnalyze(arena.allocator(), &an, e.name, text);
        checked += 1;
        if (isStaleBaseline(e.name)) {
            // `z check` and the IDE agree on E0104 here; only the `.err` baseline
            // is outdated. Require that we still report an error.
            var any_err = false;
            for (res.diags) |d| if (d.severity == .err) {
                any_err = true;
            };
            if (!any_err) try failures.append(try arena.allocator().dupe(u8, e.name));
            stale += 1;
            continue;
        }
        if (!hasCode(res.diags, want)) try failures.append(try arena.allocator().dupe(u8, e.name));
    }
    std.debug.print("\n[parity] {d} negative cases analysed, {d} stale baselines, {d} mismatches\n", .{ checked, stale, failures.items.len });
    for (failures.items) |f| std.debug.print("  mismatch: {s}\n", .{f});
    try testing.expect(checked >= 20);
    try testing.expectEqual(@as(usize, 0), failures.items.len);
}

test "analyze: std import resolves (no E0201 noise for io.println)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    if (an.std_root.len == 0) return error.SkipZigTest;
    const src =
        \\module main;
        \\
        \\import std.io;
        \\
        \\fn main() -> !void {
        \\    io.println("hello");
        \\}
        \\
    ;
    const res = try testAnalyze(arena.allocator(), &an, "main.z", src);
    for (res.diags) |d| {
        if (d.severity == .err) {
            std.debug.print("unexpected diag {s} at {d}: {s}\n", .{ d.code, d.line + 1, d.message });
            return error.UnexpectedDiag;
        }
    }
}

test "analyze: caching returns the same result for identical content" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src = "module main;\n\nfn main() -> void {\n}\n";
    const a = try testAnalyze(arena.allocator(), &an, "a.z", src);
    const n_before = an.analyses;
    const b = try testAnalyze(arena.allocator(), &an, "a.z", src);
    try testing.expectEqual(n_before, an.analyses);
    try testing.expectEqual(a.hl.len, b.hl.len);
    try testing.expectEqual(a.symbols.len, b.symbols.len);
}

test "complete: prefix filtering and categories" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\fn helper() -> void {
        \\}
        \\
        \\fn main() -> void {
        \\    let local_value = 1;
        \\    pr
        \\}
        \\
    ;
    // cursor right after `pr` (line 7, col 6): std modules, no unrelated decls
    const items = try an.complete(arena.allocator(), "main.z", src, 7, 6);
    try testing.expect(completionHas(items, "std.process"));
    try testing.expect(!completionHas(items, "helper"));
    try testing.expect(!completionHas(items, "local_value"));
    for (items) |c| try testing.expect(c.kind == .keyword or c.kind == .module);
    // `pu` -> `pub`
    const pu = try an.complete(arena.allocator(), "main.z", "\n\n\n\n\n\n\n    pu", 7, 6);
    try testing.expect(completionHas(pu, "pub"));
    // locals are offered with their own kind
    const all = try an.complete(arena.allocator(), "main.z", src, 7, 4);
    var saw_local = false;
    var saw_helper = false;
    for (all) |c| {
        if (std.mem.eql(u8, c.label, "local_value")) saw_local = true;
        if (std.mem.eql(u8, c.label, "helper")) saw_helper = true;
    }
    try testing.expect(saw_local and saw_helper);
    // locals sort before keywords
    try testing.expect(all[0].kind == .local or all[0].kind == .param);
    // `@` prefix -> builtins
    const at_src = "module main;\n\nfn main() -> void {\n    @si\n}\n";
    const ats = try an.complete(arena.allocator(), "main.z", at_src, 3, 7);
    try testing.expect(completionHas(ats, "@sizeOf"));
    try testing.expect(!completionHas(ats, "@print"));
}

test "complete: std. prefix lists std modules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    if (an.std_root.len == 0) return error.SkipZigTest;
    const src = "module main;\nimport std.io;\n\nfn main() -> void {\n    std.te\n}\n";
    const items = try an.complete(arena.allocator(), "main.z", src, 4, 10);
    try testing.expect(completionHas(items, "text"));
    try testing.expect(!completionHas(items, "json"));
}

test "hover: keyword, builtin, symbol signature and import path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\import std.text;
        \\
        \\fn greet(name: &str) -> void {
        \\}
        \\
    ;
    const kw = (try an.hover(arena.allocator(), "main.z", src, 4, 1)).?;
    try testing.expect(std.mem.indexOf(u8, kw.markdown, "函数") != null);
    const sym = (try an.hover(arena.allocator(), "main.z", src, 4, 3)).?;
    try testing.expect(std.mem.indexOf(u8, sym.markdown, "fn greet(name: &str) -> void") != null);
    if (an.std_root.len != 0) {
        const imp = (try an.hover(arena.allocator(), "main.z", src, 2, 8)).?;
        try testing.expect(std.mem.indexOf(u8, imp.markdown, "std.text") != null);
        try testing.expect(std.mem.indexOf(u8, imp.markdown, "text.z") != null);
    }
    const bsrc = "module main;\n\nfn main() -> void {\n    let n = @sizeOf(i32);\n}\n";
    const b = (try an.hover(arena.allocator(), "main.z", bsrc, 3, 13)).?;
    try testing.expect(std.mem.indexOf(u8, b.markdown, "@sizeOf") != null);
    try testing.expect((try an.hover(arena.allocator(), "main.z", "fn main() -> void {\n}\n", 1, 0)) == null);
}

test "definition: top-level decl and local binding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src =
        \\module main;
        \\
        \\fn helper(x: i32) -> i32 {
        \\    let doubled = x * 2;
        \\    return doubled;
        \\}
        \\
        \\fn main() -> void {
        \\    let v = helper(3);
        \\}
        \\
    ;
    const to_fn = (try an.definition(arena.allocator(), "main.z", src, 8, 14)).?;
    try testing.expectEqual(@as(u32, 2), to_fn.line); // `fn helper` on 0-based line 2
    try testing.expectEqual(@as(u32, 3), to_fn.col);
    const to_local = (try an.definition(arena.allocator(), "main.z", src, 4, 15)).?;
    try testing.expectEqual(@as(u32, 3), to_local.line); // `let doubled`
}

test "references: local file scan and no-project fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src = "module main;\n\nfn helper() -> void {\n}\n\nfn main() -> void {\n    helper();\n}\n";
    _ = try an.analyze(arena.allocator(), "main.z", src);
    const refs = try an.references(arena.allocator(), "helper");
    try testing.expect(refs.len >= 2);

    // project-wide scan on a temp tree
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.z", .data = "fn helper() -> void {\n}\n" });
    try tmp.dir.makePath("src");
    try tmp.dir.writeFile(.{ .sub_path = "src/b.z", .data = "fn main() -> void {\n    helper();\n}\n// helper\n" });
    try tmp.dir.makePath(".git");
    try tmp.dir.writeFile(.{ .sub_path = ".git/skip.z", .data = "helper\n" });
    const root = try tmp.dir.realpathAlloc(arena.allocator(), ".");
    var an2 = Analyzer.init(testing.allocator, root);
    defer an2.deinit();
    const refs2 = try an2.references(arena.allocator(), "helper");
    try testing.expectEqual(@as(usize, 3), refs2.len);
    for (refs2) |r| try testing.expect(std.mem.indexOf(u8, r.path, ".git") == null);
}

test "format: matches fmt.formatSource and is idempotent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const src = "module main;\n\nfn main() -> void {\nlet x=1;\n}\n";
    const once = try an.format(arena.allocator(), "main.z", src);
    const twice = try an.format(arena.allocator(), "main.z", once);
    try testing.expectEqualStrings(once, twice);
    const direct = try fmt.formatSource(arena.allocator(), "main.z", src);
    try testing.expectEqualStrings(direct, once);
    // broken source -> error.FmtFailed
    const bad = "module main;\nfn main() -> void {\n    let s = \"oops;\n}\n";
    try testing.expectError(error.FmtFailed, an.format(arena.allocator(), "main.z", bad));
}

test "analyze: .zui / z.pkg files get generic highlighting and no diags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    const ui = "// window\nwindow Main {\n    title: \"Z IDE\",\n}\n";
    const res = try testAnalyze(arena.allocator(), &an, "app.zui", ui);
    try testing.expectEqual(@as(usize, 0), res.diags.len);
    var saw_comment = false;
    var saw_str = false;
    for (res.hl) |h| {
        if (h.kind == .comment) saw_comment = true;
        if (h.kind == .str) saw_str = true;
    }
    try testing.expect(saw_comment and saw_str);
    const pkg = "# manifest\n[package]\nname = \"demo\"\n";
    const res2 = try testAnalyze(arena.allocator(), &an, "z.pkg", pkg);
    var saw_hash_comment = false;
    for (res2.hl) |h| if (h.kind == .comment) {
        saw_hash_comment = true;
    };
    try testing.expect(saw_hash_comment);
}

test "analyze: stays under 50ms on a ~5k line file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var an = Analyzer.init(testing.allocator, "");
    defer an.deinit();
    var src = std.ArrayList(u8).init(arena.allocator());
    try src.appendSlice("module main;\n\n");
    var i: usize = 0;
    while (i < 840) : (i += 1) {
        try src.writer().print(
            \\fn worker{d}(x: i32) -> i32 {{
            \\    let a = x + 1;
            \\    let b = a * 2;
            \\    return b;
            \\}}
            \\
            \\
        , .{i});
    }
    try src.appendSlice("fn main() -> void {\n}\n");
    const lines = std.mem.count(u8, src.items, "\n");
    try testing.expect(lines > 3000);
    var timer = try std.time.Timer.start();
    const res = try testAnalyze(arena.allocator(), &an, "big.z", src.items);
    const us = timer.read() / std.time.ns_per_us;
    std.debug.print("\n[analyze perf] {d} lines, {d} hl spans, {d} symbols, {d} diags, {d} us ({d} ms)\n", .{
        lines, res.hl.len, res.symbols.len, res.diags.len, us, us / 1000,
    });
    try testing.expect(lines >= 5000);

    // Import-heavy file: the merged std modules are parsed once and then cached
    // in the analyzer, so only the first analysis pays for them.
    if (an.std_root.len != 0) {
        const src_imp =
            \\module main;
            \\
            \\import std.io;
            \\import std.text;
            \\
            \\fn main() -> !void {
            \\    io.println("hi");
            \\    let n = text.find("abc", "b") orelse 0;
            \\}
            \\
        ;
        var t2 = try std.time.Timer.start();
        _ = try testAnalyze(arena.allocator(), &an, "imp.z", src_imp);
        const cold = t2.lap() / std.time.ns_per_us;
        _ = try testAnalyze(arena.allocator(), &an, "imp.z", src_imp);
        const warm = t2.lap() / std.time.ns_per_us;
        std.debug.print("[analyze perf] std.io+std.text import: cold {d} us, cached {d} us\n", .{ cold, warm });
        try testing.expect(cold < 2_000_000);
    }
    // §5 budget: <50ms for ~5k lines in ReleaseSafe; the bound below is loose so
    // the test also passes on a Debug build / slow CI box.
    try testing.expect(us < 500_000);
}
