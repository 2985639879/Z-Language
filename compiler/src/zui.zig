//! `.zui` — declarative Windows UI files (§11.1).
//!
//! The parser/transformer runs at compile time: no runtime parser, no
//! interpretation, every event binding resolved to a Z function (§11.1.7).
//! OWNER: tooling teammate.

const std = @import("std");

pub fn dump(alloc: std.mem.Allocator, path: []const u8, source: []const u8, writer: anytype) !void {
    _ = alloc;
    _ = path;
    _ = source;
    _ = writer;
    return error.NotImplemented;
}

pub fn emitZ(alloc: std.mem.Allocator, path: []const u8, source: []const u8) ![]u8 {
    _ = alloc;
    _ = path;
    _ = source;
    return error.NotImplemented;
}

test "zui stub compiles" {
    try std.testing.expect(true);
}
