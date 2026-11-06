//! Z lexer — tokenizes source into the `token.Token` stream.
//!
//! §8.3(1): production path must use DFA/SIMD-style scanning for ASCII runs;
//! a per-character switch chain may exist only as a correctness reference
//! implementation used by differential tests.
//!
//! OWNER: frontend teammate. Contract: `token.zig`.

const std = @import("std");
const token = @import("token.zig");
const diag = @import("diag.zig");

/// Tokenize `source`. Tokens point into `source` (no copies of lexemes).
/// String literals are decoded into `alloc`.
pub fn tokenize(alloc: std.mem.Allocator, source: []const u8, diags: *diag.DiagBag) ![]token.Token {
    _ = alloc;
    _ = source;
    _ = diags;
    return error.NotImplemented;
}

test "lexer stub compiles" {
    try std.testing.expect(true);
}
