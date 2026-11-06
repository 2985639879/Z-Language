//! Z parser — recursive descent with error recovery (§8.3(2)).
//!
//! Produces `ast.File`. OWNER: frontend teammate.

const std = @import("std");
const token = @import("token.zig");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");

pub fn parseFile(alloc: std.mem.Allocator, source: []const u8, diags: *diag.DiagBag) !ast.File {
    const toks = try lexer.tokenize(alloc, source, diags);
    return parseTokens(alloc, toks, diags);
}

pub fn parseTokens(alloc: std.mem.Allocator, toks: []const token.Token, diags: *diag.DiagBag) !ast.File {
    _ = alloc;
    _ = toks;
    _ = diags;
    return error.NotImplemented;
}

test "parser stub compiles" {
    try std.testing.expect(true);
}
