//! `z pkg` — package manager (RFC-0008, §13).
//!
//! OWNER: tooling teammate. This module owns manifest/lockfile parsing,
//! version resolution, SBOM/publish helpers and the `z pkg` subcommand CLI.
//!
//! API contract used by the Lead (main.zig) and backend (pipeline imports):
//!   pub fn run(alloc, args_after_pkg, stdout, stderr) !u8
//!   pub fn dependencyRoots(alloc, project_dir) ![]DepRoot
//!
//! M2-8 offline mode remains the default: path dependencies, deterministic
//! lockfile, verify/audit/sbom, `publish --dry-run`. Network operations are
//! explicit opt-ins (`--registry`); publish without it and the vulnerability DB
//! stay explicit "offline: ..." errors (exit 2).
//!
//! M2-23 adds an **explicitly opt-in** plain-HTTP registry (TLS is M3):
//!   registry protocol
//!     GET  <registry>/index/<name>              -> {"name","versions":[...]}
//!     GET  <registry>/packages/<name>/<version> -> package document
//!     PUT  <registry>/packages/<name>/<version> <- package document (Bearer token)
//!   commands
//!     z pkg publish --registry URL [--token T|--no-auth] [--key FILE]
//!     z pkg add --registry URL <name>[@ver] [--version req] [--token T|--no-auth] [--trust-key HEX]
//!     z pkg update [--token T|--no-auth] [--trust-key HEX]   (re-resolves registry deps)
//!     z pkg keygen [--out DIR]                     (ed25519 seed 0600 + hex pubkey)
//!     z pkg yank --registry URL [--token T|--no-auth] <name>[@ver] [--undo]
//!     z pkg deprecate --registry URL [--token T|--no-auth] <name>[@ver] --message TEXT
//!   package document
//!     { "name", "version", "edition", "manifest",
//!       "files": [ {"path","sha256","content_b64"} ],
//!       "dependencies": [...], "signature"?: hex, "pubkey"?: hex }
//!   signature
//!     ed25519 over SHA-256("z-pkg-v1\0" name "\0" version "\0" edition "\0"
//!     + sorted path "\0" sha256_hex "\n" per file). Trusted keys come from
//!     `z.pkg [trust] keys = ["<hex>", ...]`; `--trust-key` is persisted there.
//!   cache
//!     $Z_PKG_CACHE (default $HOME/.cache/z/pkg)/<sha256(registry)[0..12]>/
//!     <name>-<version>/  (extracted z.pkg+src/** plus `.z-registry.json`)
//!   M2-26 yank/deprecate metadata
//!     POST /packages/<n>/<v>/yank       {"yanked": true|false}   (Bearer token)
//!     POST /packages/<n>/<v>/deprecate  {"message": "..."}       (Bearer token)
//!     GET /index/<n> versions are objects `{version, yanked?, deprecated?}`;
//!     legacy plain-string version arrays are still accepted (=> not yanked).
//!     Policy: yanked versions are never selected by add/update; an exact
//!     `name@1.2.3` hit on a yanked version fails with an explicit error; a
//!     range whose matches are all yanked fails and says so. Deprecated
//!     versions are usable; their message + yanked state are cached in
//!     `.z-registry.json` and shown as warnings by `list`/`audit` (never a
//!     verify failure).
//!   M3-32 private registry auth
//!     token sources (highest wins): `--token` > env `Z_PKG_TOKEN` >
//!     `z.pkg [registry] token_env` (value is an env var name);
//!     write operations (publish/yank/deprecate) require a token, reads may be
//!     anonymous; `--no-auth` forces anonymous reads (and is a clear error on
//!     writes). Tokens are validated (non-empty, <= 512 bytes, no CR/LF to
//!     prevent header injection) before `Authorization: Bearer <token>` is
//!     emitted.
//!   bounds: 10s HTTP timeout, 16 MiB response/file/package payload,
//!     4096 files, path traversal rejected; http:// only (https => M3 error).
//!
//! Manifest format: TOML subset — table headers, `key = value`, basic strings,
//! integers, inline tables `{ k = v }` and `#` comments; arrays of strings are
//! accepted for `[trust] keys` (multi-line strings are still M3). Unknown sections/keys are ignored when reading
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
//! Registry packages additionally carry
//! `"source": "registry+http://host:port"`, `"signature_status"` and `"pubkey"`.
//!
//! Tree hash: SHA-256 over sorted relative file paths + contents
//! (`path\0content\0` per file); excludes `.git`, `zig-out`, `.zig-cache`,
//! `build`, `z.lock` and registry cache `.z-registry.json`. `publish --dry-run`
//! hashes only the publishable set (`z.pkg` + `src/**`).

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
    /// Path dependency: relative path exactly as written (`../x` allowed).
    path: ?[]const u8 = null,
    /// Registry dependency: base URL (`http://host:port`, TLS is M3).
    registry: ?[]const u8 = null,
    /// Pinned version for a registry dependency (written by `z pkg add/update`).
    resolved: ?[]const u8 = null,
    /// Raw constraint text (`^0.1.0`, `1.2.3`, `~1.2.3`, or "" for any).
    version_req: []const u8 = "",
    req: VersionReq = .any,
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

/// `[registry]` manifest table (M3-32 private registry auth).
pub const RegistryConfig = struct {
    /// Environment variable name holding the registry bearer token.
    token_env: ?[]const u8 = null,
};

pub const Manifest = struct {
    package: PackageInfo = .{},
    dependencies: []const Dependency = &.{},
    zig_dependencies: []const ZigDependency = &.{},
    compiler: CompilerOptions = .{},
    registry: RegistryConfig = .{},
    /// Trusted ed25519 public keys (hex) for registry signature verification.
    trust_keys: []const []const u8 = &.{},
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

/// Parse a TOML array of strings (`["a", "b"]`); other element types are
/// rejected (the M2-8 TOML subset only needs string arrays for trust keys).
fn parseTomlStringArray(alloc: std.mem.Allocator, raw: []const u8) ![][]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r");
    if (text.len < 2 or text[0] != '[' or text[text.len - 1] != ']') return error.Invalid;
    const body = text[1 .. text.len - 1];
    const parts = try splitTopLevel(alloc, body, ',');
    var out = std.ArrayList([]const u8).init(alloc);
    for (parts) |part| {
        if (part.len == 0) continue;
        try out.append(try parseTomlString(alloc, part));
    }
    return out.toOwnedSlice();
}

fn validateRegistryUrl(self: *Ctx, url: []const u8, line_no: u32, dep: []const u8) !void {
    if (std.mem.startsWith(u8, url, "https://")) {
        return self.fail("z.pkg:{d}: dependency `{s}` uses https but TLS is not implemented (M3); use plain http:// for M2-23", .{ line_no, dep });
    }
    if (!std.mem.startsWith(u8, url, "http://")) {
        return self.fail("z.pkg:{d}: dependency `{s}` registry URL must start with http://", .{ line_no, dep });
    }
    if (url.len == 7) return self.fail("z.pkg:{d}: dependency `{s}` registry URL has no host", .{ line_no, dep });
}

fn findField(fields: []const InlineField, key: []const u8) ?[]const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return f.raw;
    return null;
}

// ===========================================================================
// Manifest parsing / validation
// ===========================================================================

const Section = enum { none, package, dependencies, zig_dependencies, compiler, registry, trust, unknown };

fn parseSection(name: []const u8) Section {
    if (std.mem.eql(u8, name, "package")) return .package;
    if (std.mem.eql(u8, name, "dependencies")) return .dependencies;
    if (std.mem.eql(u8, name, "zig-dependencies")) return .zig_dependencies;
    if (std.mem.eql(u8, name, "compiler")) return .compiler;
    if (std.mem.eql(u8, name, "registry")) return .registry;
    if (std.mem.eql(u8, name, "trust")) return .trust;
    return .unknown;
}

fn parseManifest(self: *Ctx, text: []const u8) !Manifest {
    var package = PackageInfo{};
    var deps = std.ArrayList(Dependency).init(self.alloc);
    var zig_deps = std.ArrayList(ZigDependency).init(self.alloc);
    var compiler = CompilerOptions{};
    var registry_cfg = RegistryConfig{};
    var trust_keys = std.ArrayList([]const u8).init(self.alloc);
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
                var dep = Dependency{ .name = key };
                if (findField(fields, "path")) |dep_path| {
                    const path = parseTomlString(self.alloc, dep_path) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` path must be a string", .{ line_no, key });
                    if (path.len == 0) return self.fail("z.pkg:{d}: dependency `{s}` path is empty", .{ line_no, key });
                    if (std.fs.path.isAbsolute(path)) return self.fail("z.pkg:{d}: dependency `{s}` path must be relative (lock must be reproducible)", .{ line_no, key });
                    dep.path = path;
                }
                if (findField(fields, "registry")) |reg_raw| {
                    const url = parseTomlString(self.alloc, reg_raw) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` registry must be a string", .{ line_no, key });
                    if (dep.path != null) return self.fail("z.pkg:{d}: dependency `{s}` cannot have both `path` and `registry`", .{ line_no, key });
                    try validateRegistryUrl(self, url, line_no, key);
                    dep.registry = url;
                }
                if (dep.path == null and dep.registry == null) {
                    return self.fail("z.pkg:{d}: dependency `{s}` needs `path` (local) or `registry` (network)", .{ line_no, key });
                }
                if (findField(fields, "version")) |ver_raw| {
                    dep.version_req = parseTomlString(self.alloc, ver_raw) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` version must be a string", .{ line_no, key });
                    dep.req = parseVersionReq(self.alloc, dep.version_req) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` has an invalid version constraint `{s}` (exact/^/~ only)", .{ line_no, key, dep.version_req });
                }
                if (findField(fields, "resolved")) |res_raw| {
                    if (dep.registry == null) return self.fail("z.pkg:{d}: `resolved` is only valid for registry dependencies", .{line_no});
                    const resolved = parseTomlString(self.alloc, res_raw) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` resolved version must be a string", .{ line_no, key });
                    _ = parseSemver(self.alloc, resolved) catch
                        return self.fail("z.pkg:{d}: dependency `{s}` resolved version `{s}` is not SemVer", .{ line_no, key, resolved });
                    dep.resolved = resolved;
                }
                for (deps.items) |existing| {
                    if (std.mem.eql(u8, existing.name, key)) return self.fail("z.pkg:{d}: duplicate dependency `{s}`", .{ line_no, key });
                }
                try deps.append(dep);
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
            .trust => {
                if (std.mem.eql(u8, key, "keys")) {
                    const arr = parseTomlStringArray(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `trust.keys` must be an array of strings", .{line_no});
                    for (arr) |k| {
                        if (!validHex64(k)) return self.fail("z.pkg:{d}: trusted key must be 64 hex chars (ed25519 public key)", .{line_no});
                        try trust_keys.append(k);
                    }
                }
            },
            .compiler => {
                if (std.mem.eql(u8, key, "monomorph_budget")) {
                    compiler.monomorph_budget = parseTomlInt(val) catch
                        return self.fail("z.pkg:{d}: `compiler.monomorph_budget` must be a non-negative integer", .{line_no});
                }
            },
            .registry => {
                if (std.mem.eql(u8, key, "token_env")) {
                    const name = parseTomlString(self.alloc, val) catch
                        return self.fail("z.pkg:{d}: `registry.token_env` must be a string", .{line_no});
                    if (name.len == 0) return self.fail("z.pkg:{d}: `registry.token_env` is empty", .{line_no});
                    for (name) |c| {
                        if (!((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_')) {
                            return self.fail("z.pkg:{d}: `registry.token_env` must be an environment variable name", .{line_no});
                        }
                    }
                    registry_cfg.token_env = name;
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
        .registry = registry_cfg,
        .trust_keys = try trust_keys.toOwnedSlice(),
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

fn registryDependencyLine(self: *Ctx, name: []const u8, registry: []const u8, constraint: []const u8, resolved: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(self.alloc);
    try out.appendSlice(name);
    try out.appendSlice(" = { registry = ");
    try appendQuoted(&out, registry);
    if (constraint.len != 0) {
        try out.appendSlice(", version = ");
        try appendQuoted(&out, constraint);
    }
    try out.appendSlice(", resolved = ");
    try appendQuoted(&out, resolved);
    try out.appendSlice(" }");
    return out.toOwnedSlice();
}

/// Upsert `name = ...` inside `[dependencies]`, preserving every other line.
fn editManifestUpsert(self: *Ctx, text: []const u8, name: []const u8, new_line: []const u8) ![]const u8 {
    const lines = try splitLines(self.alloc, text);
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

fn editManifestAdd(self: *Ctx, text: []const u8, name: []const u8, path: []const u8, constraint: []const u8) ![]const u8 {
    const new_line = try dependencyLine(self.alloc, name, path, constraint);
    return editManifestUpsert(self, text, name, new_line);
}

fn editManifestTrustKeys(self: *Ctx, text: []const u8, keys: []const []const u8) ![]const u8 {
    if (keys.len == 0) return text;
    // Render the merged key list as a TOML string array.
    var list = std.ArrayList(u8).init(self.alloc);
    try list.append('[');
    var seen = std.ArrayList([]const u8).init(self.alloc);
    for (keys) |k| {
        var dup = false;
        for (seen.items) |e| if (std.mem.eql(u8, e, k)) {
            dup = true;
        };
        if (dup) continue;
        try seen.append(k);
        if (seen.items.len > 1) try list.appendSlice(", ");
        try appendQuoted(&list, k);
    }
    try list.append(']');
    const new_line = try std.fmt.allocPrint(self.alloc, "keys = {s}", .{list.items});

    const lines = try splitLines(self.alloc, text);
    var out = std.ArrayList([]const u8).init(self.alloc);
    if (findSection(lines, "trust")) |range| {
        var replaced = false;
        var i: usize = 0;
        while (i < lines.len) : (i += 1) {
            if (i >= range.start and i < range.end) {
                if (lineKey(lines[i])) |key| {
                    if (std.mem.eql(u8, key, "keys")) {
                        try out.append(new_line);
                        replaced = true;
                        continue;
                    }
                }
            }
            try out.append(lines[i]);
        }
        if (!replaced) {
            var insert_at: usize = range.end;
            while (insert_at > range.start) : (insert_at -= 1) {
                if (std.mem.trim(u8, lines[insert_at - 1], " \t\r").len != 0) break;
            }
            try out.insert(insert_at, new_line);
        }
    } else {
        try out.appendSlice(lines);
        if (out.items.len > 0 and std.mem.trim(u8, out.items[out.items.len - 1], " \t\r").len != 0) {
            try out.append("");
        }
        try out.append("[trust]");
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
    // Registry cache metadata is bookkeeping, not package content.
    if (std.mem.eql(u8, rel, cache_meta_file)) return true;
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
    /// `path+<relative path>` or `registry+<base url>`.
    source: []const u8,
    sha256: []const u8,
    constraint: []const u8,
    /// Names of direct dependencies (sorted).
    dependencies: []const []const u8 = &.{},
    /// Registry packages only: `verified` | `signed` | `unsigned`.
    signature_status: ?[]const u8 = null,
    /// Registry packages only: signing public key (hex) when signed.
    pubkey: ?[]const u8 = null,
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
    signature_status: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
};

const BuildState = struct {
    alloc: std.mem.Allocator,
    resolved: std.ArrayList(ResolvedDep),
    visiting: std.ArrayList([]const u8),
    zig_packages: std.ArrayList(ZigLockPackage),
    trust_keys: []const []const u8 = &.{},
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
        .trust_keys = root_manifest.trust_keys,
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
            .signature_status = r.signature_status,
            .pubkey = r.pubkey,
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
        if (dep.registry) |reg| {
            const expected_source = try std.fmt.allocPrint(self.alloc, "registry+{s}", .{reg});
            if (!std.mem.eql(u8, existing.source, expected_source)) {
                return self.fail("dependency `{s}` resolves to two different sources (`{s}` and `{s}`)", .{ dep.name, existing.source, expected_source });
            }
        } else {
            const dep_path = dep.path orelse return self.fail("dependency `{s}` has neither path nor registry", .{dep.name});
            const abs = std.fs.path.join(self.alloc, &.{ parent_root, dep_path }) catch return error.OutOfMemory;
            const real = std.fs.cwd().realpathAlloc(self.alloc, abs) catch
                return self.fail("dependency `{s}` directory not found: `{s}` (run `z pkg verify`)", .{ dep.name, abs });
            if (!std.mem.eql(u8, real, existing.abs_root)) {
                return self.fail("dependency name `{s}` resolves to two different directories (`{s}` and `{s}`)", .{ dep.name, existing.abs_root, real });
            }
        }
        const v = parseSemver(self.alloc, existing.version) catch unreachable;
        if (!reqSatisfied(dep.req, v)) {
            return self.fail("dependency `{s}` version {s} does not satisfy constraint `{s}`", .{ dep.name, existing.version, dep.version_req });
        }
        return;
    }
    if (dep.registry) |registry| {
        return resolveRegistryDep(self, state, dep, registry);
    }
    const dep_path = dep.path orelse return self.fail("dependency `{s}` has neither path nor registry", .{dep.name});
    const abs = std.fs.path.join(self.alloc, &.{ parent_root, dep_path }) catch return error.OutOfMemory;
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
    const source = try std.fmt.allocPrint(self.alloc, "path+{s}", .{dep_path});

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

/// Resolve a registry dependency from the local cache (offline for verify/build).
fn resolveRegistryDep(self: *Ctx, state: *BuildState, dep: Dependency, registry: []const u8) anyerror!void {
    const resolved = dep.resolved orelse
        return self.fail("registry dependency `{s}` has no pinned version; run `z pkg update`", .{dep.name});
    const v = parseSemver(self.alloc, resolved) catch
        return self.fail("registry dependency `{s}` has invalid resolved version `{s}`", .{ dep.name, resolved });
    if (!reqSatisfied(dep.req, v)) {
        return self.fail("registry dependency `{s}` resolved {s} does not satisfy constraint `{s}`; run `z pkg update`", .{ dep.name, resolved, dep.version_req });
    }
    const dir = try cacheDirFor(self, registry, dep.name, resolved);
    std.fs.accessAbsolute(dir, .{}) catch
        return self.fail("registry cache for `{s}@{s}` is missing (`{s}`); run `z pkg update`", .{ dep.name, resolved, dir });
    const meta = try readCacheMeta(self, dir);
    if (!std.mem.eql(u8, meta.registry, registry) or !std.mem.eql(u8, meta.name, dep.name) or !std.mem.eql(u8, meta.version, resolved)) {
        return self.fail("registry cache metadata mismatch for `{s}@{s}`; run `z pkg update`", .{ dep.name, resolved });
    }
    const cached_manifest = try readManifestDir(self, dir);
    if (!std.mem.eql(u8, cached_manifest.package.name, dep.name) or !std.mem.eql(u8, cached_manifest.package.version, resolved)) {
        return self.fail("registry cache for `{s}@{s}` has an inconsistent manifest; run `z pkg update`", .{ dep.name, resolved });
    }
    if (cached_manifest.dependencies.len != 0) {
        return self.fail("registry package `{s}@{s}` declares dependencies, which M2-23 does not support (flat registry packages only)", .{ dep.name, resolved });
    }
    for (cached_manifest.zig_dependencies) |zd| try addZigPackage(self, state, zd);
    const status = try verifyCachedSignature(self, dir, meta, state.trust_keys);
    const hash = try treeHash(self, dir);
    const source = try std.fmt.allocPrint(self.alloc, "registry+{s}", .{registry});
    try state.resolved.append(.{
        .name = dep.name,
        .abs_root = dir,
        .version = resolved,
        .source = source,
        .sha256 = hash,
        .constraint = dep.version_req,
        .dependencies = &.{},
        .signature_status = status.text(),
        .pubkey = meta.pubkey,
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
        try w.writeAll("]");
        if (pkg.signature_status) |st| {
            try w.writeAll(",\n      \"signature_status\": ");
            try jsonString(w, st);
        }
        if (pkg.pubkey) |pk| {
            try w.writeAll(",\n      \"pubkey\": ");
            try jsonString(w, pk);
        }
        try w.writeAll("\n    }");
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
    signature_status: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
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
        if (std.mem.startsWith(u8, p.source, "path+")) {
            if (p.source.len == "path+".len) return self.fail("invalid z.lock: `{s}` has an empty path source", .{p.name});
        } else if (std.mem.startsWith(u8, p.source, "registry+")) {
            const base = p.source["registry+".len..];
            if (!std.mem.startsWith(u8, base, "http://") and !std.mem.startsWith(u8, base, "https://")) {
                return self.fail("invalid z.lock: `{s}` registry source must be `registry+http(s)://...`", .{p.name});
            }
            if (base.len <= "https://".len) return self.fail("invalid z.lock: `{s}` registry source has no host", .{p.name});
        } else {
            return self.fail("invalid z.lock: `{s}` source must be `path+...` or `registry+http(s)://...`", .{p.name});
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
            .signature_status = if (p.signature_status) |sst| try self.alloc.dupe(u8, sst) else null,
            .pubkey = if (p.pubkey) |pk| try self.alloc.dupe(u8, pk) else null,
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
        sameStringLists(a.dependencies, b.dependencies) and
        optStrEq(a.signature_status, b.signature_status) and optStrEq(a.pubkey, b.pubkey);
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
// M2-23: registry protocol (plain HTTP/JSON), ed25519 signing, local cache
// ===========================================================================
//
// Protocol (plain HTTP; TLS is explicitly M3):
//   GET  <registry>/index/<name>              -> {"name","versions":[...]}
//   GET  <registry>/packages/<name>/<version> -> package document
//   PUT  <registry>/packages/<name>/<version> <- package document (Bearer token)
//
// Package document:
//   { "name", "version", "edition", "manifest",
//     "files": [ {"path","sha256","content_b64"} ],
//     "dependencies": [ {"name","version"} ],
//     "signature"?: "<hex>", "pubkey"?: "<hex>" }
//
// Signature: ed25519 over SHA-256 of the canonical package digest:
//   "z-pkg-v1\0" name "\0" version "\0" edition "\0"
//   for each file sorted by path: path "\0" sha256_hex "\n"
//
// Cache: `$Z_PKG_CACHE` (default `$HOME/.cache/z/pkg`), layout
//   <cache>/<sha256(registry)[0..12]>/<name>-<version>/   (extracted files +
//   `.z-registry.json` metadata). The directory tree hash excludes the metadata
//   file, so lock hashes only cover published content.

const Ed25519 = std.crypto.sign.Ed25519;

pub const registry_timeout_ms_default: u64 = 10_000;
pub const max_response_bytes: usize = 16 * 1024 * 1024;
pub const max_file_bytes: usize = 16 * 1024 * 1024;
pub const max_files: usize = 4096;
const cache_meta_file = ".z-registry.json";

/// Test hooks (set by the unit tests below; unset in production).
var test_cache_override: ?[]const u8 = null;
var test_timeout_override: ?u64 = null;

const SignatureStatus = enum {
    verified,
    signed,
    unsigned,

    fn text(self: SignatureStatus) []const u8 {
        return switch (self) {
            .verified => "verified",
            .signed => "signed",
            .unsigned => "unsigned",
        };
    }
};

fn registryTimeoutMs() u64 {
    if (test_timeout_override) |t| return t;
    const gpa = std.heap.page_allocator;
    const env = std.process.getEnvVarOwned(gpa, "Z_PKG_HTTP_TIMEOUT_MS") catch return registry_timeout_ms_default;
    defer gpa.free(env);
    return std.fmt.parseInt(u64, std.mem.trim(u8, env, " \t\r\n"), 10) catch registry_timeout_ms_default;
}

fn hexEncode(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const hex = "0123456789abcdef";
    const buf = try alloc.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 0xf];
    }
    return buf;
}

fn hexDecode(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len % 2 != 0) return error.Invalid;
    const buf = try alloc.alloc(u8, t.len / 2);
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        const hi = std.fmt.charToDigit(t[i * 2], 16) catch return error.Invalid;
        const lo = std.fmt.charToDigit(t[i * 2 + 1], 16) catch return error.Invalid;
        buf[i] = (hi << 4) | lo;
    }
    return buf;
}

fn sha256(alloc: std.mem.Allocator, data: []const u8) ![32]u8 {
    _ = alloc;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return digest;
}

fn base64Encode(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try alloc.alloc(u8, enc.calcSize(data.len));
    return enc.encode(buf, data);
}

fn base64Decode(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(text) catch return error.Invalid;
    const buf = try alloc.alloc(u8, n);
    dec.decode(buf, text) catch return error.Invalid;
    return buf;
}

fn validHex64String(s: []const u8) bool {
    return s.len == 64 and validHex64(s);
}

fn validHexLen(s: []const u8, len: usize) bool {
    if (s.len != len) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

// ---- ed25519 keys / signatures -------------------------------------------

fn loadEd25519KeyPair(self: *Ctx, keyfile: []const u8) !Ed25519.KeyPair {
    const text = std.fs.cwd().readFileAlloc(self.alloc, keyfile, 1024 * 1024) catch
        return self.fail("cannot read key file `{s}`", .{keyfile});
    const seed_bytes = hexDecode(self.alloc, text) catch
        return self.fail("key file `{s}` must contain a hex ed25519 seed (64 hex chars)", .{keyfile});
    if (seed_bytes.len != Ed25519.KeyPair.seed_length) {
        return self.fail("key file `{s}` must contain a 32-byte ed25519 seed (64 hex chars)", .{keyfile});
    }
    return Ed25519.KeyPair.generateDeterministic(seed_bytes[0..Ed25519.KeyPair.seed_length].*) catch
        return self.fail("key file `{s}` is not a usable ed25519 seed", .{keyfile});
}

/// Canonical package digest over the sorted file list (see header comment).
fn canonicalDigest(self: *Ctx, name: []const u8, ver: []const u8, edition: []const u8, files: []const DocFile) ![32]u8 {
    var sorted = try self.alloc.dupe(DocFile, files);
    var i: usize = 1;
    while (i < sorted.len) : (i += 1) {
        const cur = sorted[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur.path, sorted[j - 1].path)) : (j -= 1) {
            sorted[j] = sorted[j - 1];
        }
        sorted[j] = cur;
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("z-pkg-v1\x00");
    h.update(name);
    h.update("\x00");
    h.update(ver);
    h.update("\x00");
    h.update(edition);
    h.update("\x00");
    for (sorted) |f| {
        h.update(f.path);
        h.update("\x00");
        h.update(f.sha256);
        h.update("\n");
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

/// Files that make up a published package: `z.pkg` + everything under `src/`.
fn collectPackageFiles(self: *Ctx, root: []const u8) ![]DocFile {
    var dir = std.fs.openDirAbsolute(root, .{ .iterate = true }) catch
        return self.fail("cannot open package directory `{s}`", .{root});
    defer dir.close();
    var walker = dir.walk(self.alloc) catch return self.fail("cannot walk package directory `{s}`", .{root});
    defer walker.deinit();
    var files = std.ArrayList(DocFile).init(self.alloc);
    var total: usize = 0;
    while (walker.next() catch return self.fail("cannot walk package directory `{s}`", .{root})) |entry| {
        if (entry.kind != .file) continue;
        const rel = entry.path;
        if (!std.mem.eql(u8, rel, "z.pkg") and !std.mem.startsWith(u8, rel, "src/")) continue;
        if (!isSafeRelativePath(rel)) return self.fail("package contains unsafe path `{s}`", .{rel});
        if (files.items.len >= max_files) return self.fail("package has more than {d} files", .{max_files});
        const abs = try std.fs.path.join(self.alloc, &.{ root, rel });
        const content = std.fs.cwd().readFileAlloc(self.alloc, abs, max_file_bytes + 1) catch
            return self.fail("cannot read package file `{s}`", .{rel});
        if (content.len > max_file_bytes) return self.fail("package file `{s}` exceeds {d} bytes", .{ rel, max_file_bytes });
        total += content.len;
        if (total > max_file_bytes) return self.fail("package payload exceeds {d} bytes", .{max_file_bytes});
        const digest = try sha256(self.alloc, content);
        try files.append(.{
            .path = try self.alloc.dupe(u8, rel),
            .sha256 = try sha256Hex(self.alloc, digest),
            .content_b64 = try base64Encode(self.alloc, content),
        });
    }
    // Deterministic order.
    var i: usize = 1;
    while (i < files.items.len) : (i += 1) {
        const cur = files.items[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, cur.path, files.items[j - 1].path)) : (j -= 1) {
            files.items[j] = files.items[j - 1];
        }
        files.items[j] = cur;
    }
    if (files.items.len == 0) return self.fail("package `{s}` has no z.pkg/src files to publish", .{root});
    return files.toOwnedSlice();
}

fn packageTreeHash(self: *Ctx, root: []const u8) ![]const u8 {
    const files = try collectPackageFiles(self, root);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (files) |f| {
        const content = base64Decode(self.alloc, f.content_b64) catch
            return self.fail("cannot decode package file `{s}`", .{f.path});
        hasher.update(f.path);
        hasher.update(&[_]u8{0});
        hasher.update(content);
        hasher.update(&[_]u8{0});
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return sha256Hex(self.alloc, digest);
}

fn isSafeRelativePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

// ---- HTTP client (plain HTTP only; 10s timeout; 16MiB cap) ----------------

const HttpResponse = struct {
    status: u16,
    body: []u8,
};

fn httpDeadlineMs() i64 {
    return std.time.milliTimestamp() + @as(i64, @intCast(registryTimeoutMs()));
}

fn pollUntil(self: *Ctx, stream: std.net.Stream, events: i16, deadline: i64) !void {
    while (true) {
        const now = std.time.milliTimestamp();
        if (now >= deadline) return self.fail("registry request timed out after {d} ms", .{registryTimeoutMs()});
        const remaining: i64 = deadline - now;
        const timeout_i32: i32 = @intCast(@min(remaining, std.math.maxInt(i32)));
        var fds = [_]std.posix.pollfd{.{ .fd = stream.handle, .events = events, .revents = 0 }};
        const n = std.posix.poll(&fds, timeout_i32) catch
            return self.fail("registry connection failed while waiting for I/O", .{});
        if (n == 0) return self.fail("registry request timed out after {d} ms", .{registryTimeoutMs()});
        if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) return;
        if ((fds[0].revents & events) != 0) return;
    }
}

fn parseHttpUrl(self: *Ctx, url: []const u8) !struct { host: []const u8, port: u16, path: []const u8 } {
    const trimmed = std.mem.trimRight(u8, url, "/");
    if (std.mem.startsWith(u8, trimmed, "https://")) {
        return self.fail("registry `{s}` uses https but TLS is not implemented in M2-23 (M3)", .{url});
    }
    if (!std.mem.startsWith(u8, trimmed, "http://")) {
        return self.fail("registry URL must start with http:// (got `{s}`)", .{url});
    }
    const rest = trimmed["http://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const base_path = if (slash < rest.len) rest[slash..] else "";
    if (authority.len == 0) return self.fail("registry URL has no host: `{s}`", .{url});
    var host = authority;
    var port: u16 = 80;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (colon + 1 < authority.len) {
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch
                return self.fail("registry URL has an invalid port: `{s}`", .{url});
            host = authority[0..colon];
        }
    }
    if (host.len == 0) return self.fail("registry URL has no host: `{s}`", .{url});
    return .{ .host = host, .port = port, .path = if (base_path.len == 0) "/" else base_path };
}

// ---------------------------------------------------------------------------
// M3-32 registry auth: token sources, validation, Authorization header
// ---------------------------------------------------------------------------

pub const TokenValidationError = error{
    TokenEmpty,
    TokenTooLong,
    TokenHasControlChars,
};

/// Token must be non-empty, <= 512 bytes, and must not contain CR/LF (header
/// injection). This is enforced before any Authorization header is emitted.
pub fn validateRegistryToken(token: []const u8) TokenValidationError!void {
    if (token.len == 0) return error.TokenEmpty;
    if (token.len > 512) return error.TokenTooLong;
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.TokenHasControlChars;
}

fn tokenValidationMessage(e: TokenValidationError) []const u8 {
    return switch (e) {
        error.TokenEmpty => "package registry token is empty",
        error.TokenTooLong => "package registry token is too long (max 512 bytes)",
        error.TokenHasControlChars => "package registry token must not contain CR/LF (header injection)",
    };
}

/// Priority: CLI `--token` > env `Z_PKG_TOKEN` > `z.pkg [registry] token_env`
/// (whose value is the env var name, already resolved by the caller). Empty
/// values fall through to the next source. `--no-auth` is handled by callers.
pub fn resolveRegistryTokenSources(
    cli: ?[]const u8,
    env: ?[]const u8,
    manifest_env_name: ?[]const u8,
    manifest_env_value: ?[]const u8,
) ?[]const u8 {
    if (cli) |t| return t;
    if (env) |t| {
        if (t.len != 0) return t;
    }
    if (manifest_env_name) |name| {
        if (name.len != 0) {
            if (manifest_env_value) |t| {
                if (t.len != 0) return t;
            }
        }
    }
    return null;
}

fn envValue(self: *Ctx, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    return std.process.getEnvVarOwned(self.alloc, name) catch null;
}

/// Read `[registry] token_env` from the project manifest (absent root/invalid
/// manifest => no manifest token source).
fn manifestTokenEnv(self: *Ctx, root: ?[]const u8) ?[]const u8 {
    const project_root = root orelse return null;
    const manifest = readManifestDir(self, project_root) catch return null;
    return manifest.registry.token_env;
}

/// Resolve a token for a registry operation. `required` is true for writes
/// (publish/yank/deprecate); reads may remain anonymous.
fn tokenFor(self: *Ctx, cli_token: ?[]const u8, no_auth: bool, root: ?[]const u8, required: bool) !?[]const u8 {
    if (no_auth) {
        if (required) {
            return self.usageFail("registry write operation requires a token; `--no-auth` is only for anonymous reads", .{});
        }
        return null;
    }
    const env_token = std.process.getEnvVarOwned(self.alloc, "Z_PKG_TOKEN") catch null;
    const token_env_name = manifestTokenEnv(self, root);
    const token_env_value = if (token_env_name) |n| envValue(self, n) else null;
    const picked = resolveRegistryTokenSources(cli_token, env_token, token_env_name, token_env_value);
    if (picked) |t| {
        validateRegistryToken(t) catch |e| {
            return self.usageFail("{s}", .{tokenValidationMessage(e)});
        };
        return t;
    }
    if (required) {
        return self.usageFail("registry write operation requires a token (--token, Z_PKG_TOKEN, or z.pkg [registry] token_env)", .{});
    }
    return null;
}

fn requiredToken(self: *Ctx, cli_token: ?[]const u8, no_auth: bool, root: ?[]const u8) ![]const u8 {
    const token = try tokenFor(self, cli_token, no_auth, root, true);
    return token orelse self.usageFail("registry write operation requires a token", .{});
}

/// Append `Authorization: Bearer <token>\r\n`, validating the token first.
/// (The error set includes writer errors; callers that need the specific token
/// validation message should validate first.)
fn appendAuthorizationHeader(writer: anytype, token: []const u8) !void {
    try validateRegistryToken(token);
    try writer.writeAll("Authorization: Bearer ");
    try writer.writeAll(token);
    try writer.writeAll("\r\n");
}

fn httpRequest(self: *Ctx, method: []const u8, url: []const u8, token: ?[]const u8, body: ?[]const u8) anyerror!HttpResponse {
    const parsed = try parseHttpUrl(self, url);
    var stream = std.net.tcpConnectToHost(self.alloc, parsed.host, parsed.port) catch
        return self.fail("cannot connect to registry `{s}:{d}`", .{ parsed.host, parsed.port });
    defer stream.close();
    const deadline = httpDeadlineMs();

    var req = std.ArrayList(u8).init(self.alloc);
    try req.writer().print("{s} {s} HTTP/1.1\r\nHost: {s}", .{ method, parsed.path, parsed.host });
    if (parsed.port != 80) try req.writer().print(":{d}", .{parsed.port});
    try req.writer().print("\r\nAccept: application/json\r\n", .{});
    if (token) |t| {
        if (t.len != 0) {
            validateRegistryToken(t) catch |e| {
                return self.fail("{s}", .{tokenValidationMessage(e)});
            };
            try req.writer().print("Authorization: Bearer {s}\r\n", .{t});
        }
    }
    if (body) |b| {
        try req.writer().print("Content-Type: application/json\r\nContent-Length: {d}\r\n", .{b.len});
    }
    try req.writer().print("Connection: close\r\n\r\n", .{});
    if (body) |b| try req.appendSlice(b);

    var written: usize = 0;
    while (written < req.items.len) {
        try pollUntil(self, stream, std.posix.POLL.OUT, deadline);
        const n = std.posix.write(stream.handle, req.items[written..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return self.fail("registry connection write failed: {s}", .{@errorName(e)}),
        };
        written += n;
    }

    // Read the whole response (Connection: close), bounded.
    var resp = std.ArrayList(u8).init(self.alloc);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        try pollUntil(self, stream, std.posix.POLL.IN, deadline);
        const n = std.posix.read(stream.handle, &chunk) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return self.fail("registry connection read failed: {s}", .{@errorName(e)}),
        };
        if (n == 0) break;
        if (resp.items.len + n > max_response_bytes) {
            return self.fail("registry response exceeds {d} bytes", .{max_response_bytes});
        }
        try resp.appendSlice(chunk[0..n]);
    }
    if (resp.items.len == 0) return self.fail("registry returned an empty response", .{});

    // Split headers/body.
    const head_end = std.mem.indexOf(u8, resp.items, "\r\n\r\n") orelse
        return self.fail("registry response has no HTTP headers", .{});
    const head = resp.items[0..head_end];
    var raw_body = resp.items[head_end + 4 ..];
    var status: u16 = 0;
    var content_length: ?usize = null;
    var chunked = false;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    var first = true;
    while (lines.next()) |line| {
        if (first) {
            first = false;
            var it = std.mem.splitScalar(u8, line, ' ');
            _ = it.next(); // HTTP/1.1
            const code = it.next() orelse return self.fail("malformed registry status line", .{});
            status = std.fmt.parseInt(u16, code, 10) catch return self.fail("malformed registry status code `{s}`", .{code});
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and
            std.ascii.indexOfIgnoreCase(value, "chunked") != null)
        {
            chunked = true;
        }
    }
    if (chunked) {
        raw_body = try decodeChunkedBody(self, raw_body);
    } else if (content_length) |len| {
        if (len > raw_body.len) return self.fail("registry response truncated (content-length {d}, got {d})", .{ len, raw_body.len });
        raw_body = raw_body[0..len];
    } else {
        // No framing: body runs to EOF (Connection: close already consumed).
    }
    return .{ .status = status, .body = try self.alloc.dupe(u8, raw_body) };
}

fn decodeChunkedBody(self: *Ctx, body: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(self.alloc);
    var pos: usize = 0;
    while (true) {
        const line_end = std.mem.indexOf(u8, body[pos..], "\r\n") orelse
            return self.fail("malformed chunked registry response", .{});
        const size_text = std.mem.trim(u8, body[pos .. pos + line_end], " \t");
        const semi = std.mem.indexOfScalar(u8, size_text, ';') orelse size_text.len;
        const size = std.fmt.parseInt(usize, size_text[0..semi], 16) catch
            return self.fail("malformed chunk size in registry response", .{});
        pos += line_end + 2;
        if (size == 0) break; // trailers ignored
        if (pos + size + 2 > body.len) return self.fail("truncated chunked registry response", .{});
        if (out.items.len + size > max_response_bytes) return self.fail("registry response exceeds {d} bytes", .{max_response_bytes});
        try out.appendSlice(body[pos .. pos + size]);
        pos += size + 2;
    }
    return out.toOwnedSlice();
}

// ---- Package documents / index -------------------------------------------

pub const DocFile = struct {
    path: []const u8,
    sha256: []const u8,
    content_b64: []const u8,
};

pub const DocDependency = struct {
    name: []const u8,
    version: []const u8 = "",
    registry: ?[]const u8 = null,
};

pub const PkgDocument = struct {
    name: []const u8,
    version: []const u8,
    edition: []const u8,
    manifest: []const u8,
    files: []const DocFile,
    dependencies: []const DocDependency = &.{},
    signature: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
};

pub const IndexVersion = struct {
    version: []const u8,
    /// Yanked versions are never selected by `add`/`update`.
    yanked: bool = false,
    /// Optional deprecation message (`deprecated: true` => empty message).
    deprecated: ?[]const u8 = null,
};

pub const RegistryIndex = struct {
    name: []const u8,
    versions: []IndexVersion,
};

const DecodedDoc = struct {
    files: []DecodedFile,
    status: SignatureStatus,
    pubkey: ?[]const u8,
};

const DecodedFile = struct {
    path: []const u8,
    content: []u8,
};

fn registryGet(self: *Ctx, url: []const u8, token: ?[]const u8) ![]const u8 {
    const resp = try httpRequest(self, "GET", url, token, null);
    if (resp.status == 404) return self.fail("registry returned 404 for `{s}`", .{url});
    if (resp.status < 200 or resp.status >= 300) {
        return self.fail("registry returned HTTP {d} for `{s}`: {s}", .{ resp.status, url, truncateForMessage(resp.body) });
    }
    return resp.body;
}

fn truncateForMessage(body: []const u8) []const u8 {
    return if (body.len <= 200) body else body[0..200];
}

/// Parse a registry index. Backward compatible: entries may be plain version
/// strings (old format, treated as not yanked) or objects
/// `{version, yanked?, deprecated?}`.
fn parseRegistryIndexJson(self: *Ctx, body: []const u8, expected_name: []const u8) !RegistryIndex {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch
        return self.fail("registry index for `{s}` is not valid JSON", .{expected_name});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return self.fail("registry index for `{s}` must be a JSON object", .{expected_name});
    const name_val = root.object.get("name") orelse
        return self.fail("registry index for `{s}` has no `name` field", .{expected_name});
    if (name_val != .string) return self.fail("registry index `name` must be a string", .{});
    const name = name_val.string;
    if (!std.mem.eql(u8, name, expected_name)) {
        return self.fail("registry index name mismatch (asked `{s}`, got `{s}`)", .{ expected_name, name });
    }
    const versions_val = root.object.get("versions") orelse
        return self.fail("registry index for `{s}` has no `versions` field", .{name});
    if (versions_val != .array) return self.fail("registry index `versions` must be an array", .{});
    var out = std.ArrayList(IndexVersion).init(self.alloc);
    for (versions_val.array.items) |item| {
        switch (item) {
            .string => |v| {
                _ = parseSemver(self.alloc, v) catch
                    return self.fail("registry index for `{s}` contains invalid version `{s}`", .{ name, v });
                try out.append(.{ .version = try self.alloc.dupe(u8, v) });
            },
            .object => |obj| {
                const ver_val = obj.get("version") orelse
                    return self.fail("registry index entry for `{s}` is missing `version`", .{name});
                if (ver_val != .string) return self.fail("registry index `version` must be a string", .{});
                const v = ver_val.string;
                _ = parseSemver(self.alloc, v) catch
                    return self.fail("registry index for `{s}` contains invalid version `{s}`", .{ name, v });
                var entry = IndexVersion{ .version = try self.alloc.dupe(u8, v) };
                if (obj.get("yanked")) |y| {
                    switch (y) {
                        .bool => |b| entry.yanked = b,
                        else => return self.fail("registry index `yanked` for `{s}@{s}` must be a boolean", .{ name, v }),
                    }
                }
                if (obj.get("deprecated")) |d| {
                    switch (d) {
                        .string => |msg| entry.deprecated = try self.alloc.dupe(u8, msg),
                        .bool => |b| {
                            if (b) entry.deprecated = "";
                        },
                        else => return self.fail("registry index `deprecated` for `{s}@{s}` must be a string or boolean", .{ name, v }),
                    }
                }
                try out.append(entry);
            },
            else => return self.fail("registry index `versions` entries must be strings or objects", .{}),
        }
    }
    if (out.items.len == 0) return self.fail("registry has no versions for `{s}`", .{name});
    return .{ .name = try self.alloc.dupe(u8, name), .versions = try out.toOwnedSlice() };
}

fn fetchRegistryIndex(self: *Ctx, registry: []const u8, name: []const u8, token: ?[]const u8) !RegistryIndex {
    const url = try std.fmt.allocPrint(self.alloc, "{s}/index/{s}", .{ std.mem.trimRight(u8, registry, "/"), name });
    const body = try registryGet(self, url, token);
    return parseRegistryIndexJson(self, body, name);
}

fn fetchRegistryDocument(self: *Ctx, registry: []const u8, name: []const u8, ver: []const u8, token: ?[]const u8) !PkgDocument {
    const url = try std.fmt.allocPrint(self.alloc, "{s}/packages/{s}/{s}", .{ std.mem.trimRight(u8, registry, "/"), name, ver });
    const body = try registryGet(self, url, token);
    const parsed = std.json.parseFromSlice(PkgDocument, self.alloc, body, .{ .ignore_unknown_fields = true }) catch
        return self.fail("registry package document for `{s}@{s}` is not valid JSON", .{ name, ver });
    // Keep slices valid after `parsed` is deinitialized by duplicating the doc.
    defer parsed.deinit();
    const p = parsed.value;
    if (!validPackageName(p.name)) return self.fail("registry document has invalid package name `{s}`", .{p.name});
    var files = std.ArrayList(DocFile).init(self.alloc);
    for (p.files) |f| {
        try files.append(.{
            .path = try self.alloc.dupe(u8, f.path),
            .sha256 = try self.alloc.dupe(u8, f.sha256),
            .content_b64 = try self.alloc.dupe(u8, f.content_b64),
        });
    }
    var deps = std.ArrayList(DocDependency).init(self.alloc);
    for (p.dependencies) |d| {
        try deps.append(.{
            .name = try self.alloc.dupe(u8, d.name),
            .version = try self.alloc.dupe(u8, d.version),
            .registry = if (d.registry) |r| try self.alloc.dupe(u8, r) else null,
        });
    }
    return .{
        .name = try self.alloc.dupe(u8, p.name),
        .version = try self.alloc.dupe(u8, p.version),
        .edition = try self.alloc.dupe(u8, p.edition),
        .manifest = try self.alloc.dupe(u8, p.manifest),
        .files = try files.toOwnedSlice(),
        .dependencies = try deps.toOwnedSlice(),
        .signature = if (p.signature) |s| try self.alloc.dupe(u8, s) else null,
        .pubkey = if (p.pubkey) |k| try self.alloc.dupe(u8, k) else null,
    };
}

/// Validate + decode a package document: file hashes, sizes, path safety,
/// signature (when present / trusted). Returns decoded files + signature status.
fn validateDocument(self: *Ctx, doc: PkgDocument, expected_name: []const u8, expected_version: []const u8, trust_keys: []const []const u8) !DecodedDoc {
    if (!std.mem.eql(u8, doc.name, expected_name)) {
        return self.fail("registry document name mismatch (`{s}` != `{s}`)", .{ doc.name, expected_name });
    }
    if (!std.mem.eql(u8, doc.version, expected_version)) {
        return self.fail("registry document version mismatch (`{s}` != `{s}`)", .{ doc.version, expected_version });
    }
    if (doc.files.len == 0) return self.fail("registry package `{s}` has no files", .{doc.name});
    if (doc.files.len > max_files) return self.fail("registry package `{s}` has more than {d} files", .{ doc.name, max_files });
    var decoded = std.ArrayList(DecodedFile).init(self.alloc);
    var total: usize = 0;
    for (doc.files) |f| {
        if (!isSafeRelativePath(f.path)) {
            return self.fail("registry package `{s}` contains unsafe path `{s}` (path traversal rejected)", .{ doc.name, f.path });
        }
        if (!std.mem.eql(u8, f.path, "z.pkg") and !std.mem.startsWith(u8, f.path, "src/")) {
            return self.fail("registry package `{s}` contains unexpected file `{s}` (only z.pkg and src/** are publishable)", .{ doc.name, f.path });
        }
        if (decoded.items.len != 0 and std.mem.eql(u8, decoded.items[decoded.items.len - 1].path, f.path)) {
            return self.fail("registry package `{s}` contains duplicate path `{s}`", .{ doc.name, f.path });
        }
        if (!validHex64String(f.sha256)) return self.fail("registry file `{s}` has malformed sha256", .{f.path});
        const content = base64Decode(self.alloc, f.content_b64) catch
            return self.fail("registry file `{s}` has invalid base64 content", .{f.path});
        if (content.len > max_file_bytes) return self.fail("registry file `{s}` exceeds {d} bytes", .{ f.path, max_file_bytes });
        total += content.len;
        if (total > max_file_bytes) return self.fail("registry package `{s}` payload exceeds {d} bytes", .{ doc.name, max_file_bytes });
        const digest = try sha256(self.alloc, content);
        const actual = try hexEncode(self.alloc, &digest);
        if (!std.mem.eql(u8, actual, f.sha256)) {
            return self.fail("registry file `{s}` sha256 mismatch (tampered content rejected)", .{f.path});
        }
        try decoded.append(.{ .path = try self.alloc.dupe(u8, f.path), .content = content });
    }
    // Canonical digest must cover the *declared* file set (which we verified).
    const digest = try canonicalDigest(self, doc.name, doc.version, doc.edition, doc.files);
    var status: SignatureStatus = .unsigned;
    var used_pubkey: ?[]const u8 = null;
    if (doc.signature) |sig_hex| {
        if (doc.pubkey == null) return self.fail("registry package `{s}` has a signature but no pubkey", .{doc.name});
        if (!validHexLen(sig_hex, 128)) return self.fail("registry package `{s}` has a malformed signature (expected 128 hex chars)", .{doc.name});
        if (!validHex64String(doc.pubkey.?)) return self.fail("registry package `{s}` has a malformed pubkey", .{doc.name});
        const sig_bytes = hexDecode(self.alloc, sig_hex) catch return self.fail("malformed signature", .{});
        const pub_bytes = hexDecode(self.alloc, doc.pubkey.?) catch return self.fail("malformed pubkey", .{});
        const sig = Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
        const pubkey = Ed25519.PublicKey.fromBytes(pub_bytes[0..32].*) catch
            return self.fail("registry package `{s}` has an invalid pubkey", .{doc.name});
        sig.verify(&digest, pubkey) catch
            return self.fail("registry package `{s}` signature verification failed (rejected)", .{doc.name});
        used_pubkey = doc.pubkey;
        status = .signed;
    }
    if (trust_keys.len != 0) {
        if (doc.signature == null) {
            return self.fail("registry package `{s}` is unsigned but trusted keys are configured (rejected)", .{doc.name});
        }
        var trusted = false;
        for (trust_keys) |k| {
            if (std.mem.eql(u8, k, doc.pubkey.?)) trusted = true;
        }
        if (!trusted) return self.fail("registry package `{s}` is signed by an untrusted key `{s}` (rejected)", .{ doc.name, doc.pubkey.? });
        status = .verified;
    }
    const files_out = try self.alloc.alloc(DecodedFile, decoded.items.len);
    @memcpy(files_out, decoded.items);
    return .{ .files = files_out, .status = status, .pubkey = used_pubkey };
}

// ---- local cache ----------------------------------------------------------

fn ensureDirAbsolute(self: *Ctx, path: []const u8) !void {
    if (path.len == 0) return;
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return self.fail("path too long: `{s}`", .{path});
    @memcpy(buf[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and buf[i] != '/') continue;
        const slice = buf[0..i];
        std.fs.makeDirAbsolute(slice) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return self.fail("cannot create cache directory `{s}`: {s}", .{ slice, @errorName(e) }),
        };
    }
}

fn cacheRoot(self: *Ctx) ![]const u8 {
    if (test_cache_override) |dir| return self.alloc.dupe(u8, dir);
    const gpa = std.heap.page_allocator;
    if (std.process.getEnvVarOwned(gpa, "Z_PKG_CACHE")) |env| {
        defer gpa.free(env);
        return std.fs.cwd().realpathAlloc(self.alloc, env) catch self.alloc.dupe(u8, env);
    } else |_| {}
    if (std.process.getEnvVarOwned(gpa, "HOME")) |home| {
        defer gpa.free(home);
        return std.fs.path.join(self.alloc, &.{ home, ".cache", "z", "pkg" });
    } else |_| {}
    return self.fail("cannot determine package cache directory (set Z_PKG_CACHE or HOME)", .{});
}

fn cacheDirFor(self: *Ctx, registry: []const u8, name: []const u8, ver: []const u8) ![]const u8 {
    const root = try cacheRoot(self);
    const digest = try sha256(self.alloc, registry);
    const hex = try hexEncode(self.alloc, &digest);
    return std.fs.path.join(self.alloc, &.{ root, hex[0..12], try std.fmt.allocPrint(self.alloc, "{s}-{s}", .{ name, ver }) });
}

fn cacheMetaJson(self: *Ctx, meta: CacheMeta) ![]u8 {
    var out = std.ArrayList(u8).init(self.alloc);
    const w = out.writer();
    try w.writeAll("{\n  \"registry\": ");
    try jsonString(w, meta.registry);
    try w.writeAll(",\n  \"name\": ");
    try jsonString(w, meta.name);
    try w.writeAll(",\n  \"version\": ");
    try jsonString(w, meta.version);
    try w.writeAll(",\n  \"signature_status\": ");
    try jsonString(w, meta.signature_status);
    if (meta.signature) |s| {
        try w.writeAll(",\n  \"signature\": ");
        try jsonString(w, s);
    }
    if (meta.pubkey) |k| {
        try w.writeAll(",\n  \"pubkey\": ");
        try jsonString(w, k);
    }
    if (meta.deprecated) |msg| {
        try w.writeAll(",\n  \"deprecated\": ");
        try jsonString(w, msg);
    }
    if (meta.yanked) try w.writeAll(",\n  \"yanked\": true");
    try w.writeAll("\n}\n");
    return out.toOwnedSlice();
}

const CacheMeta = struct {
    registry: []const u8,
    name: []const u8,
    version: []const u8,
    signature_status: []const u8,
    signature: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
    deprecated: ?[]const u8 = null,
    yanked: bool = false,
};

const CacheMetaJson = struct {
    registry: []const u8,
    name: []const u8,
    version: []const u8,
    signature_status: []const u8,
    signature: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
    deprecated: ?[]const u8 = null,
    yanked: bool = false,
};

fn readCacheMeta(self: *Ctx, dir: []const u8) !CacheMeta {
    const path = try std.fs.path.join(self.alloc, &.{ dir, cache_meta_file });
    const text = std.fs.cwd().readFileAlloc(self.alloc, path, 1024 * 1024) catch
        return self.fail("registry cache is missing `{s}` (run `z pkg update`)", .{path});
    const parsed = std.json.parseFromSlice(CacheMetaJson, self.alloc, text, .{ .ignore_unknown_fields = true }) catch
        return self.fail("registry cache metadata is corrupt: `{s}`", .{path});
    defer parsed.deinit();
    const p = parsed.value;
    return .{
        .registry = try self.alloc.dupe(u8, p.registry),
        .name = try self.alloc.dupe(u8, p.name),
        .version = try self.alloc.dupe(u8, p.version),
        .signature_status = try self.alloc.dupe(u8, p.signature_status),
        .signature = if (p.signature) |s| try self.alloc.dupe(u8, s) else null,
        .pubkey = if (p.pubkey) |k| try self.alloc.dupe(u8, k) else null,
        .deprecated = if (p.deprecated) |msg| try self.alloc.dupe(u8, msg) else null,
        .yanked = p.yanked,
    };
}

/// Write a validated package document into the cache. Files are written to a
/// temporary sibling directory and renamed into place for atomicity.
fn installCachePackage(self: *Ctx, registry: []const u8, doc: PkgDocument, decoded: DecodedDoc, index_entry: IndexVersion) ![]const u8 {
    const final_dir = try cacheDirFor(self, registry, doc.name, doc.version);
    const tmp_dir = try std.fmt.allocPrint(self.alloc, "{s}.tmp-{d}", .{ final_dir, std.time.milliTimestamp() });
    std.fs.deleteTreeAbsolute(tmp_dir) catch {};
    try ensureDirAbsolute(self, tmp_dir);
    for (decoded.files) |f| {
        const abs = try std.fs.path.join(self.alloc, &.{ tmp_dir, f.path });
        if (std.fs.path.dirname(abs)) |parent| try ensureDirAbsolute(self, parent);
        const file = std.fs.createFileAbsolute(abs, .{ .truncate = true, .mode = 0o644 }) catch
            return self.fail("cannot write cache file `{s}`", .{abs});
        defer file.close();
        file.writeAll(f.content) catch return self.fail("cannot write cache file `{s}`", .{abs});
    }
    const meta = CacheMeta{
        .registry = registry,
        .name = doc.name,
        .version = doc.version,
        .signature_status = decoded.status.text(),
        .signature = doc.signature,
        .pubkey = decoded.pubkey,
        .deprecated = index_entry.deprecated,
        .yanked = index_entry.yanked,
    };
    const meta_json = try cacheMetaJson(self, meta);
    {
        const meta_abs = try std.fs.path.join(self.alloc, &.{ tmp_dir, cache_meta_file });
        const file = std.fs.createFileAbsolute(meta_abs, .{ .truncate = true, .mode = 0o644 }) catch
            return self.fail("cannot write cache metadata `{s}`", .{meta_abs});
        defer file.close();
        file.writeAll(meta_json) catch return self.fail("cannot write cache metadata `{s}`", .{meta_abs});
    }
    std.fs.deleteTreeAbsolute(final_dir) catch {};
    std.fs.renameAbsolute(tmp_dir, final_dir) catch
        return self.fail("cannot install registry cache at `{s}`", .{final_dir});
    return final_dir;
}

/// Recompute a cached package's canonical digest and verify its stored
/// signature (used by offline `verify`/build). Enforces trust keys.
fn verifyCachedSignature(self: *Ctx, dir: []const u8, meta: CacheMeta, trust_keys: []const []const u8) !SignatureStatus {
    // Build the canonical file list from the cache (z.pkg + src/** only).
    var files = std.ArrayList(DocFile).init(self.alloc);
    var root = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch
        return self.fail("registry cache missing: `{s}` (run `z pkg update`)", .{dir});
    defer root.close();
    var walker = root.walk(self.alloc) catch return self.fail("cannot walk registry cache `{s}`", .{dir});
    defer walker.deinit();
    while (walker.next() catch return self.fail("cannot walk registry cache `{s}`", .{dir})) |entry| {
        if (entry.kind != .file) continue;
        const rel = entry.path;
        if (!std.mem.eql(u8, rel, "z.pkg") and !std.mem.startsWith(u8, rel, "src/")) continue;
        const abs = try std.fs.path.join(self.alloc, &.{ dir, rel });
        const content = std.fs.cwd().readFileAlloc(self.alloc, abs, max_file_bytes + 1) catch
            return self.fail("cannot read registry cache file `{s}`", .{rel});
        const d = try sha256(self.alloc, content);
        try files.append(.{ .path = try self.alloc.dupe(u8, rel), .sha256 = try sha256Hex(self.alloc, d), .content_b64 = "" });
    }
    // Edition comes from the cached manifest.
    const cached_manifest = try readManifestDir(self, dir);
    const file_list = try files.toOwnedSlice();
    const digest = try canonicalDigest(self, meta.name, meta.version, cached_manifest.package.edition, file_list);
    if (meta.signature == null) {
        if (trust_keys.len != 0) return self.fail("registry package `{s}@{s}` is unsigned but trusted keys are configured", .{ meta.name, meta.version });
        return .unsigned;
    }
    const sig_hex = meta.signature.?;
    const pub_hex = meta.pubkey orelse return self.fail("registry cache `{s}` has signature without pubkey", .{dir});
    if (!validHexLen(sig_hex, 128) or !validHex64String(pub_hex)) return self.fail("registry cache `{s}` has malformed signature material", .{dir});
    const sig_bytes = hexDecode(self.alloc, sig_hex) catch return self.fail("malformed signature", .{});
    const pub_bytes = hexDecode(self.alloc, pub_hex) catch return self.fail("malformed pubkey", .{});
    const sig = Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
    const pubkey = Ed25519.PublicKey.fromBytes(pub_bytes[0..32].*) catch return self.fail("invalid pubkey", .{});
    sig.verify(&digest, pubkey) catch
        return self.fail("registry package `{s}@{s}` signature verification failed", .{ meta.name, meta.version });
    if (trust_keys.len != 0) {
        var trusted = false;
        for (trust_keys) |k| if (std.mem.eql(u8, k, pub_hex)) {
            trusted = true;
        };
        if (!trusted) return self.fail("registry package `{s}@{s}` is signed by an untrusted key", .{ meta.name, meta.version });
        return .verified;
    }
    return .signed;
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
        \\    add --registry URL <name>[@ver] [--version req] [--token T] [--no-auth] [--trust-key HEX]
        \\                                         fetch a registry dependency into the local cache
        \\    remove <name>                        remove a dependency
        \\    update [--token T] [--no-auth] [--trust-key HEX]  re-resolve dependencies, rewrite z.lock
        \\    list                                 print the dependency tree
        \\    verify                               check manifest <-> z.lock <-> content hashes
        \\    audit [--vuln-db FILE] [--json]      verify + offline supply-chain report (local vuln DB)
        \\    sbom [-o <file>]                     CycloneDX-lite JSON (components + hashes)
        \\    publish --dry-run                    validate publishable content + print tree hash
        \\    publish --registry URL [--token T|--no-auth] [--key FILE]
        \\                                         publish to a plain-HTTP registry (TLS: M3)
        \\    keygen [--out DIR]                   generate an ed25519 signing key pair
        \\    yank --registry URL --token T <name>[@ver] [--undo]
        \\                                         mark a version unusable for new resolution
        \\    deprecate --registry URL --token T <name>[@ver] --message TEXT
        \\                                         attach a deprecation warning to a version
        \\    help                                 show this help
        \\
        \\Registry auth token priority: --token > Z_PKG_TOKEN > z.pkg
        \\[registry] token_env = "ENV_NAME". Writes (publish/yank/deprecate)
        \\require a token; reads may be anonymous; --no-auth is read-only.
        \\Registry commands use plain HTTP (TLS: M3). `add`/`update` never select
        \\yanked versions; deprecated versions are usable but shown as warnings in
        \\`list`/`audit`. Without --registry, publish stays offline (exit 2).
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
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--registry")) return cmdAddRegistry(self, root, args);
    }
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

fn mergeTrustKeys(self: *Ctx, manifest_keys: []const []const u8, cli_keys: []const []const u8) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(self.alloc);
    for (manifest_keys) |k| try out.append(k);
    for (cli_keys) |k| try out.append(k);
    return out.toOwnedSlice();
}

fn checkTrustKeyArg(self: *Ctx, key: []const u8) !void {
    if (!validHex64String(key)) {
        return self.usageFail("`--trust-key` must be a 64-hex ed25519 public key", .{});
    }
}

/// Select the highest non-yanked version satisfying `req`.
/// Policy: yanked versions are NEVER selected. If the request pins that exact
/// version (`name@1.2.3` / exact constraint), the error says so explicitly; if
/// a range only matches yanked versions, it reports that all are yanked.
fn selectRegistryVersion(self: *Ctx, index: RegistryIndex, req: VersionReq, req_raw: []const u8) !IndexVersion {
    var best: ?IndexVersion = null;
    var best_v: ?Semver = null;
    var yanked_matches: usize = 0;
    for (index.versions) |entry| {
        const v = parseSemver(self.alloc, entry.version) catch continue;
        if (!reqSatisfied(req, v)) continue;
        if (entry.yanked) {
            if (req == .exact and compareSemver(v, req.exact) == .eq) {
                return self.fail("requested version `{s}@{s}` is yanked; yanked versions are never selected by add/update", .{ index.name, entry.version });
            }
            yanked_matches += 1;
            continue;
        }
        if (best_v == null or compareSemver(v, best_v.?) == .gt) {
            best_v = v;
            best = entry;
        }
    }
    if (best) |b| return b;
    if (yanked_matches != 0) {
        return self.fail("all registry versions of `{s}` satisfying `{s}` are yanked; choose another version", .{ index.name, if (req_raw.len == 0) "*" else req_raw });
    }
    return self.fail("no registry version of `{s}` satisfies constraint `{s}`", .{ index.name, if (req_raw.len == 0) "*" else req_raw });
}

const FetchedPackage = struct {
    version: []const u8,
    dir: []const u8,
    doc: PkgDocument,
    status: SignatureStatus,
};

/// Fetch a registry package (index -> document -> validate -> cache).
fn fetchPackage(self: *Ctx, registry: []const u8, name: []const u8, req_raw: []const u8, req: VersionReq, token: ?[]const u8, trust_keys: []const []const u8) anyerror!FetchedPackage {
    const index = try fetchRegistryIndex(self, registry, name, token);
    const selected = try selectRegistryVersion(self, index, req, req_raw);
    const chosen_version = selected.version;
    const doc = try fetchRegistryDocument(self, registry, name, chosen_version, token);
    if (!std.mem.eql(u8, doc.edition, KnownEdition)) {
        return self.fail("registry package `{s}@{s}` has unknown edition `{s}`", .{ name, chosen_version, doc.edition });
    }
    const doc_manifest = parseManifest(self, doc.manifest) catch
        return self.fail("registry package `{s}@{s}` contains an invalid manifest", .{ name, chosen_version });
    if (!std.mem.eql(u8, doc_manifest.package.name, name) or !std.mem.eql(u8, doc_manifest.package.version, chosen_version)) {
        return self.fail("registry package `{s}@{s}` manifest does not match the document name/version", .{ name, chosen_version });
    }
    if (doc_manifest.dependencies.len != 0) {
        return self.fail("registry package `{s}@{s}` declares dependencies; M2-23 supports flat registry packages only", .{ name, chosen_version });
    }
    if (doc.dependencies.len != 0) {
        return self.fail("registry document `{s}@{s}` declares dependencies; M2-23 supports flat registry packages only", .{ name, chosen_version });
    }
    var has_manifest = false;
    for (doc.files) |f| if (std.mem.eql(u8, f.path, "z.pkg")) {
        has_manifest = true;
    };
    if (!has_manifest) return self.fail("registry package `{s}@{s}` has no z.pkg file", .{ name, chosen_version });
    const decoded = try validateDocument(self, doc, name, chosen_version, trust_keys);
    const dir = try installCachePackage(self, registry, doc, decoded, selected);
    return .{ .version = chosen_version, .dir = dir, .doc = doc, .status = decoded.status };
}

fn findDependency(manifest: Manifest, name: []const u8) ?Dependency {
    for (manifest.dependencies) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

fn cmdAddRegistry(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    var registry: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var no_auth = false;
    var req_raw_flag: ?[]const u8 = null;
    var name_arg: ?[]const u8 = null;
    var cli_trust = std.ArrayList([]const u8).init(self.alloc);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--registry")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--registry` requires a URL", .{});
            registry = args[i];
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--token` requires a value", .{});
            token = args[i];
        } else if (std.mem.eql(u8, arg, "--no-auth")) {
            no_auth = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--version` requires a value", .{});
            req_raw_flag = args[i];
        } else if (std.mem.eql(u8, arg, "--trust-key")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--trust-key` requires a hex public key", .{});
            try checkTrustKeyArg(self, args[i]);
            try cli_trust.append(args[i]);
        } else if (arg.len > 0 and arg[0] == '-') {
            return self.usageFail("unknown option `{s}` for `z pkg add --registry`", .{arg});
        } else if (name_arg == null) {
            name_arg = arg;
        } else {
            return self.usageFail("unexpected argument `{s}` for `z pkg add`", .{arg});
        }
    }
    const registry_v = registry orelse return self.usageFail("`z pkg add --registry` requires a registry URL", .{});
    const raw_name = name_arg orelse return self.usageFail("`z pkg add --registry` requires a package name", .{});
    var name: []const u8 = raw_name;
    var req_raw: []const u8 = "";
    if (std.mem.indexOfScalar(u8, raw_name, '@')) |at| {
        name = raw_name[0..at];
        req_raw = raw_name[at + 1 ..];
    }
    if (req_raw_flag) |r| req_raw = r;
    if (!validPackageName(name)) return self.fail("invalid package name `{s}`", .{name});
    const req = parseVersionReq(self.alloc, req_raw) catch
        return self.fail("invalid version constraint `{s}` (exact/^/~ only)", .{req_raw});
    const manifest = try readManifestDir(self, root);
    const effective_token = try tokenFor(self, token, no_auth, root, false);
    const trust = try mergeTrustKeys(self, manifest.trust_keys, cli_trust.items);
    const fetched = try fetchPackage(self, registry_v, name, req_raw, req, effective_token, trust);

    const manifest_path = try std.fs.path.join(self.alloc, &.{ root, "z.pkg" });
    const old_text = std.fs.cwd().readFileAlloc(self.alloc, manifest_path, 16 * 1024 * 1024) catch
        return self.fail("cannot read `{s}`", .{manifest_path});
    const new_line = try registryDependencyLine(self, name, registry_v, req_raw, fetched.version);
    var new_text = try editManifestUpsert(self, old_text, name, new_line);
    if (cli_trust.items.len != 0) new_text = try editManifestTrustKeys(self, new_text, trust);
    try writeFileAt(self, manifest_path, new_text);
    const lock = buildLock(self, root) catch |e| {
        writeFileAt(self, manifest_path, old_text) catch {};
        return e;
    };
    try writeLock(self, root, lock);
    try self.printOut("added {s} {s} (registry+{s}, signature: {s})\n", .{ name, fetched.version, registry_v, fetched.status.text() });
    return 0;
}

fn cmdKeygen(self: *Ctx, args: []const []const u8) anyerror!u8 {
    var out_dir: []const u8 = ".";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--out` requires a directory", .{});
            out_dir = args[i];
        } else {
            return self.usageFail("unknown argument `{s}` for `z pkg keygen`", .{args[i]});
        }
    }
    const dir_abs = std.fs.cwd().realpathAlloc(self.alloc, out_dir) catch
        return self.fail("key output directory `{s}` does not exist (create it first)", .{out_dir});
    const secret_path = try std.fs.path.join(self.alloc, &.{ dir_abs, "id_ed25519" });
    const pub_path = try std.fs.path.join(self.alloc, &.{ dir_abs, "id_ed25519.pub" });
    if (std.fs.accessAbsolute(secret_path, .{})) |_| {
        return self.fail("refusing to overwrite existing key `{s}`", .{secret_path});
    } else |_| {}
    const kp = Ed25519.KeyPair.generate();
    const seed_hex = try hexEncode(self.alloc, &kp.secret_key.seed());
    const pub_hex = try hexEncode(self.alloc, &kp.public_key.toBytes());
    {
        const f = std.fs.createFileAbsolute(secret_path, .{ .truncate = true, .mode = 0o600 }) catch
            return self.fail("cannot write private key `{s}`", .{secret_path});
        defer f.close();
        try f.writeAll(seed_hex);
        try f.writeAll("\n");
    }
    {
        const f = std.fs.createFileAbsolute(pub_path, .{ .truncate = true, .mode = 0o644 }) catch
            return self.fail("cannot write public key `{s}`", .{pub_path});
        defer f.close();
        try f.writeAll(pub_hex);
        try f.writeAll("\n");
    }
    try self.printOut("keygen: wrote {s} (0600) and {s}\n", .{ secret_path, pub_path });
    try self.printOut("pubkey: {s}\n", .{pub_hex});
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
    var cli_trust = std.ArrayList([]const u8).init(self.alloc);
    var token: ?[]const u8 = null;
    var no_auth = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--token")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--token` requires a value", .{});
            token = args[i];
        } else if (std.mem.eql(u8, args[i], "--no-auth")) {
            no_auth = true;
        } else if (std.mem.eql(u8, args[i], "--trust-key")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--trust-key` requires a hex public key", .{});
            try checkTrustKeyArg(self, args[i]);
            try cli_trust.append(args[i]);
        } else {
            return self.usageFail("unknown argument `{s}` for `z pkg update`", .{args[i]});
        }
    }
    const manifest = try readManifestDir(self, root);
    const effective_token = try tokenFor(self, token, no_auth, root, false);
    const trust = try mergeTrustKeys(self, manifest.trust_keys, cli_trust.items);
    var manifest_path: ?[]const u8 = null;
    var text: []const u8 = "";
    var registry_updates: usize = 0;
    for (manifest.dependencies) |dep| {
        const registry = dep.registry orelse continue;
        const fetched = try fetchPackage(self, registry, dep.name, dep.version_req, dep.req, effective_token, trust);
        registry_updates += 1;
        if (manifest_path == null) {
            manifest_path = try std.fs.path.join(self.alloc, &.{ root, "z.pkg" });
            text = std.fs.cwd().readFileAlloc(self.alloc, manifest_path.?, 16 * 1024 * 1024) catch
                return self.fail("cannot read `{s}`", .{manifest_path.?});
        }
        const new_line = try registryDependencyLine(self, dep.name, registry, dep.version_req, fetched.version);
        text = try editManifestUpsert(self, text, dep.name, new_line);
    }
    if (cli_trust.items.len != 0 and manifest_path != null) {
        text = try editManifestTrustKeys(self, text, trust);
    }
    if (manifest_path) |mp| try writeFileAt(self, mp, text);
    const lock = try buildLock(self, root);
    try writeLock(self, root, lock);
    if (registry_updates != 0) {
        try self.printOut("updated z.lock ({d} package(s), {d} registry dependency(ies) re-resolved)\n", .{ lock.packages.len, registry_updates });
    } else {
        try self.printOut("updated z.lock ({d} package(s))\n", .{lock.packages.len});
    }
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
            try self.printOut("{s}{s} {s} {s} sha256:{s} {s}", .{
                prefix, p.name, p.version, p.source, p.sha256[0..12], if (p.constraint.len == 0) "*" else p.constraint,
            });
            if (p.signature_status) |st| try self.printOut(" signature:{s}", .{st});
            try self.printOut("\n", .{});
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
                try self.printOut("{s}{s}{s} {s} {s} sha256:{s}", .{ pad.items, prefix, p.name, p.version, p.source, p.sha256[0..12] });
                if (p.signature_status) |st| try self.printOut(" signature:{s}", .{st});
                try self.printOut("\n", .{});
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
    try printRegistryAdvisories(self, lock);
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

/// RFC-0044 M3-27: compare dotted numeric versions (fallback: lexicographic).
fn versionCompare(va: []const u8, vb: []const u8) i32 {
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        const as = ai;
        while (ai < va.len and va[ai] != '.') ai += 1;
        const bs = bi;
        while (bi < vb.len and vb[bi] != '.') bi += 1;
        const ap = va[as..ai];
        const bp = vb[bs..bi];
        const an = std.fmt.parseInt(u64, ap, 10) catch null;
        const bn = std.fmt.parseInt(u64, bp, 10) catch null;
        if (an != null and bn != null) {
            if (an.? < bn.?) return -1;
            if (an.? > bn.?) return 1;
        } else {
            const ord = std.mem.order(u8, ap, bp);
            if (ord == .lt) return -1;
            if (ord == .gt) return 1;
        }
        if (ai >= va.len and bi >= vb.len) return 0;
        if (ai >= va.len) return -1;
        if (bi >= vb.len) return 1;
        ai += 1;
        bi += 1;
    }
}

/// Match a simple version requirement: `*`, exact, `>=X`, and `<X`.
fn versionReqMatches(req: []const u8, ver: []const u8) bool {
    const r = std.mem.trim(u8, req, " \t");
    if (r.len == 0 or std.mem.eql(u8, r, "*")) return true;
    if (std.mem.startsWith(u8, r, ">=")) {
        return versionCompare(ver, r[2..]) >= 0;
    }
    if (std.mem.startsWith(u8, r, "<")) {
        return versionCompare(ver, r[1..]) < 0;
    }
    return std.mem.eql(u8, r, ver);
}

const VulnHit = struct {
    id: []const u8,
    dep: []const u8,
    version: []const u8,
    severity: []const u8,
    description: []const u8,
};

fn cmdAudit(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    var vuln_db_path: ?[]const u8 = null;
    var json_out = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--vuln-db")) {
            i += 1;
            if (i >= args.len) return self.usageFail("usage: z pkg audit [--vuln-db FILE] [--json]", .{});
            vuln_db_path = args[i];
        } else if (std.mem.startsWith(u8, a, "--vuln-db=")) {
            vuln_db_path = a["--vuln-db=".len..];
        } else if (std.mem.eql(u8, a, "--json")) {
            json_out = true;
        } else {
            return self.usageFail("usage: z pkg audit [--vuln-db FILE] [--json]", .{});
        }
    }
    if (vuln_db_path == null) {
        const env = std.process.getEnvVarOwned(self.alloc, "Z_VULN_DB") catch null;
        if (env) |e| {
            if (e.len != 0) vuln_db_path = e;
        }
    }
    const lock = try verifyOrReport(self, root) orelse return 1;
    var hits = std.ArrayList(VulnHit).init(self.alloc);
    defer hits.deinit();
    var db_note: []const u8 = "offline: vulnerability database unavailable; no network scan performed (RFC-0008; pass --vuln-db or set Z_VULN_DB)";
    if (vuln_db_path) |dbp| {
        const data = std.fs.cwd().readFileAlloc(self.alloc, dbp, 1024 * 1024) catch |e| {
            try self.printErr("z pkg audit: cannot read vulnerability database '{s}': {s}\n", .{ dbp, @errorName(e) });
            return 2;
        };
        var line_no: usize = 0;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimRight(u8, raw, "\r");
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            line_no += 1;
            if (line_no > 1000) {
                try self.printErr("z pkg audit: vulnerability database exceeds 1000 entries\n", .{});
                return 2;
            }
            var fields: [5][]const u8 = undefined;
            var nfields: usize = 0;
            var fit = std.mem.splitScalar(u8, line, '\t');
            while (fit.next()) |f| {
                if (nfields < fields.len) fields[nfields] = std.mem.trim(u8, f, " \t");
                nfields += 1;
            }
            if (nfields < 4) continue; // tolerate malformed rows (skip)
            const id = fields[0];
            const dep_name = fields[1];
            const req = fields[2];
            const severity = fields[3];
            const desc = if (nfields >= 5) fields[4] else "";
            for (lock.packages) |p| {
                if (!std.mem.eql(u8, p.name, dep_name)) continue;
                if (!versionReqMatches(req, p.version)) continue;
                try hits.append(.{
                    .id = id,
                    .dep = p.name,
                    .version = p.version,
                    .severity = severity,
                    .description = desc[0..@min(desc.len, 256)],
                });
            }
        }
        db_note = "vulnerability database scanned (offline)";
    }
    if (json_out) {
        var out = std.ArrayList(u8).init(self.alloc);
        const w = out.writer();
        try w.writeAll("{\"vulnerable\":[");
        for (hits.items, 0..) |h, idx| {
            if (idx != 0) try w.writeAll(",");
            try w.writeAll("{\"id\":");
            try jsonString(w, h.id);
            try w.writeAll(",\"dependency\":");
            try jsonString(w, h.dep);
            try w.writeAll(",\"version\":");
            try jsonString(w, h.version);
            try w.writeAll(",\"severity\":");
            try jsonString(w, h.severity);
            try w.writeAll(",\"description\":");
            try jsonString(w, h.description);
            try w.writeAll("}");
        }
        try std.fmt.format(w, "],\"count\":{d}}}\n", .{hits.items.len});
        try self.printOut("{s}", .{out.items});
    } else {
        try self.printOut("audit: supply-chain report ({d} package(s))\n", .{lock.packages.len});
        for (lock.packages) |p| {
            try self.printOut("  - {s} {s} {s} sha256:{s}", .{ p.name, p.version, p.source, p.sha256 });
            if (p.signature_status) |st| try self.printOut(" signature:{s}", .{st});
            if (p.pubkey) |pk| try self.printOut(" pubkey:{s}", .{pk[0..@min(pk.len, 12)]});
            try self.printOut("\n", .{});
        }
        for (lock.zig_packages) |zp| {
            try self.printOut("  - {s} (zig dependency, level {s}) {s} hash:{s}\n", .{ zp.name, if (zp.level == .A) "A" else "B", zp.url, zp.hash });
        }
        try printRegistryAdvisories(self, lock);
        for (hits.items) |h| {
            try self.printOut("vuln: {s} {s}@{s} severity={s} {s}\n", .{ h.id, h.dep, h.version, h.severity, h.description });
        }
        try self.printOut("{s}; {d} vulnerability match(es)\n", .{ db_note, hits.items.len });
    }
    return if (hits.items.len > 0) 1 else 0;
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
        try w.writeAll(" }");
        if (p.signature_status) |st| {
            try w.writeAll(",\n        { \"name\": \"z:signature_status\", \"value\": ");
            try jsonString(w, st);
            try w.writeAll(" }");
        }
        if (p.pubkey) |pk| {
            try w.writeAll(",\n        { \"name\": \"z:pubkey\", \"value\": ");
            try jsonString(w, pk);
            try w.writeAll(" }");
        }
        try w.writeAll("\n      ]\n    }");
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

const RegistryCli = struct {
    registry: ?[]const u8 = null,
    token: ?[]const u8 = null,
    no_auth: bool = false,
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    undo: bool = false,
    message: ?[]const u8 = null,
};

fn parseRegistryCli(self: *Ctx, args: []const []const u8, allow_undo: bool, allow_message: bool) !RegistryCli {
    var cli = RegistryCli{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--registry")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--registry` requires a URL", .{});
            cli.registry = args[i];
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--token` requires a value", .{});
            cli.token = args[i];
        } else if (std.mem.eql(u8, arg, "--no-auth")) {
            cli.no_auth = true;
        } else if (allow_undo and std.mem.eql(u8, arg, "--undo")) {
            cli.undo = true;
        } else if (allow_message and std.mem.eql(u8, arg, "--message")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--message` requires a value", .{});
            cli.message = args[i];
        } else if (arg.len > 0 and arg[0] == '-') {
            return self.usageFail("unknown option `{s}`", .{arg});
        } else if (cli.name == null) {
            if (std.mem.indexOfScalar(u8, arg, '@')) |at| {
                cli.name = arg[0..at];
                cli.version = arg[at + 1 ..];
            } else {
                cli.name = arg;
            }
        } else {
            return self.usageFail("unexpected argument `{s}`", .{arg});
        }
    }
    return cli;
}

/// Resolve the version a yank/deprecate action applies to: explicit `@ver`, or
/// the highest non-yanked version (M2-26 policy: yanked versions are never
/// selected; deprecating/yanking an already-yanked version needs `@ver`).
fn registryActionVersion(self: *Ctx, cli: RegistryCli, token: ?[]const u8) ![]const u8 {
    if (cli.version) |v| {
        _ = parseSemver(self.alloc, v) catch return self.fail("invalid version `{s}`", .{v});
        return v;
    }
    const registry = cli.registry orelse unreachable;
    const name = cli.name orelse unreachable;
    const index = try fetchRegistryIndex(self, registry, name, token);
    const chosen = try selectRegistryVersion(self, index, .any, "");
    return chosen.version;
}

/// After a successful yank/deprecate, refresh the local cache metadata when
/// that exact package@version is cached (so `list`/`audit` show warnings
/// without waiting for a network re-resolve via `update`).
fn updateCachedAdvisory(self: *Ctx, registry: []const u8, name: []const u8, ver: []const u8, deprecated: ?[]const u8, yanked: ?bool) !void {
    const dir = cacheDirFor(self, registry, name, ver) catch return;
    std.fs.accessAbsolute(dir, .{}) catch return;
    var meta = readCacheMeta(self, dir) catch return;
    var changed = false;
    if (deprecated) |msg| {
        meta.deprecated = msg;
        changed = true;
    }
    if (yanked) |y| {
        meta.yanked = y;
        changed = true;
    }
    if (!changed) return;
    const meta_json = try cacheMetaJson(self, meta);
    const path = try std.fs.path.join(self.alloc, &.{ dir, cache_meta_file });
    try writeFileAt(self, path, meta_json);
}

fn checkRegistryActionResponse(self: *Ctx, resp: HttpResponse, action: []const u8) !void {
    if (resp.status >= 200 and resp.status < 300) return;
    if (resp.status == 401 or resp.status == 403) {
        return self.fail("registry rejected the token (HTTP {d}) while trying to {s}; check `--token`", .{ resp.status, action });
    }
    if (resp.status == 404) return self.fail("registry returned 404 while trying to {s} (package or version not found)", .{action});
    return self.fail("registry returned HTTP {d} while trying to {s}: {s}", .{ resp.status, action, truncateForMessage(resp.body) });
}

fn cmdYank(self: *Ctx, args: []const []const u8, default_undo: bool) anyerror!u8 {
    var cli = try parseRegistryCli(self, args, true, false);
    cli.undo = cli.undo or default_undo;
    const registry = cli.registry orelse return self.usageFail("`z pkg yank` requires `--registry URL`", .{});
    const root_opt = findProjectRootUp(self.alloc, ".") catch null;
    const token = try requiredToken(self, cli.token, cli.no_auth, root_opt);
    const name = cli.name orelse return self.usageFail("`z pkg yank` requires `<name>[@version]`", .{});
    if (!validPackageName(name)) return self.fail("invalid package name `{s}`", .{name});
    const target_version = try registryActionVersion(self, cli, token);
    const base = std.mem.trimRight(u8, registry, "/");
    const url = try std.fmt.allocPrint(self.alloc, "{s}/packages/{s}/{s}/yank", .{ base, name, target_version });
    const body = if (cli.undo) "{\"yanked\":false}" else "{\"yanked\":true}";
    const action = if (cli.undo) "unyank" else "yank";
    const resp = try httpRequest(self, "POST", url, token, body);
    try checkRegistryActionResponse(self, resp, action);
    try updateCachedAdvisory(self, registry, name, target_version, null, !cli.undo);
    if (cli.undo) {
        try self.printOut("unyanked {s}@{s}\n", .{ name, target_version });
    } else {
        try self.printOut("yanked {s}@{s}\n", .{ name, target_version });
    }
    return 0;
}

fn cmdDeprecate(self: *Ctx, args: []const []const u8) anyerror!u8 {
    const cli = try parseRegistryCli(self, args, false, true);
    const registry = cli.registry orelse return self.usageFail("`z pkg deprecate` requires `--registry URL`", .{});
    const root_opt = findProjectRootUp(self.alloc, ".") catch null;
    const token = try requiredToken(self, cli.token, cli.no_auth, root_opt);
    const name = cli.name orelse return self.usageFail("`z pkg deprecate` requires `<name>[@version]`", .{});
    const message = cli.message orelse return self.usageFail("`z pkg deprecate` requires `--message TEXT`", .{});
    if (!validPackageName(name)) return self.fail("invalid package name `{s}`", .{name});
    const target_version = try registryActionVersion(self, cli, token);
    const base = std.mem.trimRight(u8, registry, "/");
    const url = try std.fmt.allocPrint(self.alloc, "{s}/packages/{s}/{s}/deprecate", .{ base, name, target_version });
    var body = std.ArrayList(u8).init(self.alloc);
    try body.appendSlice("{\"message\": ");
    try jsonString(body.writer(), message);
    try body.appendSlice("}");
    const resp = try httpRequest(self, "POST", url, token, body.items);
    try checkRegistryActionResponse(self, resp, "deprecate");
    try updateCachedAdvisory(self, registry, name, target_version, message, null);
    try self.printOut("deprecated {s}@{s}: {s}\n", .{ name, target_version, message });
    return 0;
}

fn registryMetaForPackage(self: *Ctx, p: LockPackage) ?CacheMeta {
    if (!std.mem.startsWith(u8, p.source, "registry+")) return null;
    const base = p.source["registry+".len..];
    const dir = cacheDirFor(self, base, p.name, p.version) catch return null;
    return readCacheMeta(self, dir) catch null;
}

/// M2-26 advisory output: deprecated/yanked registry packages are usable but
/// must be visible in `list`/`audit` (never a `verify` failure).
fn printRegistryAdvisories(self: *Ctx, lock: Lock) !void {
    for (lock.packages) |p| {
        const meta = registryMetaForPackage(self, p) orelse continue;
        if (meta.deprecated) |msg| {
            if (msg.len == 0) {
                try self.printOut("  warning: {s}@{s} is deprecated\n", .{ p.name, p.version });
            } else {
                try self.printOut("  warning: {s}@{s} is deprecated: {s}\n", .{ p.name, p.version, msg });
            }
        }
        if (meta.yanked) {
            try self.printOut("  warning: {s}@{s} is yanked (installed copy still usable; run `z pkg update` to move)\n", .{ p.name, p.version });
        }
    }
}

fn cmdPublish(self: *Ctx, root: []const u8, args: []const []const u8) anyerror!u8 {
    var dry_run = false;
    var registry: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var no_auth = false;
    var keyfile: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--registry")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--registry` requires a URL", .{});
            registry = args[i];
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--token` requires a value", .{});
            token = args[i];
        } else if (std.mem.eql(u8, arg, "--no-auth")) {
            no_auth = true;
        } else if (std.mem.eql(u8, arg, "--key")) {
            i += 1;
            if (i >= args.len) return self.usageFail("`--key` requires a key file", .{});
            keyfile = args[i];
        } else {
            return self.usageFail("unknown argument `{s}` for `z pkg publish`", .{arg});
        }
    }
    if (registry) |reg| {
        if (dry_run) return self.usageFail("`publish --dry-run` and `--registry` cannot be combined", .{});
        const tok = try requiredToken(self, token, no_auth, root);
        const manifest = try readManifestDir(self, root);
        const manifest_text = std.fs.cwd().readFileAlloc(self.alloc, try std.fs.path.join(self.alloc, &.{ root, "z.pkg" }), 16 * 1024 * 1024) catch
            return self.fail("cannot read z.pkg", .{});
        const files = try collectPackageFiles(self, root);
        var doc_json = std.ArrayList(u8).init(self.alloc);
        const w = doc_json.writer();
        try w.writeAll("{\n  \"name\": ");
        try jsonString(w, manifest.package.name);
        try w.writeAll(",\n  \"version\": ");
        try jsonString(w, manifest.package.version);
        try w.writeAll(",\n  \"edition\": ");
        try jsonString(w, manifest.package.edition);
        try w.writeAll(",\n  \"manifest\": ");
        try jsonString(w, manifest_text);
        try w.writeAll(",\n  \"files\": [");
        for (files, 0..) |f, fi| {
            if (fi != 0) try w.writeAll(",");
            try w.writeAll("\n    { \"path\": ");
            try jsonString(w, f.path);
            try w.writeAll(", \"sha256\": ");
            try jsonString(w, f.sha256);
            try w.writeAll(", \"content_b64\": ");
            try jsonString(w, f.content_b64);
            try w.writeAll(" }");
        }
        try w.writeAll(if (files.len != 0) "\n  ]" else "]");
        try w.writeAll(",\n  \"dependencies\": [");
        for (manifest.dependencies, 0..) |d, di| {
            if (di != 0) try w.writeAll(", ");
            try w.writeAll("{ \"name\": ");
            try jsonString(w, d.name);
            try w.writeAll(", \"version\": ");
            try jsonString(w, d.version_req);
            try w.writeAll(" }");
        }
        try w.writeAll("]");
        if (keyfile) |kf| {
            const kp = try loadEd25519KeyPair(self, kf);
            const digest = try canonicalDigest(self, manifest.package.name, manifest.package.version, manifest.package.edition, files);
            const sig = kp.sign(&digest, null) catch
                return self.fail("ed25519 signing failed", .{});
            const sig_bytes = sig.toBytes();
            const pub_bytes = kp.public_key.toBytes();
            try w.writeAll(",\n  \"signature\": ");
            try jsonString(w, try hexEncode(self.alloc, &sig_bytes));
            try w.writeAll(",\n  \"pubkey\": ");
            try jsonString(w, try hexEncode(self.alloc, &pub_bytes));
        }
        try w.writeAll("\n}\n");
        const base = std.mem.trimRight(u8, reg, "/");
        const url = try std.fmt.allocPrint(self.alloc, "{s}/packages/{s}/{s}", .{ base, manifest.package.name, manifest.package.version });
        const resp = try httpRequest(self, "PUT", url, tok, doc_json.items);
        if (resp.status != 200 and resp.status != 201) {
            return self.fail("registry returned HTTP {d} when publishing `{s}@{s}`: {s}", .{ resp.status, manifest.package.name, manifest.package.version, truncateForMessage(resp.body) });
        }
        const signed = if (keyfile == null) "unsigned" else "signed";
        try self.printOut("published {s} {s} -> {s} ({s})\n", .{ manifest.package.name, manifest.package.version, url, signed });
        return 0;
    }
    if (!dry_run) {
        try self.printErr("offline: publishing to a registry requires `--registry URL --token TOKEN` (plain HTTP; TLS is M3); use `--dry-run` for an offline check\n", .{});
        return 2;
    }
    const manifest = try readManifestDir(self, root);
    const hash = try packageTreeHash(self, root);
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
    if (std.mem.eql(u8, cmd, "keygen")) return cmdKeygen(self, rest);
    if (std.mem.eql(u8, cmd, "yank")) return cmdYank(self, rest, false);
    if (std.mem.eql(u8, cmd, "un-yank")) return cmdYank(self, rest, true);
    if (std.mem.eql(u8, cmd, "deprecate")) return cmdDeprecate(self, rest);
    if (std.mem.eql(u8, cmd, "undeprecate")) {
        return self.usageFail("`undeprecate` is not supported in M2-26 (deprecation messages are advisory registry metadata)", .{});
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
        if (dep.registry) |registry| {
            const resolved = dep.resolved orelse return error.LockStale;
            const dir = cacheDirFor(&ctx, registry, dep.name, resolved) catch return error.LockStale;
            try deps.append(.{ .name = try alloc.dupe(u8, dep.name), .root = dir });
        } else {
            const dep_path = dep.path orelse return error.ManifestInvalid;
            const abs = try std.fs.path.join(alloc, &.{ root, dep_path });
            const real = std.fs.cwd().realpathAlloc(alloc, abs) catch return error.LockStale;
            try deps.append(.{ .name = try alloc.dupe(u8, dep.name), .root = real });
        }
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
    try testing.expectEqualStrings("../mylib", m.dependencies[0].path.?);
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

test "pkg: yank/deprecate require a registry (usage exit 2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf = std.ArrayList(u8).init(a);
    var err_buf = std.ArrayList(u8).init(a);
    const out_w = out_buf.writer();
    const err_w = err_buf.writer();
    var ctx = Ctx{ .alloc = a, .out = out_w.any(), .err = err_w.any() };
    try expectExit(dispatch(&ctx, &.{ "yank", "mylib@0.1.0" }), 2);
    try testing.expect(std.mem.indexOf(u8, ctx.err_msg.?, "requires `--registry") != null);
    ctx.err_msg = null;
    try expectExit(dispatch(&ctx, &.{ "deprecate", "mylib@0.1.0", "--message", "x" }), 2);
    try testing.expect(std.mem.indexOf(u8, ctx.err_msg.?, "requires `--registry") != null);
    ctx.err_msg = null;
    // `undeprecate` is explicitly unsupported (usage, not silent offline).
    try expectExit(dispatch(&ctx, &.{"undeprecate"}), 2);
    try testing.expect(std.mem.indexOf(u8, ctx.err_msg.?, "not supported") != null);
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
    try testing.expect(std.mem.indexOf(u8, err_buf.items, "requires `--registry") != null);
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

// ---------------------------------------------------------------------------
// M2-23 registry tests: in-process HTTP registry stub + publish/fetch/sign.
// ---------------------------------------------------------------------------

const TestRegistry = struct {
    alloc: std.mem.Allocator,
    listener: std.net.Server,
    thread: ?std.Thread = null,
    mutex: std.Thread.Mutex = .{},
    packages: std.StringHashMap([]const u8),
    yanked: std.StringHashMap(bool),
    deprecated: std.StringHashMap([]const u8),
    old_index_format: bool = false,
    token: ?[]const u8 = null,
    force_status: ?u16 = null,
    delay_ms: u64 = 0,
    requests: usize = 0,
    stopping: bool = false,

    fn start() !*TestRegistry {
        const alloc = std.heap.page_allocator;
        const self = try alloc.create(TestRegistry);
        const addr = try std.net.Address.parseIp("127.0.0.1", 0);
        const listener = try addr.listen(.{ .reuse_address = true });
        self.* = .{
            .alloc = alloc,
            .listener = listener,
            .packages = std.StringHashMap([]const u8).init(alloc),
            .yanked = std.StringHashMap(bool).init(alloc),
            .deprecated = std.StringHashMap([]const u8).init(alloc),
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    fn stop(self: *TestRegistry) void {
        // Unblock `accept()` with a dummy connection, then let the loop exit.
        self.mutex.lock();
        self.stopping = true;
        self.mutex.unlock();
        if (std.net.tcpConnectToAddress(self.listener.listen_address)) |conn| {
            conn.close();
        } else |_| {}
        if (self.thread) |t| t.join();
        self.thread = null;
        self.listener.deinit();
    }

    fn baseUrl(self: *TestRegistry, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{self.listener.listen_address.getPort()});
    }

    fn seed(self: *TestRegistry, name: []const u8, ver: []const u8, body: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ name, ver });
        try self.packages.put(key, try self.alloc.dupe(u8, body));
    }

    fn getStored(self: *TestRegistry, alloc: std.mem.Allocator, name: []const u8, ver: []const u8) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ name, ver }) catch return null;
        const value = self.packages.get(key) orelse return null;
        return alloc.dupe(u8, value) catch null;
    }

    fn serveLoop(self: *TestRegistry) void {
        while (true) {
            const conn = self.listener.accept() catch return;
            defer conn.stream.close();
            self.handle(conn.stream) catch {};
            self.mutex.lock();
            const stopping = self.stopping;
            self.mutex.unlock();
            if (stopping) return;
        }
    }

    fn handle(self: *TestRegistry, stream: std.net.Stream) !void {
        var buf = std.ArrayList(u8).init(self.alloc);
        var tmp: [8192]u8 = undefined;
        var head_end: ?usize = null;
        while (head_end == null) {
            const n = try stream.read(&tmp);
            if (n == 0) return;
            try buf.appendSlice(tmp[0..n]);
            head_end = std.mem.indexOf(u8, buf.items, "\r\n\r\n");
            if (buf.items.len > 64 * 1024) return;
        }
        const split = head_end.?;
        var content_length: usize = 0;
        var method: []const u8 = "";
        var path: []const u8 = "";
        var auth: []const u8 = "";
        var it = std.mem.splitSequence(u8, buf.items[0..split], "\r\n");
        var first = true;
        while (it.next()) |line| {
            if (first) {
                first = false;
                var parts = std.mem.splitScalar(u8, line, ' ');
                method = parts.next() orelse "";
                path = parts.next() orelse "";
                continue;
            }
            const c = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const nm = std.mem.trim(u8, line[0..c], " \t");
            const val = std.mem.trim(u8, line[c + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(nm, "content-length")) content_length = std.fmt.parseInt(usize, val, 10) catch 0;
            if (std.ascii.eqlIgnoreCase(nm, "authorization")) auth = val;
        }
        var body = std.ArrayList(u8).init(self.alloc);
        try body.appendSlice(buf.items[split + 4 ..]);
        while (body.items.len < content_length) {
            const n = try stream.read(&tmp);
            if (n == 0) break;
            try body.appendSlice(tmp[0..n]);
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        self.requests += 1;
        if (self.delay_ms != 0) std.time.sleep(self.delay_ms * std.time.ns_per_ms);
        if (self.force_status) |st| {
            try respond(stream, st, "forced");
            return;
        }
        try self.route(stream, method, path, auth, body.items);
    }

    fn checkToken(self: *TestRegistry, auth: []const u8) bool {
        const tok = self.token orelse return true;
        var expected_buf: [160]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buf, "Bearer {s}", .{tok}) catch return false;
        return std.mem.eql(u8, auth, expected);
    }

    fn route(self: *TestRegistry, stream: std.net.Stream, method: []const u8, path: []const u8, auth: []const u8, body: []const u8) !void {
        if (std.mem.eql(u8, path, "/health")) {
            try respond(stream, 200, "{\"status\":\"ok\"}");
            return;
        }
        if (std.mem.startsWith(u8, path, "/packages/")) {
            const rest = path["/packages/".len..];
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                const name = rest[0..slash];
                const ver = rest[slash + 1 ..];
                if (std.mem.eql(u8, method, "PUT")) {
                    if (!self.checkToken(auth)) {
                        try respond(stream, 401, "{\"error\":\"unauthorized\"}");
                        return;
                    }
                    const key = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ name, ver });
                    try self.packages.put(key, try self.alloc.dupe(u8, body));
                    try respond(stream, 201, "{\"ok\":true}");
                    return;
                }
                if (std.mem.eql(u8, method, "POST")) {
                    // /packages/<name>/<version>/{yank,deprecate}
                    var segs = std.mem.splitScalar(u8, path, '/');
                    _ = segs.next(); // ""
                    _ = segs.next(); // "packages"
                    const n = segs.next() orelse "";
                    const v = segs.next() orelse "";
                    const action = segs.next() orelse "";
                    if (!self.checkToken(auth)) {
                        try respond(stream, 401, "{\"error\":\"unauthorized\"}");
                        return;
                    }
                    const key = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ n, v });
                    if (!self.packages.contains(key)) {
                        try respond(stream, 404, "{\"error\":\"not found\"}");
                        return;
                    }
                    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch {
                        try respond(stream, 400, "{\"error\":\"bad json\"}");
                        return;
                    };
                    defer parsed.deinit();
                    if (std.mem.eql(u8, action, "yank")) {
                        const y = parsed.value.object.get("yanked") orelse {
                            try respond(stream, 400, "{\"error\":\"missing yanked\"}");
                            return;
                        };
                        if (y != .bool) {
                            try respond(stream, 400, "{\"error\":\"yanked must be bool\"}");
                            return;
                        }
                        try self.yanked.put(key, y.bool);
                        try respond(stream, 200, "{\"ok\":true}");
                        return;
                    }
                    if (std.mem.eql(u8, action, "deprecate")) {
                        const m = parsed.value.object.get("message") orelse {
                            try respond(stream, 400, "{\"error\":\"missing message\"}");
                            return;
                        };
                        if (m != .string) {
                            try respond(stream, 400, "{\"error\":\"message must be string\"}");
                            return;
                        }
                        try self.deprecated.put(key, try self.alloc.dupe(u8, m.string));
                        try respond(stream, 200, "{\"ok\":true}");
                        return;
                    }
                    try respond(stream, 404, "{\"error\":\"unknown action\"}");
                    return;
                }
                if (std.mem.eql(u8, method, "GET")) {
                    const key = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ name, ver });
                    if (self.packages.get(key)) |doc| {
                        try respond(stream, 200, doc);
                    } else {
                        try respond(stream, 404, "{\"error\":\"not found\"}");
                    }
                    return;
                }
            }
        }
        if (std.mem.startsWith(u8, path, "/index/")) {
            const name = path["/index/".len..];
            var version_keys = std.ArrayList([]const u8).init(self.alloc);
            var kit = self.packages.keyIterator();
            while (kit.next()) |k| {
                const key = k.*;
                if (std.mem.startsWith(u8, key, name) and key.len > name.len and key[name.len] == '/') {
                    try version_keys.append(key);
                }
            }
            sortStrings(version_keys.items);
            var out = std.ArrayList(u8).init(self.alloc);
            const w = out.writer();
            try w.writeAll("{\"name\": ");
            try jsonString(w, name);
            try w.writeAll(", \"versions\": [");
            for (version_keys.items, 0..) |key, idx| {
                if (idx != 0) try w.writeAll(", ");
                const v = key[name.len + 1 ..];
                if (self.old_index_format) {
                    try jsonString(w, v);
                } else {
                    try w.writeAll("{\"version\": ");
                    try jsonString(w, v);
                    if (self.yanked.get(key) orelse false) try w.writeAll(", \"yanked\": true");
                    if (self.deprecated.get(key)) |msg| {
                        try w.writeAll(", \"deprecated\": ");
                        try jsonString(w, msg);
                    }
                    try w.writeAll("}");
                }
            }
            try w.writeAll("]}");
            try respond(stream, 200, out.items);
            return;
        }
        try respond(stream, 404, "{\"error\":\"not found\"}");
    }

    fn respond(stream: std.net.Stream, status: u16, body: []const u8) !void {
        var head: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&head, "HTTP/1.1 {d} {s}\r\nContent-Length: {d}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n", .{
            status, reasonText(status), body.len,
        });
        try stream.writeAll(text);
        try stream.writeAll(body);
    }

    fn reasonText(status: u16) []const u8 {
        return switch (status) {
            200 => "OK",
            201 => "Created",
            401 => "Unauthorized",
            404 => "Not Found",
            500 => "Internal Server Error",
            else => "Status",
        };
    }
};

fn mutateAfter(alloc: std.mem.Allocator, doc: []const u8, marker: []const u8, hex_mode: bool) ![]u8 {
    const idx = std.mem.indexOf(u8, doc, marker) orelse return alloc.dupe(u8, doc);
    var out = try alloc.dupe(u8, doc);
    const pos = idx + marker.len;
    if (pos < out.len) {
        if (hex_mode) {
            out[pos] = if (out[pos] == 'a') 'b' else 'a';
        } else {
            out[pos] = if (out[pos] == 'A') 'B' else 'A';
        }
    }
    return out;
}

fn extractPubkey(out: []const u8) []const u8 {
    const marker = "pubkey: ";
    const idx = std.mem.indexOf(u8, out, marker) orelse return "";
    return std.mem.trim(u8, out[idx + marker.len ..], " \t\r\n");
}

fn makeSignedKey(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, cap: *Captured) !struct { keyfile: []const u8, pubkey: []const u8 } {
    try tmp.dir.makePath("keys");
    const keys_dir = try absOf(tmp, alloc, "keys");
    cap.reset();
    try expectExit(cmdKeygen(&cap.ctx, &.{ "--out", keys_dir }), 0);
    const pubkey = try alloc.dupe(u8, extractPubkey(cap.out_buf.items));
    const keyfile = try std.fs.path.join(alloc, &.{ keys_dir, "id_ed25519" });
    return .{ .keyfile = keyfile, .pubkey = pubkey };
}

fn publishRegistry(cap: *Captured, root: []const u8, base: []const u8, token: []const u8, keyfile: ?[]const u8) !void {
    var args = std.ArrayList([]const u8).init(cap.alloc);
    try args.appendSlice(&.{ "--registry", base, "--token", token });
    if (keyfile) |k| try args.appendSlice(&.{ "--key", k });
    cap.reset();
    try expectExit(cmdPublish(&cap.ctx, root, args.items), 0);
}

fn rewriteSrc(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, dir: []const u8, ver: []const u8, body: []const u8) !void {
    try writePackage(tmp, alloc, dir, "mylib", ver, "");
    try writeRel(tmp, alloc, try std.fs.path.join(alloc, &.{ dir, "src/mod.z" }), body);
}

test "pkg: registry publish/add/verify/update with ed25519 signatures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cap = try Captured.init(a);
    const keys = try makeSignedKey(&tmp, a, cap);
    try testing.expectEqual(@as(usize, 64), keys.pubkey.len);

    const lib = try absOf(&tmp, a, "lib");
    try rewriteSrc(&tmp, a, "lib", "0.1.0", "pub fn value() -> i32 {\n    return 1;\n}\n");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");

    const srv = try TestRegistry.start();
    defer srv.stop();
    const base = try srv.baseUrl(a);
    test_cache_override = try absOf(&tmp, a, "cache");
    defer test_cache_override = null;

    // publish signed 0.1.0
    try publishRegistry(cap, lib, base, "test-token", keys.keyfile);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "published mylib 0.1.0") != null);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "(signed)") != null);
    try testing.expectEqual(@as(usize, 1), srv.requests);

    // add from registry with trust
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--version", "^0.1.0", "--trust-key", keys.pubkey }), 0);
    const manifest_text = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest_text, "registry = ") != null);
    try testing.expect(std.mem.indexOf(u8, manifest_text, "resolved = \"0.1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, manifest_text, "[trust]") != null);
    try testing.expect(std.mem.indexOf(u8, manifest_text, keys.pubkey) != null);
    const lock_text = try readRel(&tmp, a, "app/z.lock");
    try testing.expect(std.mem.indexOf(u8, lock_text, "registry+") != null);
    try testing.expect(std.mem.indexOf(u8, lock_text, "\"signature_status\": \"verified\"") != null);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    // dependencyRoots points at the cache
    const roots = try dependencyRoots(a, app);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expect(std.mem.indexOf(u8, roots[0].root, "cache") != null);
    // list / sbom expose signature status
    cap.reset();
    try expectExit(cmdList(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "signature:verified") != null);
    cap.reset();
    try expectExit(cmdSbom(&cap.ctx, app, &.{ "-o", "sbom.json" }), 0);
    const sbom = try readRel(&tmp, a, "app/sbom.json");
    try testing.expect(std.mem.indexOf(u8, sbom, "z:signature_status") != null);

    // update re-resolves registry dependency to 0.1.1
    try rewriteSrc(&tmp, a, "lib", "0.1.1", "pub fn value() -> i32 {\n    return 2;\n}\n");
    try publishRegistry(cap, lib, base, "test-token", keys.keyfile);
    cap.reset();
    try expectExit(cmdUpdate(&cap.ctx, app, &.{ "--trust-key", keys.pubkey }), 0);
    const manifest2 = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest2, "resolved = \"0.1.1\"") != null);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
}

test "pkg: registry rejects tampered content, bad signatures, 404, traversal, timeout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cap = try Captured.init(a);
    const keys = try makeSignedKey(&tmp, a, cap);
    const lib = try absOf(&tmp, a, "lib");
    try rewriteSrc(&tmp, a, "lib", "0.1.0", "pub fn value() -> i32 {\n    return 1;\n}\n");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");

    const srv = try TestRegistry.start();
    defer srv.stop();
    const base = try srv.baseUrl(a);
    test_cache_override = try absOf(&tmp, a, "cache");
    defer test_cache_override = null;

    try publishRegistry(cap, lib, base, "tok", keys.keyfile);
    const stored = srv.getStored(a, "mylib", "0.1.0").?;

    // Tampered content -> sha256 mismatch (same base64 length, one char differs).
    var tampered = try mutateAfter(a, stored, "\"content_b64\": \"", false);
    try srv.seed("mylib", "0.1.0", tampered);
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--trust-key", keys.pubkey }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "sha256 mismatch") != null);

    // Bad signature -> rejected.
    tampered = try mutateAfter(a, stored, "\"signature\": \"", true);
    try srv.seed("mylib", "0.1.0", tampered);
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--trust-key", keys.pubkey }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "signature verification failed") != null);

    // Unsigned package + trusted keys -> rejected.
    try srv.seed("mylib", "0.1.0", stored);
    try publishRegistry(cap, lib, base, "tok", null);
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--trust-key", keys.pubkey }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "unsigned but trusted") != null);

    // Path traversal rejected before hashing.
    const traversal = try std.mem.replaceOwned(u8, a, stored, "src/mod.z", "../evil.z");
    try srv.seed("mylib", "0.1.0", traversal);
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--trust-key", keys.pubkey }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "path traversal") != null);

    // 404 for a package that does not exist.
    try srv.seed("mylib", "0.1.0", stored);
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "nosuchpkg" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "no versions") != null);

    // Non-2xx publish response is an error.
    try writePackage(&tmp, a, "badlib", "badlib", "0.1.0", "");
    const badlib = try absOf(&tmp, a, "badlib");
    srv.force_status = 500;
    cap.reset();
    try expectExit(cmdPublish(&cap.ctx, badlib, &.{ "--registry", base, "--token", "tok" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "HTTP 500") != null);
    srv.force_status = null;

    // Bounded timeout (test override 150ms, server delays 500ms).
    srv.delay_ms = 500;
    test_timeout_override = 150;
    defer test_timeout_override = null;
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "timed out") != null);
    srv.delay_ms = 0;

    // https is rejected (TLS is M3).
    cap.reset();
    try expectExit(cmdPublish(&cap.ctx, badlib, &.{ "--registry", "https://127.0.0.1:1", "--token", "t" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "TLS") != null);
}

test "pkg: keygen writes a 0600 ed25519 seed and hex pubkey" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("keys");
    const keys_dir = try absOf(&tmp, a, "keys");
    var cap = try Captured.init(a);
    cap.reset();
    try expectExit(cmdKeygen(&cap.ctx, &.{ "--out", keys_dir }), 0);
    const pubkey = extractPubkey(cap.out_buf.items);
    try testing.expectEqual(@as(usize, 64), pubkey.len);
    const seed_text = try readRel(&tmp, a, "keys/id_ed25519");
    try testing.expectEqual(@as(usize, 64), std.mem.trim(u8, seed_text, " \t\r\n").len);
    const pub_text = try readRel(&tmp, a, "keys/id_ed25519.pub");
    try testing.expectEqualStrings(pubkey, std.mem.trim(u8, pub_text, " \t\r\n"));
    const stat = try std.fs.cwd().statFile(try std.fs.path.join(a, &.{ keys_dir, "id_ed25519" }));
    try testing.expectEqual(@as(std.fs.File.Mode, 0o600), stat.mode & 0o777);
    // Refuse to overwrite existing keys.
    cap.reset();
    try expectExit(cmdKeygen(&cap.ctx, &.{ "--out", keys_dir }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "refusing to overwrite") != null);
}

test "pkg: manifest [trust] keys parse + registry dependency shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cap = try Captured.init(a);
    const text =
        \\[package]
        \\name = "app"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
        \\[dependencies]
        \\mylib = { registry = "http://127.0.0.1:8080", version = "^0.1.0", resolved = "0.1.2" }
        \\
        \\[trust]
        \\keys = ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
        \\
    ;
    const m = try parseManifest(&cap.ctx, text);
    try testing.expectEqual(@as(usize, 1), m.dependencies.len);
    try testing.expectEqualStrings("http://127.0.0.1:8080", m.dependencies[0].registry.?);
    try testing.expectEqualStrings("0.1.2", m.dependencies[0].resolved.?);
    try testing.expectEqual(@as(usize, 1), m.trust_keys.len);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", m.trust_keys[0]);
}

test "pkg: registry yank/deprecate skip yanked, warn deprecated, auth/404" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cap = try Captured.init(a);
    const lib = try absOf(&tmp, a, "lib");
    try rewriteSrc(&tmp, a, "lib", "0.1.0", "pub fn value() -> i32 {\n    return 1;\n}\n");
    try writePackage(&tmp, a, "app", "app", "0.1.0", "");
    const app = try absOf(&tmp, a, "app");
    try writePackage(&tmp, a, "app2", "app2", "0.1.0", "");
    const app2 = try absOf(&tmp, a, "app2");

    const srv = try TestRegistry.start();
    defer srv.stop();
    srv.token = "tok";
    const base = try srv.baseUrl(a);
    test_cache_override = try absOf(&tmp, a, "cache");
    defer test_cache_override = null;

    try publishRegistry(cap, lib, base, "tok", null); // unsigned 0.1.0
    try rewriteSrc(&tmp, a, "lib", "0.1.1", "pub fn value() -> i32 {\n    return 2;\n}\n");
    try publishRegistry(cap, lib, base, "tok", null); // unsigned 0.1.1

    // yank 0.1.1
    cap.reset();
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib@0.1.1" }, false), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "yanked mylib@0.1.1") != null);

    // add must skip the yanked 0.1.1 and resolve 0.1.0
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app, app, &.{ "--registry", base, "mylib", "--version", "^0.1.0" }), 0);
    const manifest = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest, "resolved = \"0.1.0\"") != null);

    // deprecate the installed 0.1.0 -> warnings in list/audit (advisory only)
    cap.reset();
    try expectExit(cmdDeprecate(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib@0.1.0", "--message", "use 0.2" }), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "deprecated mylib@0.1.0: use 0.2") != null);
    cap.reset();
    try expectExit(cmdList(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "warning: mylib@0.1.0 is deprecated: use 0.2") != null);
    cap.reset();
    try expectExit(cmdAudit(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "warning: mylib@0.1.0 is deprecated: use 0.2") != null);
    // verify stays green (advisory metadata does not fail verification)
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);

    // exact hit on a yanked version -> explicit rejection
    cap.reset();
    try expectExit(cmdAdd(&cap.ctx, app2, app2, &.{ "--registry", base, "mylib@0.1.1" }), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "is yanked") != null);

    // wrong token -> 401; unknown version -> 404; missing --message -> usage
    cap.reset();
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", base, "--token", "bad", "mylib@0.1.1" }, false), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "rejected the token") != null);
    cap.reset();
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib@9.9.9" }, false), 1);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "not found") != null);
    cap.reset();
    try expectExit(cmdDeprecate(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib@0.1.0" }), 2);
    try testing.expect(std.mem.indexOf(u8, cap.ctx.err_msg.?, "requires `--message") != null);

    // unyank 0.1.1 -> update moves to the newest non-yanked version
    cap.reset();
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib@0.1.1", "--undo" }, false), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "unyanked mylib@0.1.1") != null);
    cap.reset();
    try expectExit(cmdUpdate(&cap.ctx, app, &.{}), 0);
    const manifest2 = try readRel(&tmp, a, "app/z.pkg");
    try testing.expect(std.mem.indexOf(u8, manifest2, "resolved = \"0.1.1\"") != null);
    cap.reset();
    try expectExit(cmdVerify(&cap.ctx, app, &.{}), 0);
    cap.reset();
    try expectExit(cmdList(&cap.ctx, app, &.{}), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "is deprecated") == null);

    // no-version yank targets the highest non-yanked version (0.1.1 now)
    cap.reset();
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", base, "--token", "tok", "mylib" }, false), 0);
    try testing.expect(std.mem.indexOf(u8, cap.out_buf.items, "yanked mylib@0.1.1") != null);

    // index parsing: old string format + new object fields
    const old_idx = try parseRegistryIndexJson(&cap.ctx, "{\"name\":\"mylib\",\"versions\":[\"0.1.0\"]}", "mylib");
    try testing.expectEqual(@as(usize, 1), old_idx.versions.len);
    try testing.expect(!old_idx.versions[0].yanked);
    try testing.expect(old_idx.versions[0].deprecated == null);
    const new_idx = try parseRegistryIndexJson(
        &cap.ctx,
        "{\"name\":\"mylib\",\"versions\":[{\"version\":\"0.2.0\",\"yanked\":true},{\"version\":\"0.3.0\",\"deprecated\":\"old api\"}]}",
        "mylib",
    );
    try testing.expectEqual(@as(usize, 2), new_idx.versions.len);
    try testing.expect(new_idx.versions[0].yanked);
    try testing.expectEqualStrings("old api", new_idx.versions[1].deprecated.?);
}

test "pkg: registry index older format is accepted (no yank metadata)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cap = try Captured.init(a);
    // Old format used by a pre-M2-26 stub: plain string versions.
    const idx = try parseRegistryIndexJson(&cap.ctx, "{\"name\":\"legacy\",\"versions\":[\"0.1.0\",\"0.1.1\"]}", "legacy");
    try testing.expectEqual(@as(usize, 2), idx.versions.len);
    try testing.expect(!idx.versions[0].yanked);
    try testing.expect(!idx.versions[1].yanked);
    try testing.expectEqualStrings("0.1.1", idx.versions[1].version);
    // Name mismatch is still rejected.
    try testing.expectError(error.PkgFailed, parseRegistryIndexJson(&cap.ctx, "{\"name\":\"other\",\"versions\":[\"0.1.0\"]}", "legacy"));
}

test "pkg: audit version requirement matching (M3-27)" {
    try testing.expect(versionReqMatches("*", "0.1.0"));
    try testing.expect(versionReqMatches("0.1.0", "0.1.0"));
    try testing.expect(!versionReqMatches("0.2.0", "0.1.0"));
    try testing.expect(versionReqMatches(">=0.1.0", "0.1.0"));
    try testing.expect(versionReqMatches(">=0.1.0", "0.2.0"));
    try testing.expect(!versionReqMatches(">=1.0.0", "0.9.9"));
    try testing.expect(versionReqMatches("<2.0.0", "1.9.0"));
    try testing.expect(!versionReqMatches("<1.0.0", "1.0.0"));
    try testing.expectEqual(@as(i32, -1), versionCompare("1.2.3", "1.2.10"));
    try testing.expectEqual(@as(i32, 1), versionCompare("2.0.0", "1.9.9"));
    try testing.expectEqual(@as(i32, 0), versionCompare("1.0.0", "1.0.0"));
}

// ---------------------------------------------------------------------------
// M3-32 registry auth tests
// ---------------------------------------------------------------------------

test "pkg auth: token source priority --token > Z_PKG_TOKEN > z.pkg token_env" {
    try testing.expectEqualStrings("cli", resolveRegistryTokenSources("cli", "env", "MANIFEST_TOKEN", "manifest").?);
    try testing.expectEqualStrings("env", resolveRegistryTokenSources(null, "env", "MANIFEST_TOKEN", "manifest").?);
    try testing.expectEqualStrings("manifest", resolveRegistryTokenSources(null, null, "MANIFEST_TOKEN", "manifest").?);
    try testing.expect(resolveRegistryTokenSources(null, "", "", "") == null);
    try testing.expect(resolveRegistryTokenSources(null, null, "MANIFEST_TOKEN", null) == null);
    // Empty manifest env value falls through to nothing (no lower source exists).
    try testing.expect(resolveRegistryTokenSources(null, null, "MANIFEST_TOKEN", "") == null);
}

test "pkg auth: token length and CR/LF validation" {
    try validateRegistryToken("tok");
    var long: [512]u8 = undefined;
    @memset(&long, 'a');
    try validateRegistryToken(&long);
    try testing.expectError(error.TokenEmpty, validateRegistryToken(""));
    var too_long: [513]u8 = undefined;
    @memset(&too_long, 'a');
    try testing.expectError(error.TokenTooLong, validateRegistryToken(&too_long));
    try testing.expectError(error.TokenHasControlChars, validateRegistryToken("abc\r\ndef"));
    try testing.expectError(error.TokenHasControlChars, validateRegistryToken("abc\n"));
    try testing.expectError(error.TokenHasControlChars, validateRegistryToken("abc\r"));
}

test "pkg auth: write operation rejects missing token / --no-auth clearly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cap = try Captured.init(a);
    // --no-auth is only for anonymous reads; yank is a write -> usage error.
    try expectExit(cmdYank(&cap.ctx, &.{ "--registry", "http://127.0.0.1:1", "--no-auth", "mylib@1.0.0" }, false), 2);
    const msg = cap.ctx.err_msg orelse "";
    try testing.expect(std.mem.indexOf(u8, msg, "write operation requires a token") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "--no-auth") != null);
}

test "pkg auth: Authorization Bearer header is emitted only for valid tokens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf = std.ArrayList(u8).init(a);
    try appendAuthorizationHeader(buf.writer(), "secret-token");
    try testing.expectEqualStrings("Authorization: Bearer secret-token\r\n", buf.items);
    try testing.expectError(error.TokenHasControlChars, appendAuthorizationHeader(buf.writer(), "bad\r\n"));
    try testing.expectError(error.TokenEmpty, appendAuthorizationHeader(buf.writer(), ""));
}
