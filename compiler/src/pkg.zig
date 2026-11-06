//! `z pkg` — package manager (RFC-0008, §13).
//!
//! OWNER: tooling teammate. This module owns manifest/lockfile parsing,
//! version resolution, SBOM/publish helpers and the `z pkg` subcommand CLI.
//!
//! API contract used by the Lead (main.zig) and backend (pipeline imports):
//!   pub fn run(alloc, args_after_pkg, stdout, stderr) !u8
//!   pub fn dependencyRoots(alloc, project_dir) ![]DepRoot
//!
//! M2-8 is strictly **offline**: registry operations (publish/yank/deprecate,
//! vulnerability databases) are explicit "offline: not supported" errors with
//! exit code 2. Nothing here pretends to reach a network.
//!
//! Manifest format: TOML subset — table headers, `key = value`, basic strings,
//! integers, inline tables `{ k = v }` and `#` comments. Arrays/multi-line
//! strings are rejected (M3). Unknown sections/keys are ignored when reading
//! and preserved by `add`/`remove` (those commands edit only dependency lines).
//!
//! Lockfile `z.lock`: deterministic JSON (sorted packages, no timestamps, no
//! machine paths in `sha256`):
//! ```json
//! {
//!   "lock_version": 1,
//!   "generator": "z 0.1.0",
//!   "packages": [
//!     { "name": "mylib", "version": "0.1.0", "source": "path+../mylib",
//!       "sha256": "<64 hex>", "constraint": "^0.1.0", "dependencies": [] }
//!   ]
//! }
//! ```
//! Tree hash: SHA-256 over sorted relative file paths + contents
//! (`path\0content\0` per file); excludes `.git`, `zig-out`, `.zig-cache`,
//! `build` and `z.lock`.

const std = @import("std");

pub const version = "0.1.0";
pub const generator = "z " ++ version;
pub const lock_version: u32 = 1;

/// A dependency package that the compiler may import from.
pub const DepRoot = struct {
    name: []const u8,
    /// Filesystem root of the package (contains `src/` and `z.pkg`).
    root: []const u8,
};

// ===========================================================================
// SemVer 2.0
// ===========================================================================

pub const Semver = struct {
    major: u32 = 0,
    minor: u32 = 0,
    patch: u32 = 0,
    /// Raw pre-release string without the leading `-` ("" = none).
    pre: []const u8 = "",
    /// Raw build-metadata string without the leading `+` (ignored in ordering).
    build: []const u8 = "",
};

pub fn compareSemver(a: Semver, b: Semver) std.math.Order {
    if (a.major != b.major) return std.math.order(a.major, b.major);
    if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
    if (a.patch != b.patch) return std.math.order(a.patch, b.patch);
    return comparePre(a.pre, b.pre);
}

fn comparePre(a: []const u8, b: []const u8) std.math.Order {
    if (a.len == 0 and b.len == 0) return .eq;
    if (a.len == 0) return .gt; // release > pre-release
    if (b.len == 0) return .lt;
    var ai = std.mem.splitScalar(u8, a, '.');
    var bi = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = ai.next();
        const y = bi.next();
        if (x == null and y == null) return .eq;
        if (x == null) return .lt;
        if (y == null) return .gt;
        const xs = x.?;
        const ys = y.?;
        const xn = isAllDigits(xs);
        const yn = isAllDigits(ys);
        const ord: std.math.Order = blk: {
            if (xn and yn) {
                const xv = std.fmt.parseInt(u64, xs, 10) catch 0;
                const yv = std.fmt.parseInt(u64, ys, 10) catch 0;
                break :blk std.math.order(xv, yv);
            }
            if (xn) break :blk .lt;
            if (yn) break :blk .gt;
            break :blk std.mem.order(u8, xs, ys);
        };
        if (ord != .eq) return ord;
    }
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// Parse a strict SemVer 2.0 string (`MAJOR.MINOR.PATCH[-pre][+build]`).
pub fn parseSemver(alloc: std.mem.Allocator, text: []const u8) !Semver {
    var rest = std.mem.trim(u8, text, " \t\r\n");
    var build: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '+')) |i| {
        build = rest[i + 1 ..];
        rest = rest[0..i];
        try validateSemverIdents(build, true);
    }
    var pre: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '-')) |i| {
        pre = rest[i + 1 ..];
        rest = rest[0..i];
        try validateSemverIdents(pre, false);
    }
    var it = std.mem.splitScalar(u8, rest, '.');
    const major_s = it.next() orelse return error.Invalid;
    const minor_s = it.next() orelse return error.Invalid;
    const patch_s = it.next() orelse return error.Invalid;
    if (it.next() != null) return error.Invalid;
    const major = try parseSemverNumber(major_s);
    const minor = try parseSemverNumber(minor_s);
    const patch = try parseSemverNumber(patch_s);
    return .{
        .major = major,
        .minor = minor,
        .patch = patch,
        .pre = try alloc.dupe(u8, pre),
        .build = try alloc.dupe(u8, build),
    };
}

fn validateSemverIdents(s: []const u8, is_build: bool) !void {
    if (s.len == 0) return error.Invalid;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |part| {
        if (part.len == 0) return error.Invalid;
        var all_digits = true;
        for (part) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-')) return error.Invalid;
            if (!std.ascii.isDigit(c)) all_digits = false;
        }
        // Numeric pre-release identifiers must not have leading zeroes.
        if (!is_build and all_digits and part.len > 1 and part[0] == '0') return error.Invalid;
    }
}

fn parseSemverNumber(s: []const u8) !u32 {
    if (s.len == 0) return error.Invalid;
    if (s.len > 1 and s[0] == '0') return error.Invalid;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.Invalid;
    return std.fmt.parseInt(u32, s, 10) catch error.Invalid;
}

pub const VersionReq = union(enum) {
    any,
    exact: Semver,
    caret: Semver,
    tilde: Semver,
};

pub fn parseVersionReq(alloc: std.mem.Allocator, text: []const u8) !VersionReq {
    const raw = std.mem.trim(u8, text, " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, "*")) return .any;
    if (raw[0] == '^') {
        return .{ .caret = try parseSemver(alloc, raw[1..]) };
    }
    if (raw[0] == '~') {
        return .{ .tilde = try parseSemver(alloc, raw[1..]) };
    }
    // Reject other operators explicitly (RFC-0008: only exact/^/~).
    if (raw[0] == '>' or raw[0] == '<' or raw[0] == '=') return error.Invalid;
    return .{ .exact = try parseSemver(alloc, raw) };
}

pub fn reqSatisfied(req: VersionReq, v: Semver) bool {
    switch (req) {
        .any => return true,
        .exact => |base| return compareSemver(v, base) == .eq,
        .caret => |base| {
            if (compareSemver(v, base) == .lt) return false;
            const upper = upperBound(base, true);
            return compareSemver(v, upper) == .lt;
        },
        .tilde => |base| {
            if (compareSemver(v, base) == .lt) return false;
            const upper = upperBound(base, false);
            return compareSemver(v, upper) == .lt;
        },
    }
}

fn upperBound(base: Semver, caret: bool) Semver {
    if (caret) {
        if (base.major > 0) return .{ .major = base.major + 1 };
        if (base.minor > 0) return .{ .minor = base.minor + 1 };
        return .{ .patch = base.patch + 1 };
    }
    return .{ .major = base.major, .minor = base.minor + 1, .patch = 0 };
}

// ===========================================================================
// Manifest (z.pkg, TOML subset)
// ===========================================================================

pub const PackageInfo = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    edition: []const u8 = "z2026",
    description: ?[]const u8 = null,
    license: ?[]const u8 = null,
};

pub const Dependency = struct {
    name: []const u8,
    /// Path exactly as written in the manifest (relative, `../x` allowed).
    path: []const u8,
    /// Raw constraint text (`^0.1.0`, `1.2.3`, `~1.2.3`, or "" for any).
    version_req: []const u8,
    req: VersionReq,
};

pub const ZigLevel = enum { A, B };

pub const ZigDependency = struct {
    name: []const u8,
    url: []const u8,
    hash: []const u8,
    level: ZigLevel = .A,
    reason: ?[]const u8 = null,
};

pub const CompilerOptions = struct {
    monomorph_budget: ?u32 = null,
};

pub const Manifest = struct {
    package: PackageInfo = .{},
    dependencies: []const Dependency = &.{},
    zig_dependencies: []const ZigDependency = &.{},
    compiler: CompilerOptions = .{},
};

/// Validate `[a-z][a-z0-9-]*` package names (§13.3.2).
pub fn validPackageName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(name[0] >= 'a' and name[0] <= 'z')) return false;
    for (name[1..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) return false;
    }
    return true;
}

const KnownEdition = "z2026";

// ===========================================================================
// Ctx: command context (allocator, stdout/stderr, error message slot)
// ===========================================================================

const Ctx = struct {
    alloc: std.mem.Allocator,
    out: ?std.io.AnyWriter,
    err: ?std.io.AnyWriter,
    err_msg: ?[]const u8 = null,

    fn init(alloc: std.mem.Allocator, out: std.io.AnyWriter, err: std.io.AnyWriter) Ctx {
        return .{ .alloc = alloc, .out = out, .err = err };
    }

    fn silent(alloc: std.mem.Allocator) Ctx {
        return .{ .alloc = alloc, .out = null, .err = null };
    }

    fn printOut(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        if (self.out) |w| try w.print(fmt, args);
    }

    fn printErr(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        if (self.err) |w| try w.print(fmt, args);
    }

    fn setErr(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        self.err_msg = try std.fmt.allocPrint(self.alloc, fmt, args);
    }

    /// A recoverable user error: run() prints the message and exits 1.
    fn fail(self: *Ctx, comptime fmt: []const u8, args: anytype) anyerror {
        try self.setErr(fmt, args);
        return error.PkgFailed;
    }

    /// A command-line usage error: run() prints usage hint and exits 2.
    fn usageFail(self: *Ctx, comptime fmt: []const u8, args: anytype) anyerror {
        try self.setErr(fmt, args);
        return error.Usage;
    }

    fn offline(self: *Ctx, what: []const u8) !u8 {
        try self.printErr("offline: {s} requires a registry and is not supported in M2-8 (see RFC-0008; M3)\n", .{what});
        return 2;
    }
};

// ===========================================================================
// TOML-subset helpers
// ===========================================================================

fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn splitTopLevel(alloc: std.mem.Allocator, text: []const u8, sep: u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).init(alloc);
    var depth: i32 = 0;
    var in_string = false;
    var escaped = false;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (in_string) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{', '(' => depth += 1,
            '}', ')' => depth -= 1,
            else => {},
        }
        if (c == sep and depth == 0) {
            try out.append(std.mem.trim(u8, text[start..i], " \t\r"));
            start = i + 1;
        }
    }
    try out.append(std.mem.trim(u8, text[start..], " \t\r"));
    return out.toOwnedSlice();
}

fn parseTomlString(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r");
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return error.Invalid;
    var out = std.ArrayList(u8).init(alloc);
    var i: usize = 1;
    while (i + 1 < text.len) : (i += 1) {
        const c = text[i];
        if (c != '\\') {
            try out.append(c);
            continue;
        }
        i += 1;
        if (i + 1 > text.len) return error.Invalid;
        switch (text[i]) {
            '"' => try out.append('"'),
            '\\' => try out.append('\\'),
            'n' => try out.append('\n'),
            't' => try out.append('\t'),
            'r' => try out.append('\r'),
            '0' => try out.append(0),
            else => return error.Invalid,
        }
    }
    return out.toOwnedSlice();
}

fn parseTomlInt(raw: []const u8) !u32 {
    const text = std.mem.trim(u8, raw, " \t\r");
    if (text.len == 0) return error.Invalid;
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (c == '_') continue;
        if (!std.ascii.isDigit(c)) return error.Invalid;
        if (n >= buf.len) return error.Invalid;
        buf[n] = c;
        n += 1;
    }
    return std.fmt.parseInt(u32, buf[0..n], 10) catch error.Invalid;
}

const InlineField = struct { key: []const u8, raw: []const u8 };

fn parseInlineTable(alloc: std.mem.Allocator, raw: []const u8) ![]InlineField {
    const text = std.mem.trim(u8, raw, " \t\r");
    if (text.len < 2 or text[0] != '{' or text[text.len - 1] != '}') return error.Invalid;
    const body = text[1 .. text.len - 1];
    const parts = try splitTopLevel(alloc, body, ',');
    var fields = std.ArrayList(InlineField).init(alloc);
    for (parts) |part| {
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return error.Invalid;
        try fields.append(.{
            .key = std.mem.trim(u8, part[0..eq], " \t\r"),
            .raw = std.mem.trim(u8, part[eq + 1 ..], " \t\r"),
        });
    }
    return fields.toOwnedSlice();
}

fn findField(fields: []const InlineField, key: []const u8) ?[]const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return f.raw;
    return null;
}

// ===========================================================================
// Manifest parsing / validation
// ===========================================================================

const Section = enum { none, package, dependencies, zig_dependencies, compiler, unknown };

fn parseSection(name: []const u8) Section {
    if (std.mem.eql(u8, name, "package")) return .package;
    if (std.mem.eql(u8, name, "dependencies")) return .dependencies;
    if (std.mem.eql(u8, name, "zig-dependencies")) return .zig_dependencies;
    if (std.mem.eql(u8, name, "compiler")) return .compiler;
    return .unknown;
}

fn parseManifest(self: *Ctx, text: []const u8) !Manifest {
    var package = PackageInfo{};
    var deps = std.ArrayList(Dependency).init(self.alloc);
    var zig_deps = std.ArrayList(ZigDependency).init(self.alloc);
    var compiler = CompilerOptions{};
    var section: Section = .none;
    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return self.fail("z.pkg:{d}: malformed table header", .{line_no});
            section = parseSection(std.mem.trim(u8, line[1 .. line.len - 1], " \t\r"));
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse
            return self.fail("z.pkg:{d}: expected `key = value`", .{line_no});
        const key = std.mem.trim(u8, line[0..eq], " \t\r");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (key.len == 0) return self.fail("z.pkg:{d}: empty key", .{line_no});
        switch (section) {
            .package => {
                if (std.mem.eql(u8, key, "name")) {
                    package.name = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `package.name` must be a string", .{line_no});
                } else if (std.mem.eql(u8, key, "version")) {
                    package.version = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `package.version` must be a string", .{line_no});
                } else if (std.mem.eql(u8, key, "edition")) {
                    package.edition = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `package.edition` must be a string", .{line_no});
                } else if (std.mem.eql(u8, key, "description")) {
                    package.description = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `package.description` must be a string", .{line_no});
                } else if (std.mem.eql(u8, key, "license")) {
                    package.license = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `package.license` must be a string", .{line_no});
                } else {
                    // Unknown [package] key: ignored (preserved by add/remove).
                }
            },
            .dependencies => {
                if (val.len == 0 or val[0] != '{') {
                    return self.fail("z.pkg:{d}: dependency `{s}` must be an inline table `{{ path = \"...\" }}`", .{ line_no, key });
                }
                const fields = parseInlineTable(self.alloc, val) catch
                    return self.fail("z.pkg:{d}: malformed inline table for dependency `{s}`", .{ line_no, key });
                const dep_path = findField(fields, "path") orelse
                    return self.fail("z.pkg:{d}: dependency `{s}` is missing `path`", .{ line_no, key });
                const path = parseTomlString(self.alloc, dep_path) catch
                    return self.fail("z.pkg:{d}: dependency `{s}` path must be a string", .{ line_no, key });
                if (path.len == 0) return self.fail("z.pkg:{d}: dependency `{s}` path is empty", .{ line_no, key });
                if (std.fs.path.isAbsolute(path)) return self.fail("z.pkg:{d}: dependency `{s}` path must be relative (lock must be reproducible)", .{ line_no, key });
                var raw_req: []const u8 = "";
                var req: VersionReq = .any;
                if (findField(fields, "version")) |ver_raw| {
                    raw_req = parseTomlString(self.alloc, ver_raw) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` version must be a string", .{ line_no, key });
                    req = parseVersionReq(self.alloc, raw_req) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` has an invalid version constraint `{s}` (exact/^/~ only)", .{ line_no, key, raw_req });
                }
                for (deps.items) |existing| {
                    if (std.mem.eql(u8, existing.name, key)) return self.fail("z.pkg:{d}: duplicate dependency `{s}`", .{ line_no, key });
                }
                try deps.append(.{ .name = key, .path = path, .version_req = raw_req, .req = req });
            },
            .zig_dependencies => {
                if (val.len == 0 or val[0] != '{') {
                    return self.fail("z.pkg:{d}: zig dependency `{s}` must be an inline table", .{ line_no, key });
                }
                const fields = parseInlineTable(self.alloc, val) catch
                    return self.fail("z.pkg:{d}: malformed inline table for zig dependency `{s}`", .{ line_no, key });
                const url_raw = findField(fields, "url") orelse
                    return self.fail("z.pkg:{d}: zig dependency `{s}` is missing `url`", .{ line_no, key });
                const hash_raw = findField(fields, "hash") orelse
                    return self.fail("z.pkg:{d}: zig dependency `{s}` is missing `hash`", .{ line_no, key });
                const url = parseTomlString(self.alloc, url_raw) catch
                    return self.fail("z.pkg:{d}: zig dependency `{s}` url must be a string", .{ line_no, key });
                const hash = parseTomlString(self.alloc, hash_raw) catch
                    return self.fail("z.pkg:{d}: zig dependency `{s}` hash must be a string", .{ line_no, key });
                var level: ZigLevel = .A;
                if (findField(fields, "level")) |level_raw| {
                    const lvl = parseTomlString(self.alloc, level_raw) catch
                        return self.fail("z.pkg:{d}: zig dependency `{s}` level must be a string", .{ line_no, key });
                    if (std.mem.eql(u8, lvl, "A")) level = .A else if (std.mem.eql(u8, lvl, "B")) level = .B else return self.fail("z.pkg:{d}: zig dependency `{s}` level must be \"A\" or \"B\"", .{ line_no, key });
                }
                var reason: ?[]const u8 = null;
                if (findField(fields, "reason")) |reason_raw| {
                    reason = parseTomlString(self.alloc, reason_raw) catch
                        return self.fail("z.pkg:{d}: zig dependency `{s}` reason must be a string", .{ line_no, key });
                }
                if (level == .B and (reason == null or reason.?.len == 0)) {
                    return self.fail("z.pkg:{d}: zig dependency `{s}` level B requires a `reason`", .{ line_no, key });
                }
                try zig_deps.append(.{ .name = key, .url = url, .hash = hash, .level = level, .reason = reason });
            },
            .compiler => {
                if (std.mem.eql(u8, key, "monomorph_budget")) {
                    compiler.monomorph_budget = parseTomlInt(val) catch
                        return self.fail("z.pkg:{d}: `compiler.monomorph_budget` must be a non-negative integer", .{line_no});
                }
            },
            .none => return self.fail("z.pkg:{d}: `{s}` appears before any table header", .{ line_no, key }),
            .unknown => {},
        }
    }
    if (package.name.len == 0) return self.fail("z.pkg: missing `[package] name`", .{});
    if (!validPackageName(package.name)) {
        return self.fail("z.pkg: invalid package name `{s}` (must match [a-z][a-z0-9-]*)", .{package.name});
    }
    if (package.version.len == 0) return self.fail("z.pkg: missing `[package] version`", .{});
    _ = parseSemver(self.alloc, package.version) catch
        return self.fail("z.pkg: invalid SemVer version `{s}`", .{package.version});
    if (!std.mem.eql(u8, package.edition, KnownEdition)) {
        return self.fail("z.pkg: unknown edition `{s}` (known: {s})", .{ package.edition, KnownEdition });
    }
    return .{
        .package = package,
        .dependencies = try deps.toOwnedSlice(),
        .zig_dependencies = try zig_deps.toOwnedSlice(),
        .compiler = compiler,
    };
}

// ===========================================================================
// Manifest editing (`add` / `remove` edit dependency lines only)
// ===========================================================================

fn appendQuoted(out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append('"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice("\\\""),
        '\\' => try out.appendSlice("\\\\"),
        '\n' => try out.appendSlice("\\n"),
        '\t' => try out.appendSlice("\\t"),
        '\r' => try out.appendSlice("\\r"),
        else => try out.append(c),
    };
    try out.append('"');
}

fn dependencyLine(alloc: std.mem.Allocator, name: []const u8, path: []const u8, constraint: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    try out.appendSlice(name);
    try out.appendSlice(" = { path = ");
    try appendQuoted(&out, path);
    if (constraint.len != 0) {
        try out.appendSlice(", version = ");
        try appendQuoted(&out, constraint);
    }
    try out.appendSlice(" }");
    return out.toOwnedSlice();
}

fn splitLines(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines = std.ArrayList([]const u8).init(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(l);
    // `splitScalar` yields a trailing empty segment for text ending in `\n`;
    // drop it (the trailing newline is re-added by `renderLines`).
    if (text.len != 0 and text[text.len - 1] == '\n' and lines.items.len != 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }
    return lines.toOwnedSlice();
}

fn renderLines(alloc: std.mem.Allocator, lines: []const []const u8, trailing_newline: bool) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    for (lines, 0..) |line, i| {
        try out.appendSlice(line);
        if (i + 1 < lines.len or trailing_newline) try out.append('\n');
    }
    return out.toOwnedSlice();
}

fn lineKey(line: []const u8) ?[]const u8 {
    const stripped = std.mem.trim(u8, stripComment(line), " \t\r");
    if (stripped.len == 0 or stripped[0] == '[') return null;
    const eq = std.mem.indexOfScalar(u8, stripped, '=') orelse return null;
    return std.mem.trim(u8, stripped[0..eq], " \t\r");
}

const SectionRange = struct { header: usize, start: usize, end: usize };

fn findSection(lines: []const []const u8, name: []const u8) ?SectionRange {
    var i: usize = 0;
    while (i < lines.len) : (i += 1) {
        const stripped = std.mem.trim(u8, stripComment(lines[i]), " \t\r");
        if (stripped.len >= 2 and stripped[0] == '[' and stripped[stripped.len - 1] == ']') {
            const header = std.mem.trim(u8, stripped[1 .. stripped.len - 1], " \t\r");
            if (std.mem.eql(u8, header, name)) {
                var j = i + 1;
                while (j < lines.len) : (j += 1) {
                    const s2 = std.mem.trim(u8, stripComment(lines[j]), " \t\r");
                    if (s2.len >= 2 and s2[0] == '[' and s2[s2.len - 1] == ']') break;
                }
                return .{ .header = i, .start = i + 1, .end = j };
            }
        }
    }
    return null;
}

fn editManifestAdd(self: *Ctx, text: []const u8, name: []const u8, path: []const u8, constraint: []const u8) ![]const u8 {
    const lines = try splitLines(self.alloc, text);
    const new_line = try dependencyLine(self.alloc, name, path, constraint);
    var out = std.ArrayList([]const u8).init(self.alloc);
    if (findSection(lines, "dependencies")) |range| {
        var replaced = false;
        var i: usize = 0;
        while (i < lines.len) : (i += 1) {
            if (i >= range.start and i < range.end) {
                if (lineKey(lines[i])) |key| {
                    if (std.mem.eql(u8, key, name)) {
                        try out.append(new_line);
                        replaced = true;
                        continue;
                    }
                }
            }
            try out.append(lines[i]);
        }
        if (!replaced) {
            // Insert at the end of the [dependencies] section.
            var insert_at: usize = range.end;
            while (insert_at > range.start) : (insert_at -= 1) {
                if (std.mem.trim(u8, lines[insert_at - 1], " \t\r").len != 0) break;
            }
            try out.insert(insert_at, new_line);
        }
    } else {
        try out.appendSlice(lines);
        // Ensure a blank line before the new table when needed.
        if (out.items.len > 0 and std.mem.trim(u8, out.items[out.items.len - 1], " \t\r").len != 0) {
            try out.append("");
        }
        try out.append("[dependencies]");
        try out.append(new_line);
    }
    const trailing = text.len > 0 and text[text.len - 1] == '\n';
    return renderLines(self.alloc, out.items, trailing);
}

fn editManifestRemove(self: *Ctx, text: []const u8, name: []const u8) ![]const u8 {
    const lines = try splitLines(self.alloc, text);
    if (findSection(lines, "dependencies")) |range| {
        var out = std.ArrayList([]const u8).init(self.alloc);
        var removed = false;
        var i: usize = 0;
        while (i < lines.len) : (i += 1) {
            if (i >= range.start and i < range.end) {
                if (lineKey(lines[i])) |key| {
                    if (std.mem.eql(u8, key, name)) {
                        removed = true;
                        continue;
                    }
                }
            }
            try out.append(lines[i]);
        }
        if (!removed) return self.fail("dependency `{s}` not found in z.pkg", .{name});
        const trailing = text.len > 0 and text[text.len - 1] == '\n';
        return renderLines(self.alloc, out.items, trailing);
    }
    return self.fail("dependency `{s}` not found in z.pkg", .{name});
}

// ===========================================================================
// Tree hash (SHA-256 over sorted relative paths + contents)
// ===========================================================================

fn isExcludedPath(rel: []const u8) bool {
    if (std.mem.eql(u8, rel, "z.lock")) return true;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".git") or
            std.mem.eql(u8, part, "zig-out") or
            std.mem.eql(u8, part, ".zig-cache") or
            std.mem.eql(u8, part, "build")) return true;
    }
    return false;
}

fn sha256Hex(alloc: std.mem.Allocator, digest: [32]u8) ![]const u8 {
    const hex = "0123456789abcdef";
    var buf: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 0xf];
    }
    return alloc.dupe(u8, &buf);
}

/// Deterministic tree hash of `abs_dir`: SHA-256 over sorted relative paths and
/// file contents (`path\0content\0`). Excludes `.git`, `zig-out`, `.zig-cache`,
/// `build` and `z.lock`; ignores mtime/permissions (reproducible).
fn treeHash(self: *Ctx, abs_dir: []const u8) ![]const u8 {
    var dir = std.fs.openDirAbsolute(abs_dir, .{ .iterate = true }) catch
        return self.fail("cannot open package directory `{s}`", .{abs_dir});
    defer dir.close();
    var walker = dir.walk(self.alloc) catch return self.fail("cannot walk package directory `{s}`", .{abs_dir});
    defer walker.deinit();
    var paths = std.ArrayList([]const u8).init(self.alloc);
    while (walker.next() catch return self.fail("cannot walk package directory `{s}`", .{abs_dir})) |entry| {
        if (entry.kind != .file) continue; // symlinks: target content is M3
        const rel = try self.alloc.dupe(u8, entry.path);
        if (isExcludedPath(rel)) continue;
        try paths.append(rel);
    }
    // Deterministic order: byte-wise sort of relative paths.
    var i: usize = 1;
    while (i < paths.items.len) : (i += 1) {
        const cur = paths.items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur, paths.items[j - 1])) : (j -= 1) {
            paths.items[j] = paths.items[j - 1];
        }
        paths.items[j] = cur;
    }
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (paths.items) |rel| {
        const abs = try std.fs.path.join(self.alloc, &.{ abs_dir, rel });
        const content = std.fs.cwd().readFileAlloc(self.alloc, abs, 256 * 1024 * 1024) catch
            return self.fail("cannot read package file `{s}`", .{abs});
        hasher.update(rel);
        hasher.update(&[_]u8{0});
        hasher.update(content);
        hasher.update(&[_]u8{0});
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return sha256Hex(self.alloc, digest);
}

// ===========================================================================
// Lock file (z.lock)
// ===========================================================================

pub const LockPackage = struct {
    name: []const u8,
    version: []const u8,
    /// `path+<relative path exactly as written in the manifest>`.
    source: []const u8,
    sha256: []const u8,
    constraint: []const u8,
    /// Names of direct dependencies (sorted).
    dependencies: []const []const u8 = &.{},
};

/// `[zig-dependencies]` bookkeeping in the lock/SBOM (M2-8 does not download
/// them; see RFC-0008 §风险与诚实边界).
pub const ZigLockPackage = struct {
    name: []const u8,
    url: []const u8,
    hash: []const u8,
    level: ZigLevel = .A,
    reason: ?[]const u8 = null,
};

pub const Lock = struct {
    lock_version: u32 = lock_version,
    generator: []const u8 = generator,
    packages: []LockPackage = &.{},
    zig_packages: []ZigLockPackage = &.{},
};

const ResolvedDep = struct {
    name: []const u8,
    abs_root: []const u8,
    version: []const u8,
    source: []const u8,
    sha256: []const u8,
    /// Constraint from the first edge that introduced this package (every edge
    /// is still validated against the resolved version).
    constraint: []const u8,
    dependencies: []const []const u8,
};

const BuildState = struct {
    alloc: std.mem.Allocator,
    resolved: std.ArrayList(ResolvedDep),
    visiting: std.ArrayList([]const u8),
    zig_packages: std.ArrayList(ZigLockPackage),
};

fn addZigPackage(self: *Ctx, state: *BuildState, zd: ZigDependency) !void {
    for (state.zig_packages.items) |existing| {
        if (std.mem.eql(u8, existing.name, zd.name)) {
            if (!std.mem.eql(u8, existing.url, zd.url) or !std.mem.eql(u8, existing.hash, zd.hash) or existing.level != zd.level) {
                return self.fail("zig dependency `{s}` is declared twice with different url/hash/level", .{zd.name});
            }
            return;
        }
    }
    try state.zig_packages.append(.{ .name = zd.name, .url = zd.url, .hash = zd.hash, .level = zd.level, .reason = zd.reason });
}

fn findResolved(state: *BuildState, name: []const u8) ?ResolvedDep {
    for (state.resolved.items) |r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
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

fn readManifestDir(self: *Ctx, dir_abs: []const u8) !Manifest {
    const path = try std.fs.path.join(self.alloc, &.{ dir_abs, "z.pkg" });
    const text = std.fs.cwd().readFileAlloc(self.alloc, path, 16 * 1024 * 1024) catch
        return self.fail("cannot read `{s}`", .{path});
    return parseManifest(self, text);
}

/// Build the expected lock (manifest + transitive dependencies + tree hashes).
/// Also validates constraints, cycles, depth and duplicate names.
fn buildLock(self: *Ctx, root: []const u8) !Lock {
    const root_manifest = try readManifestDir(self, root);
    var state = BuildState{
        .alloc = self.alloc,
        .resolved = std.ArrayList(ResolvedDep).init(self.alloc),
        .visiting = std.ArrayList([]const u8).init(self.alloc),
        .zig_packages = std.ArrayList(ZigLockPackage).init(self.alloc),
    };
    for (root_manifest.zig_dependencies) |zd| try addZigPackage(self, &state, zd);
    for (root_manifest.dependencies) |dep| {
        try resolveDep(self, &state, root, dep, 1);
    }
    // Deterministic zig-dependency order.
    var zi: usize = 1;
    while (zi < state.zig_packages.items.len) : (zi += 1) {
        const cur = state.zig_packages.items[zi];
        var j = zi;
        while (j > 0 and std.mem.lessThan(u8, cur.name, state.zig_packages.items[j - 1].name)) : (j -= 1) {
            state.zig_packages.items[j] = state.zig_packages.items[j - 1];
        }
        state.zig_packages.items[j] = cur;
    }
    // Deterministic package order.
    var packages = std.ArrayList(LockPackage).init(self.alloc);
    var i: usize = 0;
    while (i < state.resolved.items.len) : (i += 1) {
        const r = state.resolved.items[i];
        try packages.append(.{
            .name = r.name,
            .version = r.version,
            .source = r.source,
            .sha256 = r.sha256,
            .constraint = r.constraint,
            .dependencies = r.dependencies,
        });
    }
    var p: usize = 1;
    while (p < packages.items.len) : (p += 1) {
        const cur = packages.items[p];
        var j = p;
        while (j > 0 and std.mem.lessThan(u8, cur.name, packages.items[j - 1].name)) : (j -= 1) {
            packages.items[j] = packages.items[j - 1];
        }
        packages.items[j] = cur;
    }
    return .{
        .lock_version = lock_version,
        .generator = generator,
        .packages = try packages.toOwnedSlice(),
        .zig_packages = try state.zig_packages.toOwnedSlice(),
    };
}

fn resolveDep(self: *Ctx, state: *BuildState, parent_root: []const u8, dep: Dependency, depth: usize) anyerror!void {
    if (depth > 64) return self.fail("dependency graph is deeper than 64 levels (at `{s}`)", .{dep.name});
    // Cycle detection on the current path.
    for (state.visiting.items) |active| {
        if (std.mem.eql(u8, active, dep.name)) {
            var buf = std.ArrayList(u8).init(self.alloc);
            try buf.appendSlice("circular dependency: ");
            for (state.visiting.items) |n| {
                try buf.appendSlice(n);
                try buf.appendSlice(" -> ");
            }
            try buf.appendSlice(dep.name);
            return self.fail("{s}", .{buf.items});
        }
    }
    // Already resolved (diamond dependency): must be the same package.
    if (findResolved(state, dep.name)) |existing| {
        const abs = std.fs.path.join(self.alloc, &.{ parent_root, dep.path }) catch return error.OutOfMemory;
        const real = std.fs.cwd().realpathAlloc(self.alloc, abs) catch
            return self.fail("dependency `{s}` directory not found: `{s}` (run `z pkg verify`)", .{ dep.name, abs });
        if (!std.mem.eql(u8, real, existing.abs_root)) {
            return self.fail("dependency name `{s}` resolves to two different directories (`{s}` and `{s}`)", .{ dep.name, existing.abs_root, real });
        }
        const v = parseSemver(self.alloc, existing.version) catch unreachable;
        if (!reqSatisfied(dep.req, v)) {
            return self.fail("dependency `{s}` version {s} does not satisfy constraint `{s}`", .{ dep.name, existing.version, dep.version_req });
        }
        return;
    }
    const abs = std.fs.path.join(self.alloc, &.{ parent_root, dep.path }) catch return error.OutOfMemory;
    const real = std.fs.cwd().realpathAlloc(self.alloc, abs) catch
        return self.fail("dependency `{s}` directory not found: `{s}`", .{ dep.name, abs });
    const manifest = readManifestDir(self, real) catch
        return self.fail("dependency `{s}` has no valid z.pkg at `{s}`", .{ dep.name, real });
    const dep_version = parseSemver(self.alloc, manifest.package.version) catch
        return self.fail("dependency `{s}` has invalid version `{s}`", .{ dep.name, manifest.package.version });
    if (!reqSatisfied(dep.req, dep_version)) {
        return self.fail("dependency `{s}` version {s} does not satisfy constraint `{s}`", .{ dep.name, manifest.package.version, dep.version_req });
    }
    for (manifest.zig_dependencies) |zd| try addZigPackage(self, state, zd);
    const hash = try treeHash(self, real);
    const source = try std.fmt.allocPrint(self.alloc, "path+{s}", .{dep.path});

    // Transitive dependencies (sorted for determinism).
    var child_names = std.ArrayList([]const u8).init(self.alloc);
    for (manifest.dependencies) |child| try child_names.append(try self.alloc.dupe(u8, child.name));
    sortStrings(child_names.items);

    try state.visiting.append(dep.name);
    defer _ = state.visiting.pop();
    var children = std.ArrayList(Dependency).init(self.alloc);
    for (manifest.dependencies) |child| try children.append(child);
    // deterministic traversal order
    var ci: usize = 1;
    while (ci < children.items.len) : (ci += 1) {
        const cur = children.items[ci];
        var j = ci;
        while (j > 0 and std.mem.lessThan(u8, cur.name, children.items[j - 1].name)) : (j -= 1) {
            children.items[j] = children.items[j - 1];
        }
        children.items[j] = cur;
    }
    for (children.items) |child| try resolveDep(self, state, real, child, depth + 1);

    try state.resolved.append(.{
        .name = dep.name,
        .abs_root = real,
        .version = manifest.package.version,
        .source = source,
        .sha256 = hash,
        .constraint = dep.version_req,
        .dependencies = try child_names.toOwnedSlice(),
    });
}

fn jsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => {
            if (c < 0x20) {
                try writer.print("\\u{x:0>4}", .{c});
            } else {
                try writer.writeByte(c);
            }
        },
    };
    try writer.writeByte('"');
}

fn lockToJson(self: *Ctx, lock: Lock) ![]u8 {
    var out = std.ArrayList(u8).init(self.alloc);
    const w = out.writer();
    try w.print("{{\n  \"lock_version\": {d},\n  \"generator\": ", .{lock.lock_version});
    try jsonString(w, lock.generator);
    try w.writeAll(",\n  \"packages\": [");
    for (lock.packages, 0..) |pkg, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("\n    {\n      \"name\": ");
        try jsonString(w, pkg.name);
        try w.writeAll(",\n      \"version\": ");
        try jsonString(w, pkg.version);
        try w.writeAll(",\n      \"source\": ");
        try jsonString(w, pkg.source);
        try w.writeAll(",\n      \"sha256\": ");
        try jsonString(w, pkg.sha256);
        try w.writeAll(",\n      \"constraint\": ");
        try jsonString(w, pkg.constraint);
        try w.writeAll(",\n      \"dependencies\": [");
        for (pkg.dependencies, 0..) |dep, di| {
            if (di != 0) try w.writeAll(", ");
            try jsonString(w, dep);
        }
        try w.writeAll("]\n    }");
    }
    if (lock.packages.len != 0) try w.writeAll("\n  ");
    try w.writeAll("]");
    if (lock.zig_packages.len != 0) {
        try w.writeAll(",\n  \"zig_packages\": [");
        for (lock.zig_packages, 0..) |zp, idx| {
            if (idx != 0) try w.writeAll(",");
            try w.writeAll("\n    {\n      \"name\": ");
            try jsonString(w, zp.name);
            try w.writeAll(",\n      \"url\": ");
            try jsonString(w, zp.url);
            try w.writeAll(",\n      \"hash\": ");
            try jsonString(w, zp.hash);
            try w.writeAll(",\n      \"level\": ");
            try jsonString(w, if (zp.level == .A) "A" else "B");
            if (zp.reason) |r| {
                try w.writeAll(",\n      \"reason\": ");
                try jsonString(w, r);
            }
            try w.writeAll("\n    }");
        }
        try w.writeAll("\n  ]");
    }
    try w.writeAll("\n}\n");
    return out.toOwnedSlice();
}

const LockJsonPackage = struct {
    name: []const u8,
    version: []const u8,
    source: []const u8,
    sha256: []const u8,
    constraint: []const u8 = "",
    dependencies: []const []const u8 = &.{},
};

const LockJsonZigPackage = struct {
    name: []const u8,
    url: []const u8,
    hash: []const u8,
    level: []const u8 = "A",
    reason: ?[]const u8 = null,
};

const LockJson = struct {
    lock_version: u32 = lock_version,
    generator: []const u8 = "",
    packages: []const LockJsonPackage = &.{},
    zig_packages: []const LockJsonZigPackage = &.{},
};

fn validHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn parseLock(self: *Ctx, text: []const u8) !Lock {
    const parsed = std.json.parseFromSlice(LockJson, self.alloc, text, .{ .ignore_unknown_fields = true }) catch
        return self.fail("invalid z.lock: not valid JSON (run `z pkg update`)", .{});
    defer parsed.deinit();
    const src = parsed.value;
    if (src.lock_version != lock_version) {
        return self.fail("unsupported z.lock version {d} (expected {d})", .{ src.lock_version, lock_version });
    }
    var packages = std.ArrayList(LockPackage).init(self.alloc);
    for (src.packages) |p| {
        if (!validPackageName(p.name)) return self.fail("invalid z.lock: bad package name `{s}`", .{p.name});
        if (!validHex64(p.sha256)) return self.fail("invalid z.lock: `{s}` has a malformed sha256", .{p.name});
        if (!std.mem.startsWith(u8, p.source, "path+")) {
            return self.fail("invalid z.lock: `{s}` source must be `path+...` (M2-8 is offline)", .{p.name});
        }
        var deps = std.ArrayList([]const u8).init(self.alloc);
        for (p.dependencies) |d| {
            if (!validPackageName(d)) return self.fail("invalid z.lock: `{s}` has a bad dependency name `{s}`", .{ p.name, d });
            try deps.append(try self.alloc.dupe(u8, d));
        }
        try packages.append(.{
            .name = try self.alloc.dupe(u8, p.name),
            .version = try self.alloc.dupe(u8, p.version),
            .source = try self.alloc.dupe(u8, p.source),
            .sha256 = try self.alloc.dupe(u8, p.sha256),
            .constraint = try self.alloc.dupe(u8, p.constraint),
            .dependencies = try deps.toOwnedSlice(),
        });
    }
    var p: usize = 1;
    while (p < packages.items.len) : (p += 1) {
        const cur = packages.items[p];
        var j = p;
        while (j > 0 and std.mem.lessThan(u8, cur.name, packages.items[j - 1].name)) : (j -= 1) {
            packages.items[j] = packages.items[j - 1];
        }
        packages.items[j] = cur;
    }
    for (packages.items, 0..) |pkg, idx| {
        if (idx > 0 and std.mem.eql(u8, packages.items[idx - 1].name, pkg.name)) {
            return self.fail("invalid z.lock: duplicate package `{s}`", .{pkg.name});
        }
    }
    var zig_packages = std.ArrayList(ZigLockPackage).init(self.alloc);
    for (src.zig_packages) |zp| {
        if (!validPackageName(zp.name)) return self.fail("invalid z.lock: bad zig dependency name `{s}`", .{zp.name});
        var level: ZigLevel = .A;
        if (std.mem.eql(u8, zp.level, "A")) {
            level = .A;
        } else if (std.mem.eql(u8, zp.level, "B")) {
            level = .B;
        } else {
            return self.fail("invalid z.lock: zig dependency `{s}` has bad level `{s}`", .{ zp.name, zp.level });
        }
        try zig_packages.append(.{
            .name = try self.alloc.dupe(u8, zp.name),
            .url = try self.alloc.dupe(u8, zp.url),
            .hash = try self.alloc.dupe(u8, zp.hash),
            .level = level,
            .reason = if (zp.reason) |r| try self.alloc.dupe(u8, r) else null,
        });
    }
    var zi: usize = 1;
    while (zi < zig_packages.items.len) : (zi += 1) {
        const cur = zig_packages.items[zi];
        var j = zi;
        while (j > 0 and std.mem.lessThan(u8, cur.name, zig_packages.items[j - 1].name)) : (j -= 1) {
            zig_packages.items[j] = zig_packages.items[j - 1];
        }
        zig_packages.items[j] = cur;
    }
    return .{
        .lock_version = src.lock_version,
        .generator = try self.alloc.dupe(u8, src.generator),
        .packages = try packages.toOwnedSlice(),
        .zig_packages = try zig_packages.toOwnedSlice(),
    };
}

fn strEq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn sameStringLists(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!strEq(x, y)) return false;
    return true;
}

fn zigPackagesEqual(a: ZigLockPackage, b: ZigLockPackage) bool {
    return strEq(a.name, b.name) and strEq(a.url, b.url) and strEq(a.hash, b.hash) and
        a.level == b.level and optStrEq(a.reason, b.reason);
}

fn optStrEq(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return strEq(a.?, b.?);
}

fn lockPackagesEqual(a: LockPackage, b: LockPackage) bool {
    return strEq(a.name, b.name) and strEq(a.version, b.version) and strEq(a.source, b.source) and
        strEq(a.sha256, b.sha256) and strEq(a.constraint, b.constraint) and
        sameStringLists(a.dependencies, b.dependencies);
}

/// Human-readable description of the first differences between the expected
/// lock (manifest + current content) and the committed one.
fn describeLockMismatch(self: *Ctx, expected: Lock, actual: Lock) ![]const u8 {
    var msg = std.ArrayList(u8).init(self.alloc);
    const w = msg.writer();
    var found: usize = 0;
    for (expected.packages) |e| {
        const a = blk: {
            for (actual.packages) |p| if (strEq(p.name, e.name)) break :blk p;
            try w.print("  - package `{s}` is missing from z.lock\n", .{e.name});
            found += 1;
            if (found >= 3) return msg.toOwnedSlice();
            break :blk null;
        };
        if (a == null) continue;
        if (!strEq(e.sha256, a.?.sha256)) {
            try w.print("  - package `{s}`: content hash mismatch (lock {s}.. != tree {s}..); run `z pkg update`\n", .{ e.name, a.?.sha256[0..12], e.sha256[0..12] });
            found += 1;
        } else if (!lockPackagesEqual(e, a.?)) {
            try w.print("  - package `{s}`: metadata mismatch (version/source/constraint/dependencies); run `z pkg update`\n", .{e.name});
            found += 1;
        }
        if (found >= 3) return msg.toOwnedSlice();
    }
    for (actual.packages) |a| {
        var present = false;
        for (expected.packages) |e| if (strEq(e.name, a.name)) {
            present = true;
        };
        if (!present) {
            try w.print("  - package `{s}` is stale in z.lock; run `z pkg update`\n", .{a.name});
            found += 1;
            if (found >= 3) break;
        }
    }
    for (expected.zig_packages) |e| {
        var mismatched = false;
        for (actual.zig_packages) |a| {
            if (strEq(e.name, a.name) and !zigPackagesEqual(e, a)) mismatched = true;
        }
        if (mismatched) {
            try w.print("  - zig dependency `{s}`: url/hash/level mismatch in z.lock; run `z pkg update`\n", .{e.name});
            found += 1;
        }
        if (found >= 3) break;
    }
    if (found == 0) try w.writeAll("  - z.lock is out of date; run `z pkg update`\n");
    return msg.toOwnedSlice();
}

const LockCheck = union(enum) {
    ok: Lock,
    missing_lock,
    stale: []const u8,
};

fn readLockFile(self: *Ctx, root: []const u8) !?Lock {
    const path = try std.fs.path.join(self.alloc, &.{ root, "z.lock" });
    const text = std.fs.cwd().readFileAlloc(self.alloc, path, 16 * 1024 * 1024) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return self.fail("cannot read `{s}`", .{path}),
    };
    return try parseLock(self, text);
}

fn checkLock(self: *Ctx, root: []const u8) !LockCheck {
    const expected = try buildLock(self, root);
    const actual = try readLockFile(self, root);
    if (actual == null) {
        // No dependencies => no lockfile is required (trivially verified).
        if (expected.packages.len == 0) return .{ .ok = expected };
        return .missing_lock;
    }
    const actual_lock = actual.?;
    var equal = expected.lock_version == actual_lock.lock_version and
        expected.packages.len == actual_lock.packages.len and
        expected.zig_packages.len == actual_lock.zig_packages.len;
    if (equal) {
        for (expected.packages, actual_lock.packages) |e, a| {
            if (!lockPackagesEqual(e, a)) {
                equal = false;
                break;
            }
        }
    }
    if (equal) {
        for (expected.zig_packages, actual_lock.zig_packages) |e, a| {
            if (!zigPackagesEqual(e, a)) {
                equal = false;
                break;
            }
        }
    }
    if (equal) return .{ .ok = expected };
    return .{ .stale = try describeLockMismatch(self, expected, actual_lock) };
}

fn writeFileAt(self: *Ctx, abs_path: []const u8, data: []const u8) !void {
    const f = std.fs.createFileAbsolute(abs_path, .{ .truncate = true }) catch
        return self.fail("cannot write `{s}`", .{abs_path});
    defer f.close();
    f.writeAll(data) catch return self.fail("cannot write `{s}`", .{abs_path});
}

fn writeLock(self: *Ctx, root: []const u8, lock: Lock) !void {
    const json = try lockToJson(self, lock);
    const path = try std.fs.path.join(self.alloc, &.{ root, "z.lock" });
    try writeFileAt(self, path, json);
}

// ===========================================================================
// Commands
// ===========================================================================

fn printUsage(self: *Ctx) !void {
    try self.printOut(
        \\z pkg — offline package manager (RFC-0008, M2-8)
        \\
        \\USAGE:
        \\    z pkg <command> [args]
        \\
        \\COMMANDS:
        \\    add <path> [--name N] [--version V]  add/update a path dependency
        \\    remove <name>                        remove a dependency
        \\    update                               re-resolve dependencies, rewrite z.lock
        \\    list                                 print the dependency tree
        \\    verify                               check manifest <-> z.lock <-> content hashes
        \\    audit                                verify + offline supply-chain report
        \\    sbom [-o <file>]                     CycloneDX-lite JSON (components + hashes)
        \\    publish --dry-run                    validate publishable content + print tree hash
        \\    help                                 show this help
        \\
        \\Offline (M2-8): registry operations (publish/yank/deprecate, vulnerability
        \\databases) exit 2 with an explicit "offline" error; see RFC-0008.
        \\
    , .{});
}

fn findProjectRootUp(alloc: std.mem.Allocator, start: []const u8) !?[]const u8 {
    var dir = std.fs.cwd().realpathAlloc(alloc, start) catch return null;
    // If `start` points at a file, use its directory.
    const stat = std.fs.cwd().statFile(dir) catch return null;
    if (stat.kind == .file) {
        const parent = std.fs.path.dirname(dir) orelse return null;
        dir = try alloc.dupe(u8, parent);
    }
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ dir, "z.pkg" });
        if (std.fs.accessAbsolute(candidate, .{})) |_| {
            return dir;
        } else |e| switch (e) {
            error.FileNotFound => {},
            else => return null,
        }
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = try alloc.dupe(u8, parent);
    }
}

fn requireProjectRoot(self: *Ctx) ![]const u8 {
    const cwd = std.fs.cwd().realpathAlloc(self.alloc, ".") catch
        return self.usageFail("cannot resolve current directory", .{});
    return findProjectRootUp(self.alloc, cwd) catch null orelse
        self.usageFail("not inside a Z project (no z.pkg found in this directory or its parents)", .{});
}

/// Resolve a user-supplied dependency path to (absolute root, manifest-relative
/// path as written). Absolute inputs are made relative to the project root so
/// that z.lock stays reproducible.
fn resolveDepPathArg(self: *Ctx, root: []const u8, cwd: []const u8, arg: []const u8) !struct { abs: []const u8, rel: []const u8 } {
    const abs = if (std.fs.path.isAbsolute(arg))
        try self.alloc.dupe(u8, arg)
    else
        try std.fs.path.join(self.alloc, &.{ cwd, arg });
    const real = std.fs.cwd().realpathAlloc(self.alloc, abs) catch
        return self.fail("dependency path not found: `{s}`", .{arg});
    const rel = std.fs.path.relative(self.alloc, root, real) catch
        return self.fail("cannot compute a relative path from the project root to `{s}`", .{arg});
    if (rel.len == 0 or std.fs.path.isAbsolute(rel)) {
        return self.fail("dependency path `{s}` cannot be represented as a relative path", .{arg});
    }
    return .{ .abs = real, .rel = rel };
}

fn cmdAdd(self: *Ctx, root: []const u8, cwd: []const u8, args: []const []const u8) anyerror!u8 {
    var path_arg: ?[]const u8 = null;
    var name_flag: ?[]const u8 = null;
    var version_flag: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--name")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--name` requires a value", .{});
            name_flag = args[i];
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--version` requires a value", .{});
            version_flag = args[i];
        } else if (arg.len > 0 and arg[0] == '-') {
            return self.usageFail("unknown option `{s}` for `z pkg add`", .{arg});
        } else if (path_arg == null) {
            path_arg = arg;
        } else {
            return self.usageFail("unexpected argument `{s}` for `z pkg add`", .{arg});
        }
    }
    const path_arg_v = path_arg orelse return self.usageFail("`z pkg add` requires a dependency path", .{});
    const resolved = try resolveDepPathArg(self, root, cwd, path_arg_v);
    const target = try readManifestDir(self, resolved.abs);
    const name = name_flag orelse target.package.name;
    if (!validPackageName(name)) return self.fail("invalid dependency name `{s}`", .{name});
    const target_version = parseSemver(self.alloc, target.package.version) catch
        return self.fail("dependency `{s}` has invalid version `{s}`", .{ name, target.package.version });
    var constraint: []const u8 = "";
    if (version_flag) |v| {
        const req = parseVersionReq(self.alloc, v) catch
            return self.fail("invalid version constraint `{s}` (exact/^/~ only)", .{v});
        if (!reqSatisfied(req, target_version)) {
            return self.fail("target version {s} does not satisfy constraint `{s}`", .{ target.package.version, v });
        }
        constraint = v;
    } else {
        constraint = try std.fmt.allocPrint(self.alloc, "^{s}", .{target.package.version});
    }
    const manifest_path = try std.fs.path.join(self.alloc, &.{ root, "z.pkg" });
    const old_text = std.fs.cwd().readFileAlloc(self.alloc, manifest_path, 16 * 1024 * 1024) catch
        return self.fail("cannot read `{s}`", .{manifest_path});
    const new_text = try editManifestAdd(self, old_text, name, resolved.rel, constraint);
    try writeFileAt(self, manifest_path, new_text);
    const lock = buildLock(self, root) catch |e| {
        // Roll back the manifest edit when the dependency graph is invalid.
        writeFileAt(self, manifest_path, old_text) catch {};
        return e;
    };
    try writeLock(self, root, lock);
    try self.printOut("added {s} {s} (path+{s})\n", .{ name, constraint, resolved.rel });
    return 0;
}

fn cmdRemove(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    if (args.len != 1 or (args[0].len > 0 and args[0][0] == '-')) {
        return self.usageFail("usage: z pkg remove <name>", .{});
    }
    const name = args[0];
    const manifest_path = try std.fs.path.join(self.alloc, &.{ root, "z.pkg" });
    const old_text = std.fs.cwd().readFileAlloc(self.alloc, manifest_path, 16 * 1024 * 1024) catch
        return self.fail("cannot read `{s}`", .{manifest_path});
    const new_text = try editManifestRemove(self, old_text, name);
    try writeFileAt(self, manifest_path, new_text);
    const lock = buildLock(self, root) catch |e| {
        writeFileAt(self, manifest_path, old_text) catch {};
        return e;
    };
    try writeLock(self, root, lock);
    try self.printOut("removed {s}\n", .{name});
    return 0;
}

fn cmdUpdate(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    if (args.len != 0) return self.usageFail("usage: z pkg update", .{});
    const lock = try buildLock(self, root);
    try writeLock(self, root, lock);
    try self.printOut("updated z.lock ({d} package(s))\n", .{lock.packages.len});
    return 0;
}

fn printDepTree(self: *Ctx, lock: Lock, manifest_deps: []const Dependency) !void {
    for (manifest_deps, 0..) |dep, idx| {
        const last = idx + 1 == manifest_deps.len;
        const pkg = blk: {
            for (lock.packages) |p| if (std.mem.eql(u8, p.name, dep.name)) break :blk p;
            break :blk null;
        };
        const prefix = if (last) "  \\- " else "  |- ";
        if (pkg) |p| {
            try self.printOut("{s}{s} {s} {s} sha256:{s} {s}\n", .{
                prefix, p.name, p.version, p.source, p.sha256[0..12], if (p.constraint.len == 0) "*" else p.constraint,
            });
            try printDepsOf(self, lock, p.dependencies, 2);
        } else {
            try self.printOut("{s}{s} (missing from z.lock)\n", .{ prefix, dep.name });
        }
    }
}

fn printDepsOf(self: *Ctx, lock: Lock, deps: []const []const u8, depth: usize) !void {
    for (deps, 0..) |name, idx| {
        var pad = std.ArrayList(u8).init(self.alloc);
        var k: usize = 0;
        while (k < depth) : (k += 1) try pad.appendSlice("  ");
        const last = idx + 1 == deps.len;
        const prefix = if (last) "\\- " else "|- ";
        var found = false;
        for (lock.packages) |p| {
            if (std.mem.eql(u8, p.name, name)) {
                found = true;
                try self.printOut("{s}{s}{s} {s} {s} sha256:{s}\n", .{ pad.items, prefix, p.name, p.version, p.source, p.sha256[0..12] });
                try printDepsOf(self, lock, p.dependencies, depth + 1);
                break;
            }
        }
        if (!found) try self.printOut("{s}{s}{s} (missing from z.lock)\n", .{ pad.items, prefix, name });
    }
}

fn cmdList(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    if (args.len != 0) return self.usageFail("usage: z pkg list", .{});
    const manifest = try readManifestDir(self, root);
    const lock = if (try readLockFile(self, root)) |l| l else try buildLock(self, root);
    try self.printOut("{s} {s} (project)\n", .{ manifest.package.name, manifest.package.version });
    try printDepTree(self, lock, manifest.dependencies);
    if (lock.zig_packages.len != 0) {
        try self.printOut("  zig-dependencies (bookkeeping only, not downloaded):\n", .{});
        for (lock.zig_packages) |zp| {
            try self.printOut("  - {s} (level {s}) {s} hash:{s}\n", .{ zp.name, if (zp.level == .A) "A" else "B", zp.url, zp.hash });
        }
    }
    return 0;
}

fn verifyOrReport(self: *Ctx, root: []const u8) anyerror!?Lock {
    const check = try checkLock(self, root);
    switch (check) {
        .ok => |lock| return lock,
        .missing_lock => {
            try self.printErr("z.lock is missing (run `z pkg update`)\n", .{});
            return null;
        },
        .stale => |msg| {
            try self.printErr("z.lock is inconsistent with z.pkg/content:\n{s}", .{msg});
            return null;
        },
    }
}

fn cmdVerify(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    if (args.len != 0) return self.usageFail("usage: z pkg verify", .{});
    const lock = try verifyOrReport(self, root) orelse return 1;
    try self.printOut("verify: ok ({d} package(s))\n", .{lock.packages.len});
    return 0;
}

fn cmdAudit(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    if (args.len != 0) return self.usageFail("usage: z pkg audit", .{});
    const lock = try verifyOrReport(self, root) orelse return 1;
    try self.printOut("audit: supply-chain report ({d} package(s))\n", .{lock.packages.len});
    for (lock.packages) |p| {
        try self.printOut("  - {s} {s} {s} sha256:{s}\n", .{ p.name, p.version, p.source, p.sha256 });
    }
    for (lock.zig_packages) |zp| {
        try self.printOut("  - {s} (zig dependency, level {s}) {s} hash:{s}\n", .{ zp.name, if (zp.level == .A) "A" else "B", zp.url, zp.hash });
    }
    try self.printOut("offline: vulnerability database unavailable; no network scan performed (RFC-0008; M3)\n", .{});
    return 0;
}

fn sbomToJson(self: *Ctx, manifest: Manifest, lock: Lock) ![]u8 {
    var out = std.ArrayList(u8).init(self.alloc);
    const w = out.writer();
    try w.writeAll("{\n  \"bomFormat\": \"CycloneDX\",\n  \"specVersion\": \"1.4\",\n  \"version\": 1,\n  \"metadata\": {\n    \"component\": {\n      \"type\": \"application\",\n      \"name\": ");
    try jsonString(w, manifest.package.name);
    try w.writeAll(",\n      \"version\": ");
    try jsonString(w, manifest.package.version);
    try w.writeAll("\n    }\n  },\n  \"components\": [");
    for (lock.packages, 0..) |p, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("\n    {\n      \"type\": \"library\",\n      \"name\": ");
        try jsonString(w, p.name);
        try w.writeAll(",\n      \"version\": ");
        try jsonString(w, p.version);
        try w.writeAll(",\n      \"hashes\": [\n        { \"alg\": \"SHA-256\", \"content\": ");
        try jsonString(w, p.sha256);
        try w.writeAll(" }\n      ],\n      \"properties\": [\n        { \"name\": \"z:source\", \"value\": ");
        try jsonString(w, p.source);
        try w.writeAll(" },\n        { \"name\": \"z:constraint\", \"value\": ");
        try jsonString(w, p.constraint);
        try w.writeAll(" }\n      ]\n    }");
    }
    for (lock.zig_packages, 0..) |zp, idx| {
        if (lock.packages.len != 0 or idx != 0) try w.writeAll(",");
        try w.writeAll("\n    {\n      \"type\": \"library\",\n      \"name\": ");
        try jsonString(w, zp.name);
        try w.writeAll(",\n      \"hashes\": [\n        { \"alg\": \"SHA-256\", \"content\": ");
        const raw_hash = if (std.mem.startsWith(u8, zp.hash, "sha256-")) zp.hash[7..] else zp.hash;
        try jsonString(w, raw_hash);
        try w.writeAll(" }\n      ],\n      \"properties\": [\n        { \"name\": \"z:source\", \"value\": ");
        try jsonString(w, zp.url);
        try w.writeAll(" },\n        { \"name\": \"z:level\", \"value\": ");
        try jsonString(w, if (zp.level == .A) "A" else "B");
        try w.writeAll(" }");
        if (zp.reason) |r| {
            try w.writeAll(",\n        { \"name\": \"z:reason\", \"value\": ");
            try jsonString(w, r);
            try w.writeAll(" }");
        }
        try w.writeAll("\n      ]\n    }");
    }
    if (lock.packages.len + lock.zig_packages.len != 0) try w.writeAll("\n  ");
    try w.writeAll("]\n}\n");
    return out.toOwnedSlice();
}

fn cmdSbom(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    var out_file: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-o") or std.mem.eql(u8, args[i], "--output")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`-o` requires a file path", .{});
            out_file = args[i];
        } else {
            return self.usageFail("unknown argument `{s}` for `z pkg sbom`", .{args[i]});
        }
    }
    const manifest = try readManifestDir(self, root);
    const lock = try verifyOrReport(self, root) orelse return 1;
    const json = try sbomToJson(self, manifest, lock);
    if (out_file) |path| {
        const abs = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(self.alloc, &.{ root, path });
        try writeFileAt(self, abs, json);
        try self.printOut("sbom: wrote {s} ({d} component(s))\n", .{ path, lock.packages.len + lock.zig_packages.len });
    } else {
        try self.printOut("{s}", .{json});
    }
    return 0;
}

fn cmdPublish(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    var dry_run = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else {
            return self.usageFail("unknown argument `{s}` for `z pkg publish` (only --dry-run is supported offline)", .{arg});
        }
    }
    if (!dry_run) {
        try self.printErr("offline: publishing to a registry is not supported in M2-8; use `z pkg publish --dry-run` (RFC-0008; M3)\n", .{});
        return 2;
    }
    const manifest = try readManifestDir(self, root);
    const hash = try treeHash(self, root);
    try self.printOut("publish --dry-run: {s} {s}\n", .{ manifest.package.name, manifest.package.version });
    try self.printOut("  edition: {s}\n", .{manifest.package.edition});
    try self.printOut("  sha256:  {s}\n", .{hash});
    return 0;
}

fn cmdOffline(self: *Ctx, command: []const u8) !u8 {
    return self.offline(command);
}

// ===========================================================================
// Entry points: `z pkg <command>` and `dependencyRoots`
// ===========================================================================

fn dispatch(self: *Ctx, args: []const []const u8) anyerror!u8 {
    if (args.len == 0) {
        try printUsage(self);
        return 2;
    }
    const cmd = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try printUsage(self);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "yank")) return cmdOffline(self, "yank");
    if (std.mem.eql(u8, cmd, "deprecate") or std.mem.eql(u8, cmd, "un-yank") or std.mem.eql(u8, cmd, "undeprecate")) {
        return cmdOffline(self, cmd);
    }
    const root = try requireProjectRoot(self);
    const cwd = std.fs.cwd().realpathAlloc(self.alloc, ".") catch return self.usageFail("cannot resolve current directory", .{});
    if (std.mem.eql(u8, cmd, "add")) return cmdAdd(self, root, cwd, rest);
    if (std.mem.eql(u8, cmd, "remove")) return cmdRemove(self, root, rest);
    if (std.mem.eql(u8, cmd, "update")) return cmdUpdate(self, root, rest);
    if (std.mem.eql(u8, cmd, "list")) return cmdList(self, root, rest);
    if (std.mem.eql(u8, cmd, "verify")) return cmdVerify(self, root, rest);
    if (std.mem.eql(u8, cmd, "audit")) return cmdAudit(self, root, rest);
    if (std.mem.eql(u8, cmd, "sbom")) return cmdSbom(self, root, rest);
    if (std.mem.eql(u8, cmd, "publish")) return cmdPublish(self, root, rest);
    if (std.mem.eql(u8, cmd, "add-zig") or std.mem.eql(u8, cmd, "remove-zig")) {
        return cmdOffline(self, "zig-dependency download");
    }
    return self.usageFail("unknown command `{s}` (try `z pkg help`)", .{cmd});
}

/// Run `z pkg <args...>` and return the process exit code.
pub fn run(alloc: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    // `any()` needs a stable address: keep local copies of the writers alive
    // for the duration of the call (writers are cheap value types).
    var out_writer = stdout;
    var err_writer = stderr;
    var ctx = Ctx.init(alloc, out_writer.any(), err_writer.any());
    return dispatch(&ctx, args) catch |e| switch (e) {
        error.Usage => blk: {
            if (ctx.err_msg) |msg| ctx.printErr("z pkg: {s}\n", .{msg}) catch {};
            ctx.printErr("try `z pkg help` for usage\n", .{}) catch {};
            break :blk 2;
        },
        error.PkgFailed => blk: {
            if (ctx.err_msg) |msg| ctx.printErr("z pkg: {s}\n", .{msg}) catch {};
            break :blk 1;
        },
        error.OutOfMemory => blk: {
            ctx.printErr("z pkg: out of memory\n", .{}) catch {};
            break :blk 1;
        },
        else => blk: {
            ctx.printErr("z pkg: {s}\n", .{@errorName(e)}) catch {};
            break :blk 1;
        },
    };
}

/// Resolve dependency roots for `import <pkg>.<module>` resolution.
///
/// Project root discovery walks up from `project_dir` looking for `z.pkg`; no
/// manifest means "no package dependencies" (empty slice). When the manifest
/// declares dependencies, `z.lock` must exist and be consistent with both the
/// manifest and the current dependency content (tree hashes). No network.
pub fn dependencyRoots(alloc: std.mem.Allocator, project_dir: []const u8) ![]DepRoot {
    var ctx = Ctx.silent(alloc);
    const root = findProjectRootUp(alloc, project_dir) catch null orelse return try alloc.alloc(DepRoot, 0);
    const manifest = readManifestDir(&ctx, root) catch return error.ManifestInvalid;
    if (manifest.dependencies.len == 0) return try alloc.alloc(DepRoot, 0);
    const check = checkLock(&ctx, root) catch |e| switch (e) {
        error.PkgFailed => return error.LockStale,
        else => return e,
    };
    switch (check) {
        .ok => {},
        .missing_lock => return error.LockMissing,
        .stale => return error.LockStale,
    }
    var deps = std.ArrayList(DepRoot).init(alloc);
    for (manifest.dependencies) |dep| {
        const abs = try std.fs.path.join(alloc, &.{ root, dep.path });
        const real = std.fs.cwd().realpathAlloc(alloc, abs) catch return error.LockStale;
        try deps.append(.{ .name = try alloc.dupe(u8, dep.name), .root = real });
    }
    // Deterministic order by name.
    var i: usize = 1;
    while (i < deps.items.len) : (i += 1) {
        const cur = deps.items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur.name, deps.items[j - 1].name)) : (j -= 1) {
            deps.items[j] = deps.items[j - 1];
        }
        deps.items[j] = cur;
    }
    return deps.toOwnedSlice();
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const Captured = struct {
    alloc: std.mem.Allocator,
    out_buf: std.ArrayList(u8),
    err_buf: std.ArrayList(u8),
    out_w: std.ArrayList(u8).Writer,
    err_w: std.ArrayList(u8).Writer,
    ctx: Ctx,

    fn init(alloc: std.mem.Allocator) !*Captured {
        const self = try alloc.create(Captured);
        self.* = .{
            .alloc = alloc,
            .out_buf = std.ArrayList(u8).init(alloc),
            .err_buf = std.ArrayList(u8).init(alloc),
            .out_w = undefined,
            .err_w = undefined,
            .ctx = undefined,
        };
        self.out_w = self.out_buf.writer();
        self.err_w = self.err_buf.writer();
        self.ctx = .{ .alloc = alloc, .out = self.out_w.any(), .err = self.err_w.any(), .err_msg = null };
        return self;
    }

    fn reset(self: *Captured) void {
        self.out_buf.clearRetainingCapacity();
        self.err_buf.clearRetainingCapacity();
    }
};

/// Run a command and compare the CLI-equivalent exit code (errors map like
/// `run()` does: Usage -> 2, PkgFailed -> 1).
fn expectExit(result: anyerror!u8, want: u8) !void {
    const code = result catch |e| switch (e) {
        error.Usage => 2,
        error.PkgFailed => 1,
        else => return e,
    };
    try std.testing.expectEqual(want, code);
}

fn writeRel(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |d| try tmp.dir.makePath(d);
    _ = alloc;
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn readRel(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel: []const u8) ![]const u8 {
    return tmp.dir.readFileAlloc(alloc, rel, 16 * 1024 * 1024);
}

fn absOf(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    if (rel.len == 0) return root;
    return std.fs.path.join(alloc, &.{ root, rel });
}

fn writePackage(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, rel_dir: []const u8, name: []const u8, ver: []const u8, deps_inline: []const u8) !void {
    var text = std.ArrayList(u8).init(alloc);
    try text.writer().print(
        "[package]\nname = \"{s}\"\nversion = \"{s}\"\nedition = \"z2026\"\n",
        .{ name, ver },
    );
    if (deps_inline.len != 0) {
        try text.appendSlice("\n[dependencies]\n");
        try text.appendSlice(deps_inline);
        try text.append('\n');
    }
    try writeRel(tmp, alloc, try std.fs.path.join(alloc, &.{ rel_dir, "z.pkg" }), text.items);
    try writeRel(tmp, alloc, try std.fs.path.join(alloc, &.{ rel_dir, "src/mod.z" }), "pub fn value() -> i32 {\n    return 1;\n}\n");
}

/// Create `app` depending on `mylib` (path ../mylib) with a valid z.lock.
fn makeAppWithDep(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, constraint: []const u8) !struct { app: []const u8, lib: []const u8 } {
    try writePackage(tmp, alloc, "mylib", "mylib", "0.1.0", "");
    const dep_line = try std.fmt.allocPrint(alloc, "mylib = {{ path = \"../mylib\", version = \"{s}\" }}\n", .{constraint});
    try writePackage(tmp, alloc, "app", "app", "0.1.0", dep_line);
    const app = try absOf(tmp, alloc, "app");
    const lib = try absOf(tmp, alloc, "mylib");
    var cap = try Captured.init(alloc);
    _ = try cmdUpdate(&cap.ctx, app, &.{});
    return .{ .app = app, .lib = lib };
}

// ---- SemVer ---------------------------------------------------------------

test "pkg: semver parse/compare/constraints" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v1 = try parseSemver(a, "1.2.3");
    const v2 = try parseSemver(a, "1.2.4");
    try testing.expectEqual(std.math.Order.lt, compareSemver(v1, v2));
    try testing.expectEqual(std.math.Order.eq, compareSemver(try parseSemver(a, "1.2.3"), v1));
    try testing.expectEqual(std.math.Order.gt, compareSemver(try parseSemver(a, "2.0.0"), v1));
    try testing.expectEqual(std.math.Order.gt, compareSemver(try parseSemver(a, "1.2.3"), try parseSemver(a, "1.2.3-alpha.1")));
    try testing.expectEqual(std.math.Order.lt, compareSemver(try parseSemver(a, "1.2.3-alpha.1"), try parseSemver(a, "1.2.3-alpha.2")));
    try testing.expectEqual(std.math.Order.lt, compareSemver(try parseSemver(a, "1.2.3-alpha"), try parseSemver(a, "1.2.3")));

    // exact
    const exact = try parseVersionReq(a, "1.2.3");
    try testing.expect(reqSatisfied(exact, try parseSemver(a, "1.2.3")));
    try testing.expect(!reqSatisfied(exact, try parseSemver(a, "1.2.4")));
    // caret
    const caret = try parseVersionReq(a, "^1.2.3");
    try testing.expect(reqSatisfied(caret, try parseSemver(a, "1.9.9")));
    try testing.expect(!reqSatisfied(caret, try parseSemver(a, "2.0.0")));
    try testing.expect(!reqSatisfied(caret, try parseSemver(a, "1.2.2")));
    const caret0 = try parseVersionReq(a, "^0.2.3");
    try testing.expect(reqSatisfied(caret0, try parseSemver(a, "0.2.9")));
    try testing.expect(!reqSatisfied(caret0, try parseSemver(a, "0.3.0")));
    const caret00 = try parseVersionReq(a, "^0.0.3");
    try testing.expect(reqSatisfied(caret00, try parseSemver(a, "0.0.3")));
    try testing.expect(!reqSatisfied(caret00, try parseSemver(a, "0.0.4")));
    // tilde
    const tilde = try parseVersionReq(a, "~1.2.3");
    try testing.expect(reqSatisfied(tilde, try parseSemver(a, "1.2.9")));
    try testing.expect(!reqSatisfied(tilde, try parseSemver(a, "1.3.0")));
    // any
    try testing.expect(reqSatisfied(.any, try parseSemver(a, "9.9.9")));
}

test "pkg: invalid semver and constraints are rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad_versions = [_][]const u8{ "", "1.2", "1.2.3.4", "01.2.3", "1.2.3-", "1.2.03", "v1.2.3", "1.2.x" };
    for (bad_versions) |v| {
        try testing.expectError(error.Invalid, parseSemver(a, v));
    }
    const bad_reqs = [_][]const u8{ ">=1.2.3", "<=1.2.3", "=1.2.3", "1.2", "^", "~x" };
    for (bad_reqs) |r| {
        try testing.expectError(error.Invalid, parseVersionReq(a, r));
    }
    // Valid ones still accepted.
    _ = try parseVersionReq(a, "*");
    _ = try parseVersionReq(a, "^0.1.0");
    _ = try parseVersionReq(a, "~2.3.4");
}

// ---- Manifest -------------------------------------------------------------

test "pkg: manifest parses full TOML subset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cap = try Captured.init(a);
    const text =
        \\# manifest
        \\[package]
        \\name = "app"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\description = "demo app"
        \\license = "MIT"
        \\
        \\[dependencies]
        \\mylib = { path = "../mylib", version = "^0.1.0" }
        \\other = { path = "../other" }
        \\
        \\[zig-dependencies]
        \\somezig = { url = "https://example.invalid/x.tar.gz", hash = "sha256-abc", level = "A" }
        \\bee = { url = "file:///x", hash = "sha256-def", level = "B", reason = "needed for SIMD" }
        \\
        \\[compiler]
        \\monomorph_budget = 128
        \\
        \\[unknown-section]
        \\whatever = "ignored"
        \\
    ;
    const m = try parseManifest(&cap.ctx, text);
    try testing.expectEqualStrings("app", m.package.name);
    try testing.expectEqualStrings("0.1.0", m.package.version);
    try testing.expectEqualStrings("MIT", m.package.license.?);
    try testing.expectEqual(@as(usize, 2), m.dependencies.len);
    try testing.expectEqualStrings("mylib", m.dependencies[0].name);
    try testing.expectEqualStrings("../mylib", m.dependencies[0].path);
    try testing.expectEqualStrings("^0.1.0", m.dependencies[0].version_req);
    try testing.expectEqualStrings("", m.dependencies[1].version_req);
    try testing.expectEqual(@as(usize, 2), m.zig_dependencies.len);
    try testing.expectEqual(ZigLevel.A, m.zig_dependencies[0].level);
    try testing.expectEqual(ZigLevel.B, m.zig_dependencies[1].level);
    try testing.expectEqualStrings("needed for SIMD", m.zig_dependencies[1].reason.?);
    try testing.expectEqual(@as(?u32, 128), m.compiler.monomorph_budget);
}

test "pkg: invalid manifests report clear errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        // bad name
        "[package]\nname = \"App\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n",
        // bad version
        "[package]\nname = \"app\"\nversion = \"1.0\"\nedition = \"z2026\"\n",
        // unknown edition
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z9999\"\n",
        // missing name
        "[package]\nversion = \"0.1.0\"\nedition = \"z2026\"\n",
        // missing dependency path
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n[dependencies]\nx = { version = \"^0.1.0\" }\n",
        // absolute dependency path
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n[dependencies]\nx = { path = \"/tmp/x\", version = \"^0.1.0\" }\n",
        // unsupported constraint operator
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n[dependencies]\nx = { path = \"../x\", version = \">=0.1.0\" }\n",
        // level B zig dependency without reason
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n[zig-dependencies]\nz = { url = \"u\", hash = \"h\", level = \"B\" }\n",
        // duplicate dependency
        "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"z2026\"\n[dependencies]\nx = { path = \"../x\" }\nx = { path = \"../y\" }\n",
    };
    for (bad) |text| {
        var cap = try Captured.init(a);
        try testing.expectError(error.PkgFailed, parseManifest(&cap.ctx, text));
        try testing.expect(cap.ctx.err_msg != null);
    }
}

test "pkg: add/remove edit only dependency lines and keep unknown sections" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "mylib", "mylib", "0.1.0", "");
    try writeRel(&tmp, a, "app/z.pkg",
        \\# app manifest
        \\[package]
        \\name = "app"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
        \\[build]
        \\compiler = "src/main.zig"
        \\
    );
    try writeRel(&tmp, a, "app/src/main.z", "fn main() -> !void {}\n");
    const app = try absOf(&tmp, a, "app");
    var cap = try Captured.init(a);
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{"../mylib"}), 0);
    const after_add = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, after_add, "[build]") != null);
    try testing.expect(std.mem.indexOf(u8, after_add, "compiler = \"src/main.zig\"") != null);
    try testing.expect(std.mem.indexOf(u8, after_add, "mylib = { path = \"../mylib\", version = \"^0.1.0\" }") != null);
    // Idempotent re-add keeps a single dependency line.
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{"../mylib"}), 0);
    const after_readd = try readRel(&tmp, a, "app/z.pkg");
    const occurrences = std.mem.count(u8, after_readd, "mylib = {");
    try testing.expectEqual(@as(usize, 1), occurrences);
    // remove
    try expectExit(cmdRemove(&cap.ctx, app, &.{"mylib"}), 0);
    const after_remove = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, after_remove, "mylib") == null);
    try testing.expect(std.mem.indexOf(u8, after_remove, "[build]") != null);
    // removing a missing dependency is a user error (exit 1)
    try expectExit(cmdRemove(&cap.ctx, app, &.{"mylib"}), 1);
}

// ---- Tree hash ------------------------------------------------------------

test "pkg: tree hash is deterministic and excludes build/lock files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "p", "p", "0.1.0", "");
    try writeRel(&tmp, a, "p/README.md", "hello\n");
    const p = try absOf(&tmp, a, "p");
    var ctx = Ctx.silent(a);
    const h1 = try treeHash(&ctx, p);
    const h2 = try treeHash(&ctx, p);
    try testing.expectEqualStrings(h1, h2);
    try testing.expectEqual(@as(usize, 64), h1.len);
    // Excluded files/dirs do not change the hash.
    try writeRel(&tmp, a, "p/.git/HEAD", "ref");
    try writeRel(&tmp, a, "p/zig-out/bin/x", "bin");
    try writeRel(&tmp, a, "p/.zig-cache/tmp", "tmp");
    try writeRel(&tmp, a, "p/build/out.c", "c");
    try writeRel(&tmp, a, "p/z.lock", "{}");
    try testing.expectEqualStrings(h1, try treeHash(&ctx, p));
    // Content changes do change the hash.
    try writeRel(&tmp, a, "p/README.md", "hello!\n");
    const h3 = try treeHash(&ctx, p);
    try testing.expect(!std.mem.eql(u8, h1, h3));
}

// ---- Lock ---------------------------------------------------------------

test "pkg: lock build/serialize/parse roundtrip is deterministic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    var ctx = Ctx.silent(a);
    const lock = try buildLock(&ctx, fixture.app);
    try testing.expectEqual(@as(usize, 1), lock.packages.len);
    try testing.expectEqualStrings("mylib", lock.packages[0].name);
    try testing.expectEqualStrings("0.1.0", lock.packages[0].version);
    try testing.expectEqualStrings("path+../mylib", lock.packages[0].source);
    try testing.expectEqualStrings("^0.1.0", lock.packages[0].constraint);
    try testing.expectEqual(@as(usize, 64), lock.packages[0].sha256.len);
    const json1 = try lockToJson(&ctx, lock);
    const json2 = try lockToJson(&ctx, lock);
    try testing.expectEqualStrings(json1, json2);
    try testing.expect(std.mem.indexOf(u8, json1, "\"lock_version\": 1") != null);
    try testing.expect(std.mem.indexOf(u8, json1, "\"generator\": \"z " ++ version ++ "\"") != null);
    const parsed = try parseLock(&ctx, json1);
    try testing.expectEqual(@as(usize, 1), parsed.packages.len);
    try testing.expectEqualStrings(lock.packages[0].sha256, parsed.packages[0].sha256);
    try testing.expectEqualStrings(lock.packages[0].source, parsed.packages[0].source);
    const json3 = try lockToJson(&ctx, parsed);
    try testing.expectEqualStrings(json1, json3);
}

test "pkg: transitive dependencies, cycle detection, constraint mismatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // app -> lib -> base
    try writePackage(&tmp, a, "base", "base", "1.0.0", "");
    try writePackage(&tmp, a, "lib", "lib", "0.2.0", "base = { path = \"../base\", version = \"^1.0.0\" }\n");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "lib = { path = \"../lib\", version = \"^0.2.0\" }\n");
    const app = try absOf(&tmp, a, "app");
    var cap = try Captured.init(a);
    try expectExit(cmdUpdate(&cap.ctx, app, &.{}), 0);
    var ctx = Ctx.silent(a);
    const lock = try buildLock(&ctx, app);
    try testing.expectEqual(@as(usize, 2), lock.packages.len);
    try testing.expectEqualStrings("base", lock.packages[0].name);
    try testing.expectEqualStrings("lib", lock.packages[1].name);
    try testing.expectEqual(@as(usize, 1), lock.packages[1].dependencies.len);
    try testing.expectEqualStrings("base", lock.packages[1].dependencies[0]);

    // Cycle: app -> a -> b -> a
    try writePackage(&tmp, a, "cyc-app", "cyc-app", "0.1.0", "ca = { path = \"../ca\", version = \"^0.1.0\" }\n");
    try writePackage(&tmp, a, "ca", "ca", "0.1.0", "cb = { path = \"../cb\", version = \"^0.1.0\" }\n");
    try writePackage(&tmp, a, "cb", "cb", "0.1.0", "ca = { path = \"../ca\", version = \"^0.1.0\" }\n");
    const cyc_app = try absOf(&tmp, a, "cyc-app");
    var cap2 = try Captured.init(a);
    try expectExit(cmdUpdate(&cap2.ctx, cyc_app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap2.ctx.err_msg.?, "circular dependency") != null);

    // Constraint mismatch: app wants ^0.1.0 but lib is 0.2.0.
    try writePackage(&tmp, a, "app2", "app2", "0.1.0", "lib = { path = \"../lib\", version = \"^0.1.0\" }\n");
    const app2 = try absOf(&tmp, a, "app2");
    var cap3 = try Captured.init(a);
    try expectExit(cmdUpdate(&cap3.ctx, app2, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap3.ctx.err_msg.?, "does not satisfy") != null);
}

test "pkg: verify success/failure scenarios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    var cap = try Captured.init(a);

    // verify ok
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "verify: ok") != null);

    // Dependency content changed -> hash mismatch.
    try writeRel(&tmp, a, "mylib/src/mod.z", "pub fn value() -> i32 {\n    return 2;\n}\n");
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "hash mismatch") != null);
    try expectExit(cmdUpdate(&cap.ctx, fixture.app, &.{}), 0);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 0);

    // Manifest changed without updating the lock -> stale metadata.
    const app_pkg = try readRel(&tmp, a, "app/z.pkg");
    // Add a second dependency by editing the manifest text directly.
    var text = std.ArrayList(u8).init(a);
    try text.appendSlice(app_pkg);
    try text.appendSlice("base = { path = \"../base\", version = \"^1.0.0\" }\n");
    try writeRel(&tmp, a, "app/z.pkg", text.items);
    try writePackage(&tmp, a, "base", "base", "1.0.0", "");
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "missing from z.lock") != null);
    cap.reset();
    try expectExit(cmdUpdate(&cap.ctx, fixture.app, &.{}), 0);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 0);

    // Missing dependency directory.
    std.fs.deleteTreeAbsolute(fixture.lib) catch {};
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, fixture.app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "not found") != null);
}

test "pkg: verify with no dependencies needs no lock (repo CI gate)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "solo", "solo", "0.1.0", "");
    const solo = try absOf(&tmp, a, "solo");
    var cap = try Captured.init(a);
    try expectExit(cmdVerify(&cap.ctx, solo, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "0 package(s)") != null);
}

test "pkg: add/update/remove workflow writes a valid lock" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "mylib", "mylib", "0.1.0", "");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");
    var cap = try Captured.init(a);
    // no dependencies and no lock -> trivially verified (repo CI gate)
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    // add
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{"../mylib"}), 0);
    const lock_text = try readRel(&tmp, a, "app/z.lock");
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"name\": \"mylib\"") != null);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    // list
    cap.reset();
    try expectExit(cmdList(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "mylib 0.1.0 path+../mylib sha256:") != null);
    // remove
    cap.reset();
    try expectExit(cmdRemove(&cap.ctx, app, &.{"mylib"}), 0);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
}

test "pkg: add with --version and absolute path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "mylib", "mylib", "0.1.0", "");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");
    const lib = try absOf(&tmp, a, "mylib");
    var cap = try Captured.init(a);
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ lib, "--version", "^0.1.0" }), 0);
    const text = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, text, "mylib = { path = \"../mylib\", version = \"^0.1.0\" }") != null);
    // Constraint that the target cannot satisfy is rejected before editing.
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ lib, "--version", "^2.0.0" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "does not satisfy") != null);
}

// ---- SBOM / audit / publish / offline -------------------------------------

test "pkg: add --name aliases a dependency for import resolution" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "realpkg", "realpkg", "0.1.0", "");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");
    const lib = try absOf(&tmp, a, "realpkg");
    var cap = try Captured.init(a);
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ lib, "--name", "alias" }), 0);
    const manifest_text = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest_text, "alias = { path = \"../realpkg\", version = \"^0.1.0\" }") != null);
    const lock_text = try readRel(&tmp, a, "app/z.lock");
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"name\": \"alias\"") != null);
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    const roots = try dependencyRoots(a, app);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings("alias", roots[0].name);
}

test "pkg: sbom emits CycloneDX-lite JSON with hashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    var cap = try Captured.init(a);
    cap.reset();
    try expectExit(cmdSbom(&cap.ctx, fixture.app, &.{ "-o", "sbom.json" }), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "sbom: wrote sbom.json") != null);
    const json = try readRel(&tmp, a, "app/sbom.json");
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    try testing.expectEqualStrings("CycloneDX", root.object.get("bomFormat").?.string);
    const components = root.object.get("components").?.array;
    try testing.expectEqual(@as(usize, 1), components.items.len);
    const comp = components.items[0].object;
    try testing.expectEqualStrings("mylib", comp.get("name").?.string);
    const hashes = comp.get("hashes").?.array;
    try testing.expectEqualStrings("SHA-256", hashes.items[0].object.get("alg").?.string);
    try testing.expectEqual(@as(usize, 64), hashes.items[0].object.get("content").?.string.len);
}

test "pkg: audit verifies and reports the offline vulnerability DB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    var cap = try Captured.init(a);
    cap.reset();
    try expectExit(cmdAudit(&cap.ctx, fixture.app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "offline: vulnerability database unavailable") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "mylib 0.1.0 path+../mylib sha256:") != null);
    // Audit fails when the lock is stale.
    try writeRel(&tmp, a, "mylib/src/mod.z", "pub fn value() -> i32 {\n    return 9;\n}\n");
    cap.reset();
    try expectExit(cmdAudit(&cap.ctx, fixture.app, &.{}), 1);
}

test "pkg: publish --dry-run prints tree hash; real publish is offline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "pkg", "pkg", "0.1.0", "");
    const root = try absOf(&tmp, a, "pkg");
    var cap = try Captured.init(a);
    cap.reset();
    try expectExit(cmdPublish(&cap.ctx, root, &.{"--dry-run"}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "publish --dry-run: pkg 0.1.0") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "sha256:  ") != null);
    cap.reset();
    try expectExit(cmdPublish(&cap.ctx, root, &.{}), 2);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "offline: publishing") != null);
}

test "pkg: yank/deprecate are explicit offline errors (exit 2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf = std.ArrayList(u8).init(a);
    var err_buf = std.ArrayList(u8).init(a);
    const out_w = out_buf.writer();
    const err_w = err_buf.writer();
    var ctx = Ctx{ .alloc = a, .out = out_w.any(), .err = err_w.any() };
    const code = try dispatch(&ctx, &.{ "yank", "mylib", "0.1.0" });
    try testing.expectEqual(@as(u8, 2), code);
    try testing.expect(std.mem.indexOf(u8, err_buf.items, "offline: yank") != null);
    err_buf.clearRetainingCapacity();
    const code2 = try dispatch(&ctx, &.{ "deprecate", "mylib", "0.1.0" });
    try testing.expectEqual(@as(u8, 2), code2);
    try testing.expect(std.mem.indexOf(u8, err_buf.items, "offline: deprecate") != null);
}

// ---- dependencyRoots / run() ----------------------------------------------

test "pkg: dependencyRoots resolves path dependencies via manifest+lock" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    const roots = try dependencyRoots(a, fixture.app);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings("mylib", roots[0].name);
    const want = try std.fs.cwd().realpathAlloc(a, fixture.lib);
    try testing.expectEqualStrings(want, roots[0].root);

    // No manifest at all -> no dependencies (not an error).
    try tmp.dir.makePath("no_manifest");
    const empty_dir = try absOf(&tmp, a, "no_manifest");
    const none = try dependencyRoots(a, empty_dir);
    try testing.expectEqual(@as(usize, 0), none.len);

    // Missing lock -> LockMissing.
    try std.fs.deleteFileAbsolute(try std.fs.path.join(a, &.{ fixture.app, "z.lock" }));
    try testing.expectError(error.LockMissing, dependencyRoots(a, fixture.app));

    // Stale lock (content changed) -> LockStale.
    var cap = try Captured.init(a);
    try expectExit(cmdUpdate(&cap.ctx, fixture.app, &.{}), 0);
    try writeRel(&tmp, a, "mylib/src/mod.z", "pub fn value() -> i32 {\n    return 7;\n}\n");
    try testing.expectError(error.LockStale, dependencyRoots(a, fixture.app));
}

test "pkg: run() resolves the project from cwd and maps exit codes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try makeAppWithDep(&tmp, a, "^0.1.0");
    const original_cwd = try std.fs.cwd().realpathAlloc(a, ".");
    defer std.process.changeCurDir(original_cwd) catch {};
    try std.process.changeCurDir(fixture.app);
    var out_buf = std.ArrayList(u8).init(a);
    var err_buf = std.ArrayList(u8).init(a);
    const out_w = out_buf.writer();
    const err_w = err_buf.writer();
    try testing.expectEqual(@as(u8, 0), try run(a, &.{"verify"}, out_w, err_w));
    try testing.expect(std.mem.indexOf(u8, out_buf.items, "verify: ok") != null);
    err_buf.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 2), try run(a, &.{ "yank", "mylib" }, out_w, err_w));
    try testing.expect(std.mem.indexOf(u8, err_buf.items, "offline: yank") != null);
    err_buf.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 1), try run(a, &.{ "remove", "does-not-exist" }, out_w, err_w));
    try testing.expect(std.mem.indexOf(u8, err_buf.items, "not found") != null);
}

test "pkg: verify reports a missing z.lock for declared dependencies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(&tmp, a, "mylib", "mylib", "0.1.0", "");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "mylib = { path = \"../mylib\", version = \"^0.1.0\" }\n");
    const app = try absOf(&tmp, a, "app");
    var cap = try Captured.init(a);
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "z.lock is missing") != null);
    // `update` creates it and verify then passes.
    try expectExit(cmdUpdate(&cap.ctx, app, &.{}), 0);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
}

test "pkg: dependency depth limit is enforced (64 levels)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var i: usize = 0;
    while (i <= 66) : (i += 1) {
        const dir = try std.fmt.allocPrint(a, "chain/p{d}", .{i});
        const name = try std.fmt.allocPrint(a, "p{d}", .{i});
        const deps = if (i == 66) "" else try std.fmt.allocPrint(a, "p{d} = {{ path = \"../p{d}\", version = \"^0.1.0\" }}\n", .{ i + 1, i + 1 });
        try writePackage(&tmp, a, dir, name, "0.1.0", deps);
    }
    const root = try absOf(&tmp, a, "chain/p0");
    var cap = try Captured.init(a);
    try expectExit(cmdUpdate(&cap.ctx, root, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "deeper than 64") != null);
}

test "pkg: zig-dependencies are recorded in lock/SBOM but never downloaded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeRel(&tmp, a, "app/z.pkg",
        \\[package]
        \\name = "app"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
        \\[zig-dependencies]
        \\somesimd = { url = "https://example.invalid/somesimd.tar.gz", hash = "sha256-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", level = "A" }
        \\bee = { url = "file:///bee", hash = "sha256-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", level = "B", reason = "needed for SIMD backend" }
        \\
    );
    try writeRel(&tmp, a, "app/src/main.z", "fn main() -> !void {}\n");
    const app = try absOf(&tmp, a, "app");
    var cap = try Captured.init(a);
    try expectExit(cmdUpdate(&cap.ctx, app, &.{}), 0);
    const lock_text = try readRel(&tmp, a, "app/z.lock");
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"zig_packages\"") != null);
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"name\": \"somesimd\"") != null);
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"level\": \"B\"") != null);
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"reason\": \"needed for SIMD backend\"") != null);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    // SBOM records both zig components (no download happened).
    cap.reset();
    try expectExit(cmdSbom(&cap.ctx, app, &.{ "-o", "sbom.json" }), 0);
    const sbom = try readRel(&tmp, a, "app/sbom.json");
    const parsed = try std.json.parseFromSlice(std.json.Value, a, sbom, .{});
    defer parsed.deinit();
    const components = parsed.value.object.get("components").?.array;
    try testing.expectEqual(@as(usize, 2), components.items.len);
    // audit mentions zig dependencies.
    cap.reset();
    try expectExit(cmdAudit(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "zig dependency, level A") != null);
    // Hash change in the manifest -> verify becomes stale, update fixes it.
    const text = try readRel(&tmp, a, "app/z.pkg");
    const mutated = try std.mem.replaceOwned(u8, a, text, "sha256-aaaa", "sha256-cccc");
    try writeRel(&tmp, a, "app/z.pkg", mutated);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 1);
    try testing.expect(std.mem.indexOf(u8, cap.err_buf.items, "zig dependency") != null);
    cap.reset();
    try expectExit(cmdUpdate(&cap.ctx, app, &.{}), 0);
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
}
