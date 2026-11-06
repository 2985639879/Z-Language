//! Build pipeline: source -> tokens -> AST -> checked Program -> C99 -> binary.
//!
//! OWNER: backend teammate. This is the only module that touches the
//! filesystem layout and spawns the C compiler (Zig's bundled clang via
//! `zig cc`), so that dev/prod builds are reproducible.
//!
//! Spec: §1.1(7) static self-contained binaries, §8.4 safe-by-default
//! (-O ReleaseSafe default), §12.1 dev vs prod backends.

const std = @import("std");
const diag = @import("diag.zig");

pub const Optimize = enum { Debug, ReleaseSafe, ReleaseFast };

pub const BuildOptions = struct {
    input: []const u8 = "",
    output: ?[]const u8 = null,
    optimize: Optimize = .ReleaseSafe,
    keep_c: bool = false,
    emit_c: bool = false,
    test_mode: bool = false,
    run_args: []const []const u8 = &.{},
};

/// Build `opts.input`, return the path of the produced binary.
/// Diagnostics are rendered to stderr; returns error.CompileFailed on failure.
pub fn build(alloc: std.mem.Allocator, opts: BuildOptions) ![]const u8 {
    _ = alloc;
    _ = opts;
    std.debug.print("z: pipeline.build not implemented yet\n", .{});
    return error.NotImplemented;
}

pub fn check(alloc: std.mem.Allocator, input: []const u8) !void {
    _ = alloc;
    _ = input;
    std.debug.print("z: pipeline.check not implemented yet\n", .{});
    return error.NotImplemented;
}

pub fn lint(alloc: std.mem.Allocator, input: []const u8) !void {
    _ = alloc;
    _ = input;
    std.debug.print("z: pipeline.lint not implemented yet\n", .{});
    return error.NotImplemented;
}

test "pipeline stub compiles" {
    try std.testing.expect(true);
}
