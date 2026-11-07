//! `z fix --edition <new>` — minimal, safe edition migration (§13.4.4).
//!
//! M3-1 scope (deliberately small and conservative):
//!   * `z.pkg` `[package].edition` is rewritten to the target edition;
//!   * trailing whitespace on `//` comment lines in `.z` files is trimmed.
//!
//! Nothing else is rewritten: syntax rewrites are only performed when they are
//! provably safe, and M3-1 has no edition-specific syntax change that is safe
//! to automate. The command prints explicit manual-review guidance instead.
//!
//! Public API:
//!   pub fn run(alloc, args, stdout, stderr) !u8
//!     usage: z fix --edition <new> [--dry-run] [--check] [PATH]
//!     exit:  0 success/no changes; 1 `--check` found migratable items or no
//!            z.pkg; 2 usage / unknown edition.
//!
//! Owner: tooling. `main.zig` wiring is done by the Lead.

const std = @import("std");

/// Editions this toolchain knows about (spec §13.4 examples: z2026, z2028).
pub const known_editions = [_][]const u8{ "z2026", "z2028" };

pub fn isKnownEdition(value: []const u8) bool {
    for (known_editions) |e| {
        if (std.mem.eql(u8, e, value)) return true;
    }
    return false;
}

fn printKnownEditions(writer: anytype) !void {
    try writer.writeAll("z fix: known editions:");
    for (known_editions, 0..) |e, i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print(" {s}", .{e});
    }
    try writer.writeAll("\n");
}

const usage_text =
    \\usage: z fix --edition <new> [--dry-run] [--check] [PATH]
    \\
    \\Minimal safe edition migration (M3-1):
    \\  * rewrite z.pkg's [package].edition
    \\  * trim trailing whitespace on `//` comment lines in .z files
    \\
    \\Options:
    \\  --edition <new>  target edition (known: z2026, z2028)
    \\  --dry-run        list files/changes without writing
    \\  --check          exit 1 if anything would change (writes nothing)
    \\
;

const FileChange = struct {
    path: []const u8,
    content: []const u8,
    changes: usize,
};

pub fn run(alloc: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    var edition: ?[]const u8 = null;
    var dry_run = false;
    var check = false;
    var path_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--edition")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("z fix: missing value for --edition\n");
                try printKnownEditions(stderr);
                return 2;
            }
            edition = args[i];
        } else if (std.mem.startsWith(u8, arg, "--edition=")) {
            edition = arg["--edition=".len..];
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage_text);
            return 0;
        } else if (arg.len > 0 and arg[0] == '-') {
            try stderr.print("z fix: unknown option '{s}'\n", .{arg});
            return 2;
        } else if (path_arg == null) {
            path_arg = arg;
        } else {
            try stderr.writeAll("z fix: at most one PATH argument is supported\n");
            return 2;
        }
    }
    const target = edition orelse {
        try stderr.writeAll("z fix: missing --edition <new>\n");
        try printKnownEditions(stderr);
        return 2;
    };
    if (!isKnownEdition(target)) {
        try stderr.print("z fix: unknown edition '{s}'\n", .{target});
        try printKnownEditions(stderr);
        return 2;
    }
    const start = path_arg orelse ".";
    const root = findProjectRoot(alloc, start) catch null orelse {
        try stderr.print("z fix: no z.pkg found in '{s}' or its parents\n", .{start});
        return 1;
    };

    var files = std.ArrayList([]const u8).init(alloc);
    collectFiles(alloc, root, &files);
    sortStrings(files.items);

    var changes = std.ArrayList(FileChange).init(alloc);
    var total_changes: usize = 0;
    var current_edition: ?[]const u8 = null;
    for (files.items) |path| {
        const content = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch continue;
        const base = std.fs.path.basename(path);
        var migrated: MigrateResult = undefined;
        if (std.mem.eql(u8, base, "z.pkg")) {
            migrated = try migrateManifest(alloc, content, target);
            if (migrated.current_edition) |cur| current_edition = cur;
        } else {
            migrated = try trimCommentWhitespace(alloc, content);
        }
        if (migrated.changes == 0) continue;
        total_changes += migrated.changes;
        try changes.append(.{ .path = path, .content = migrated.content, .changes = migrated.changes });
    }

    const listing = dry_run or check;
    for (changes.items) |c| {
        if (listing) {
            try stdout.print("would fix: {s} ({d} change(s))\n", .{ c.path, c.changes });
        } else {
            const file = std.fs.createFileAbsolute(c.path, .{ .truncate = true }) catch |e| {
                try stderr.print("z fix: cannot write {s}: {s}\n", .{ c.path, @errorName(e) });
                return 1;
            };
            defer file.close();
            file.writeAll(c.content) catch |e| {
                try stderr.print("z fix: cannot write {s}: {s}\n", .{ c.path, @errorName(e) });
                return 1;
            };
            try stdout.print("fixed: {s} ({d} change(s))\n", .{ c.path, c.changes });
        }
    }

    if (total_changes == 0) {
        try stdout.print("fix: no changes needed (edition {s})\n", .{target});
        return 0;
    }
    if (check) {
        try stdout.print("fix: {d} change(s) in {d} file(s) would be applied (--check)\n", .{ total_changes, changes.items.len });
        return 1;
    }
    if (dry_run) {
        try stdout.print("fix: dry-run: {d} change(s) in {d} file(s); nothing written\n", .{ total_changes, changes.items.len });
        return 0;
    }
    try stdout.print("fix: applied {d} change(s) in {d} file(s)\n", .{ total_changes, changes.items.len });
    if (!std.mem.eql(u8, target, current_edition orelse "")) {
        try stdout.print(
            "note: M3-1 migrates only z.pkg edition + // trailing whitespace; review edition-specific syntax manually (target {s}).\n",
            .{target},
        );
    }
    return 0;
}

const MigrateResult = struct {
    content: []const u8,
    changes: usize = 0,
    current_edition: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Migrations
// ---------------------------------------------------------------------------

fn migrateManifest(alloc: std.mem.Allocator, content: []const u8, target: []const u8) !MigrateResult {
    var lines = std.ArrayList([]const u8).init(alloc);
    const trailing_newline = content.len != 0 and content[content.len - 1] == '\n';
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| try lines.append(line);
    if (trailing_newline and lines.items.len != 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }

    var changes: usize = 0;
    var current: ?[]const u8 = null;
    var in_package = false;
    var package_start: ?usize = null;
    var edition_idx: ?usize = null;
    var insert_after: ?usize = null;
    for (lines.items, 0..) |line, idx| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len != 0 and trimmed[0] == '[') {
            in_package = std.mem.eql(u8, std.mem.trim(u8, trimmed, "[] \t\r"), "package");
            if (in_package) package_start = idx;
            continue;
        }
        if (!in_package) continue;
        const key = lineKey(line) orelse continue;
        if (std.mem.eql(u8, key, "edition")) {
            edition_idx = idx;
            if (parseQuotedValue(trimmed)) |value| current = try alloc.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "version")) {
            insert_after = idx;
        }
    }

    if (edition_idx) |idx| {
        if (current != null and std.mem.eql(u8, current.?, target)) {
            return .{ .content = try joinLines(alloc, lines.items, trailing_newline), .current_edition = current };
        }
        lines.items[idx] = try std.fmt.allocPrint(alloc, "edition = \"{s}\"", .{target});
        changes += 1;
    } else {
        const header = package_start orelse
            return error.NoPackageSection;
        const at = (insert_after orelse header) + 1;
        try lines.insert(at, try std.fmt.allocPrint(alloc, "edition = \"{s}\"", .{target}));
        changes += 1;
    }
    return .{
        .content = try joinLines(alloc, lines.items, trailing_newline),
        .changes = changes,
        .current_edition = current,
    };
}

fn trimCommentWhitespace(alloc: std.mem.Allocator, content: []const u8) !MigrateResult {
    var lines = std.ArrayList([]const u8).init(alloc);
    const trailing_newline = content.len != 0 and content[content.len - 1] == '\n';
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| try lines.append(line);
    if (trailing_newline and lines.items.len != 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }
    var changes: usize = 0;
    for (lines.items, 0..) |line, idx| {
        const left = std.mem.trimLeft(u8, line, " \t");
        if (!std.mem.startsWith(u8, left, "//")) continue;
        const right = std.mem.trimRight(u8, line, " \t\r");
        if (right.len != line.len) {
            lines.items[idx] = right;
            changes += 1;
        }
    }
    if (changes == 0) return .{ .content = content };
    return .{ .content = try joinLines(alloc, lines.items, trailing_newline), .changes = changes };
}

fn joinLines(alloc: std.mem.Allocator, lines: []const []const u8, trailing_newline: bool) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    for (lines, 0..) |line, i| {
        if (i != 0) try out.append('\n');
        try out.appendSlice(line);
    }
    if (trailing_newline) try out.append('\n');
    return out.toOwnedSlice();
}

fn lineKey(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '[' or trimmed[0] == '#') return null;
    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return null;
    const key = std.mem.trim(u8, trimmed[0..eq], " \t");
    if (key.len == 0) return null;
    return key;
}

fn parseQuotedValue(trimmed: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return null;
    const rest = std.mem.trim(u8, trimmed[eq + 1 ..], " \t\r");
    if (rest.len < 2 or rest[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    return rest[1..end];
}

// ---------------------------------------------------------------------------
// Discovery helpers
// ---------------------------------------------------------------------------

fn findProjectRoot(alloc: std.mem.Allocator, start: []const u8) !?[]const u8 {
    const dir: ?[]const u8 = blk: {
        const stat = std.fs.cwd().statFile(start) catch break :blk null;
        if (stat.kind == .directory) break :blk start;
        break :blk std.fs.path.dirname(start) orelse ".";
    };
    if (dir == null) return null;
    var current: []const u8 = std.fs.cwd().realpathAlloc(alloc, dir.?) catch return null;
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ current, "z.pkg" });
        if (std.fs.accessAbsolute(candidate, .{})) |_| return current else |_| {}
        const parent = std.fs.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
}

fn collectFiles(alloc: std.mem.Allocator, root: []const u8, out: *std.ArrayList([]const u8)) void {
    const manifest = std.fs.path.join(alloc, &.{ root, "z.pkg" }) catch return;
    if (std.fs.accessAbsolute(manifest, .{})) |_| {
        out.append(manifest) catch {};
    } else |_| {}
    var dir = std.fs.openDirAbsolute(root, .{ .iterate = true }) catch return;
    defer dir.close();
    var walker = dir.walk(alloc) catch return;
    defer walker.deinit();
    while (walker.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".z")) continue;
        if (std.mem.startsWith(u8, entry.path, "zig-out") or
            std.mem.startsWith(u8, entry.path, ".zig-cache") or
            std.mem.startsWith(u8, entry.path, "build/")) continue;
        const full = std.fs.path.join(alloc, &.{ root, entry.path }) catch continue;
        out.append(full) catch {};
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

fn writeRel(tmp: *std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.makePath(parent);
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn readRel(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel: []const u8) ![]const u8 {
    return tmp.dir.readFileAlloc(alloc, rel, 8 * 1024 * 1024);
}

fn makeProject(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, edition: []const u8) ![]const u8 {
    const manifest = try std.fmt.allocPrint(
        alloc,
        "[package]\nname = \"demo\"\nversion = \"0.1.0\"\nedition = \"{s}\"\n\n[build]\ncompiler = \"src/main.zig\"\n",
        .{edition},
    );
    try writeRel(tmp, "z.pkg", manifest);
    try writeRel(tmp, "src/main.z", "// entry point   \npub fn main() -> !void {}\n");
    return tmp.dir.realpathAlloc(alloc, ".");
}

const Capture = struct {
    out: std.ArrayList(u8),
    err: std.ArrayList(u8),
    fn init(alloc: std.mem.Allocator) Capture {
        return .{ .out = std.ArrayList(u8).init(alloc), .err = std.ArrayList(u8).init(alloc) };
    }
};

test "fix: rewrites edition + trims comment whitespace, idempotent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeProject(&tmp, a, "z2026");
    var cap = Capture.init(a);

    const code = try run(a, &.{ "--edition", "z2028", root }, cap.out.writer(), cap.err.writer());
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expect(std.mem.indexOf(u8, cap.out.items, "fixed:") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out.items, "applied 2 change(s)") != null);
    const manifest = try readRel(&tmp, a, "z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest, "edition = \"z2028\"") != null);
    const main_z = try readRel(&tmp, a, "src/main.z");
    try testing.expect(std.mem.indexOf(u8, main_z, "// entry point\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_z, "// entry point   ") == null);

    // Second run: idempotent, 0 changes.
    var cap2 = Capture.init(a);
    const code2 = try run(a, &.{ "--edition", "z2028", root }, cap2.out.writer(), cap2.err.writer());
    try testing.expectEqual(@as(u8, 0), code2);
    try testing.expect(std.mem.indexOf(u8, cap2.out.items, "no changes needed") != null);
}

test "fix: --dry-run and --check write nothing; --check exits 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeProject(&tmp, a, "z2026");
    const before_manifest = try readRel(&tmp, a, "z.pkg");
    const before_main = try readRel(&tmp, a, "src/main.z");

    var cap = Capture.init(a);
    const code = try run(a, &.{ "--edition", "z2028", "--dry-run", root }, cap.out.writer(), cap.err.writer());
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expect(std.mem.indexOf(u8, cap.out.items, "would fix:") != null);
    try testing.expectEqualStrings(before_manifest, try readRel(&tmp, a, "z.pkg"));
    try testing.expectEqualStrings(before_main, try readRel(&tmp, a, "src/main.z"));

    var cap2 = Capture.init(a);
    const code2 = try run(a, &.{ "--edition", "z2028", "--check", root }, cap2.out.writer(), cap2.err.writer());
    try testing.expectEqual(@as(u8, 1), code2);
    try testing.expect(std.mem.indexOf(u8, cap2.out.items, "would be applied") != null);
    try testing.expectEqualStrings(before_manifest, try readRel(&tmp, a, "z.pkg"));

    // Apply, then --check is clean.
    var cap3 = Capture.init(a);
    try testing.expectEqual(@as(u8, 0), try run(a, &.{ "--edition", "z2028", root }, cap3.out.writer(), cap3.err.writer()));
    var cap4 = Capture.init(a);
    const code4 = try run(a, &.{ "--edition", "z2028", "--check", root }, cap4.out.writer(), cap4.err.writer());
    try testing.expectEqual(@as(u8, 0), code4);
    try testing.expect(std.mem.indexOf(u8, cap4.out.items, "no changes needed") != null);
}

test "fix: usage errors and missing project" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeProject(&tmp, a, "z2026");

    var cap = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "--edition", "z2099", root }, cap.out.writer(), cap.err.writer()));
    try testing.expect(std.mem.indexOf(u8, cap.err.items, "unknown edition") != null);

    var cap2 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "--edition", "z2028", "--bogus" }, cap2.out.writer(), cap2.err.writer()));
    try testing.expect(std.mem.indexOf(u8, cap2.err.items, "unknown option") != null);

    var cap3 = Capture.init(a);
    try testing.expectEqual(@as(u8, 2), try run(a, &.{"--dry-run"}, cap3.out.writer(), cap3.err.writer()));
    try testing.expect(std.mem.indexOf(u8, cap3.err.items, "missing --edition") != null);

    // Directory without z.pkg (outside the repo tree) -> exit 1.
    const empty = try std.fmt.allocPrint(a, "/tmp/zfix_noproject_{d}", .{std.time.milliTimestamp()});
    std.fs.deleteTreeAbsolute(empty) catch {};
    defer std.fs.deleteTreeAbsolute(empty) catch {};
    try std.fs.makeDirAbsolute(empty);
    var cap4 = Capture.init(a);
    try testing.expectEqual(@as(u8, 1), try run(a, &.{ "--edition", "z2028", empty }, cap4.out.writer(), cap4.err.writer()));
    try testing.expect(std.mem.indexOf(u8, cap4.err.items, "no z.pkg found") != null);
}

test "fix: insert edition when manifest lacks it; same-edition run is a no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z.pkg", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n");
    try writeRel(&tmp, "src/main.z", "pub fn main() -> !void {}\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    var cap = Capture.init(a);
    try testing.expectEqual(@as(u8, 0), try run(a, &.{ "--edition", "z2028", root }, cap.out.writer(), cap.err.writer()));
    const manifest = try readRel(&tmp, a, "z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest, "edition = \"z2028\"") != null);
    // Same edition: no changes.
    var cap2 = Capture.init(a);
    try testing.expectEqual(@as(u8, 0), try run(a, &.{ "--edition", "z2028", root }, cap2.out.writer(), cap2.err.writer()));
    try testing.expect(std.mem.indexOf(u8, cap2.out.items, "no changes needed") != null);
}
