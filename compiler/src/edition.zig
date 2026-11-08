//! Language edition registry and inference (spec §13.4).
//!
//! An edition is a syntax-level compatibility boundary declared in `z.pkg`:
//!
//!     [package]
//!     edition = "z2026"
//!
//! Known editions (M3-5): `z2026` (M1/M2 baseline) and `z2028` (next edition).
//! `parse`/`describe` operate on the textual name; `infer` walks up from a
//! source path to the nearest `z.pkg`, reads its `[package].edition`, and
//! defaults to `z2026` when no manifest is found. Unknown editions are an
//! error (`error.UnknownEdition`); `unknownEditionMessage` renders the
//! actionable message (including the known list) for CLI/diagnostic wiring.
//!
//! Public API (main.zig wiring suggestion at the bottom of this header):
//!   pub const Edition = enum { z2026, z2028 }
//!   pub fn parse(text) !Edition        // error.UnknownEdition when unknown
//!   pub fn parseOptional(text) ?Edition
//!   pub fn name(e) []const u8
//!   pub fn describe(e) []const u8
//!   pub fn infer(alloc, start_path) !Edition
//!   pub fn manifestEdition(text) ManifestEdition  (.known/.unknown/.absent)
//!   pub fn unknownEditionMessage(alloc, raw) ![]u8
//!   pub fn knownEditionsText(alloc) ![]u8
//!
//! Wiring suggestion:
//!   const edition = @import("edition.zig");
//!   pub const default_edition = edition.Edition.z2026;
//!   // `z version`: const ed = edition.infer(alloc, ".") catch |e| ...;
//!   //             stdout.print("z {s} (edition {s}...)", .{ version, edition.name(ed) });
//!
//! Limitations: the registry is compile-time (add new editions here + RFC); no
//! per-file `//! edition:` override; `fix.zig` keeps its own known-edition list
//! (kept in sync manually until a later refactor).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Edition = enum {
    z2026,
    z2028,

    pub fn name(self: Edition) []const u8 {
        return @tagName(self);
    }

    /// Human-readable description used by `z version --verbose`/diagnostics.
    pub fn describe(self: Edition) []const u8 {
        return switch (self) {
            .z2026 => "z2026 (M1/M2 baseline; RFC-0001 semicolons)",
            .z2028 => "z2028 (next edition; syntax changes require RFCs)",
        };
    }
};

pub const default_edition = Edition.z2026;

pub const known_editions = [_]Edition{ .z2026, .z2028 };

/// Textual names of known editions (Lead-facing convenience constant).
pub const known = [_][]const u8{ "z2026", "z2028" };

/// Result of inspecting a `z.pkg` text for its edition (no allocation; the
/// `.unknown` payload is a slice into the input text).
pub const ManifestEdition = union(enum) {
    known: Edition,
    unknown: []const u8,
    absent,
};

pub fn parse(text: []const u8) !Edition {
    return parseOptional(text) orelse error.UnknownEdition;
}

/// Non-erroring variant: `null` when the text is not a known edition.
pub fn parseOptional(text: []const u8) ?Edition {
    const t = std.mem.trim(u8, text, " \t\r\n\"'");
    for (known_editions) |e| {
        if (std.mem.eql(u8, t, e.name())) return e;
    }
    return null;
}

pub fn name(e: Edition) []const u8 {
    return e.name();
}

pub fn describe(e: Edition) []const u8 {
    return e.describe();
}

/// Inspect already-loaded `z.pkg` text. The first `edition = "..."` line wins;
/// comments/blank lines are ignored; a missing line yields `.absent`.
pub fn manifestEdition(text: []const u8) ManifestEdition {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.mem.eql(u8, key, "edition")) continue;
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (value.len < 2 or value[0] != '"') return .{ .unknown = value };
        const close = std.mem.indexOfScalarPos(u8, value, 1, '"') orelse return .{ .unknown = value };
        const raw_value = value[1..close];
        if (parseOptional(raw_value)) |e| return .{ .known = e };
        return .{ .unknown = raw_value };
    }
    return .absent;
}

pub fn knownEditionsText(alloc: Allocator) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    for (known_editions, 0..) |e, i| {
        if (i != 0) try out.appendSlice(", ");
        try out.appendSlice(e.name());
    }
    return out.toOwnedSlice();
}

pub fn unknownEditionMessage(alloc: Allocator, raw: []const u8) ![]u8 {
    const known_text = try knownEditionsText(alloc);
    return std.fmt.allocPrint(
        alloc,
        "unknown edition `{s}` (known editions: {s}); update z.pkg or add the edition in compiler/src/edition.zig",
        .{ raw, known_text },
    );
}

/// Policy helper for CLI wiring: `--edition` takes precedence over the
/// manifest; callers should warn (not fail) when they differ. Returns null when
/// equal, otherwise a one-line warning message.
pub fn mismatchMessage(alloc: Allocator, cli: Edition, manifest: Edition) !?[]u8 {
    if (cli == manifest) return null;
    return try std.fmt.allocPrint(
        alloc,
        "warning: command-line edition `{s}` differs from z.pkg edition `{s}`; using `{s}` (CLI takes precedence)",
        .{ cli.name(), manifest.name(), cli.name() },
    );
}

/// Find the nearest `z.pkg` walking up from `start_path` (file or directory).
/// Returns an absolute path, or null when none is found.
pub fn findManifest(alloc: Allocator, start_path: []const u8) !?[]const u8 {
    const dir = try startDir(alloc, start_path) orelse return null;
    var current = dir;
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ current, "z.pkg" });
        if (std.fs.accessAbsolute(candidate, .{})) |_| return candidate else |_| {}
        const parent = std.fs.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
}

/// Infer the edition for `start_path`: nearest `z.pkg` wins, otherwise the
/// default (`z2026`). Unreadable/missing edition lines fall back to the default;
/// an unknown edition name returns `error.UnknownEdition`.
pub fn infer(alloc: Allocator, start_path: []const u8) !Edition {
    const manifest_path = try findManifest(alloc, start_path) orelse return default_edition;
    const text = std.fs.cwd().readFileAlloc(alloc, manifest_path, 16 * 1024 * 1024) catch return default_edition;
    return switch (manifestEdition(text)) {
        .known => |e| e,
        .unknown => error.UnknownEdition,
        .absent => default_edition,
    };
}

/// Same as `infer` but also returns the manifest path that produced the result
/// (null => default edition, no manifest found). Useful for `z version` output
/// and diagnostics.
pub const Inferred = struct {
    edition: Edition,
    manifest_path: ?[]const u8,
};

pub fn inferWithSource(alloc: Allocator, start_path: []const u8) !Inferred {
    const manifest_path = try findManifest(alloc, start_path);
    if (manifest_path == null) return .{ .edition = default_edition, .manifest_path = null };
    const text = std.fs.cwd().readFileAlloc(alloc, manifest_path.?, 16 * 1024 * 1024) catch
        return .{ .edition = default_edition, .manifest_path = manifest_path };
    return switch (manifestEdition(text)) {
        .known => |e| .{ .edition = e, .manifest_path = manifest_path },
        .unknown => error.UnknownEdition,
        .absent => .{ .edition = default_edition, .manifest_path = manifest_path },
    };
}

fn startDir(alloc: Allocator, start_path: []const u8) !?[]const u8 {
    const real = std.fs.cwd().realpathAlloc(alloc, start_path) catch return null;
    const stat = std.fs.cwd().statFile(real) catch return null;
    if (stat.kind != .directory) {
        return @as(?[]const u8, try alloc.dupe(u8, std.fs.path.dirname(real) orelse "."));
    }
    return real;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn writeRel(tmp: *std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.makePath(parent);
    try tmp.dir.writeFile(.{ .sub_path = rel, .data = data });
}

fn writeManifest(tmp: *std.testing.TmpDir, rel: []const u8, edition: ?[]const u8) !void {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try buf.appendSlice("[package]\nname = \"demo\"\nversion = \"0.1.0\"\n");
    if (edition) |e| try buf.writer().print("edition = \"{s}\"\n", .{e});
    try writeRel(tmp, rel, buf.items);
}

test "edition: parse known/unknown names" {
    try testing.expectEqual(Edition.z2026, try parse("z2026"));
    try testing.expectEqual(Edition.z2028, try parse(" z2028\n"));
    try testing.expectEqual(Edition.z2026, try parse("\"z2026\""));
    try testing.expectError(error.UnknownEdition, parse("z2027"));
    try testing.expectError(error.UnknownEdition, parse(""));
    try testing.expectError(error.UnknownEdition, parse("Z2026")); // case-sensitive
    try testing.expectEqual(Edition.z2026, parseOptional("z2026").?);
    try testing.expect(parseOptional("z2027") == null);
}

test "edition: name/describe/known list" {
    try testing.expectEqualStrings("z2026", name(Edition.z2026));
    try testing.expectEqualStrings("z2028", name(Edition.z2028));
    try testing.expect(std.mem.indexOf(u8, describe(Edition.z2026), "z2026") != null);
    try testing.expect(std.mem.indexOf(u8, describe(Edition.z2028), "z2028") != null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("z2026, z2028", try knownEditionsText(arena.allocator()));
}

test "edition: manifestEdition known/unknown/absent" {
    const mknown = manifestEdition("[package]\nname = \"a\"\nedition = \"z2028\"\n");
    try testing.expectEqual(Edition.z2028, mknown.known);
    const absent = manifestEdition("[package]\nname = \"a\"\nversion = \"0.1.0\"\n");
    try testing.expect(absent == .absent);
    const unknown = manifestEdition("[package]\nedition = \"z9999\"\n");
    try testing.expectEqualStrings("z9999", unknown.unknown);
    // Commented-out edition lines do not count.
    try testing.expect(manifestEdition("# edition = \"z2028\"\n") == .absent);
    // `edition_foo` is not the edition key.
    try testing.expect(manifestEdition("edition_extra = \"z2028\"\n") == .absent);
}

test "edition: unknown edition message is actionable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const msg = try unknownEditionMessage(arena.allocator(), "z9999");
    try testing.expect(std.mem.indexOf(u8, msg, "unknown edition `z9999`") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "z2026") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "z2028") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "edition.zig") != null);
}

test "edition: infer nearest manifest wins and defaults without one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeManifest(&tmp, "z.pkg", "z2026");
    try writeManifest(&tmp, "sub/z.pkg", "z2028");
    try writeRel(&tmp, "sub/src/main.z", "fn main() -> !void {}\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const sub = try std.fs.path.join(a, &.{ root, "sub" });
    const src = try std.fs.path.join(a, &.{ sub, "src/main.z" });
    try testing.expectEqual(Edition.z2026, try infer(a, root));
    try testing.expectEqual(Edition.z2028, try infer(a, sub));
    // A file path resolves via its parent directory.
    try testing.expectEqual(Edition.z2028, try infer(a, src));
    const inferred = try inferWithSource(a, src);
    try testing.expectEqual(Edition.z2028, inferred.edition);
    try testing.expect(inferred.manifest_path != null);

    // A directory outside any project defaults to z2026.
    const empty = try std.fmt.allocPrint(a, "/tmp/zedition_empty_{d}", .{std.time.milliTimestamp()});
    std.fs.deleteTreeAbsolute(empty) catch {};
    defer std.fs.deleteTreeAbsolute(empty) catch {};
    try std.fs.makeDirAbsolute(empty);
    try testing.expectEqual(Edition.z2026, try infer(a, empty));
}

test "edition: infer unknown edition errors; absent edition defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeManifest(&tmp, "bad/z.pkg", "z9999");
    const bad_root = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "bad" });
    try testing.expectError(error.UnknownEdition, infer(a, bad_root));
    try testing.expectError(error.UnknownEdition, inferWithSource(a, bad_root));

    try writeManifest(&tmp, "noed/z.pkg", null);
    const noed_root = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "noed" });
    try testing.expectEqual(Edition.z2026, try infer(a, noed_root));
}

test "edition: CLI-vs-manifest mismatch policy helper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try mismatchMessage(a, Edition.z2026, Edition.z2026) == null);
    const msg = (try mismatchMessage(a, Edition.z2028, Edition.z2026)).?;
    try testing.expect(std.mem.indexOf(u8, msg, "z2028") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "z2026") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "CLI takes precedence") != null);
}
