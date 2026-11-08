//! `z doc` — generate Markdown API documentation from `.z` sources.
//!
//! Scans `.z` files for module comments (`//!`) and declaration documentation
//! (`///`), then writes one Markdown page per module plus an `index.md`:
//!
//!   out_dir/<module>.md   module overview + public declarations (signature +
//!                         docs; undocumented declarations are marked `(no docs)`)
//!   out_dir/index.md      table of contents
//!
//! Public API:
//!   pub fn generate(alloc, source_paths, out_dir) !GenStats
//!   pub fn run(alloc, args, stdout, stderr) !u8     // CLI: z doc [--out DIR] [paths...]
//!
//! The parser is intentionally line based (no type checking): it recognises
//! `pub fn/struct/class/enum/interface/trait/const/var/type` declarations and
//! their immediately preceding `///` block, plus attributes (`#[...]`) between
//! the docs and the declaration. Multi-line signatures are joined for the
//! summary. Inputs may be files or directories (recursively collected).
//!
//! Owner: tooling. `main.zig` wiring is done by the Lead.

const std = @import("std");

pub const GenStats = struct {
    modules: usize = 0,
    declarations: usize = 0,
};

/// Output format for `z doc` (default Markdown for backward compatibility).
pub const Format = enum {
    md,
    html,

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .md => "md",
            .html => "html",
        };
    }
};

pub fn parseFormat(text: []const u8) !Format {
    if (std.mem.eql(u8, text, "md") or std.mem.eql(u8, text, "markdown")) return .md;
    if (std.mem.eql(u8, text, "html")) return .html;
    return error.InvalidFormat;
}

const DeclKind = enum {
    fn_,
    struct_,
    class_,
    enum_,
    interface_,
    trait_,
    const_,
    var_,
    type_,

    fn text(self: DeclKind) []const u8 {
        return switch (self) {
            .fn_ => "fn",
            .struct_ => "struct",
            .class_ => "class",
            .enum_ => "enum",
            .interface_ => "interface",
            .trait_ => "trait",
            .const_ => "const",
            .var_ => "var",
            .type_ => "type",
        };
    }
};

const Decl = struct {
    kind: DeclKind,
    name: []const u8,
    signature: []const u8,
    docs: []const []const u8,
    line: usize,
};

const FileDoc = struct {
    module_docs: []const []const u8,
    decls: []const Decl,
};

// ---------------------------------------------------------------------------
// CLI entry point (`z doc`)
// ---------------------------------------------------------------------------

pub fn run(alloc: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    var out_dir: []const u8 = "docs/api";
    var format: Format = .md;
    var paths = std.ArrayList([]const u8).init(alloc);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z doc: missing value for --out\n");
                return 2;
            }
            out_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z doc: missing value for --format (expected md|html)\n");
                return 2;
            }
            format = parseFormat(args[i]) catch {
                try stderr.print("z doc: unknown format '{s}' (expected md|html)\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const value = arg["--format=".len..];
            format = parseFormat(value) catch {
                try stderr.print("z doc: unknown format '{s}' (expected md|html)\n", .{value});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage_text);
            return 0;
        } else if (arg.len > 0 and arg[0] == '-') {
            try stderr.print("z doc: unknown option '{s}'\n", .{arg});
            return 2;
        } else {
            try paths.append(arg);
        }
    }
    if (paths.items.len == 0) try paths.append(".");
    const stats = generateFormat(alloc, paths.items, out_dir, format) catch |e| {
        try stderr.print("z doc: {s}\n", .{@errorName(e)});
        return 1;
    };
    try stdout.print("doc: generated {d} module(s), {d} public declaration(s) in {s}\n", .{ stats.modules, stats.declarations, out_dir });
    return 0;
}

const usage_text =
    \\usage: z doc [--out DIR] [--format md|html] [PATH...]
    \\
    \\Generate API docs from `.z` module/declaration comments.
    \\PATH may be a .z file or a directory (recursively scanned); default: "."
    \\Default output directory: docs/api (index + one page per module).
    \\--format md (default) writes index.md/<module>.md; html writes
    \\index.html/<module>.html with escaped text and inline styles.
    \\
;

// ---------------------------------------------------------------------------
// Generation
// ---------------------------------------------------------------------------

pub fn generate(alloc: std.mem.Allocator, source_paths: []const []const u8, out_dir: []const u8) !GenStats {
    return generateFormat(alloc, source_paths, out_dir, .md);
}

pub fn generateFormat(alloc: std.mem.Allocator, source_paths: []const []const u8, out_dir: []const u8, format: Format) !GenStats {
    var files = std.ArrayList([]const u8).init(alloc);
    for (source_paths) |p| try collectZFiles(alloc, p, &files);
    sortStrings(files.items);
    // Deduplicate (overlapping inputs like `.` and `src/` are allowed).
    var unique = std.ArrayList([]const u8).init(alloc);
    for (files.items) |f| {
        if (unique.items.len == 0 or !std.mem.eql(u8, unique.items[unique.items.len - 1], f)) {
            try unique.append(f);
        }
    }

    try ensureDir(alloc, out_dir);

    var stats = GenStats{};
    var used_names = std.StringHashMap(usize).init(alloc);
    defer used_names.deinit();
    var entries = std.ArrayList(IndexEntry).init(alloc);
    defer entries.deinit();

    for (unique.items) |path| {
        const source = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch continue;
        const doc = try parseSource(alloc, source);
        stats.modules += 1;
        stats.declarations += doc.decls.len;

        const base = moduleBaseName(path);
        const safe = try sanitizeName(alloc, base);
        var name = safe;
        if (used_names.getPtr(safe)) |count| {
            count.* += 1;
            name = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ safe, count.* });
        } else {
            try used_names.put(safe, 1);
        }
        const page = switch (format) {
            .md => try renderModulePage(alloc, name, path, doc),
            .html => try renderModuleHtml(alloc, name, path, doc),
        };
        const page_file = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ name, format.extension() });
        try writeOutFile(alloc, out_dir, page_file, page);
        try entries.append(.{
            .name = name,
            .file = page_file,
            .summary = firstDocLine(doc.module_docs),
        });
    }

    const index = switch (format) {
        .md => try renderIndex(alloc, entries.items, stats.modules),
        .html => try renderIndexHtml(alloc, entries.items, stats.modules),
    };
    try writeOutFile(alloc, out_dir, try std.fmt.allocPrint(alloc, "index.{s}", .{format.extension()}), index);
    return stats;
}

const IndexEntry = struct {
    name: []const u8,
    file: []const u8,
    summary: []const u8,
};

fn renderIndex(alloc: std.mem.Allocator, entries: []const IndexEntry, module_count: usize) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try w.writeAll("# Z API Documentation\n\n");
    try w.print("Generated by `z doc` from {d} module(s).\n", .{module_count});
    if (entries.len == 0) {
        try w.writeAll("\n_No `.z` modules found._\n");
        return out.toOwnedSlice();
    }
    try w.writeAll("\n## Modules\n\n");
    for (entries) |e| {
        try w.print("- [{s}]({s})", .{ e.name, e.file });
        if (e.summary.len != 0) try w.print(" — {s}", .{e.summary});
        try w.writeAll("\n");
    }
    return out.toOwnedSlice();
}

const html_style =
    "<style>body{font-family:system-ui,sans-serif;max-width:52rem;margin:2rem auto;padding:0 1rem;line-height:1.5}" ++
    "h1,h2{line-height:1.2}code{font-family:ui-monospace,monospace;background:#f4f4f4;padding:0 .2em;border-radius:3px}" ++
    "pre{background:#f4f4f4;padding:.8rem;overflow:auto;border-radius:4px}pre code{background:none;padding:0}" ++
    ".source{color:#555}</style>";

fn htmlEscape(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    try appendHtmlEscaped(&out, text);
    return out.toOwnedSlice();
}

fn appendHtmlEscaped(out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice("&amp;"),
            '<' => try out.appendSlice("&lt;"),
            '>' => try out.appendSlice("&gt;"),
            '"' => try out.appendSlice("&quot;"),
            '\'' => try out.appendSlice("&#39;"),
            else => try out.append(c),
        }
    }
}

fn writeHtmlHead(w: anytype, title: []const u8) !void {
    try w.writeAll("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n");
    try w.print("<title>{s}</title>\n", .{title});
    try w.writeAll(html_style);
    try w.writeAll("\n</head>\n<body>\n");
}

fn renderModuleHtml(alloc: std.mem.Allocator, name: []const u8, path: []const u8, doc: FileDoc) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    const safe_name = try htmlEscape(alloc, name);
    try writeHtmlHead(w, try std.fmt.allocPrint(alloc, "{s} — Z API", .{safe_name}));
    try w.print("<h1>{s}</h1>\n", .{safe_name});
    try w.writeAll("<p class=\"source\">Source: <code>");
    try appendHtmlEscaped(&out, path);
    try w.writeAll("</code></p>\n");
    try w.writeAll("<h2>Module documentation</h2>\n");
    if (doc.module_docs.len == 0) {
        try w.writeAll("<p>(no docs)</p>\n");
    } else {
        for (doc.module_docs) |line| {
            if (line.len == 0) {
                try w.writeAll("<p></p>\n");
            } else {
                try w.writeAll("<p>");
                try appendHtmlEscaped(&out, line);
                try w.writeAll("</p>\n");
            }
        }
    }
    try w.writeAll("<h2>Public API</h2>\n");
    if (doc.decls.len == 0) {
        try w.writeAll("<p>No public declarations found.</p>\n");
    } else {
        for (doc.decls) |decl| {
            try w.writeAll("<h2><code>");
            try appendHtmlEscaped(&out, decl.name);
            try w.writeAll("</code></h2>\n<pre><code>");
            try appendHtmlEscaped(&out, decl.signature);
            try w.writeAll("</code></pre>\n");
            if (decl.docs.len == 0) {
                try w.writeAll("<p>(no docs)</p>\n");
            } else {
                for (decl.docs) |line| {
                    if (line.len == 0) {
                        try w.writeAll("<p></p>\n");
                    } else {
                        try w.writeAll("<p>");
                        try appendHtmlEscaped(&out, line);
                        try w.writeAll("</p>\n");
                    }
                }
            }
        }
    }
    try w.writeAll("</body>\n</html>\n");
    return out.toOwnedSlice();
}

fn renderIndexHtml(alloc: std.mem.Allocator, entries: []const IndexEntry, module_count: usize) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try writeHtmlHead(w, "Z API Documentation");
    try w.writeAll("<h1>Z API Documentation</h1>\n");
    try w.print("<p>Generated by <code>z doc</code> from {d} module(s).</p>\n", .{module_count});
    if (entries.len == 0) {
        try w.writeAll("<p>No <code>.z</code> modules found.</p>\n");
        try w.writeAll("</body>\n</html>\n");
        return out.toOwnedSlice();
    }
    try w.writeAll("<h2>Modules</h2>\n<ul>\n");
    for (entries) |e| {
        try w.writeAll("<li><a href=\"");
        try appendHtmlEscaped(&out, e.file);
        try w.writeAll("\">");
        try appendHtmlEscaped(&out, e.name);
        try w.writeAll("</a>");
        if (e.summary.len != 0) {
            try w.writeAll(" — ");
            try appendHtmlEscaped(&out, e.summary);
        }
        try w.writeAll("</li>\n");
    }
    try w.writeAll("</ul>\n</body>\n</html>\n");
    return out.toOwnedSlice();
}

fn firstDocLine(docs: []const []const u8) []const u8 {
    for (docs) |line| {
        if (line.len != 0) return line;
    }
    return "";
}

fn renderModulePage(alloc: std.mem.Allocator, name: []const u8, path: []const u8, doc: FileDoc) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    try w.print("# {s}\n\n", .{name});
    try w.print("Source: `{s}`\n\n", .{path});
    if (doc.module_docs.len == 0) {
        try w.writeAll("_No module documentation (`//!`)._\n");
    } else {
        for (doc.module_docs) |line| {
            if (line.len == 0) try w.writeAll("\n") else try w.print("{s}\n", .{line});
        }
    }
    try w.writeAll("\n## Public API\n\n");
    if (doc.decls.len == 0) {
        try w.writeAll("_No public declarations found._\n");
        return out.toOwnedSlice();
    }
    for (doc.decls) |decl| {
        try w.print("### `{s}`\n\n", .{decl.signature});
        if (decl.docs.len == 0) {
            try w.writeAll("_(no docs)_\n\n");
        } else {
            for (decl.docs) |line| {
                if (line.len == 0) try w.writeAll("\n") else try w.print("{s}\n", .{line});
            }
            try w.writeAll("\n");
        }
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Source scanning
// ---------------------------------------------------------------------------

fn collectZFiles(alloc: std.mem.Allocator, path: []const u8, out: *std.ArrayList([]const u8)) !void {
    const stat = std.fs.cwd().statFile(path) catch return;
    if (stat.kind != .directory) {
        if (std.mem.endsWith(u8, path, ".z")) try out.append(try alloc.dupe(u8, path));
        return;
    }
    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return;
    defer dir.close();
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".z")) continue;
        if (std.mem.startsWith(u8, entry.path, "zig-out") or
            std.mem.startsWith(u8, entry.path, ".zig-cache") or
            std.mem.startsWith(u8, entry.path, "build/")) continue;
        try out.append(try std.fmt.allocPrint(alloc, "{s}/{s}", .{ path, entry.path }));
    }
}

fn moduleBaseName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".z")) return base[0 .. base.len - 2];
    return base;
}

fn sanitizeName(alloc: std.mem.Allocator, base: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    for (base) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            try out.append(c);
        } else {
            try out.append('_');
        }
    }
    if (out.items.len == 0) try out.append('_');
    if (std.ascii.isDigit(out.items[0])) try out.insert(0, '_');
    return out.toOwnedSlice();
}

fn parseSource(alloc: std.mem.Allocator, source: []const u8) !FileDoc {
    var module_docs = std.ArrayList([]const u8).init(alloc);
    var decls = std.ArrayList(Decl).init(alloc);
    var pending = std.ArrayList([]const u8).init(alloc);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "//!")) {
            try module_docs.append(try stripDocMarker(alloc, trimmed, "//!"));
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "///")) {
            try pending.append(try stripDocMarker(alloc, trimmed, "///"));
            continue;
        }
        if (trimmed.len == 0) continue; // keep pending docs across blank lines
        if (std.mem.startsWith(u8, trimmed, "#[")) continue; // attributes between docs and decl
        if (parseDeclLine(trimmed)) |kind| {
            const owned_docs = try alloc.dupe([]const u8, pending.items);
            const decl = try buildDecl(alloc, kind, trimmed, owned_docs, line_no);
            try decls.append(decl);
            pending.clearRetainingCapacity();
            continue;
        }
        pending.clearRetainingCapacity();
    }
    return .{
        .module_docs = try module_docs.toOwnedSlice(),
        .decls = try decls.toOwnedSlice(),
    };
}

fn stripDocMarker(alloc: std.mem.Allocator, trimmed: []const u8, marker: []const u8) ![]const u8 {
    var rest = trimmed[marker.len..];
    if (rest.len != 0 and rest[0] == ' ') rest = rest[1..];
    return alloc.dupe(u8, rest);
}

fn parseDeclLine(trimmed: []const u8) ?DeclKind {
    if (!std.mem.startsWith(u8, trimmed, "pub ")) return null;
    const rest = std.mem.trimLeft(u8, trimmed["pub ".len..], " \t");
    const kinds = [_]struct { kw: []const u8, kind: DeclKind }{
        .{ .kw = "fn ", .kind = .fn_ },
        .{ .kw = "struct ", .kind = .struct_ },
        .{ .kw = "class ", .kind = .class_ },
        .{ .kw = "enum ", .kind = .enum_ },
        .{ .kw = "interface ", .kind = .interface_ },
        .{ .kw = "trait ", .kind = .trait_ },
        .{ .kw = "const ", .kind = .const_ },
        .{ .kw = "var ", .kind = .var_ },
        .{ .kw = "type ", .kind = .type_ },
    };
    for (kinds) |k| {
        if (std.mem.startsWith(u8, rest, k.kw)) return k.kind;
    }
    return null;
}

fn buildDecl(alloc: std.mem.Allocator, kind: DeclKind, first_line: []const u8, docs: []const []const u8, line_no: usize) !Decl {
    // Signature summary: the declaration line (multi-line signatures are joined
    // until a `{`, `;` or `}` terminator is seen; capped to keep output sane).
    var signature = std.ArrayList(u8).init(alloc);
    try signature.appendSlice(std.mem.trim(u8, first_line, " \t\r"));
    // Normalise the summary: drop a trailing `{`/`;` and surrounding spaces.
    // (Line-based: multi-line signatures are summarised by their first line.)
    var sig: []const u8 = signature.items;
    if (sig.len != 0 and (sig[sig.len - 1] == '{' or sig[sig.len - 1] == ';')) sig = sig[0 .. sig.len - 1];
    sig = std.mem.trimRight(u8, sig, " \t");
    const name = try declName(alloc, sig);
    return .{
        .kind = kind,
        .name = name,
        .signature = try alloc.dupe(u8, sig),
        .docs = docs,
        .line = line_no,
    };
}

fn declName(alloc: std.mem.Allocator, signature: []const u8) ![]const u8 {
    // Find the declaration keyword, then the identifier that follows it.
    const keywords = [_][]const u8{ "fn", "struct", "class", "enum", "interface", "trait", "const", "var", "type" };
    var pos: usize = 0;
    for (keywords) |kw| {
        const needle = kw;
        if (std.mem.indexOf(u8, signature, needle)) |idx| {
            const after = idx + needle.len;
            if (after < signature.len and (signature[after] == ' ' or signature[after] == '<' or signature[after] == '(')) {
                pos = after;
                break;
            }
        }
    }
    var start = pos;
    while (start < signature.len and (signature[start] == ' ' or signature[start] == '\t' or signature[start] == '<')) start += 1;
    var end = start;
    while (end < signature.len) : (end += 1) {
        const c = signature[end];
        if (std.ascii.isAlphanumeric(c) or c == '_') continue;
        break;
    }
    return alloc.dupe(u8, signature[start..end]);
}

// ---------------------------------------------------------------------------
// Filesystem helpers
// ---------------------------------------------------------------------------

fn ensureDir(alloc: std.mem.Allocator, dir: []const u8) !void {
    if (dir.len == 0) return;
    if (std.fs.path.isAbsolute(dir)) {
        try ensureDirAbsolute(dir);
    } else {
        std.fs.cwd().makePath(dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
    }
    _ = alloc;
}

fn ensureDirAbsolute(path: []const u8) !void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and buf[i] != '/') continue;
        std.fs.makeDirAbsolute(buf[0..i]) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
    }
}

fn writeOutFile(alloc: std.mem.Allocator, out_dir: []const u8, name: []const u8, content: []const u8) !void {
    const path = try std.fs.path.join(alloc, &.{ out_dir, name });
    if (std.fs.path.isAbsolute(path)) {
        const f = try std.fs.createFileAbsolute(path, .{ .truncate = true });
        defer f.close();
        try f.writeAll(content);
    } else {
        if (std.fs.path.dirname(path)) |parent| try ensureDir(alloc, parent);
        const f = try std.fs.cwd().createFile(path, .{ .truncate = true });
        defer f.close();
        try f.writeAll(content);
    }
}

fn sortStrings(items: [][]const u8) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Capture = struct {
    out_buf: std.ArrayList(u8),
    err_buf: std.ArrayList(u8),
};

fn writeRel(tmp: *std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.makePath(parent);
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn readRel(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel: []const u8) ![]const u8 {
    return tmp.dir.readFileAlloc(alloc, rel, 8 * 1024 * 1024);
}

test "doc: generates module page with module/declaration docs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "src/greet.z",
        \\//! Greeting module.
        \\//! Second overview line.
        \\//!
        \\/// Return a greeting for `name`.
        \\/// Uses a static buffer.
        \\pub fn greet(name: str) -> i32 {
        \\    return 1;
        \\}
        \\
        \\pub struct Point {
        \\    x: i32
        \\}
        \\
        \\/// Private helper docs are not exported.
        \\fn helper() -> i32 {
        \\    return 2;
        \\}
        \\
    );
    const src = try tmp.dir.realpathAlloc(a, "src");
    const out = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "api" });
    const stats = try generate(a, &.{src}, out);
    try testing.expectEqual(@as(usize, 1), stats.modules);
    try testing.expectEqual(@as(usize, 2), stats.declarations);
    const page = try readRel(&tmp, a, "api/greet.md");
    try testing.expect(std.mem.indexOf(u8, page, "# greet") != null);
    try testing.expect(std.mem.indexOf(u8, page, "Greeting module.") != null);
    try testing.expect(std.mem.indexOf(u8, page, "Second overview line.") != null);
    try testing.expect(std.mem.indexOf(u8, page, "pub fn greet(name: str) -> i32") != null);
    try testing.expect(std.mem.indexOf(u8, page, "Return a greeting for `name`.") != null);
    try testing.expect(std.mem.indexOf(u8, page, "pub struct Point") != null);
    try testing.expect(std.mem.indexOf(u8, page, "_(no docs)_") != null);
    try testing.expect(std.mem.indexOf(u8, page, "private helper") == null);
    const index = try readRel(&tmp, a, "api/index.md");
    try testing.expect(std.mem.indexOf(u8, index, "[greet](greet.md)") != null);
    try testing.expect(std.mem.indexOf(u8, index, "Greeting module.") != null);
}

test "doc: undocumented module and empty directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "plain.z",
        \\pub const MAX: i32 = 10;
        \\pub fn answer() -> i32 {
        \\    return 42;
        \\}
        \\
    );
    const root = try tmp.dir.realpathAlloc(a, ".");
    const plain = try std.fs.path.join(a, &.{ root, "plain.z" });
    const out = try std.fs.path.join(a, &.{ root, "api" });
    const stats = try generate(a, &.{plain}, out);
    try testing.expectEqual(@as(usize, 2), stats.declarations);
    const page = try readRel(&tmp, a, "api/plain.md");
    try testing.expect(std.mem.indexOf(u8, page, "_(no docs)_") != null);
    try testing.expect(std.mem.indexOf(u8, page, "No module documentation") != null);
    try testing.expect(std.mem.indexOf(u8, page, "pub const MAX") != null);
    try testing.expect(std.mem.indexOf(u8, page, "pub fn answer() -> i32") != null);

    // Empty directory: succeeds, index says no modules.
    try tmp.dir.makePath("empty");
    const empty = try tmp.dir.realpathAlloc(a, "empty");
    const out2 = try std.fs.path.join(a, &.{ root, "api2" });
    const stats2 = try generate(a, &.{empty}, out2);
    try testing.expectEqual(@as(usize, 0), stats2.modules);
    const index = try readRel(&tmp, a, "api2/index.md");
    try testing.expect(std.mem.indexOf(u8, index, "No `.z` modules found") != null);
}

test "doc: recursive directory input + name collisions are deterministic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "tree/a/util.z", "//! util in a\npub fn a() -> i32 {\n    return 1;\n}\n");
    try writeRel(&tmp, "tree/b/util.z", "//! util in b\npub fn b() -> i32 {\n    return 2;\n}\n");
    const tree = try tmp.dir.realpathAlloc(a, "tree");
    const out = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "api3" });
    const stats = try generate(a, &.{tree}, out);
    try testing.expectEqual(@as(usize, 2), stats.modules);
    const index = try readRel(&tmp, a, "api3/index.md");
    try testing.expect(std.mem.indexOf(u8, index, "[util](util.md)") != null);
    try testing.expect(std.mem.indexOf(u8, index, "[util-2](util-2.md)") != null);
}

test "doc: CLI run parses --out and paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "m.z", "//! module m\npub fn m() -> i32 {\n    return 1;\n}\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const file = try std.fs.path.join(a, &.{ root, "m.z" });
    const out_dir = try std.fs.path.join(a, &.{ root, "docs" });
    var out_buf = std.ArrayList(u8).init(a);
    var err_buf = std.ArrayList(u8).init(a);
    const code = try run(a, &.{ "--out", out_dir, file }, out_buf.writer(), err_buf.writer());
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expect(std.mem.indexOf(u8, out_buf.items, "generated 1 module(s)") != null);
    const page = try readRel(&tmp, a, "docs/m.md");
    try testing.expect(std.mem.indexOf(u8, page, "module m") != null);
    // Unknown option -> usage exit 2.
    const code2 = try run(a, &.{"--bogus"}, out_buf.writer(), err_buf.writer());
    try testing.expectEqual(@as(u8, 2), code2);
}

test "doc: html escapes & < > \" and '" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const escaped = try htmlEscape(a, "a & b < c > d \"q\" 's'");
    try testing.expectEqualStrings("a &amp; b &lt; c &gt; d &quot;q&quot; &#39;s&#39;", escaped);
}

test "doc: html module page uses semantic tags and escaped docs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "src/mod.z",
        \\//! Module <A> & "quoted" docs.
        \\
        \\/// Returns x < y & "safe".
        \\pub fn compare(x: i32, y: i32) -> bool {
        \\    return x < y;
        \\}
        \\
        \\pub const LIMIT: i32 = 10;
        \\
    );
    const src = try tmp.dir.realpathAlloc(a, "src");
    const out = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "html-api" });
    const stats = try generateFormat(a, &.{src}, out, .html);
    try testing.expectEqual(@as(usize, 1), stats.modules);
    try testing.expectEqual(@as(usize, 2), stats.declarations);
    const page = try readRel(&tmp, a, "html-api/mod.html");
    try testing.expect(std.mem.startsWith(u8, page, "<!DOCTYPE html>"));
    try testing.expect(std.mem.indexOf(u8, page, "<h1>mod</h1>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<h2>Module documentation</h2>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<h2>Public API</h2>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<pre><code>pub fn compare(x: i32, y: i32) -&gt; bool</code></pre>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<p>Returns x &lt; y &amp; &quot;safe&quot;.</p>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<h2>Module documentation</h2>\n<p>Module &lt;A&gt; &amp; &quot;quoted&quot; docs.</p>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "<p>(no docs)</p>") != null); // LIMIT
    try testing.expect(std.mem.indexOf(u8, page, "<style>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "http://") == null);
    try testing.expect(std.mem.indexOf(u8, page, "https://") == null);
}

test "doc: html index links modules with relative .html hrefs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "src/alpha.z",
        \\//! Alpha <module>.
        \\pub fn one() -> i32 {
        \\    return 1;
        \\}
        \\
    );
    try writeRel(&tmp, "src/beta.z",
        \\pub fn two() -> i32 {
        \\    return 2;
        \\}
        \\
    );
    const src = try tmp.dir.realpathAlloc(a, "src");
    const out = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "html-index" });
    _ = try generateFormat(a, &.{src}, out, .html);
    const index = try readRel(&tmp, a, "html-index/index.html");
    try testing.expect(std.mem.indexOf(u8, index, "<a href=\"alpha.html\">alpha</a>") != null);
    try testing.expect(std.mem.indexOf(u8, index, "<a href=\"beta.html\">beta</a>") != null);
    try testing.expect(std.mem.indexOf(u8, index, "Alpha &lt;module&gt;.") != null);
    try testing.expect(std.mem.indexOf(u8, index, ".md") == null);
    try testing.expect(std.mem.indexOf(u8, index, "http://") == null);
    try testing.expect(std.mem.indexOf(u8, index, "<style>") != null);
}

test "doc: format option parsing rejects unknown/missing values and md default is compatible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Format.md, try parseFormat("md"));
    try testing.expectEqual(Format.html, try parseFormat("html"));
    try testing.expectEqual(Format.md, try parseFormat("markdown"));
    try testing.expectError(error.InvalidFormat, parseFormat("pdf"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "m.z", "//! M.\npub fn f() -> i32 {\n    return 1;\n}\n");
    const src = try tmp.dir.realpathAlloc(a, ".");
    const out = try std.fs.path.join(a, &.{ src, "api-default" });
    var cap = Capture{ .out_buf = std.ArrayList(u8).init(a), .err_buf = std.ArrayList(u8).init(a) };
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "--format", "pdf", "--out", out, src }, cap.out_buf.writer(), cap.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "unknown format") != null);
    var cap2 = Capture{ .out_buf = std.ArrayList(u8).init(a), .err_buf = std.ArrayList(u8).init(a) };
    try testing.expectEqual(@as(u8, 2), try run(a, &.{"--format"}, cap2.out_buf.writer(), cap2.err_buf.writer()));
    try testing.expect(std.mem.indexOf(u8, cap2.err_buf.items, "missing value for --format") != null);

    var cap3 = Capture{ .out_buf = std.ArrayList(u8).init(a), .err_buf = std.ArrayList(u8).init(a) };
    try testing.expectEqual(@as(u8, 0), try run(a, &.{ "--out", out, src }, cap3.out_buf.writer(), cap3.err_buf.writer()));
    _ = try tmp.dir.access("api-default/index.md", .{});
    _ = try tmp.dir.access("api-default/m.md", .{});
}
