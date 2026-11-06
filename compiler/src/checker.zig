//! Z semantic checker — name resolution, type checking, ownership/move,
//! borrow rules, error-union coverage, null safety, generic monomorphization.
//!
//! Fills a `types.Program` consumed by `codegen_c.zig`.
//! OWNER: semantics teammate.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");

pub fn check(alloc: std.mem.Allocator, ctx: *types.TypeCtx, file: *ast.File, diags: *diag.DiagBag) !types.Program {
    _ = alloc;
    _ = ctx;
    _ = file;
    _ = diags;
    return error.NotImplemented;
}

test "checker stub compiles" {
    try std.testing.expect(true);
}
