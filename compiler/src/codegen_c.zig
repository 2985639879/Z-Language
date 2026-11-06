//! Z -> C99 backend. OWNER: backend teammate.
//!
//! Zero-allocation error model (§6.3): error unions lower to a tagged struct
//! `{ uint32_t code; T value; }` returned by value; `!void` lowers to a bare
//! `uint32_t`. No setjmp/longjmp, no unwinding.
//! Safety checks are kept on (§8.4): array index bounds, overflow, null.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");

pub const Options = struct {
    program: *types.Program,
    file: *ast.File,
    module_name: []const u8,
    /// Emit a `main` that runs `#[test]` functions instead of the program main.
    test_mode: bool = false,
    /// Include-count for struct/enum declarations already emitted by imports.
    emit_runtime_decls: bool = true,
};

pub fn emit(alloc: std.mem.Allocator, opts: Options, writer: anytype) !void {
    _ = alloc;
    _ = opts;
    _ = writer;
    return error.NotImplemented;
}

test "codegen stub compiles" {
    try std.testing.expect(true);
}
