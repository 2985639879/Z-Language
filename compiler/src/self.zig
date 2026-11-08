//! `z self` — toolchain self-inspection (spec §17.1, §7.4 platform matrix).
//!
//! Subcommands:
//!   z self version          root/version/edition/zig version/mode/target/commit + paths
//!   z self info             version info + os/arch/CPU cores + install completeness
//!   z self where [--toolchain|--bin|--std|--runtime]
//!                           print one absolute path (or the root when no flag)
//!   z self check            verify toolchain executable / zig version / key dirs
//!
//! The toolchain root is found by walking up from the current directory until a
//! `z.pkg` is seen (same rule as `z version`/edition inference). Missing root or
//! git checkout is a hard error for `version`/`info` (exit 1); unknown options
//! and unknown subcommands are usage errors (exit 2). `where`/`check` do not
//! require git.
//!
//! Limitations (M3-10): no network updates, no multi-version toolchain
//! switching (M4); `z` version and expected Zig version are constants in this
//! module (kept in sync with main.zig manually); `where` paths are derived from
//! the repository layout (no installed-prefix discovery); git is read from
//! `<root>/.git/HEAD` only.
//!
//! Owner: tooling. `main.zig` wiring is done by the Lead:
//!   if (std.mem.eql(u8, cmd, "self")) return self_mod.run(alloc, rest, stdout, stderr)
//!       catch |e| { stderr.print("z self: {s}\n", .{@errorName(e)}); return 2; };

const std = @import("std");
const Allocator = std.mem.Allocator;
const edition_mod = @import("edition.zig");

/// Kept in sync with `main.zig` (`pub const version`); self.zig cannot import
/// main.zig (it is the root module and would create a dependency cycle).
pub const z_version = "0.1.0";
/// Kept in sync with `main.zig` (`pub const toolchain_zig`).
pub const expected_zig_version = "0.14.1";

pub const Paths = struct {
    root: []const u8,
    toolchain_root: []const u8,
    zig: []const u8,
    bin: []const u8,
    std: []const u8,
    runtime: []const u8,
    compiler: []const u8,
};

pub const usage_text =
    \\usage: z self <command>
    \\
    \\COMMANDS:
    \\    version                 version/edition/zig/mode/target/commit + paths
    \\    info                    version + OS/ARCH/CPU + installation completeness
    \\    where [--toolchain|--bin|--std|--runtime]
    \\                            absolute path (root if no flag is given)
    \\    check                   verify toolchain executable, zig version and dirs
    \\
    \\Exit: 0 ok; 1 missing root/git/toolchain or failed check; 2 usage error.
    \\
;

/// Walk up from `start_path` (file or directory) to the nearest `z.pkg`.
pub fn findRoot(alloc: Allocator, start_path: []const u8) !?[]const u8 {
    const start_dir: ?[]const u8 = blk: {
        const real = std.fs.cwd().realpathAlloc(alloc, start_path) catch break :blk null;
        const stat = std.fs.cwd().statFile(real) catch break :blk null;
        if (stat.kind == .directory) break :blk real;
        break :blk std.fs.path.dirname(real) orelse ".";
    };
    var current: []const u8 = start_dir orelse return null;
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ current, "z.pkg" });
        if (std.fs.accessAbsolute(candidate, .{})) |_| return current else |_| {}
        const parent = std.fs.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
}

/// Resolve the repository-relative toolchain paths for an absolute `root`.
pub fn resolvePaths(alloc: Allocator, root: []const u8) !Paths {
    return .{
        .root = try alloc.dupe(u8, root),
        .toolchain_root = try std.fs.path.join(alloc, &.{ root, ".toolchain" }),
        .zig = try std.fs.path.join(alloc, &.{ root, ".toolchain", "bin", "zig" }),
        .bin = try std.fs.path.join(alloc, &.{ root, "zig-out", "bin", "z" }),
        .std = try std.fs.path.join(alloc, &.{ root, "std" }),
        .runtime = try std.fs.path.join(alloc, &.{ root, "runtime" }),
        .compiler = try std.fs.path.join(alloc, &.{ root, "compiler" }),
    };
}

/// Read the source commit from `<root>/.git/HEAD` (detached SHA or a ref).
pub fn readGitCommit(alloc: Allocator, root: []const u8) ![]const u8 {
    const head_path = try std.fs.path.join(alloc, &.{ root, ".git", "HEAD" });
    const text = std.fs.cwd().readFileAlloc(alloc, head_path, 4096) catch return error.GitUnavailable;
    if (text.len == 0) return error.GitUnavailable;
    if (std.mem.startsWith(u8, text, "ref: ")) {
        var ref = std.mem.trim(u8, text[5..], " \r\n\t");
        if (ref.len == 0) return error.GitUnavailable;
        if (std.mem.indexOf(u8, ref, "refs/")) |i| ref = ref[i..];
        const ref_path = try std.fs.path.join(alloc, &.{ root, ".git", ref });
        const sha = std.fs.cwd().readFileAlloc(alloc, ref_path, 128) catch return error.GitUnavailable;
        return firstCommit(sha);
    }
    return firstCommit(text);
}

fn firstCommit(text: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len < 7) return error.GitUnavailable;
    return trimmed[0..@min(trimmed.len, 40)];
}

/// Run `<zig> version` and return the trimmed first line.
pub fn runZigVersion(alloc: Allocator, zig_path: []const u8) ![]const u8 {
    const res = std.process.Child.run(.{
        .allocator = alloc,
        .argv = &.{ zig_path, "version" },
        .max_output_bytes = 64 * 1024,
    }) catch return error.ToolchainUnavailable;
    switch (res.term) {
        .Exited => |code| if (code != 0) return error.ToolchainUnavailable,
        else => return error.ToolchainUnavailable,
    }
    if (res.stdout.len == 0) return error.ToolchainUnavailable;
    return normalizeZigVersion(res.stdout);
}

pub fn normalizeZigVersion(raw: []const u8) ![]const u8 {
    const line = std.mem.trim(u8, raw, " \r\n\t");
    if (line.len == 0) return error.ToolchainUnavailable;
    const nl = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
    const first = std.mem.trim(u8, line[0..nl], " \r\n\t");
    if (first.len == 0) return error.ToolchainUnavailable;
    return first;
}

/// Human-readable list of installation problems (empty => complete install):
/// toolchain executable, runtime/zrt.c, at least one std/*.z, compiler/src and
/// the built zig-out/bin/z CLI.
pub fn installationProblems(alloc: Allocator, paths: Paths) ![][]const u8 {
    var problems = std.ArrayList([]const u8).init(alloc);
    const toolchain_stat = std.fs.cwd().statFile(paths.zig) catch null;
    if (toolchain_stat == null) {
        try problems.append(try std.fmt.allocPrint(alloc, "missing toolchain executable: {s}", .{paths.zig}));
    } else if (toolchain_stat) |st| {
        if (st.kind != .file or (st.mode & 0o111) == 0) {
            try problems.append(try std.fmt.allocPrint(alloc, "toolchain is not executable: {s}", .{paths.zig}));
        }
    }

    const zrt = std.fs.path.join(alloc, &.{ paths.runtime, "zrt.c" }) catch return error.OutOfMemory;
    const zrt_stat = std.fs.cwd().statFile(zrt) catch null;
    if (zrt_stat == null or zrt_stat.?.kind != .file) {
        try problems.append(try std.fmt.allocPrint(alloc, "missing runtime source: {s}", .{zrt}));
    }

    const std_dir = std.fs.openDirAbsolute(paths.std, .{ .iterate = true }) catch null;
    if (std_dir) |d0| {
        var d = d0;
        var found_z = false;
        var it = d.iterate();
        while (it.next() catch null) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".z")) {
                found_z = true;
                break;
            }
        }
        d.close();
        if (!found_z) try problems.append(try std.fmt.allocPrint(alloc, "no .z files in std directory: {s}", .{paths.std}));
    } else {
        try problems.append(try std.fmt.allocPrint(alloc, "missing std directory: {s}", .{paths.std}));
    }

    const compiler_src = try std.fs.path.join(alloc, &.{ paths.compiler, "src" });
    const src_stat = std.fs.cwd().statFile(compiler_src) catch null;
    if (src_stat == null or src_stat.?.kind != .directory) {
        try problems.append(try std.fmt.allocPrint(alloc, "missing compiler source directory: {s}", .{compiler_src}));
    }

    const bin_stat = std.fs.cwd().statFile(paths.bin) catch null;
    if (bin_stat == null) {
        try problems.append(try std.fmt.allocPrint(alloc, "missing CLI binary: {s} (run `zig build`)", .{paths.bin}));
    }
    return problems.toOwnedSlice();
}

pub fn run(alloc: Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    if (args.len == 0) {
        try stdout.writeAll(usage_text);
        return 2;
    }
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        try stdout.writeAll(usage_text);
        return 0;
    }

    // Usage validation happens before checkout discovery so that unknown
    // subcommands/options consistently exit 2 (even outside a checkout).
    const known_sub = std.mem.eql(u8, sub, "where") or std.mem.eql(u8, sub, "version") or
        std.mem.eql(u8, sub, "info") or std.mem.eql(u8, sub, "check");
    if (!known_sub) {
        try stderr.print("z self: unknown subcommand '{s}' (expected version | info | where | check)\n", .{sub});
        return 2;
    }
    if (std.mem.eql(u8, sub, "check") and rest.len != 0) {
        try stderr.writeAll("z self check: takes no arguments\n");
        return 2;
    }
    if (std.mem.eql(u8, sub, "where")) {
        if (rest.len > 1) {
            try stderr.writeAll("z self where: at most one of --toolchain|--bin|--std|--runtime is allowed\n");
            return 2;
        }
        if (rest.len == 1) {
            const flag = rest[0];
            if (!(std.mem.eql(u8, flag, "--toolchain") or std.mem.eql(u8, flag, "--bin") or
                std.mem.eql(u8, flag, "--std") or std.mem.eql(u8, flag, "--runtime")))
            {
                try stderr.print("z self where: unknown option '{s}' (expected --toolchain|--bin|--std|--runtime)\n", .{flag});
                return 2;
            }
        }
    }

    const root = try findRoot(alloc, ".") orelse {
        try stderr.writeAll("z self: not inside a Z toolchain checkout (no z.pkg found in this directory or its parents)\n");
        return 1;
    };
    const paths = try resolvePaths(alloc, root);

    if (std.mem.eql(u8, sub, "where")) return cmdWhere(alloc, paths, rest, stdout, stderr);
    if (std.mem.eql(u8, sub, "version")) return cmdVersion(alloc, paths, stdout, stderr);
    if (std.mem.eql(u8, sub, "info")) return cmdInfo(alloc, paths, stdout, stderr);
    if (std.mem.eql(u8, sub, "check")) {
        if (rest.len != 0) {
            try stderr.writeAll("z self check: takes no arguments\n");
            return 2;
        }
        return cmdCheck(alloc, paths, stdout, stderr);
    }
    try stderr.print("z self: unknown subcommand '{s}' (expected version | info | where | check)\n", .{sub});
    return 2;
}

fn cmdWhere(alloc: Allocator, paths: Paths, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    if (args.len > 1) {
        try stderr.writeAll("z self where: at most one of --toolchain|--bin|--std|--runtime is allowed\n");
        return 2;
    }
    var path: []const u8 = paths.root;
    if (args.len == 1) {
        const flag = args[0];
        if (std.mem.eql(u8, flag, "--toolchain")) {
            path = paths.toolchain_root;
        } else if (std.mem.eql(u8, flag, "--bin")) {
            path = paths.bin;
        } else if (std.mem.eql(u8, flag, "--std")) {
            path = paths.std;
        } else if (std.mem.eql(u8, flag, "--runtime")) {
            path = paths.runtime;
        } else {
            try stderr.print("z self where: unknown option '{s}' (expected --toolchain|--bin|--std|--runtime)\n", .{flag});
            return 2;
        }
    }
    _ = alloc;
    try stdout.print("{s}\n", .{path});
    return 0;
}

fn printVersionHeader(alloc: Allocator, paths: Paths, commit: []const u8, zig_ver: []const u8, stdout: anytype, edition: edition_mod.Edition) !void {
    try stdout.print("z {s} (edition {s})\n", .{ z_version, edition_mod.name(edition) });
    try stdout.print("root:      {s}\n", .{paths.root});
    try stdout.print("toolchain: {s} (zig {s} at {s})\n", .{ paths.toolchain_root, zig_ver, paths.zig });
    try stdout.print("bin:       {s}\n", .{paths.bin});
    try stdout.print("target:    {s}-{s}\n", .{ @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag) });
    try stdout.print("build:     {s}\n", .{@tagName(@import("builtin").mode)});
    try stdout.print("commit:    {s}\n", .{commit});
    _ = alloc;
}

fn cmdVersion(alloc: Allocator, paths: Paths, stdout: anytype, stderr: anytype) !u8 {
    const commit = readGitCommit(alloc, paths.root) catch {
        try stderr.print("z self: no git checkout found at {s}; cannot determine commit\n", .{paths.root});
        return 1;
    };
    const zig_ver = runZigVersion(alloc, paths.zig) catch {
        try stderr.print("z self: toolchain executable missing or unusable: {s}\n", .{paths.zig});
        return 1;
    };
    const edition = edition_mod.infer(alloc, paths.root) catch edition_mod.default_edition;
    try printVersionHeader(alloc, paths, commit, zig_ver, stdout, edition);
    return 0;
}

fn cpuCount() usize {
    return std.Thread.getCpuCount() catch 0;
}

fn cmdInfo(alloc: Allocator, paths: Paths, stdout: anytype, stderr: anytype) !u8 {
    const commit = readGitCommit(alloc, paths.root) catch {
        try stderr.print("z self: no git checkout found at {s}; cannot determine commit\n", .{paths.root});
        return 1;
    };
    const zig_ver = runZigVersion(alloc, paths.zig) catch {
        try stderr.print("z self: toolchain executable missing or unusable: {s}\n", .{paths.zig});
        return 1;
    };
    const edition = edition_mod.infer(alloc, paths.root) catch edition_mod.default_edition;
    try printVersionHeader(alloc, paths, commit, zig_ver, stdout, edition);
    try stdout.print("os:        {s}\n", .{@tagName(@import("builtin").os.tag)});
    try stdout.print("arch:      {s}\n", .{@tagName(@import("builtin").cpu.arch)});
    try stdout.print("cpu cores: {d}\n", .{cpuCount()});
    try stdout.print("paths:\n  root      {s}\n  toolchain {s}\n  zig       {s}\n  zig cc    {s} cc\n  bin       {s}\n  std       {s}\n  runtime   {s}\n  compiler  {s}\n", .{
        paths.root, paths.toolchain_root, paths.zig, paths.zig, paths.bin, paths.std, paths.runtime, paths.compiler,
    });
    const problems = try installationProblems(alloc, paths);
    if (problems.len == 0) {
        try stdout.writeAll("installation: complete\n");
    } else {
        try stdout.print("installation: INCOMPLETE ({d} problem(s))\n", .{problems.len});
        for (problems) |p| try stdout.print("  - {s}\n", .{p});
    }
    return 0;
}

fn cmdCheck(alloc: Allocator, paths: Paths, stdout: anytype, stderr: anytype) !u8 {
    var failures: usize = 0;
    var checks: usize = 0;
    const report = struct {
        fn ok(stdout_: anytype, what: []const u8, detail: []const u8, count: *usize) !void {
            count.* += 1;
            try stdout_.print("  ok   {s}: {s}\n", .{ what, detail });
        }
    };

    checks += 1;
    try stdout.print("  ok   root: {s}\n", .{paths.root});

    const zig_stat = std.fs.cwd().statFile(paths.zig) catch null;
    if (zig_stat != null and zig_stat.?.kind == .file and (zig_stat.?.mode & 0o111) != 0) {
        try report.ok(stdout, "toolchain", paths.zig, &checks);
    } else {
        failures += 1;
        try stdout.print("  FAIL toolchain: missing or not executable: {s}\n", .{paths.zig});
    }

    if (zig_stat != null) {
        if (runZigVersion(alloc, paths.zig)) |zig_ver| {
            if (std.mem.eql(u8, zig_ver, expected_zig_version)) {
                try report.ok(stdout, "zig version", zig_ver, &checks);
            } else {
                failures += 1;
                try stdout.print("  FAIL zig version: expected {s}, got {s}\n", .{ expected_zig_version, zig_ver });
            }
        } else |_| {
            failures += 1;
            try stdout.writeAll("  FAIL zig version: `zig version` failed\n");
        }
    } else {
        failures += 1;
        try stdout.writeAll("  FAIL zig version: toolchain executable unavailable\n");
    }

    const dirs = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "runtime", .path = paths.runtime },
        .{ .name = "std", .path = paths.std },
        .{ .name = "compiler", .path = paths.compiler },
    };
    for (dirs) |d| {
        const st = std.fs.cwd().statFile(d.path) catch null;
        if (st != null and st.?.kind == .directory) {
            try report.ok(stdout, d.name, d.path, &checks);
        } else {
            failures += 1;
            try stdout.print("  FAIL {s}: missing directory: {s}\n", .{ d.name, d.path });
        }
    }

    const bin_stat = std.fs.cwd().statFile(paths.bin) catch null;
    if (bin_stat != null and bin_stat.?.kind == .file) {
        try stdout.print("  ok   bin: {s}\n", .{paths.bin});
    } else {
        try stdout.print("  warn bin: not built yet: {s} (run `zig build`)\n", .{paths.bin});
    }

    if (failures != 0) {
        try stderr.print("z self check: {d} check(s) failed ({d} passed)\n", .{ failures, checks });
        return 1;
    }
    try stdout.print("z self check: ok ({d} checks)\n", .{checks});
    return 0;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn writeRel(tmp: *std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.makePath(parent);
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn makeDir(tmp: *std.testing.TmpDir, rel: []const u8) !void {
    try tmp.dir.makePath(rel);
}

fn absOf(tmp: *std.testing.TmpDir, alloc: Allocator, rel: []const u8) ![]const u8 {
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    if (rel.len == 0) return root;
    return std.fs.path.join(alloc, &.{ root, rel });
}

test "self: findRoot walks up to z.pkg and returns null outside a checkout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z.pkg", "[package]\nname = \"zlang\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n");
    try makeDir(&tmp, "compiler/src/deep");
    const deep = try absOf(&tmp, a, "compiler/src/deep");
    const root = (try findRoot(a, deep)).?;
    try testing.expect(std.fs.path.isAbsolute(root));
    const from_file = (try findRoot(a, try absOf(&tmp, a, "z.pkg"))).?;
    try testing.expectEqualStrings(root, from_file);

    // Outside any checkout: /tmp scratch dir has no z.pkg ancestors.
    const outside = try std.fmt.allocPrint(a, "/tmp/zself_noproj_{d}", .{std.time.milliTimestamp()});
    std.fs.deleteTreeAbsolute(outside) catch {};
    defer std.fs.deleteTreeAbsolute(outside) catch {};
    try std.fs.makeDirAbsolute(outside);
    try testing.expect((try findRoot(a, outside)) == null);
}

test "self: resolvePaths returns absolute layout paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeDir(&tmp, "root");
    const root = try absOf(&tmp, a, "root");
    const p = try resolvePaths(a, root);
    try testing.expectEqualStrings(root, p.root);
    try testing.expect(std.mem.endsWith(u8, p.toolchain_root, ".toolchain"));
    try testing.expect(std.mem.endsWith(u8, p.zig, ".toolchain/bin/zig"));
    try testing.expect(std.mem.endsWith(u8, p.bin, "zig-out/bin/z"));
    try testing.expect(std.mem.endsWith(u8, p.std, "std"));
    try testing.expect(std.mem.endsWith(u8, p.runtime, "runtime"));
    try testing.expect(std.mem.endsWith(u8, p.compiler, "compiler"));
}

test "self: normalizeZigVersion trims and validates" {
    try testing.expectEqualStrings("0.14.1", try normalizeZigVersion("0.14.1\n"));
    try testing.expectEqualStrings("0.14.1", try normalizeZigVersion("  0.14.1  \r\n"));
    try testing.expectError(error.ToolchainUnavailable, normalizeZigVersion("   \n"));
}

test "self: readGitCommit supports detached HEAD and refs; missing git errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absOf(&tmp, a, "");
    const sha = "0123456789abcdef0123456789abcdef01234567";
    try writeRel(&tmp, ".git/HEAD", sha ++ "\n");
    try testing.expectEqualStrings(sha, try readGitCommit(a, root));
    try testing.expectError(error.GitUnavailable, readGitCommit(a, "/tmp/zself_no_git_987654"));

    try writeRel(&tmp, ".git/HEAD", "ref: refs/heads/main\n");
    try writeRel(&tmp, ".git/refs/heads/main", sha ++ "\n");
    try testing.expectEqualStrings(sha, try readGitCommit(a, root));
}

test "self: installationProblems reports missing dirs/binary and accepts complete layout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absOf(&tmp, a, "");
    var p = try resolvePaths(a, root);
    const missing = try installationProblems(a, p);
    try testing.expect(missing.len >= 4);

    // Complete fake layout (toolchain executable, runtime/std/compiler, bin).
    try makeDir(&tmp, "runtime");
    try makeDir(&tmp, "std");
    try makeDir(&tmp, "compiler/src");
    try makeDir(&tmp, ".toolchain/bin");
    try makeDir(&tmp, "zig-out/bin");
    try writeRel(&tmp, "runtime/zrt.c", "/* runtime */\n");
    try writeRel(&tmp, "std/core.z", "// std\n");
    {
        const f = try tmp.dir.createFile(".toolchain/bin/zig", .{ .mode = 0o755 });
        defer f.close();
        try f.writeAll("#!/bin/sh\necho 0.14.1\n");
    }
    {
        const f = try tmp.dir.createFile("zig-out/bin/z", .{ .mode = 0o755 });
        defer f.close();
        try f.writeAll("#!/bin/sh\n");
    }
    p = try resolvePaths(a, root);
    const problems = try installationProblems(a, p);
    try testing.expectEqual(@as(usize, 0), problems.len);
}

test "self: where/unknown options; check reports failures; version needs git" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, "z.pkg", "[package]\nname = \"zlang\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n");
    try makeDir(&tmp, "runtime");
    try makeDir(&tmp, "std");
    try makeDir(&tmp, "compiler");
    try makeDir(&tmp, ".toolchain/bin");
    try makeDir(&tmp, "zig-out/bin");
    {
        const f = try tmp.dir.createFile(".toolchain/bin/zig", .{ .mode = 0o755 });
        defer f.close();
        try f.writeAll("#!/bin/sh\necho 0.14.1\n");
    }
    const root = try absOf(&tmp, a, "");
    const original = try std.fs.cwd().realpathAlloc(a, ".");
    defer std.process.changeCurDir(original) catch {};
    try std.process.changeCurDir(root);

    var out = std.ArrayList(u8).init(a);
    var err = std.ArrayList(u8).init(a);
    try testing.expectEqual(@as(u8, 0), try run(a, &.{ "where", "--std" }, out.writer(), err.writer()));
    try testing.expect(std.mem.endsWith(u8, std.mem.trimRight(u8, out.items, "\n"), "std"));
    out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "where", "--bogus" }, out.writer(), err.writer()));
    try testing.expect(std.mem.indexOf(u8, err.items, "unknown option") != null);

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 1), try run(a, &.{"version"}, out.writer(), err.writer()));
    try testing.expect(std.mem.indexOf(u8, err.items, "no git checkout") != null);

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    const check_rc = try run(a, &.{"check"}, out.writer(), err.writer());
    try testing.expectEqual(@as(u8, 0), check_rc); // dirs + executable zig version exist; bin is a warning
    try testing.expect(std.mem.indexOf(u8, out.items, "z self check: ok") != null);
}
