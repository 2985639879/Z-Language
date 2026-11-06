//! `z fmt` — the single authority for .z and .zui formatting (§3.1.5,
//! §11.1.6). Formatting must be stable/idempotent and comment preserving.
//! OWNER: tooling teammate.

const std = @import("std");

pub fn isUiPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zui");
}

pub fn formatSource(alloc: std.mem.Allocator, path: []const u8, source: []const u8) ![]u8 {
    _ = alloc;
    _ = path;
    _ = source;
    return error.NotImplemented;
}

pub fn formatUiSource(alloc: std.mem.Allocator, path: []const u8, source: []const u8) ![]u8 {
    _ = alloc;
    _ = path;
    _ = source;
    return error.NotImplemented;
}

test "fmt stub compiles" {
    try std.testing.expect(true);
}
