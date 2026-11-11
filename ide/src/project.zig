//! Project model for the Z IDE — file tree, text search, git status.
//!
//! OWNER: lang (ide-lang). Contract: `docs/ide-architecture.md` §6.
//!
//! Conventions:
//!  * `FileEntry.path` and `GitEntry.path` are **relative to `Project.root`**
//!    and always use `/` as the separator (also on Windows), so the tree view,
//!    git marks and search hits all agree on one key.
//!  * `depth` is the tree level of the entry: direct children of the root are
//!    depth 0, their children 1, and so on.
//!  * Directories come first, then files, each group alphabetical
//!    (case-insensitive) at every level.
//!  * Nothing here touches the language service; it is pure `std`.

const std = @import("std");
const builtin = @import("builtin");

/// Directory names never descended into (and never shown).
const skip_dirs = [_][]const u8{
    ".git", ".zig-cache", "zig-out", "build", ".cache", ".tmp", "node_modules",
};

/// Text-search result cap (§6).
const max_hits: usize = 1000;
/// Hard stop for pathological trees.
const max_depth: u16 = 48;
/// Files larger than this are not searched.
const max_search_file_bytes: usize = 8 * 1024 * 1024;
/// `git status --porcelain` output cap.
const max_git_output_bytes: usize = 8 * 1024 * 1024;

pub const FileEntry = struct { path: []const u8, name: []const u8, is_dir: bool, depth: u16 };

pub const SearchOpts = struct {
    case_sensitive: bool = false,
    whole_word: bool = false,
    /// Simple include filter: `""` (everything), `"*.z"`, `"*.z,*.zui"` or an
    /// exact base name like `"z.pkg"`.
    include_glob: []const u8 = "",
};

pub const Hit = struct {
    /// Root-relative path of the file the hit is in.
    path: []const u8,
    /// 0-based line.
    line: u32,
    /// 0-based byte column of the match.
    col: u32,
    /// Match length in bytes.
    len: u32,
    /// The whole line (without line ending), owned by the caller's arena.
    text: []const u8,
};

pub const GitStatus = enum { modified, added, deleted, untracked, renamed, conflicted };

pub const GitEntry = struct { path: []const u8, status: GitStatus };

const NameEnt = struct { name: []const u8, is_dir: bool };

fn lessName(_: void, a: NameEnt, b: NameEnt) bool {
    if (a.is_dir != b.is_dir) return a.is_dir; // directories first
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

fn isSkipDir(name: []const u8) bool {
    for (skip_dirs) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

pub const Project = struct {
    alloc: std.mem.Allocator,
    /// Project directory as given to `open` ("" is treated as ".").
    root: []const u8,
    entries: std.ArrayList(FileEntry),

    /// Recursively scan `root`. Returns `error.FileNotFound` (etc.) when the
    /// directory cannot be opened.
    pub fn open(alloc: std.mem.Allocator, root: []const u8) !Project {
        var self = Project{
            .alloc = alloc,
            .root = try alloc.dupe(u8, root),
            .entries = std.ArrayList(FileEntry).init(alloc),
        };
        errdefer self.deinit();
        try self.scan();
        return self;
    }

    pub fn deinit(self: *Project) void {
        self.freeEntries();
        self.entries.deinit();
        self.alloc.free(self.root);
    }

    pub fn files(self: *const Project) []const FileEntry {
        return self.entries.items;
    }

    /// Rescan from disk (expansion state is the app's business).
    pub fn refresh(self: *Project) !void {
        self.freeEntries();
        try self.scan();
    }

    /// `root/<rel>` for opening/reading a `FileEntry.path`.
    pub fn fullPath(self: *const Project, arena: std.mem.Allocator, rel: []const u8) ![]u8 {
        if (self.root.len == 0 or std.mem.eql(u8, self.root, ".")) return try arena.dupe(u8, rel);
        return try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.root, rel });
    }

    fn freeEntries(self: *Project) void {
        for (self.entries.items) |e| {
            self.alloc.free(e.path);
            self.alloc.free(e.name);
        }
        self.entries.clearRetainingCapacity();
    }

    fn scan(self: *Project) !void {
        const dir_path = if (self.root.len == 0) "." else self.root;
        var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
        defer dir.close();
        try self.scanDir(dir, "", 0);
    }

    fn scanDir(self: *Project, dir: std.fs.Dir, prefix: []const u8, depth: u16) !void {
        if (depth >= max_depth) return;
        var names = std.ArrayList(NameEnt).init(self.alloc);
        defer {
            for (names.items) |n| self.alloc.free(n.name);
            names.deinit();
        }
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            const is_dir = switch (e.kind) {
                .directory => true,
                .file => false,
                .sym_link => blk: {
                    const st = dir.statFile(e.name) catch break :blk false;
                    break :blk st.kind == .directory;
                },
                else => continue,
            };
            if (is_dir and isSkipDir(e.name)) continue;
            try names.append(.{ .name = try self.alloc.dupe(u8, e.name), .is_dir = is_dir });
        }
        std.mem.sort(NameEnt, names.items, {}, lessName);
        for (names.items) |n| {
            const rel = if (prefix.len == 0)
                try self.alloc.dupe(u8, n.name)
            else
                try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ prefix, n.name });
            errdefer self.alloc.free(rel);
            try self.entries.append(.{
                .path = rel,
                .name = try self.alloc.dupe(u8, n.name),
                .is_dir = n.is_dir,
                .depth = depth,
            });
            if (n.is_dir) {
                var sub = dir.openDir(n.name, .{ .iterate = true }) catch continue;
                defer sub.close();
                try self.scanDir(sub, rel, depth + 1);
            }
        }
    }

    /// Plain-text substring search over the scanned files (§6).
    pub fn search(
        self: *Project,
        arena: std.mem.Allocator,
        needle: []const u8,
        opts: SearchOpts,
    ) ![]Hit {
        var out = std.ArrayList(Hit).init(arena);
        if (needle.len == 0) return try out.toOwnedSlice();
        for (self.entries.items) |e| {
            if (e.is_dir) continue;
            if (!globMatch(e.path, opts.include_glob)) continue;
            const full = try self.fullPath(arena, e.path);
            const body = std.fs.cwd().readFileAlloc(arena, full, max_search_file_bytes) catch continue;
            if (looksBinary(body)) continue;
            try searchText(arena, &out, e.path, body, needle, opts);
            if (out.items.len >= max_hits) break;
        }
        return try out.toOwnedSlice();
    }

    /// `git status --porcelain`, parsed into root-relative paths.
    /// Missing `git` binary or "not a git repository" -> empty slice, no error.
    pub fn gitStatus(self: *Project, arena: std.mem.Allocator) ![]GitEntry {
        var out = std.ArrayList(GitEntry).init(arena);
        const root = if (self.root.len == 0) "." else self.root;
        const res = std.process.Child.run(.{
            .allocator = arena,
            .argv = &.{ "git", "status", "--porcelain" },
            .cwd = root,
            .max_output_bytes = max_git_output_bytes,
        }) catch return try out.toOwnedSlice();
        switch (res.term) {
            .Exited => |code| if (code != 0) return try out.toOwnedSlice(),
            else => return try out.toOwnedSlice(),
        }
        var it = std.mem.splitScalar(u8, res.stdout, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimRight(u8, raw, "\r");
            if (line.len < 4) continue;
            const parsed = parsePorcelain(line) orelse continue;
            try out.append(.{
                .path = try arena.dupe(u8, parsed.path),
                .status = parsed.status,
            });
        }
        return try out.toOwnedSlice();
    }
};

// ---------------------------------------------------------------------------
// git status parsing
// ---------------------------------------------------------------------------

const ParsedPorcelain = struct { path: []const u8, status: GitStatus };

/// `XY <path>` (porcelain v1). Renames carry `<old> -> <new>`; we keep `<new>`.
fn parsePorcelain(line: []const u8) ?ParsedPorcelain {
    if (line.len < 4) return null;
    const x = line[0];
    const y = line[1];
    var path = line[3..];
    if (path.len == 0) return null;
    // Rename / copy: keep the destination path.
    if (x == 'R' or x == 'C' or y == 'R' or y == 'C') {
        if (std.mem.indexOf(u8, path, " -> ")) |i| path = path[i + 4 ..];
    }
    path = unquote(path);
    const status: GitStatus = if (x == '?' and y == '?')
        .untracked
    else if ((x == 'U') or (y == 'U') or (x == 'A' and y == 'A') or (x == 'D' and y == 'D'))
        .conflicted
    else if (x == 'R' or y == 'R' or x == 'C' or y == 'C')
        .renamed
    else if (x == 'A' or y == 'A')
        .added
    else if (x == 'D' or y == 'D')
        .deleted
    else if (x == 'M' or y == 'M' or x == 'T' or y == 'T')
        .modified
    else
        return null;
    return .{ .path = path, .status = status };
}

/// Porcelain quotes unusual paths: `"a b/z.z"`.
fn unquote(path: []const u8) []const u8 {
    if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') return path[1 .. path.len - 1];
    return path;
}

// ---------------------------------------------------------------------------
// search helpers
// ---------------------------------------------------------------------------

fn looksBinary(body: []const u8) bool {
    const n = @min(body.len, 512);
    return std.mem.indexOfScalar(u8, body[0..n], 0) != null;
}

fn searchText(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Hit),
    path: []const u8,
    body: []const u8,
    needle: []const u8,
    opts: SearchOpts,
) !void {
    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (out.items.len >= max_hits) return;
        const line = std.mem.trimRight(u8, raw, "\r");
        var from: usize = 0;
        while (from + needle.len <= line.len) {
            const idx = if (opts.case_sensitive)
                std.mem.indexOfPos(u8, line, from, needle)
            else
                indexOfFold(line, from, needle);
            const pos = idx orelse break;
            if (!opts.whole_word or isWordBoundary(line, pos, needle.len)) {
                try out.append(.{
                    .path = path,
                    .line = line_no,
                    .col = @intCast(pos),
                    .len = @intCast(needle.len),
                    .text = try arena.dupe(u8, line),
                });
                if (out.items.len >= max_hits) return;
            }
            from = pos + 1;
        }
    }
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isWordBoundary(line: []const u8, pos: usize, len: usize) bool {
    const before_ok = pos == 0 or !isWordChar(line[pos - 1]);
    const end = pos + len;
    const after_ok = end >= line.len or !isWordChar(line[end]);
    return before_ok and after_ok;
}

/// ASCII case-insensitive `indexOfPos`.
fn indexOfFold(hay: []const u8, from: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return from;
    if (from + needle.len > hay.len) return null;
    var i = from;
    const last = hay.len - needle.len;
    while (i <= last) : (i += 1) {
        var k: usize = 0;
        while (k < needle.len) : (k += 1) {
            if (std.ascii.toLower(hay[i + k]) != std.ascii.toLower(needle[k])) break;
        }
        if (k == needle.len) return i;
    }
    return null;
}

/// `""` matches everything; `*.z` is a suffix test; comma-separated lists are
/// OR-ed; anything else is compared against the base name.
fn globMatch(path: []const u8, glob: []const u8) bool {
    if (glob.len == 0) return true;
    if (std.mem.indexOfScalar(u8, glob, ',')) |_| {
        var it = std.mem.splitScalar(u8, glob, ',');
        while (it.next()) |g| {
            const trimmed = std.mem.trim(u8, g, " \t");
            if (trimmed.len != 0 and globMatch(path, trimmed)) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, glob, "*")) return true;
    if (std.mem.startsWith(u8, glob, "*.")) return std.mem.endsWith(u8, path, glob[1..]);
    return std.mem.eql(u8, std.fs.path.basename(path), glob);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeTree(tmp: *testing.TmpDir) !void {
    try tmp.dir.makePath("src/algorithms");
    try tmp.dir.makePath(".git");
    try tmp.dir.makePath("zig-out/bin");
    try tmp.dir.writeFile(.{ .sub_path = "z.pkg", .data = "[package]\nname = \"demo\"\n" });
    try tmp.dir.writeFile(.{ .sub_path = "main.z", .data = "module main;\n\nfn helper() -> void {\n}\n" });
    try tmp.dir.writeFile(.{ .sub_path = "src/b.z", .data = "fn main() -> void {\n    helper();\n}\n" });
    try tmp.dir.writeFile(.{ .sub_path = "src/algorithms/sort.z", .data = "fn sort() -> void {\n}\n" });
    try tmp.dir.writeFile(.{ .sub_path = ".git/config", .data = "[core]\n" });
    try tmp.dir.writeFile(.{ .sub_path = "zig-out/bin/z", .data = "not a real binary" });
}

test "project.open: skips ignored dirs, dirs first, alphabetical, relative paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTree(&tmp);
    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    var p = try Project.open(testing.allocator, root);
    defer p.deinit();
    const names = p.files();
    try testing.expect(names.len >= 6);
    // no ignored directories
    for (names) |e| {
        try testing.expect(!isSkipDir(std.fs.path.basename(e.path)) or !e.is_dir);
        try testing.expect(std.mem.indexOf(u8, e.path, ".git/") == null);
        try testing.expect(std.mem.indexOf(u8, e.path, "zig-out/") == null);
        try testing.expect(std.mem.indexOfScalar(u8, e.path, '\\') == null); // '/' separators only
    }
    // direct children first: `src` (dir) before `main.z` (file) before `z.pkg`
    try testing.expectEqualStrings("src", names[0].path);
    try testing.expect(names[0].is_dir);
    try testing.expectEqual(@as(u16, 0), names[0].depth);
    // depth and relative path of a nested file
    var found = false;
    for (names) |e| {
        if (std.mem.eql(u8, e.path, "src/algorithms/sort.z")) {
            found = true;
            try testing.expectEqual(@as(u16, 2), e.depth);
            try testing.expectEqualStrings("sort.z", e.name);
            try testing.expect(!e.is_dir);
        }
        if (std.mem.eql(u8, e.path, "src/b.z")) try testing.expectEqual(@as(u16, 1), e.depth);
    }
    try testing.expect(found);
}

test "project.open: files()/fullPath agree on one key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTree(&tmp);
    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    var p = try Project.open(testing.allocator, root);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (p.files()) |e| {
        const full = try p.fullPath(arena.allocator(), e.path);
        // every entry resolves on disk
        try std.fs.cwd().access(full, .{});
    }
}

test "project.search: substring, case sensitivity, whole word, glob" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTree(&tmp);
    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    var p = try Project.open(testing.allocator, root);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // case-insensitive by default: `helper` appears in main.z and src/b.z
    const hits = try p.search(a, "helper", .{});
    try testing.expectEqual(@as(usize, 2), hits.len);
    var saw_main = false;
    for (hits) |h| {
        if (std.mem.eql(u8, h.path, "main.z")) {
            saw_main = true;
            try testing.expectEqual(@as(u32, 2), h.line); // `fn helper() -> void`
            try testing.expectEqual(@as(u32, 3), h.col); // after "fn "
            try testing.expectEqualStrings("fn helper() -> void {", h.text);
            try testing.expectEqual(@as(u32, 6), h.len);
        }
    }
    try testing.expect(saw_main);

    // case sensitivity
    try testing.expectEqual(@as(usize, 0), (try p.search(a, "HELPER", .{ .case_sensitive = true })).len);

    // glob filter
    const z_only = try p.search(a, "fn", .{ .include_glob = "*.z" });
    try testing.expect(z_only.len >= 3);
    for (z_only) |h| try testing.expect(std.mem.endsWith(u8, h.path, ".z"));
    try testing.expectEqual(@as(usize, 0), (try p.search(a, "fn", .{ .include_glob = "*.zui" })).len);

    // whole word: `helper()` matches, but `helperx` must not
    try tmp.dir.writeFile(.{ .sub_path = "src/c.z", .data = "fn helperx() -> void {\n}\n" });
    try p.refresh();
    const ww = try p.search(a, "helper", .{ .whole_word = true, .include_glob = "*.z" });
    try testing.expectEqual(@as(usize, 2), ww.len);
}

test "project.refresh: picks up new files and deletions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTree(&tmp);
    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    var p = try Project.open(testing.allocator, root);
    defer p.deinit();
    const before = p.files().len;
    try tmp.dir.writeFile(.{ .sub_path = "src/new.z", .data = "fn x() -> void {\n}\n" });
    try p.refresh();
    try testing.expectEqual(before + 1, p.files().len);
    try tmp.dir.deleteFile("src/new.z");
    try p.refresh();
    try testing.expectEqual(before, p.files().len);
}

test "project.gitStatus: empty outside a repo, parsed inside one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTree(&tmp);
    const root = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    var p = try Project.open(testing.allocator, root);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // a directory outside any repository -> empty slice, no error. (`tmpDir`
    // lives inside the repo's `.zig-cache`, where `git` would find a parent
    // repository, so use a scratch directory next to it instead.)
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const outside = "/tmp/znogit-project-test";
    std.fs.makeDirAbsolute(outside) catch {};
    defer std.fs.deleteTreeAbsolute(outside) catch {};
    var pp = try Project.open(testing.allocator, outside);
    defer pp.deinit();
    const empty = try pp.gitStatus(arena.allocator());
    try testing.expectEqual(@as(usize, 0), empty.len);

    // real repo (skipped when git is unavailable)
    const init = std.process.Child.run(.{
        .allocator = arena.allocator(),
        .argv = &.{ "git", "init", "-q" },
        .cwd = root,
    }) catch return error.SkipZigTest;
    defer arena.allocator().free(init.stdout);
    defer arena.allocator().free(init.stderr);
    if (init.term != .Exited or init.term.Exited != 0) return error.SkipZigTest;
    const entries = try p.gitStatus(arena.allocator());
    var saw_main = false;
    for (entries) |e| {
        if (std.mem.eql(u8, e.path, "main.z")) saw_main = true;
        if (std.mem.startsWith(u8, e.path, "/")) return error.AbsolutePathLeaked;
    }
    try testing.expect(saw_main); // untracked file, root-relative path
}

test "porcelain parser: all statuses and renames" {
    try testing.expectEqual(GitStatus.untracked, parsePorcelain("?? main.z").?.status);
    try testing.expectEqual(GitStatus.modified, parsePorcelain(" M src/a.z").?.status);
    try testing.expectEqual(GitStatus.added, parsePorcelain("A  src/a.z").?.status);
    try testing.expectEqual(GitStatus.deleted, parsePorcelain("D  src/a.z").?.status);
    try testing.expectEqual(GitStatus.conflicted, parsePorcelain("UU src/a.z").?.status);
    const ren = parsePorcelain("R  old.z -> new.z").?;
    try testing.expectEqual(GitStatus.renamed, ren.status);
    try testing.expectEqualStrings("new.z", ren.path);
    try testing.expectEqualStrings("a b.z", parsePorcelain("?? \"a b.z\"").?.path);
    try testing.expect(parsePorcelain("?? ") == null);
}

test "globMatch and indexOfFold helpers" {
    try testing.expect(globMatch("src/a.z", "*.z"));
    try testing.expect(!globMatch("src/a.z", "*.zui"));
    try testing.expect(globMatch("src/a.z", "*.z,*.zui"));
    try testing.expect(globMatch("z.pkg", "z.pkg"));
    try testing.expect(globMatch("src/a.z", ""));
    try testing.expectEqual(@as(?usize, 3), indexOfFold("aBcDef", 0, "def"));
    try testing.expectEqual(@as(?usize, null), indexOfFold("abc", 0, "abcd"));
}
